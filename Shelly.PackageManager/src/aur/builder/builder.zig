//! Non-root AUR package build engine. Orchestrates the build lifecycle
//! (review check, sources, lifecycle steps, package assembly) through the
//! focused sibling modules and keeps the public builder API.
const std = @import("std");
const trackReturnError = @import("diagnostics").captureError;
const diagnostics = @import("diagnostics");
const user_errors = @import("../../shared/user_errors.zig");
const builtin = @import("builtin");
pub const ShellyBuildConfiguration = @import("../shellybuild.zig").ShellyBuildConfiguration;
const pkgbuild_parser = @import("../../pkgbuild/pkgbuild_parser.zig");
const pkgbuild_execution = @import("../../pkgbuild/parser/execution.zig");
const PackageBuild = pkgbuild_parser.Pkgbuild;
const op_context = @import("operation_context");
const install_script = @import("../../pkgbuild/install_script.zig");
const metadata = @import("metadata.zig");
const security = @import("security.zig");
const steps = @import("steps.zig");
const build_path = @import("../build_path.zig");
const sources = @import("sources.zig");
const package_file = @import("package_file.zig");
const virtual_ownership = @import("virtual_ownership.zig");
const srcinfo = @import("../srcinfo.zig");

pub const pkgbuild_validation = @import("pkgbuild_validation.zig");
pub const PkgbuildValidation = pkgbuild_validation.PkgbuildValidation;
pub const pkgbuild_review = @import("pkgbuild_review.zig");
pub const checksum_update = @import("checksum_update.zig");
pub const metadata_update = @import("metadata_update.zig");
pub const pkgver_update = @import("pkgver_update.zig");
pub const PreparedPkgbuildReview = pkgbuild_review.PreparedPkgbuildReview;
pub const preparePkgbuildReview = pkgbuild_review.preparePkgbuildReview;
pub const sandbox = @import("sandbox.zig");

pub const requireNonRootEffectiveUid = security.requireNonRootEffectiveUid;
pub const uniqueWorkDirectory = security.uniqueWorkDirectory;
pub const secureBuilderProcess = security.secureBuilderProcess;
pub const setNoNewPrivs = security.setNoNewPrivs;

test {
    _ = @import("source_spec.zig");
    _ = @import("checksums.zig");
    _ = checksum_update;
    _ = metadata_update;
    _ = @import("metadata.zig");
    _ = @import("pkgver_update.zig");
    _ = @import("security.zig");
    _ = @import("sandbox.zig");
    _ = @import("steps.zig");
    _ = @import("sources.zig");
    _ = @import("package_file.zig");
    _ = @import("soname.zig");
    _ = @import("package_permissions.zig");
    _ = @import("virtual_ownership.zig");
}

pub const BuildArtifact = struct {
    path: [:0]u8,
    package_name: []const u8,

    pub fn deinit(self: BuildArtifact, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.package_name);
    }
};

pub fn deinitArtifacts(allocator: std.mem.Allocator, artifacts: []BuildArtifact) void {
    for (artifacts) |artifact| artifact.deinit(allocator);
    allocator.free(artifacts);
}

/// Native database used when collecting BUILDINFO after dependency installation.
/// Paths are borrowed and must remain valid until PackageBuilder.deinit().
pub const BuildDatabase = struct {
    const Manager = @import("../../alpm/manager.zig").Manager;
    backend: ?Manager.Backend = null,
    config_path: ?[]const u8 = null,
    root_directory: ?[]const u8 = null,
    database_path: ?[]const u8 = null,

    pub fn fromManager(manager: *const Manager, config_path: ?[]const u8) BuildDatabase {
        return .{
            .backend = manager.backend(),
            .config_path = config_path,
            .root_directory = manager.config.root_directory,
            .database_path = manager.config.database_path,
        };
    }

    pub fn initOptions(self: BuildDatabase) Manager.InitOptions {
        return .{
            .backend = self.backend,
            .config_path = self.config_path,
            .root_directory = self.root_directory,
            .database_path = self.database_path,
        };
    }
};

pub const BuildOptions = struct {
    run_check: bool,
    run_verify: bool = true,
    overwrite: bool,
    clean_after_success: bool,
    skip_source_pgp_verification: bool = false,
    /// Optional keyring override for isolated builds and tests. Production
    /// callers normally leave this null so GnuPG uses the invoking user's
    /// keyring through the builder's sanitized environment.
    source_pgp_gnupg_home: ?[]const u8 = null,
    /// Signs each published package archive with a detached binary OpenPGP
    /// signature, matching makepkg's --sign behavior.
    sign: bool = false,
    /// Key id or fingerprint passed to GPG's --local-user when signing; null
    /// selects the default key from the invoking user's keyring, matching
    /// makepkg's GPGKEY.
    sign_key: ?[]const u8 = null,
    /// Optional signing keyring override for isolated builds and tests.
    /// Production callers normally leave this null so GnuPG uses the
    /// invoking user's keyring through the builder's sanitized environment.
    sign_gnupg_home: ?[]const u8 = null,
    start_directory: []const u8,
    work_directory: []const u8,
    package_destination: []const u8,
    source_destination: []const u8,
    log_destination: []const u8,
    /// Exact PKGBUILD path used for the final in-process integrity check.
    /// It may be omitted only by unit-test fixtures.
    pkgbuild_path: ?[]const u8 = null,
    /// Allows callers with an already-verified source tree to use the custom
    /// packaging machinery without reacquiring sources. Normal AUR builds must
    /// leave this false so PackageBuilder creates $srcdir itself.
    sources_prepared: bool = false,
    /// Digest of the PKGBUILD and its reviewed local/install files. Every
    /// caller must prepare and verify this snapshot before execution.
    reviewed_pkgbuild_digest: ?[std.crypto.hash.sha2.Sha256.digest_length]u8 = null,
    /// True when the digest is an unattended caller's policy boundary. A
    /// changed final input set must fail instead of asking another question.
    review_digest_is_automation: bool = false,
    /// SHA-256 of only the PKGBUILD, for BUILDINFO v2.
    pkgbuild_sha256sum: ?[std.crypto.hash.sha2.Sha256.digest_length]u8 = null,
    /// Optional deterministic build-environment snapshot. Otherwise the builder
    /// reads native_database at metadata-generation time.
    installed_packages: ?[]const []const u8 = null,
    native_database: BuildDatabase = .{},
    /// Byte-exact install scripts retained by the approved package review.
    install_scripts: []const install_script.Script = &.{},
    /// Byte-exact local and auxiliary files retained by package review.
    reviewed_files: []const pkgbuild_review.ReviewedFile = &.{},
    /// Build every member in the final, sandbox-evaluated `pkgname` array.
    /// Direct PKGBUILD builds set this when no explicit `--package` selection
    /// was supplied. AUR/install callers keep the default and build only the
    /// names in `requested_names`.
    build_all_members: bool = false,
    /// Wrapper command prefix used to confine lifecycle steps with Landlock
    /// when `[sandbox] enabled` is set. Production callers leave this null so
    /// steps re-execute the current executable's `__sandbox-exec` entry
    /// point; tests inject a passthrough stub.
    sandbox_wrapper_prefix: ?[]const []const u8 = null,
};

pub const BuilderErrors = error{
    BuildFailed,
    OutOfMemory,
    Cancelled,
    AlreadyBuilt,
    BuilderMustNotRunAsRoot,
    UnreviewedBuilderRequest,
    ReviewedPkgbuildChanged,
    BuildDirectoryNotWritable,
    PrivilegedPackageOperationUnsupported,
    SandboxUnsupported,
    InvalidSourceDateEpoch,
};

pub const FailureLocation = struct {
    package_name: ?[]const u8 = null,
    step_name: ?[]const u8 = null,
    /// Metadata key whose value was rejected while writing package metadata.
    rejected_field: ?[]const u8 = null,
};

/// Non-root standalone package build engine.
pub const PackageBuilder = struct {
    allocator: std.mem.Allocator,
    package_builds: []PackageBuild,
    operation_context: *op_context.OperationContext,
    shellybuild_config: ShellyBuildConfiguration,
    requested_names: []const []const u8,
    options: BuildOptions,
    environ: std.process.Environ,
    io: std.Io,
    owned_environ: ?std.process.Environ = null,
    failure_location: FailureLocation = .{},
    active_operation: ?*op_context.Operation = null,
    active_log: ?*steps.BuildLog = null,
    /// Resolved once before any PKGBUILD code runs. A caller-provided value is
    /// retained; otherwise this is the native builder's start timestamp.
    source_date_epoch: ?i64 = null,
    /// Owned package names produced when sandboxed top-level evaluation turns
    /// statically unresolved split-package names into their final values.
    evaluated_requested_names: ?[][]const u8 = null,
    /// Owned replacement builds used when runtime evaluation changes the
    /// number of selected split-package members. The inputs passed to init are
    /// borrowed, so only this replacement slice is released by deinit.
    evaluated_package_builds: ?[]PackageBuild = null,
    /// Captured by the pkgver step; consumed after its borrowed plan returns.
    pending_pkgver: ?[]u8 = null,
    /// Ownership requested by the currently executing package step. This is
    /// converted to archive metadata and cleared before the next split member.
    virtual_ownership_tracker: ?virtual_ownership.Tracker = null,

    pub fn init(
        allocator: std.mem.Allocator,
        package_builds: []PackageBuild,
        operation_context: *op_context.OperationContext,
        shellybuild_configuration: ShellyBuildConfiguration,
        requested_names: []const []const u8,
        options: BuildOptions,
        environ: std.process.Environ,
        io: std.Io,
    ) !*PackageBuilder {
        if (package_builds.len == 0 or package_builds.len != requested_names.len)
            return error.InvalidBuildInput;
        const self = allocator.create(PackageBuilder) catch |err| {
            return err;
        };

        self.* = PackageBuilder{
            .allocator = allocator,
            .package_builds = package_builds,
            .operation_context = operation_context,
            .shellybuild_config = shellybuild_configuration,
            .requested_names = requested_names,
            .options = options,
            .environ = environ,
            .io = io,
        };

        return self;
    }

    pub fn deinit(self: *PackageBuilder) void {
        self.clearVirtualOwnership();
        if (self.pending_pkgver) |version| self.allocator.free(version);
        if (self.evaluated_package_builds) |builds| {
            for (builds) |*package_build| package_build.deinit(self.allocator);
            self.allocator.free(builds);
        }
        if (self.evaluated_requested_names) |names| {
            for (names) |name| self.allocator.free(name);
            self.allocator.free(names);
        }
        if (self.owned_environ) |owned| owned.block.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn clearVirtualOwnership(self: *PackageBuilder) void {
        if (self.virtual_ownership_tracker) |*tracker| tracker.deinit();
        self.virtual_ownership_tracker = null;
    }

    /// Every subprocess receives the same build-scoped PATH. Only prepare
    /// this after the non-root guard; root cannot validate user access.
    fn prepareBuildEnvironment(self: *PackageBuilder, operation: *op_context.Operation) !void {
        if (self.owned_environ != null) return;
        var bad_path: ?[]const u8 = null;
        const path = build_path.resolve(self.allocator, self.io, self.shellybuild_config.build.extra_path, &bad_path) catch |err| {
            if (bad_path) |invalid| {
                const message = try std.fmt.allocPrint(self.allocator, "Cannot use build.extra_path directory '{0f}': {1s} Configure an absolute directory searchable by the build user.\n\nTechnical details: {2s}", .{ diagnostics.safe(invalid), diagnostics.cause(err), @errorName(err) });
                defer self.allocator.free(message);
                operation.reportError(err, message, "build configuration", null, false);
            }
            return err;
        };
        defer self.allocator.free(path);
        var environment = try self.environ.createMap(self.allocator);
        defer environment.deinit();
        // the sandbox denies these under $HOME. git fails on an unreadable
        // ~/.gitconfig, and meson uses ccache from PATH on its own.
        if (self.shellybuild_config.sandbox.enabled) {
            if (environment.get("GIT_CONFIG_GLOBAL") == null)
                try environment.put("GIT_CONFIG_GLOBAL", "/dev/null");
            if (!self.shellybuild_config.build.ccache and environment.get("CCACHE_DISABLE") == null)
                try environment.put("CCACHE_DISABLE", "1");
        }
        for (self.shellybuild_config.build.env) |assignment| {
            const config = @import("../shellybuild.zig");
            config.validateEnvironmentAssignment(assignment) catch |err| {
                const message = try std.fmt.allocPrint(self.allocator, "Invalid build.env variable '{f}': {s}.", .{
                    diagnostics.safe(assignment.name), config.environmentErrorReason(err),
                });
                defer self.allocator.free(message);
                operation.reportError(err, message, "build configuration", null, false);
                return err;
            };
            try environment.put(assignment.name, assignment.value);
        }
        try environment.put("PATH", path);
        const owned: std.process.Environ = .{ .block = try environment.createPosixBlock(self.allocator, .{}) };
        self.owned_environ = owned;
        self.environ = owned;
    }

    fn resolveSourceDateEpoch(self: *PackageBuilder) !void {
        if (self.source_date_epoch != null) return;

        if (self.environ.getPosix("SOURCE_DATE_EPOCH")) |value| {
            // makepkg treats an empty variable like an unset one, but rejects
            // every non-empty value containing anything except decimal digits.
            if (value.len > 0) {
                for (value) |byte| if (!std.ascii.isDigit(byte))
                    return error.InvalidSourceDateEpoch;
                self.source_date_epoch = std.fmt.parseInt(i64, value, 10) catch
                    return error.InvalidSourceDateEpoch;
                return;
            }
        }

        const now = std.Io.Clock.real.now(self.io).toSeconds();
        if (now < 0) return error.InvalidSourceDateEpoch;
        self.source_date_epoch = now;
    }

    pub fn BuildPackage(self: *PackageBuilder) BuilderErrors![]BuildArtifact {
        const artifacts = self.run() catch |err|
            return security.narrowBuilderError(err);
        return artifacts;
    }

    /// Compatibility entry point that owns its operation lifecycle. Commands
    /// with an existing operation should call `runWithOperation` instead.
    pub fn run(self: *PackageBuilder) ![]BuildArtifact {
        var operation = self.operation_context.begin(op_context.OperationDescriptor{ .backend = .aur, .kind = .build, .subject = "Package Build" });
        var completion: op_context.CompletionStatus = .failed;
        defer operation.finish(completion);
        const artifacts = self.runWithOperation(&operation) catch |err| {
            if (err == error.Cancelled) {
                completion = .cancelled;
                return err;
            }
            if (err != error.StepFailed) {
                const message = try user_errors.format(self.allocator, err, .{
                    .operation = "the package build",
                    .subject = if (self.requested_names.len > 0) self.requested_names[0] else null,
                });
                defer self.allocator.free(message);
                operation.reportError(err, message, "build", null, false);
            }
            return err;
        };
        completion = .success;
        return artifacts;
    }

    /// Runs the standalone build core inside a caller-owned operation.
    pub fn runWithOperation(
        self: *PackageBuilder,
        operation: *op_context.Operation,
    ) ![]BuildArtifact {
        try @import("archive").validateCompression(self.shellybuild_config.package.extension, self.shellybuild_config.package.compression_level);
        const reviewed_digest = self.options.reviewed_pkgbuild_digest orelse
            return error.UnreviewedBuilderRequest;
        if (self.options.pkgbuild_path) |pkgbuild_path| {
            const current_pkgbuild = try std.Io.Dir.cwd().readFileAlloc(
                self.io,
                pkgbuild_path,
                self.allocator,
                .limited(32 * 1024 * 1024),
            );
            defer self.allocator.free(current_pkgbuild);
            var current_review = try preparePkgbuildReview(
                self.allocator,
                self.io,
                self.options.start_directory,
                current_pkgbuild,
                self.package_builds,
            );
            defer current_review.deinit();
            if (!std.mem.eql(u8, &reviewed_digest, &current_review.digest))
                return error.ReviewedPkgbuildChanged;
            if (!package_file.installScriptsMatch(self, current_review.install_scripts))
                return error.ReviewedPkgbuildChanged;
            if (!package_file.reviewedFilesMatch(self, current_review.reviewed_files))
                return error.ReviewedPkgbuildChanged;
            self.options.pkgbuild_sha256sum = current_review.pkgbuild_digest;
        } else if (!builtin.is_test) return error.UnreviewedBuilderRequest;
        if (self.active_operation != null) return error.BuildAlreadyRunning;
        self.active_operation = operation;
        defer self.active_operation = null;
        self.failure_location = .{};
        try self.resolveSourceDateEpoch();
        try steps.validateBuildDirectories(self);
        var log = try steps.openBuildLog(self);
        defer log.close();
        self.active_log = &log;
        defer self.active_log = null;
        try log.writeRecord("build", "started");
        if (self.shellybuild_config.package.compression_level) |preset| {
            const format = try @import("archive").compression_policy.Format.fromPath(self.shellybuild_config.package.extension);
            const message = try std.fmt.allocPrint(self.allocator, "preset {d} ({s}), {s} level {s}", .{
                @backingInt(preset), @tagName(preset), format.filterName(), preset.backendLevel(format),
            });
            defer self.allocator.free(message);
            try log.writeRecord("compression", message);
        }
        const artifacts = self.buildPackage(operation) catch |err| {
            const location = self.failure_location;
            const detail = if (location.rejected_field) |field|
                std.fmt.allocPrint(self.allocator, "{s}: {s}: {s} (rejected metadata field: {s})", .{
                    location.package_name orelse self.requested_names[0],
                    location.step_name orelse "build",
                    @errorName(err),
                    field,
                }) catch null
            else
                std.fmt.allocPrint(self.allocator, "{s}: {s}: {s}", .{
                    location.package_name orelse self.requested_names[0],
                    location.step_name orelse "build",
                    @errorName(err),
                }) catch null;
            if (detail) |message| {
                defer self.allocator.free(message);
                log.writeRecord("error", message) catch {};
            }
            log.writeRecord("status", if (err == error.Cancelled) "cancelled" else "failed") catch {};
            return err;
        };
        log.writeRecord("status", "success") catch |err| {
            deinitArtifacts(self.allocator, artifacts);
            return err;
        };
        return artifacts;
    }

    /// Evaluates only top-level PKGBUILD metadata in the normal lifecycle
    /// sandbox, reparses the resulting package set, and returns the complete
    /// review snapshot. No sources are acquired and no lifecycle function is
    /// invoked. The returned review is owned by the caller.
    pub fn prepareFinalReviewWithOperation(
        self: *PackageBuilder,
        operation: *op_context.Operation,
    ) !PreparedPkgbuildReview {
        const pkgbuild_path = self.options.pkgbuild_path orelse
            return error.UnreviewedBuilderRequest;
        if (self.active_operation != null) return error.BuildAlreadyRunning;
        self.active_operation = operation;
        defer self.active_operation = null;
        try security.secureBuilderProcess();
        try self.prepareBuildEnvironment(operation);
        try self.requireSandboxAvailability();
        try self.resolveSourceDateEpoch();

        var evaluated = try self.resolveEvaluatedBuilds(operation);
        defer evaluated.deinit(self.allocator);
        const content = try std.Io.Dir.cwd().readFileAlloc(
            self.io,
            pkgbuild_path,
            self.allocator,
            .limited(32 * 1024 * 1024),
        );
        defer self.allocator.free(content);
        return preparePkgbuildReview(
            self.allocator,
            self.io,
            self.options.start_directory,
            content,
            self.package_builds,
        );
    }

    const MetadataMode = enum { evaluate_only, refresh_version, update_checksums };

    /// Evaluates reviewed dependency declarations without acquiring sources,
    /// invoking lifecycle functions, or updating the PKGBUILD. Build tools may
    /// not be installed yet when the AUR coordinator calls this entry point.
    pub fn writeDependencySrcinfoWithOperation(
        self: *PackageBuilder,
        operation: *op_context.Operation,
        writer: *std.Io.Writer,
    ) !void {
        try self.writeMetadataWithOperation(operation, writer, .evaluate_only);
    }

    /// Resolves reviewed top-level PKGBUILD metadata in the normal lifecycle
    /// sandbox. When pkgver() exists, prepares sources and updates the version
    /// before writing SRCINFO. Never invokes build(), check(), or package().
    pub fn writeSrcinfoWithOperation(
        self: *PackageBuilder,
        operation: *op_context.Operation,
        writer: *std.Io.Writer,
    ) !void {
        try self.writeMetadataWithOperation(operation, writer, .refresh_version);
    }

    /// Caller supplies a staged PKGBUILD. Uses the same generator and pkgver
    /// lifecycle as --makesrcinfo, refreshing sums before and after pkgver.
    pub fn updateChecksumsWithOperation(self: *PackageBuilder, operation: *op_context.Operation, writer: *std.Io.Writer) !void {
        try self.writeMetadataWithOperation(operation, writer, .update_checksums);
    }

    fn writeMetadataWithOperation(self: *PackageBuilder, operation: *op_context.Operation, writer: *std.Io.Writer, mode: MetadataMode) !void {
        var returned_error: ?anyerror = null;
        const update_checksums = mode == .update_checksums;
        errdefer {
            const err = returned_error.?;
            // Step failures already publish their command and exit status.
            // Publish early metadata errors too, so session logs retain them.
            if (err != error.Cancelled and err != error.StepFailed) {
                const message = @import("../../shared/user_errors.zig").format(self.allocator, err, .{
                    .operation = ".SRCINFO generation",
                    .subject = if (self.requested_names.len > 0) self.requested_names[0] else null,
                }) catch null;
                if (message) |detail| {
                    defer self.allocator.free(detail);
                    operation.reportError(err, detail, "metadata", null, false);
                }
            }
        }
        const reviewed_digest = self.options.reviewed_pkgbuild_digest orelse
            return trackReturnError(error.UnreviewedBuilderRequest, &returned_error);
        const pkgbuild_path = self.options.pkgbuild_path orelse
            return trackReturnError(error.UnreviewedBuilderRequest, &returned_error);
        const current_pkgbuild = try trackReturnError(std.Io.Dir.cwd().readFileAlloc(
            self.io,
            pkgbuild_path,
            self.allocator,
            .limited(32 * 1024 * 1024),
        ), &returned_error);
        defer self.allocator.free(current_pkgbuild);
        var current_review = try trackReturnError(preparePkgbuildReview(
            self.allocator,
            self.io,
            self.options.start_directory,
            current_pkgbuild,
            self.package_builds,
        ), &returned_error);
        defer current_review.deinit();
        if (!std.mem.eql(u8, &reviewed_digest, &current_review.digest))
            return trackReturnError(error.ReviewedPkgbuildChanged, &returned_error);
        if (!package_file.installScriptsMatch(self, current_review.install_scripts))
            return trackReturnError(error.ReviewedPkgbuildChanged, &returned_error);
        if (!package_file.reviewedFilesMatch(self, current_review.reviewed_files))
            return trackReturnError(error.ReviewedPkgbuildChanged, &returned_error);

        if (self.active_operation != null) return trackReturnError(error.BuildAlreadyRunning, &returned_error);
        self.active_operation = operation;
        defer self.active_operation = null;
        try trackReturnError(security.secureBuilderProcess(), &returned_error);
        try trackReturnError(self.prepareBuildEnvironment(operation), &returned_error);
        try trackReturnError(self.requireSandboxAvailability(), &returned_error);
        try trackReturnError(self.resolveSourceDateEpoch(), &returned_error);

        var evaluated = try trackReturnError(self.resolveEvaluatedBuilds(operation), &returned_error);
        defer evaluated.deinit(self.allocator);
        var resolved_review = try trackReturnError(preparePkgbuildReview(
            self.allocator,
            self.io,
            self.options.start_directory,
            current_pkgbuild,
            self.package_builds,
        ), &returned_error);
        defer resolved_review.deinit();
        if (!std.mem.eql(u8, &reviewed_digest, &resolved_review.digest))
            return trackReturnError(error.ReviewedPkgbuildChanged, &returned_error);
        try trackReturnError(resolved_review.verifyCurrent(
            self.allocator,
            self.io,
            pkgbuild_path,
            self.options.start_directory,
        ), &returned_error);
        try trackReturnError(self.validatePackageFunctions(), &returned_error);
        const original_install_scripts = self.options.install_scripts;
        const original_reviewed_files = self.options.reviewed_files;
        defer {
            self.options.install_scripts = original_install_scripts;
            self.options.reviewed_files = original_reviewed_files;
        }
        self.options.install_scripts = resolved_review.install_scripts;
        self.options.reviewed_files = resolved_review.reviewed_files;
        if (update_checksums) {
            try trackReturnError(steps.validateBuildDirectories(self), &returned_error);
            try trackReturnError(self.refreshChecksums(operation, &resolved_review, &evaluated), &returned_error);
        }
        if (mode != .evaluate_only and self.hasSharedPhase("pkgver")) {
            try trackReturnError(steps.validateBuildDirectories(self), &returned_error);
            try trackReturnError(self.prepareVersion(operation, &resolved_review, true, update_checksums), &returned_error);
            // Source the updated file again for SRCINFO's scalar/array overrides.
            // Never reuse the snapshot taken before pkgver() ran.
            const refreshed = try trackReturnError(self.resolveEvaluatedBuilds(operation), &returned_error);
            evaluated.deinit(self.allocator);
            evaluated = refreshed;
            if (update_checksums) try trackReturnError(self.refreshChecksums(operation, &resolved_review, &evaluated), &returned_error);
        }
        try trackReturnError(resolved_review.verifyCurrent(self.allocator, self.io, pkgbuild_path, self.options.start_directory), &returned_error);
        const final_pkgbuild = try trackReturnError(std.Io.Dir.cwd().readFileAlloc(
            self.io,
            pkgbuild_path,
            self.allocator,
            .limited(32 * 1024 * 1024),
        ), &returned_error);
        defer self.allocator.free(final_pkgbuild);
        var final_review = try trackReturnError(preparePkgbuildReview(self.allocator, self.io, self.options.start_directory, final_pkgbuild, self.package_builds), &returned_error);
        defer final_review.deinit();
        if (!std.mem.eql(u8, &resolved_review.digest, &final_review.digest))
            return trackReturnError(error.ReviewedPkgbuildChanged, &returned_error);
        try trackReturnError(self.validatePackageFunctions(), &returned_error);
        try trackReturnError(srcinfo.writePkgbuild(
            self.allocator,
            self.io,
            writer,
            final_pkgbuild,
            .{
                .package_carch = self.shellybuild_config.build.carch,
                .dynamic_functions = &evaluated.functions,
                .dynamic_overrides = if (evaluated.scalars.count() > 0) &evaluated.scalars else null,
                .dynamic_unsets = if (evaluated.unset_scalars.count() > 0) &evaluated.unset_scalars else null,
                .dynamic_array_overrides = &evaluated.arrays,
                .dynamic_array_unsets = if (evaluated.unset_arrays.count() > 0) &evaluated.unset_arrays else null,
                .dynamic_assoc_overrides = &evaluated.assoc_arrays,
            },
        ), &returned_error);
    }

    fn buildPackage(self: *PackageBuilder, operation: *op_context.Operation) ![]BuildArtifact {
        try security.secureBuilderProcess();
        try self.prepareBuildEnvironment(operation);
        try self.requireSandboxAvailability();
        var resolved_review: ?PreparedPkgbuildReview = null;
        defer if (resolved_review) |*review| review.deinit();
        var original_review_digest = self.options.reviewed_pkgbuild_digest;
        const original_install_scripts = self.options.install_scripts;
        const original_reviewed_files = self.options.reviewed_files;
        defer {
            self.options.reviewed_pkgbuild_digest = original_review_digest;
            self.options.install_scripts = original_install_scripts;
            self.options.reviewed_files = original_reviewed_files;
        }
        // Production builds always have a reviewed PKGBUILD path. Source it
        // once in the lifecycle sandbox so shell-created scalar state (not
        // just statically recognizable assignments) is reflected in the
        // execution plan. Path-less unit fixtures retain their lightweight
        // static-only behavior.
        if (self.options.pkgbuild_path != null) {
            var evaluated = try self.resolveEvaluatedBuilds(operation);
            defer evaluated.deinit(self.allocator);
            const pkgbuild_path = self.options.pkgbuild_path orelse
                return error.UnreviewedBuilderRequest;
            const content = try std.Io.Dir.cwd().readFileAlloc(
                self.io,
                pkgbuild_path,
                self.allocator,
                .limited(32 * 1024 * 1024),
            );
            defer self.allocator.free(content);
            resolved_review = try preparePkgbuildReview(
                self.allocator,
                self.io,
                self.options.start_directory,
                content,
                self.package_builds,
            );
            const review = &resolved_review.?;
            const prior_digest = original_review_digest orelse
                return error.UnreviewedBuilderRequest;
            if (!std.mem.eql(u8, &prior_digest, &review.digest)) {
                if (self.options.review_digest_is_automation)
                    return error.ReviewedPkgbuildChanged;
                var answer = try operation.ask(.{
                    .kind = .review_changes,
                    .prompt = "Review files discovered by sandboxed PKGBUILD evaluation?",
                    .review = .{
                        .subject = self.requested_names[0],
                        .old_content = content,
                        .new_content = content,
                        .findings = review.findings,
                        .related_files = review.related_files,
                    },
                    .default_response = .declined,
                });
                defer answer.deinit(self.allocator);
                if (answer.response != .accepted)
                    return error.PkgbuildReviewDeclined;
            }
            try review.verifyCurrent(
                self.allocator,
                self.io,
                pkgbuild_path,
                self.options.start_directory,
            );
            self.options.reviewed_pkgbuild_digest = review.digest;
            self.options.install_scripts = review.install_scripts;
            self.options.reviewed_files = review.reviewed_files;
        }
        try self.validatePackageFunctions();
        try self.prepareVersion(operation, if (resolved_review) |*review| review else null, false, false);
        original_review_digest = self.options.reviewed_pkgbuild_digest;
        try self.runSharedPhase(operation, "build");
        if (self.options.run_check) try self.runSharedPhase(operation, "check");

        var artifacts: std.ArrayList(BuildArtifact) = .empty;
        errdefer {
            for (artifacts.items) |artifact| {
                package_file.removePublishedArtifact(self, artifact.path);
                artifact.deinit(self.allocator);
            }
            artifacts.deinit(self.allocator);
        }

        for (self.package_builds, self.requested_names) |*package_build, requested_name| {
            if (!package_file.packageSupportsArchitecture(self, package_build)) continue;
            try package_file.preparePackageDirectory(self, package_build);
            const approved_install = if (package_build.install_file) |value|
                try self.allocator.dupe(u8, value)
            else
                null;
            defer if (approved_install) |value| self.allocator.free(value);
            const approved_changelog = if (package_build.changelog_file) |value|
                try self.allocator.dupe(u8, value)
            else
                null;
            defer if (approved_changelog) |value| self.allocator.free(value);
            const package_step = if (package_build.execution) |execution|
                steps.findPackageStep(execution.steps)
            else
                null;
            if (package_step == null and
                (package_build.has_generic_package_function or package_build.has_selected_package_function))
                return error.MissingPackageStep;
            const artifact = artifact: {
                self.clearVirtualOwnership();
                defer self.clearVirtualOwnership();
                // Valid single-package PKGBUILDs may have no package function.
                // They still produce an archive containing package metadata.
                if (package_step) |step| {
                    const execution = package_build.execution.?;
                    try steps.runStep(
                        self,
                        operation,
                        requested_name,
                        step.name,
                        execution.package_prelude,
                        execution.package_helpers,
                        step.body,
                        null,
                    );
                }
                if (!metadata.reviewedAuxiliarySelectionMatches(approved_install, package_build.install_file) or
                    !metadata.reviewedAuxiliarySelectionMatches(approved_changelog, package_build.changelog_file))
                    return error.ReviewedPkgbuildChanged;
                break :artifact try package_file.assemblePackage(self, package_build);
            };
            artifacts.append(self.allocator, artifact) catch |err| {
                package_file.removePublishedArtifact(self, artifact.path);
                artifact.deinit(self.allocator);
                return err;
            };
        }

        if (self.options.clean_after_success) {
            for ([_][]const u8{ "src", "pkg" }) |name| {
                const path = try std.fs.path.join(self.allocator, &.{ self.options.work_directory, name });
                defer self.allocator.free(path);
                const cleanup = if (std.mem.eql(u8, name, "pkg"))
                    package_file.cleanPackageTree(self)
                else
                    std.Io.Dir.cwd().deleteTree(self.io, path);
                cleanup catch |err| {
                    const message = try std.fmt.allocPrint(self.allocator, "The build completed, but Shelly could not remove the temporary files in \"{s}\". You can remove them when they are no longer needed.", .{path});
                    defer self.allocator.free(message);
                    operation.reportError(err, message, "build", null, true);
                };
            }
        }

        return artifacts.toOwnedSlice(self.allocator);
    }

    fn refreshChecksums(self: *PackageBuilder, operation: *op_context.Operation, review: *PreparedPkgbuildReview, evaluated: *steps.DynamicMetadataOverrides) !void {
        const path = self.options.pkgbuild_path.?;
        try review.verifyCurrent(self.allocator, self.io, path, self.options.start_directory);
        const original = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(32 * 1024 * 1024));
        defer self.allocator.free(original);
        const updated = try checksum_update.generate(self, operation, evaluated, original);
        defer self.allocator.free(updated);
        if (!try pkgver_update.write(self.allocator, self.io, path, original, updated)) return error.PkgbuildNotWritable;
        const expected = pkgbuild_review.digestPreparedReview(updated, review.reviewed_files);
        self.options.reviewed_pkgbuild_digest = expected;
        var digest: pkgbuild_review.Digest = undefined;
        std.crypto.hash.sha2.Sha256.hash(updated, &digest, .{});
        self.options.pkgbuild_sha256sum = digest;
        var refreshed = try self.resolveEvaluatedBuilds(operation);
        errdefer refreshed.deinit(self.allocator);
        try checksum_update.verifyRendered(self.allocator, self.io, updated, evaluated, &refreshed);
        var refreshed_review = try preparePkgbuildReview(self.allocator, self.io, self.options.start_directory, updated, self.package_builds);
        errdefer refreshed_review.deinit();
        if (!std.mem.eql(u8, &expected, &refreshed_review.digest)) return error.ReviewedPkgbuildChanged;
        try refreshed_review.verifyCurrent(self.allocator, self.io, path, self.options.start_directory);
        review.deinit();
        review.* = refreshed_review;
        evaluated.deinit(self.allocator);
        evaluated.* = refreshed;
        self.options.install_scripts = review.install_scripts;
        self.options.reviewed_files = review.reviewed_files;
    }

    fn hasSharedPhase(self: *const PackageBuilder, phase: []const u8) bool {
        const execution = self.package_builds[0].execution orelse return false;
        for (execution.steps) |step| {
            if (std.mem.eql(u8, step.name, phase)) return true;
        }
        return false;
    }

    fn runSharedPhase(self: *PackageBuilder, operation: *op_context.Operation, phase: []const u8) !void {
        const execution = self.package_builds[0].execution orelse return;
        const step = for (execution.steps) |candidate| {
            if (std.mem.eql(u8, candidate.name, phase)) break candidate;
        } else return;
        try steps.runStep(self, operation, self.requested_names[0], step.name, execution.shared_prelude, execution.shared_helpers, step.body, null);
    }

    /// Shared source/prepare/pkgver lifecycle. No execution-plan pointers may
    /// survive finishPkgver, which can replace all evaluated package members.
    fn prepareVersion(
        self: *PackageBuilder,
        operation: *op_context.Operation,
        review: ?*PreparedPkgbuildReview,
        require_writeback: bool,
        refresh_source_review: bool,
    ) !void {
        if (!self.options.sources_prepared) try sources.prepareSources(self, operation);
        try self.runSharedPhase(operation, "prepare");
        try self.runSharedPhase(operation, "pkgver");
        if (self.pending_pkgver != null)
            try self.finishPkgver(operation, review orelse return error.UnreviewedBuilderRequest, require_writeback, refresh_source_review);
    }

    fn finishPkgver(self: *PackageBuilder, operation: *op_context.Operation, review: *PreparedPkgbuildReview, require_writeback: bool, refresh_source_review: bool) !void {
        const version = self.pending_pkgver.?;
        self.pending_pkgver = null;
        defer self.allocator.free(version);
        if (std.mem.eql(u8, version, self.package_builds[0].pkg_version orelse "")) return;
        const path = self.options.pkgbuild_path.?;
        try review.verifyCurrent(self.allocator, self.io, path, self.options.start_directory);
        const original = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(32 * 1024 * 1024));
        defer self.allocator.free(original);
        var original_digest: pkgbuild_review.Digest = undefined;
        std.crypto.hash.sha2.Sha256.hash(original, &original_digest, .{});
        if (!std.mem.eql(u8, &original_digest, &review.pkgbuild_digest)) return error.ReviewedPkgbuildChanged;
        const updated = try pkgver_update.render(self.allocator, original, version);
        defer self.allocator.free(updated);
        if (!try pkgver_update.write(self.allocator, self.io, path, original, updated)) {
            if (require_writeback) return error.PkgbuildNotWritable;
            operation.status(.warning, "PKGBUILD is not writable; keeping the original package version and release", "build.pkgver", null);
            return;
        }
        const updated_digest = pkgbuild_review.digestPreparedReview(updated, review.reviewed_files);
        // Only the controlled edit is approved. Newly discovered inputs or
        // any other modification must still pass the normal review boundary.
        self.options.reviewed_pkgbuild_digest = updated_digest;
        var updated_pkgbuild_digest: pkgbuild_review.Digest = undefined;
        std.crypto.hash.sha2.Sha256.hash(updated, &updated_pkgbuild_digest, .{});
        self.options.pkgbuild_sha256sum = updated_pkgbuild_digest;
        self.failure_location = .{};
        var evaluated = try self.resolveEvaluatedBuilds(operation);
        defer evaluated.deinit(self.allocator);
        self.failure_location = .{};
        var refreshed = try preparePkgbuildReview(self.allocator, self.io, self.options.start_directory, updated, self.package_builds);
        errdefer refreshed.deinit();
        if (!std.mem.eql(u8, &updated_digest, &refreshed.digest)) {
            if (!refresh_source_review or self.options.review_digest_is_automation) return error.ReviewedPkgbuildChanged;
            // A new version can select new local source filenames. The
            // metadata updater hashes them next; existing reviewed inputs
            // must still match the snapshot taken before pkgver().
            var controlled_review = review.*;
            controlled_review.digest = updated_digest;
            try controlled_review.verifyCurrent(self.allocator, self.io, path, self.options.start_directory);
        }
        self.options.reviewed_pkgbuild_digest = refreshed.digest;
        try refreshed.verifyCurrent(self.allocator, self.io, path, self.options.start_directory);
        try self.validatePackageFunctions();
        const message = try std.fmt.allocPrint(self.allocator, "Updated version: {s}-{s}", .{ self.package_builds[0].pkg_version orelse "", self.package_builds[0].pkg_rel orelse "" });
        defer self.allocator.free(message);
        review.deinit();
        review.* = refreshed;
        self.options.install_scripts = review.install_scripts;
        self.options.reviewed_files = review.reviewed_files;
        operation.status(.information, message, "build.pkgver", null);
    }

    /// Sources the reviewed PKGBUILD in the sandbox and reparses it with the
    /// resulting scalar, indexed-array, and function state. This makes
    /// source acquisition and lifecycle steps share one coherent top-level
    /// shell state. Replaces `package_builds` contents in place.
    fn resolveEvaluatedBuilds(
        self: *PackageBuilder,
        operation: *op_context.Operation,
    ) !steps.DynamicMetadataOverrides {
        var evaluated = try steps.evaluateDynamicMetadata(self, operation);
        errdefer evaluated.deinit(self.allocator);
        // Reparsing replaces package metadata (and its borrowed name). Keep the
        // stage, but let failure logging use the current owned requested name.
        self.failure_location.package_name = null;
        try self.resolveEvaluatedRequestedNames(
            if (evaluated.scalars.count() > 0) &evaluated.scalars else null,
            if (evaluated.unset_scalars.count() > 0) &evaluated.unset_scalars else null,
            &evaluated.arrays,
            if (evaluated.unset_arrays.count() > 0) &evaluated.unset_arrays else null,
            &evaluated.assoc_arrays,
        );
        try self.reparseEvaluatedBuilds(
            &evaluated.functions,
            if (evaluated.scalars.count() > 0) &evaluated.scalars else null,
            if (evaluated.unset_scalars.count() > 0) &evaluated.unset_scalars else null,
            &evaluated.arrays,
            if (evaluated.unset_arrays.count() > 0) &evaluated.unset_arrays else null,
            &evaluated.assoc_arrays,
        );
        try self.applyShellOptionDelta(evaluated.shell_options);
        try self.applyAssociativeArrayOverrides(&evaluated.assoc_arrays);
        return evaluated;
    }

    /// Replays Bash's associative arrays into the lifecycle preludes so helper
    /// state such as `declare -Ag` architecture maps survives the handoff from
    /// metadata evaluation to the steps that call the lifecycle functions.
    /// Applied after the statically reconstructed declarations so the
    /// evaluated state, like the sourced PKGBUILD, has the last word.
    fn applyAssociativeArrayOverrides(
        self: *PackageBuilder,
        overrides: *const steps.DynamicAssocArrayOverrides,
    ) !void {
        if (overrides.count() == 0) return;

        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(self.allocator);
        var iterator = overrides.keyIterator();
        while (iterator.next()) |name| try names.append(self.allocator, name.*);
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.order(u8, lhs, rhs) == .lt;
            }
        }.lessThan);

        var replay: std.Io.Writer.Allocating = .init(self.allocator);
        defer replay.deinit();
        const writer = &replay.writer;
        for (names.items) |name| {
            const entries = overrides.get(name).?;
            try writer.print("unset -v {s}\ndeclare -A {s}=(", .{ name, name });
            var index: usize = 0;
            while (index < entries.len) : (index += 2) {
                if (index != 0) try writer.writeAll(" ");
                try writer.writeByte('[');
                try pkgbuild_execution.write_shell_word(writer, entries[index]);
                try writer.writeAll("]=");
                try pkgbuild_execution.write_shell_word(writer, entries[index + 1]);
            }
            try writer.writeAll(")\n");
        }

        for (self.package_builds) |*package_build| {
            const execution = &(package_build.execution orelse continue);
            const shared_prelude = try std.mem.concat(
                self.allocator,
                u8,
                &.{ execution.shared_prelude, replay.written() },
            );
            errdefer self.allocator.free(shared_prelude);
            const package_prelude = try std.mem.concat(
                self.allocator,
                u8,
                &.{ execution.package_prelude, replay.written() },
            );
            self.allocator.free(execution.shared_prelude);
            self.allocator.free(execution.package_prelude);
            execution.shared_prelude = shared_prelude;
            execution.package_prelude = package_prelude;
        }
    }

    fn applyShellOptionDelta(
        self: *PackageBuilder,
        delta: steps.ShellOptionDelta,
    ) !void {
        if (delta.isEmpty()) return;

        var replay: std.Io.Writer.Allocating = .init(self.allocator);
        defer replay.deinit();
        const writer = &replay.writer;
        // Apply regular shell options first because modes such as `posix` can
        // affect shopt defaults. Reapplying the shopt delta last restores the
        // exact state observed after sourcing the PKGBUILD.
        for (delta.shell_disable) |name| try writer.print("set +o {s}\n", .{name});
        for (delta.shell_enable) |name| try writer.print("set -o {s}\n", .{name});
        for (delta.shopt_disable) |name| try writer.print("shopt -u {s}\n", .{name});
        for (delta.shopt_enable) |name| try writer.print("shopt -s {s}\n", .{name});

        for (self.package_builds) |*package_build| {
            const execution = &(package_build.execution orelse continue);
            const shared_prelude = try std.mem.concat(
                self.allocator,
                u8,
                &.{ replay.written(), execution.shared_prelude },
            );
            errdefer self.allocator.free(shared_prelude);
            const package_prelude = try std.mem.concat(
                self.allocator,
                u8,
                &.{ replay.written(), execution.package_prelude },
            );
            self.allocator.free(execution.shared_prelude);
            self.allocator.free(execution.package_prelude);
            execution.shared_prelude = shared_prelude;
            execution.package_prelude = package_prelude;
        }
    }

    /// Keeps explicit package selections stable when top-level shell state
    /// resolves a dynamic pkgbase/pkgname. A name already present in the final
    /// list is retained; otherwise a statically discovered placeholder maps to
    /// the final name at the same split-package index.
    fn resolveEvaluatedRequestedNames(
        self: *PackageBuilder,
        overrides: ?*const std.StringHashMap([]const u8),
        unset_overrides: ?*const steps.DynamicScalarUnsets,
        array_overrides: ?*const steps.DynamicArrayOverrides,
        unset_array_overrides: ?*const steps.DynamicArrayUnsets,
        assoc_overrides: ?*const steps.DynamicAssocArrayOverrides,
    ) !void {
        const pkgbuild_path = self.options.pkgbuild_path orelse
            return error.UnreviewedBuilderRequest;
        const content = try std.Io.Dir.cwd().readFileAlloc(
            self.io,
            pkgbuild_path,
            self.allocator,
            .limited(32 * 1024 * 1024),
        );
        defer self.allocator.free(content);

        var static_names = try (pkgbuild_parser.PkgbuildParser{
            .allocator = self.allocator,
            .io = self.io,
            .package_carch = self.shellybuild_config.build.carch,
        }).package_names_content(content);
        defer static_names.deinit(self.allocator);
        var evaluated_names = try (pkgbuild_parser.PkgbuildParser{
            .allocator = self.allocator,
            .io = self.io,
            .package_carch = self.shellybuild_config.build.carch,
            .dynamic_overrides = overrides,
            .dynamic_unsets = unset_overrides,
            .dynamic_array_overrides = array_overrides,
            .dynamic_array_unsets = unset_array_overrides,
            .dynamic_assoc_overrides = assoc_overrides,
        }).package_names_content(content);
        defer evaluated_names.deinit(self.allocator);
        const target_count = if (self.options.build_all_members)
            evaluated_names.items.len
        else
            self.requested_names.len;
        const mapped = try self.allocator.alloc([]const u8, target_count);
        var mapped_count: usize = 0;
        errdefer {
            for (mapped[0..mapped_count]) |name| self.allocator.free(name);
            self.allocator.free(mapped);
        }
        if (self.options.build_all_members) {
            for (evaluated_names.items, mapped) |name, *destination| {
                destination.* = try self.allocator.dupe(u8, name);
                mapped_count += 1;
            }
        } else {
            for (self.requested_names, mapped) |requested_name, *destination| {
                var selected: ?[]const u8 = null;
                for (evaluated_names.items) |name| {
                    if (std.mem.eql(u8, name, requested_name)) {
                        selected = name;
                        break;
                    }
                }
                if (selected == null) {
                    for (static_names.items, 0..) |name, index| {
                        if (!std.mem.eql(u8, name, requested_name)) continue;
                        if (index >= evaluated_names.items.len)
                            return error.SelectedPackageNotFound;
                        selected = evaluated_names.items[index];
                        break;
                    }
                }
                destination.* = try self.allocator.dupe(
                    u8,
                    selected orelse return error.SelectedPackageNotFound,
                );
                mapped_count += 1;
            }
        }

        if (self.evaluated_requested_names) |old_names| {
            for (old_names) |name| self.allocator.free(name);
            self.allocator.free(old_names);
        }
        self.evaluated_requested_names = mapped;
        self.requested_names = mapped;
    }

    fn reparseEvaluatedBuilds(
        self: *PackageBuilder,
        functions: *const std.StringHashMap([]const u8),
        overrides: ?*const std.StringHashMap([]const u8),
        unset_overrides: ?*const steps.DynamicScalarUnsets,
        array_overrides: ?*const steps.DynamicArrayOverrides,
        unset_array_overrides: ?*const steps.DynamicArrayUnsets,
        assoc_overrides: ?*const steps.DynamicAssocArrayOverrides,
    ) !void {
        const pkgbuild_path = self.options.pkgbuild_path orelse
            return error.UnreviewedBuilderRequest;
        const content = try std.Io.Dir.cwd().readFileAlloc(
            self.io,
            pkgbuild_path,
            self.allocator,
            .limited(32 * 1024 * 1024),
        );
        defer self.allocator.free(content);

        if (self.package_builds.len == self.requested_names.len) {
            for (self.package_builds, self.requested_names) |*package_build, requested_name| {
                const reparsed = try (pkgbuild_parser.PkgbuildParser{
                    .allocator = self.allocator,
                    .io = self.io,
                    .selected_package_name = requested_name,
                    .package_carch = self.shellybuild_config.build.carch,
                    .dynamic_functions = functions,
                    .dynamic_overrides = overrides,
                    .dynamic_unsets = unset_overrides,
                    .dynamic_array_overrides = array_overrides,
                    .dynamic_array_unsets = unset_array_overrides,
                    .dynamic_assoc_overrides = assoc_overrides,
                }).parser_content(content, self.options.start_directory);
                package_build.deinit(self.allocator);
                package_build.* = reparsed;
            }
            return;
        }

        const reparsed_builds = try self.allocator.alloc(PackageBuild, self.requested_names.len);
        var parsed_count: usize = 0;
        errdefer {
            for (reparsed_builds[0..parsed_count]) |*package_build|
                package_build.deinit(self.allocator);
            self.allocator.free(reparsed_builds);
        }
        for (self.requested_names, reparsed_builds) |requested_name, *package_build| {
            package_build.* = try (pkgbuild_parser.PkgbuildParser{
                .allocator = self.allocator,
                .io = self.io,
                .selected_package_name = requested_name,
                .package_carch = self.shellybuild_config.build.carch,
                .dynamic_functions = functions,
                .dynamic_overrides = overrides,
                .dynamic_unsets = unset_overrides,
                .dynamic_array_overrides = array_overrides,
                .dynamic_array_unsets = unset_array_overrides,
                .dynamic_assoc_overrides = assoc_overrides,
            }).parser_content(content, self.options.start_directory);
            parsed_count += 1;
        }
        if (self.evaluated_package_builds) |old_builds| {
            for (old_builds) |*package_build| package_build.deinit(self.allocator);
            self.allocator.free(old_builds);
        }
        self.evaluated_package_builds = reparsed_builds;
        self.package_builds = reparsed_builds;
    }

    /// Sandboxed builds hard-fail when the kernel cannot confine the steps:
    /// silently dropping the sandbox would run untrusted PKGBUILD code with
    /// full user access despite the explicit configuration.
    fn requireSandboxAvailability(self: *const PackageBuilder) !void {
        if (!self.shellybuild_config.sandbox.enabled) return;
        if (sandbox.abiVersion() < 1) return error.SandboxUnsupported;
    }

    fn validatePackageFunctions(self: *const PackageBuilder) !void {
        for (self.package_builds) |package_build| {
            if (package_build.has_invalid_package_assignment)
                return error.InvalidPackageFunctionVariable;
            if (package_build.is_split) {
                if (package_build.has_generic_package_function)
                    return error.ExtraSplitPackageFunction;
                if (!package_build.has_complete_split_functions or
                    !package_build.has_selected_package_function)
                    return error.MissingSplitPackageFunction;
                continue;
            }
            if (package_build.has_generic_package_function and
                package_build.has_selected_package_function)
                return error.ConflictingPackageFunctions;
            if (package_build.has_build_function and
                !package_build.has_generic_package_function and
                !package_build.has_selected_package_function)
                return error.MissingPackageFunction;
        }
    }
};
