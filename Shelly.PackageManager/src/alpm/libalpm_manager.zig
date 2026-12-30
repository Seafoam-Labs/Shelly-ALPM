const std = @import("std");
const trackReturnError = @import("diagnostics").captureError;
const build_transaction = @import("build_transaction.zig");
const diagnostics = @import("diagnostics");
const restart_checks = @import("restarts.zig");
const architecture_utils = @import("architectures.zig");
const native_output = @import("native_output");
const bindings = @import("bindings.zig");
const events = @import("events.zig");
const configuration = @import("configuration.zig");
const builtin = @import("builtin");
const downloader = @import("../shared/downloader.zig");
const download_queue = @import("../shared/download_queue.zig");
const listDictionary = @import("../shared/list_dictionary.zig");
const os_tool = @import("distribution-hooks/os_utilities.zig");
const TransFlag = bindings.libalpm.TransFlag;
const cachyos = @import("distribution-hooks/CachyOS/update_notice.zig");
const operation_api = @import("operation_context");
const user_errors = @import("../shared/user_errors.zig");

const libalpm = bindings.libalpm; // typed aliases (Handle, Database, Config, ...)
const rawLibalpm = bindings.libalpm.alpm;
const single_server_setup_timeout_seconds: u32 = 3;
const multi_server_setup_timeout_seconds: u32 = 1;
const database_file_permissions = std.Io.File.Permissions.fromMode(0o644);
const database_directory_permissions = std.Io.File.Permissions.fromMode(0o755);
var default_download_address_family_policy = std.atomic.Value(u8).init(
    @backingInt(downloader.AddressFamilyPolicy.prefer_ipv4),
);
var default_parallel_download_count = std.atomic.Value(u8).init(download_queue.default_limit);

const DatabaseSignaturePolicy = enum {
    disabled,
    optional,
    required,
};

const contract = @import("contract.zig");
pub const ConfigError = contract.ConfigError;
pub const InitError = contract.InitError;
pub const TransactionError = contract.TransactionError;
pub const QueryError = contract.QueryError;
pub const ReverseDependencyOptions = contract.ReverseDependencyOptions;
pub const IgnorePackageError = contract.IgnorePackageError;
pub const HoldPackageError = contract.HoldPackageError;
pub const RepositoryError = contract.RepositoryError;
pub const DependencySatisfier = contract.DependencySatisfier;
pub const ServiceRestartFailureKind = contract.ServiceRestartFailureKind;
pub const AffectedProcess = contract.AffectedProcess;
pub const ServiceRestartFailure = contract.ServiceRestartFailure;
pub const RestartReport = contract.RestartReport;
pub const InitOptions = contract.InitOptions;
const applyInitPathOverrides = contract.applyInitPathOverrides;
const RestartCheckOptions = contract.RestartCheckOptions;
pub const Manager = struct {
    handle: libalpm.Handle = null,
    is_initialized: bool = false,
    detected_cachyos: bool = false,
    hooks_disabled: bool = false,
    /// Defers automatic service restarts collected by the post-upgrade scan
    /// until the caller applies them via `restarts.applyAutomaticRestarts`.
    defer_restarts: bool = false,
    root_hooks_only: bool = false,
    package_setup_failed: bool = false,
    active_hook: ?[]const u8 = null,
    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    config_path: []const u8,
    config: configuration.Configuration.Config,
    dispatcher: events.Dispatcher,
    threaded: std.Io.Threaded,
    local_db: ?bindings.libalpm.Database = null,
    sync_dbs: std.ArrayList(bindings.libalpm.Database) = .empty,
    package_download: bool = false,
    databases_synced: bool = false,
    is_root: bool = false,
    temp_root_path: []const u8,
    show_hidden_packages: bool = false,
    download_address_family_policy: downloader.AddressFamilyPolicy = .prefer_ipv4,
    parallel_download_count: u8 = download_queue.default_limit,
    operation_context: ?*operation_api.OperationContext = null,
    unexpected_fetch_reported: std.atomic.Value(bool) = .init(false),

    /// Sets the address-family policy inherited by managers created afterwards.
    pub fn setDefaultDownloadAddressFamilyPolicy(policy: downloader.AddressFamilyPolicy) void {
        default_download_address_family_policy.store(@backingInt(policy), .release);
    }

    /// Returns the current process-wide policy for newly created managers.
    pub fn defaultDownloadAddressFamilyPolicy() downloader.AddressFamilyPolicy {
        return @fromBackingInt(@intCast(default_download_address_family_policy.load(.acquire)));
    }

    /// Sets the limit inherited by subsequently created managers, including
    /// those owned by AUR operations. Zero restores the native default.
    pub fn setDefaultParallelDownloadCount(count: u8) void {
        default_parallel_download_count.store(download_queue.normalizeLimit(count), .release);
    }

    pub fn defaultParallelDownloadCount() u8 {
        return default_parallel_download_count.load(.acquire);
    }

    /// A null config path selects the distribution profile default.
    /// The caller owns the returned manager and must call deinit when finished.
    pub fn init(
        allocator: std.mem.Allocator,
        environ: std.process.Environ,
        options: InitOptions,
    ) InitError!*Manager {
        const config_path = options.config_path orelse @import("paths").config_file;
        const self = allocator.create(Manager) catch return InitError.InitFailed;
        errdefer allocator.destroy(self);

        var init_operation: ?operation_api.Operation = if (options.operation_context) |context|
            context.begin(.{ .backend = .alpm, .kind = .configure, .subject = "libalpm" })
        else
            null;

        var completion: operation_api.CompletionStatus = .failed;
        defer if (init_operation) |*operation| operation.finish(completion);

        const owned_config_path = allocator.dupe(u8, config_path) catch return InitError.InitFailed;
        errdefer allocator.free(owned_config_path);
        self.* = Manager{
            .handle = null,
            .is_initialized = true,
            .allocator = allocator,
            .environ = environ,
            .config_path = owned_config_path,
            .dispatcher = events.Dispatcher.init(allocator),
            .threaded = .init(allocator, .{ .environ = environ }),
            .config = undefined,
            .is_root = options.use_root,
            .temp_root_path = options.temp_root_path orelse "",
            .download_address_family_policy = defaultDownloadAddressFamilyPolicy(),
            .parallel_download_count = defaultParallelDownloadCount(),
            .operation_context = options.operation_context,
            .root_hooks_only = options.root_hooks_only,
        };

        if (init_operation) |*operation| {
            self.dispatcher.setOperation(operation);
        }
        defer self.dispatcher.setOperation(null);

        errdefer self.threaded.deinit();
        errdefer self.dispatcher.deinit();
        self.config = (if (options.config_path != null) &configuration.Configuration.parseStrict else &configuration.Configuration.parse)(allocator, self.io(), config_path) catch {
            return InitError.ConfigParseFailed;
        };
        errdefer self.config.deinitialize();
        if (self.config.parallel_downloads == 0) return error.ConfigParseFailed;
        errdefer self.sync_dbs.deinit(self.allocator);
        applyInitPathOverrides(&self.config, options) catch return InitError.InitFailed;
        if (os_tool.prettyName(self.allocator, self.io())) |pretty_name| {
            defer self.allocator.free(pretty_name);
            if (std.ascii.eqlIgnoreCase("cachyos", pretty_name)) self.detected_cachyos = true;
        }

        // Checks to see if the temp path is being used to run in non-root mode
        // for update checking. Symlink the real local database into the temp
        // path so ALPM can see installed packages when checking for updates.
        if (self.temp_root_path.len != 0) {
            const configured_db_path = std.fs.path.resolve(
                self.allocator,
                &.{self.config.database_path},
            ) catch return InitError.InitFailed;
            defer self.allocator.free(configured_db_path);
            const resolved_temp_root = std.fs.path.resolve(
                self.allocator,
                &.{self.temp_root_path},
            ) catch return InitError.InitFailed;
            defer self.allocator.free(resolved_temp_root);
            if (std.mem.eql(u8, configured_db_path, resolved_temp_root))
                return InitError.InitFailed;

            // "{DBPath}/local" for the *real* database, captured before we repoint DBPath.
            const real_local_db = blk: {
                const s = std.fmt.allocPrint(self.allocator, "{s}/local", .{self.config.database_path}) catch {
                    return InitError.InitFailed;
                };
                defer self.allocator.free(s);
                break :blk self.allocator.dupeSentinel(u8, s, 0) catch return InitError.InitFailed;
            };
            defer self.allocator.free(real_local_db);

            // From here on libalpm should read/write the local db under the temp root.
            self.config.database_path = self.config.arena.allocator().dupeSentinel(u8, self.temp_root_path, 0) catch {
                return InitError.InitFailed;
            };

            // "{tempPath}/local" — the symlink we want to (re)create.
            const temp_local_db = blk: {
                const s = std.fmt.allocPrint(self.allocator, "{s}/local", .{self.temp_root_path}) catch {
                    return InitError.InitFailed;
                };
                defer self.allocator.free(s);
                break :blk self.allocator.dupeSentinel(u8, s, 0) catch return InitError.InitFailed;
            };
            defer self.allocator.free(temp_local_db);

            // Only link if the real local database actually exists.
            if (std.Io.Dir.cwd().statFile(self.io(), real_local_db, .{})) |_| {
                // Remove any existing dir/symlink at the temp location so we can create
                // a fresh symlink. deleteTree unlinks a symlink (leaving its target
                // intact) and recursively removes a real directory, covering both of
                // the C# branches; a missing path is not an error we care about.
                std.Io.Dir.cwd().deleteTree(self.io(), temp_local_db) catch {};
                _ = rawLibalpm.symlink(real_local_db.ptr, temp_local_db.ptr);
            } else |_| {}
        }

        var err: rawLibalpm.alpm_errno_t = 0;

        self.handle = rawLibalpm.alpm_initialize(self.config.root_directory, self.config.database_path, &err) orelse {
            const code: c_int = @intCast(err);
            const message = std.fmt.allocPrint(self.allocator, "Could not open the package databases. {0f}", .{diagnostics.safe(std.mem.span(rawLibalpm.alpm_strerror(err)))}) catch "Could not open the package databases. Shelly could not allocate memory for the error details.";
            defer self.allocator.free(message);

            if (init_operation) |*operation| {
                operation.reportError(error.InitFailed, message, "alpm", code, false);
            } else {
                std.log.err("Could not open the package databases. {0f}", .{diagnostics.safe(std.mem.span(rawLibalpm.alpm_strerror(err)))});
            }
            return error.InitFailed;
        };

        self.is_initialized = true;

        errdefer _ = rawLibalpm.alpm_release(self.handle);
        self.applyConfig(self.config) catch return InitError.InitFailed;
        self.setupCallbacks();
        completion = .success;
        return self;
    }

    pub fn load_archive(self: *Manager, path: []const u8) !libalpm.OwnedPackage {
        const path_z = try self.allocator.dupeSentinel(u8, path, 0);
        defer self.allocator.free(path_z);
        var package: ?*rawLibalpm.alpm_pkg_t = null;
        if (rawLibalpm.alpm_pkg_load(self.handle, path_z, 1, @bitCast(self.config.local_file_signature_level), &package) != 0) return error.PackageLoadFailed;
        defer _ = rawLibalpm.alpm_pkg_free(package);
        return libalpm.OwnedPackage.init(self.allocator, libalpm.Package{ .ptr = package.? });
    }

    pub fn toggle_hidden_packages(self: *Manager) bool {
        self.show_hidden_packages = !self.show_hidden_packages;
        return self.show_hidden_packages;
    }

    /// Borrows a shared operation context; it must outlive this manager and all
    /// synchronous calls made through it.
    pub fn setOperationContext(self: *Manager, context: ?*operation_api.OperationContext) void {
        self.operation_context = context;
    }

    /// Changes the address-family policy for subsequent repository database and
    /// package downloads. Existing connections are unaffected.
    pub fn setDownloadAddressFamilyPolicy(self: *Manager, policy: downloader.AddressFamilyPolicy) void {
        self.download_address_family_policy = policy;
    }

    pub fn sync(self: *Manager, force: bool) TransactionError!void {
        try self.syncDatabases(force, true);
        self.databases_synced = true;
    }

    /// Synchronizes repository databases for a non-root update preview. This
    /// mirrors the C# temporary-DB path: downloads and reloads the user-owned
    /// databases, but leaves signature enforcement to the eventual root
    /// transaction instead of rejecting an otherwise readable preview cache.
    pub fn sync_for_update_check(self: *Manager, force: bool) TransactionError!void {
        return self.syncDatabases(force, false);
    }

    fn syncDatabases(
        self: *Manager,
        force: bool,
        enforce_signature_verification: bool,
    ) TransactionError!void {
        if (self.handle == null) return TransactionError.SyncDbFailed;
        var operation_scope = OperationScope.init(self, .sync, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        var signature_policies = std.StringHashMap(DatabaseSignaturePolicy).init(self.allocator);
        defer signature_policies.deinit();
        self.package_download = false;
        self.dispatcher.notifyDownload(.{ .name = "", .state = .batch_start });
        var databases: libalpm.DatabaseList = rawLibalpm.alpm_get_syncdbs(self.handle);
        if (databases == null) return TransactionError.SyncDbFailed;
        var dict = listDictionary.ListDictionary.init(self.allocator);
        defer dict.deinit();
        while (databases != null) : (databases = databases.?.next) {
            const db = databases.?.data orelse continue;
            var db_struct: libalpm.Database = .{ .ptr = @ptrCast(@alignCast(db)) };
            if (!db_struct.allowUsage(.sync)) continue;
            const db_name: []const u8 = db_struct.name() orelse continue;
            signature_policies.put(db_name, databaseSignaturePolicy(db_struct.sigLevel())) catch {
                return TransactionError.SyncDbFailed;
            };
            var servers = db_struct.servers();
            while (servers.next()) |server| {
                dict.add(db_name, server) catch {
                    return TransactionError.SyncDbFailed;
                };
            }
        }
        const syncDirectory = std.fs.path.join(self.allocator, &.{ self.config.database_path, "sync" }) catch {
            return TransactionError.SyncDbFailed;
        };
        defer self.allocator.free(syncDirectory);

        std.Io.Dir.cwd().createDirPath(self.io(), syncDirectory) catch |err| {
            std.log.err("Could not create database sync directory {0f}: {1s}\n\nTechnical details: {2s}", .{ diagnostics.safe(syncDirectory), diagnostics.cause(err), @errorName(err) });
            return TransactionError.SyncDbFailed;
        };
        std.Io.Dir.cwd().setFilePermissions(self.io(), syncDirectory, database_directory_permissions, .{}) catch |err| {
            std.log.err("Could not set database sync directory permissions on {0f}: {1s}\n\nTechnical details: {2s}", .{ diagnostics.safe(syncDirectory), diagnostics.cause(err), @errorName(err) });
            return TransactionError.SyncDbFailed;
        };

        // All repositories in this synchronization share one certificate
        // bundle and HTTP connection pool. Per-repository setup deadlines are
        // still enforced by each lightweight downloader; the session carries
        // the largest permitted address-race deadline.
        var download_session = downloader.DownloadSession.init(
            self.allocator,
            self.io(),
            if (self.config.disable_download_timeout) 0 else single_server_setup_timeout_seconds,
            self.download_address_family_policy,
        );
        defer download_session.deinit();

        const DatabaseJob = struct {
            name: []const u8,
            urls: std.ArrayList([]const u8),
            signature_policy: DatabaseSignaturePolicy,
        };
        var jobs: std.ArrayList(DatabaseJob) = .empty;
        defer jobs.deinit(self.allocator);
        var dict_iterator = dict.map.iterator();
        while (dict_iterator.next()) |entry| {
            jobs.append(self.allocator, .{
                .name = entry.key_ptr.*,
                .urls = entry.value_ptr.*,
                .signature_policy = signature_policies.get(entry.key_ptr.*) orelse .disabled,
            }) catch return TransactionError.OutOfMemory;
        }
        const Batch = struct {
            manager: *Manager,
            session: *downloader.DownloadSession,
            jobs: []const DatabaseJob,
            directory: []const u8,
            force: bool,

            fn execute(batch: @This(), index: usize) !void {
                try batch.manager.checkOperationCancelled();
                const job = batch.jobs[index];
                try batch.manager.download_database(batch.session, job.name, job.urls, batch.directory, batch.force, job.signature_policy);
            }
        };
        var failed = false;
        var cancelled = false;
        download_queue.run(self.io(), self.parallel_download_count, jobs.items.len, Batch{
            .manager = self,
            .session = &download_session,
            .jobs = jobs.items,
            .directory = syncDirectory,
            .force = force,
        }, Batch.execute) catch |err| {
            failed = true;
            cancelled = err == error.Cancelled;
        };

        // Database downloads close and atomically rename their temporary files
        // without individually forcing a filesystem transaction. Commit the
        // directory entries once after every worker has finished instead.
        syncDatabaseDirectory(self.io(), syncDirectory) catch |err| {
            std.log.err("Could not synchronize database directory {0f}: {1s}\n\nTechnical details: {2s}", .{ diagnostics.safe(syncDirectory), diagnostics.cause(err), @errorName(err) });
            failed = true;
        };

        if (cancelled) return TransactionError.Cancelled;
        if (failed) return TransactionError.UpdateFetchFailed;

        if (enforce_signature_verification) {
            var failed_dbs: std.ArrayList([]const u8) = .empty;
            defer failed_dbs.deinit(self.allocator);
            for (self.sync_dbs.items) |db| {
                if (!db.allowUsage(.sync)) continue;
                if (db.verify()) continue;
                const name = db.name() orelse continue;
                failed_dbs.append(self.allocator, name) catch return TransactionError.OutOfMemory;
                const db_path = std.fmt.allocPrint(self.allocator, "{s}/{s}.db", .{ syncDirectory, name }) catch continue;
                defer self.allocator.free(db_path);
                const sig_path = std.fmt.allocPrint(self.allocator, "{s}.sig", .{db_path}) catch continue;
                defer self.allocator.free(sig_path);
                std.Io.Dir.cwd().deleteFile(self.io(), db_path) catch {};
                std.Io.Dir.cwd().deleteFile(self.io(), sig_path) catch {};
            }
            if (failed_dbs.items.len != 0) {
                const failed_items = std.mem.join(self.allocator, ", ", failed_dbs.items) catch return TransactionError.OutOfMemory;
                defer self.allocator.free(failed_items);
                const error_message = std.fmt.allocPrint(self.allocator, "Could not verify signatures for {0f}. Check the signing keys and obtain valid package signatures before retrying.", .{diagnostics.safe(failed_items)}) catch return TransactionError.OutOfMemory;
                defer self.allocator.free(error_message);
                self.dispatcher.raiseError(.{ .message = error_message });

                return TransactionError.SyncDbFailed;
            }
        }
        try self.refresh();
    }

    pub fn get_installed_packages(self: *Manager) TransactionError![]libalpm.OwnedPackage {
        return self.get_installed_packages_with_reverse_dependencies(.{});
    }

    pub fn get_installed_packages_with_reverse_dependencies(
        self: *Manager,
        reverse_dependencies: ReverseDependencyOptions,
    ) TransactionError![]libalpm.OwnedPackage {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        const database = rawLibalpm.alpm_get_localdb(self.handle);
        const packages: libalpm.DatabaseList = rawLibalpm.alpm_db_get_pkgcache(database);
        var package_list: std.ArrayList(libalpm.OwnedPackage) = .empty;
        errdefer {
            libalpm.OwnedPackage.deinitItems(self.allocator, package_list.items);
            package_list.deinit(self.allocator);
        }
        var pkg_ptr = packages;
        while (pkg_ptr != null) : (pkg_ptr = pkg_ptr.?.*.next) {
            const package_ptr = pkg_ptr.?.data orelse continue;
            const package = libalpm.Package.from(package_ptr) orelse continue;
            var owned_package = libalpm.OwnedPackage.initWithReverseDependencies(
                self.allocator,
                package,
                reverse_dependencies,
            ) catch return TransactionError.OutOfMemory;
            package_list.append(self.allocator, owned_package) catch {
                owned_package.deinit(self.allocator);
                return TransactionError.OutOfMemory;
            };
        }
        return package_list.toOwnedSlice(self.allocator) catch return TransactionError.OutOfMemory;
    }

    pub fn get_single_installed_package(self: *Manager, package_name: [:0]const u8) TransactionError!?libalpm.Package {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .search, package_name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        const database = rawLibalpm.alpm_get_localdb(self.handle);
        const package = rawLibalpm.alpm_db_get_pkg(database, package_name.ptr);
        if (package == null) {
            std.log.debug("Could not find installed package {0f}. Check the installed-package list and package name.", .{diagnostics.safe(package_name)});
            return null;
        }

        return libalpm.Package.from(package.?);
    }

    pub fn get_foreign_packages(self: *Manager) TransactionError![]libalpm.OwnedPackage {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();

        // Foreign packages are installed packages that are not provided by any
        // registered sync database (e.g. AUR or locally built packages).
        var foreign_packages: std.ArrayList(libalpm.OwnedPackage) = .empty;
        errdefer {
            libalpm.OwnedPackage.deinitItems(self.allocator, foreign_packages.items);
            foreign_packages.deinit(self.allocator);
        }

        const sync_databases = rawLibalpm.alpm_get_syncdbs(self.handle);
        const local_database = rawLibalpm.alpm_get_localdb(self.handle);
        var packages = rawLibalpm.alpm_db_get_pkgcache(local_database);
        while (packages != null) : (packages = packages.*.next) {
            const package_data = packages.*.data orelse continue;
            const package = libalpm.Package.from(package_data) orelse continue;
            const package_name = package.name() orelse continue;
            var found_in_sync: bool = false;
            var sync_ptr = sync_databases;
            while (sync_ptr != null) : (sync_ptr = sync_ptr.?.*.next) {
                const db_data = sync_ptr.?.*.data orelse continue;
                const database = libalpm.Database.from(db_data) orelse continue;
                if (database.getPackage(package_name) != null) {
                    found_in_sync = true;
                    break;
                }
            }
            if (found_in_sync) continue;

            if (!self.show_hidden_packages) {
                var ignored = false;
                for (self.config.ignore_package.items) |ignore| {
                    if (std.mem.eql(u8, package_name, ignore)) {
                        ignored = true;
                        break;
                    }
                }
                if (ignored) continue;
            }

            var owned_package = libalpm.OwnedPackage.init(self.allocator, package) catch return TransactionError.OutOfMemory;
            foreign_packages.append(self.allocator, owned_package) catch {
                owned_package.deinit(self.allocator);
                return TransactionError.OutOfMemory;
            };
        }
        return foreign_packages.toOwnedSlice(self.allocator) catch return TransactionError.OutOfMemory;
    }

    pub fn get_available_packages(self: *Manager) TransactionError![]libalpm.OwnedPackage {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        var packages: std.ArrayList(libalpm.OwnedPackage) = .empty;
        errdefer {
            libalpm.OwnedPackage.deinitItems(self.allocator, packages.items);
            packages.deinit(self.allocator);
        }

        var sync_database: libalpm.DatabaseList = rawLibalpm.alpm_get_syncdbs(self.handle);
        while (sync_database != null) : (sync_database = sync_database.?.*.next) {
            const db_data = sync_database.?.*.data orelse continue;
            const database = libalpm.Database.from(db_data) orelse continue;
            if (!database.allowUsage(.search)) continue;
            var tempPackages = database.packages();
            while (tempPackages.next()) |pkg| {
                var owned_package = libalpm.OwnedPackage.init(self.allocator, pkg) catch return TransactionError.OutOfMemory;
                packages.append(self.allocator, owned_package) catch {
                    owned_package.deinit(self.allocator);
                    return TransactionError.OutOfMemory;
                };
            }
        }
        return packages.toOwnedSlice(self.allocator) catch return TransactionError.OutOfMemory;
    }

    pub fn get_available_packages_from_group(self: *Manager, groupName: [:0]const u8) TransactionError![]libalpm.OwnedPackage {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .search, groupName);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        var packages: std.ArrayList(libalpm.OwnedPackage) = .empty;
        errdefer {
            libalpm.OwnedPackage.deinitItems(self.allocator, packages.items);
            packages.deinit(self.allocator);
        }

        var sync_database: libalpm.DatabaseList = rawLibalpm.alpm_get_syncdbs(self.handle);
        while (sync_database != null) : (sync_database = sync_database.?.*.next) {
            const db = sync_database.?.*.data orelse continue;
            const database = libalpm.Database.from(db) orelse continue;
            if (!database.allowUsage(.search)) continue;
            const group = database.getGroup(groupName) orelse continue;
            var package_list = group.packages();
            while (package_list.next()) |pkg| {
                const owned_pkg = try libalpm.OwnedPackage.init(self.allocator, pkg);
                packages.append(self.allocator, owned_pkg) catch return TransactionError.OutOfMemory;
            }
            break;
        }
        return packages.toOwnedSlice(self.allocator) catch TransactionError.OutOfMemory;
    }

    pub fn get_updates_available(self: *Manager) TransactionError![]libalpm.OwnedPackageWithUpdate {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        var package_updates: std.ArrayList(libalpm.OwnedPackageWithUpdate) = .empty;
        errdefer {
            for (package_updates.items) |*update| update.deinit(self.allocator);
            package_updates.deinit(self.allocator);
        }
        if (rawLibalpm.alpm_trans_init(self.handle, rawLibalpm.ALPM_TRANS_FLAG_NOLOCK) != 0)
            return TransactionError.TransInitFailed;
        defer _ = rawLibalpm.alpm_trans_release(self.handle);
        var preview: UpgradePreview = .{ .allocator = self.allocator, .updates = &package_updates };
        const previous_callback = rawLibalpm.alpm_option_get_questioncb(self.handle);
        const previous_context = rawLibalpm.alpm_option_get_questioncb_ctx(self.handle);
        _ = rawLibalpm.alpm_option_set_questioncb(self.handle, UpgradePreview.question, &preview);
        defer _ = rawLibalpm.alpm_option_set_questioncb(self.handle, previous_callback, previous_context);
        if (rawLibalpm.alpm_sync_sysupgrade(self.handle, 0) != 0)
            return TransactionError.UpdateFetchFailed;
        if (preview.failed) return TransactionError.OutOfMemory;
        try self.checkOperationCancelled();

        // Accepted replacements can lose to another repository's package.
        var index: usize = 0;
        while (index < package_updates.items.len) {
            const next = package_updates.items[index].new_package;
            var additions = rawLibalpm.alpm_trans_get_add(self.handle);
            const selected = while (additions != null) : (additions = additions.*.next) {
                const package = libalpm.Package.from(additions.*.data orelse continue) orelse continue;
                if (std.mem.eql(u8, package.name() orelse "", next.name_value) and
                    std.mem.eql(u8, package.database().?.name() orelse "", next.repository_value orelse "")) break true;
            } else false;
            if (selected) {
                index += 1;
            } else {
                var rejected = package_updates.orderedRemove(index);
                rejected.deinit(self.allocator);
            }
        }

        const local = rawLibalpm.alpm_get_localdb(self.handle);
        var additions = rawLibalpm.alpm_trans_get_add(self.handle);
        while (additions != null) : (additions = additions.*.next) {
            const next = libalpm.Package.from(additions.*.data orelse continue) orelse continue;
            const old_ptr = rawLibalpm.alpm_db_get_pkg(local, (next.name() orelse continue).ptr) orelse continue;
            try preview.append(.{ .ptr = old_ptr }, next);
        }
        return package_updates.toOwnedSlice(self.allocator) catch return TransactionError.OutOfMemory;
    }

    const UpgradePreview = struct {
        allocator: std.mem.Allocator,
        updates: *std.ArrayList(libalpm.OwnedPackageWithUpdate),
        failed: bool = false,

        fn append(self: *UpgradePreview, old: libalpm.Package, next: libalpm.Package) error{OutOfMemory}!void {
            if (libalpm.OwnedPackageWithUpdate.containsPair(self.updates.items, old.name() orelse "", next.name() orelse "")) return;
            var update = try libalpm.OwnedPackageWithUpdate.init(self.allocator, old, next);
            errdefer update.deinit(self.allocator);
            try self.updates.append(self.allocator, update);
        }

        fn question(context: ?*anyopaque, value: [*c]rawLibalpm.alpm_question_t) callconv(.c) void {
            const self: *UpgradePreview = @ptrCast(@alignCast(context.?));
            if (value.*.type != rawLibalpm.ALPM_QUESTION_REPLACE_PKG) return;
            const replacement = libalpm.ReplacePackageQuestion.from(@ptrCast(value)).?;
            self.append(replacement.old_package(), replacement.new_package()) catch {
                self.failed = true;
                return;
            };
            replacement.confirm_replace(true);
        }
    };

    pub fn install_packages(
        self: *Manager,
        package_names: [][:0]const u8,
        trans_flags_arg: TransFlag,
    ) TransactionError!void {
        return self.installBuildTransaction(package_names, trans_flags_arg, null);
    }

    pub fn installBuildTransaction(self: *Manager, package_names: [][:0]const u8, trans_flags_arg: TransFlag, build_request: ?build_transaction.Request) TransactionError!void {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .install, if (package_names.len == 0) null else package_names[0]);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        return self.repositoryTransaction(package_names, trans_flags_arg, build_request, false);
    }

    fn missingTarget(self: *Manager, target: []const u8) TransactionError {
        const message = diagnostics.missingPackage(self.allocator, target) catch return TransactionError.OutOfMemory;
        defer self.allocator.free(message);
        self.dispatcher.raiseError(.{ .message = message });
        return TransactionError.PackageFetchFailed;
    }

    fn repositoryTransaction(self: *Manager, package_names: [][:0]const u8, trans_flags_arg: TransFlag, build_request: ?build_transaction.Request, system_upgrade: bool) TransactionError!void {
        const sync_databases = rawLibalpm.alpm_get_syncdbs(self.handle);
        var packages: std.ArrayList(*rawLibalpm.alpm_pkg_t) = .empty;
        defer packages.deinit(self.allocator);
        var optional_names: std.ArrayList([:0]const u8) = .empty;
        defer optional_names.deinit(self.allocator);

        for (package_names) |target| {
            const before = packages.items.len;
            const slash = std.mem.indexOfScalar(u8, target, '/');
            if (slash) |i| {
                if (i == 0 or i + 1 >= target.len) return self.missingTarget(target);
                const repo = target[0..i];
                const name = target[i + 1 ..];
                var node = sync_databases;
                var found: ?*rawLibalpm.alpm_pkg_t = null;
                while (node != null) : (node = node.*.next) {
                    const db_data: ?*anyopaque = node.*.data;
                    const db_ptr: *rawLibalpm.alpm_db_t = @ptrCast(@alignCast(db_data orelse continue));
                    const db_name = libalpm.str(rawLibalpm.alpm_db_get_name(db_ptr)) orelse continue;
                    if (!std.ascii.eqlIgnoreCase(repo, db_name)) continue;
                    found = rawLibalpm.alpm_db_get_pkg(db_ptr, name.ptr);
                    break;
                }
                try packages.append(self.allocator, found orelse return self.missingTarget(target));
            } else {
                var current_packages: std.ArrayList(*rawLibalpm.alpm_pkg_t) = .empty;
                defer current_packages.deinit(self.allocator);
                var node = sync_databases;
                while (node != null) : (node = node.*.next) {
                    const db_data: ?*anyopaque = node.*.data;
                    const db_ptr: *rawLibalpm.alpm_db_t = @ptrCast(@alignCast(db_data orelse continue));
                    const database = libalpm.Database.from(db_ptr) orelse continue;
                    if (!database.allowUsage(.install)) continue;
                    if (rawLibalpm.alpm_db_get_pkg(db_ptr, target.ptr)) |pkg| {
                        if (current_packages.items.len > 0) current_packages.clearRetainingCapacity();
                        current_packages.append(self.allocator, pkg) catch return TransactionError.OutOfMemory;
                        break;
                    }
                    if (current_packages.items.len != 0) continue;
                    if (rawLibalpm.alpm_db_get_group(db_ptr, target.ptr)) |group| {
                        var pkg_node = group.*.packages;
                        while (pkg_node != null) : (pkg_node = pkg_node.*.next) {
                            const pkg_data: ?*anyopaque = pkg_node.*.data;
                            const pkg: *rawLibalpm.alpm_pkg_t = @ptrCast(@alignCast(pkg_data orelse continue));
                            current_packages.append(self.allocator, pkg) catch return TransactionError.OutOfMemory;
                        }
                    }

                    if (current_packages.items.len != 0) continue;
                    if (rawLibalpm.alpm_find_satisfier(rawLibalpm.alpm_db_get_pkgcache(db_ptr), target.ptr)) |pkg| {
                        current_packages.append(self.allocator, pkg) catch return TransactionError.OutOfMemory;
                    }
                }
                for (current_packages.items) |pkg| {
                    packages.append(self.allocator, pkg) catch return TransactionError.OutOfMemory;
                }
            }
            if (build_request) |request| if (packages.items.len == before) {
                if (request.issues) |output| {
                    const issues = try request.allocator.alloc(build_transaction.Issue, 1);
                    issues[0] = .{ .requirement = try request.allocator.dupe(u8, target), .requiredBy = "environment", .code = "not_in_repositories" };
                    output.* = issues;
                }
                return error.NoPackageFound;
            };
            // Never silently drop a missing target from a combined upgrade.
            if (packages.items.len == before) return self.missingTarget(target);
        }
        if (packages.items.len == 0 and !system_upgrade) return TransactionError.PackageFetchFailed;

        // Ask once per package. Shared callers return every selected option index;
        // legacy handlers may still return a single package name in `pkg`.
        const initial_count = packages.items.len;
        for (packages.items[0..if (build_request == null) initial_count else 0]) |pkg| {
            // libalpm will skip these targets when adding them to the
            // transaction. Do not prompt for their optional dependencies.
            if (trans_flags_arg.needed) {
                const local_db = rawLibalpm.alpm_get_localdb(self.handle);
                const name = rawLibalpm.alpm_pkg_get_name(pkg);
                if (rawLibalpm.alpm_db_get_pkg(local_db, name)) |local| {
                    if (rawLibalpm.alpm_pkg_vercmp(
                        rawLibalpm.alpm_pkg_get_version(local),
                        rawLibalpm.alpm_pkg_get_version(pkg),
                    ) == 0) continue;
                }
            }
            var names: std.ArrayList([]const u8) = .empty;
            defer names.deinit(self.allocator);
            var options: std.ArrayList(events.ProviderOption) = .empty;
            defer options.deinit(self.allocator);
            var deps = (libalpm.Package{ .ptr = pkg }).optional_depends();
            while (deps.next()) |dep| {
                const name = dep.name() orelse continue;
                if (!(self.get_opt_depend_if_available(name) catch false)) continue;
                const local_cache = rawLibalpm.alpm_db_get_pkgcache(rawLibalpm.alpm_get_localdb(self.handle));
                try names.append(self.allocator, name);
                try options.append(self.allocator, .{
                    .name = name,
                    .description = dep.description() orelse "No description found",
                    .is_installed = rawLibalpm.alpm_find_satisfier(local_cache, name.ptr) != null,
                });
            }
            if (options.items.len == 0 or
                (self.dispatcher.operation == null and self.dispatcher.question.items.len == 0)) continue;
            const pkg_name = libalpm.str(rawLibalpm.alpm_pkg_get_name(pkg)) orelse "package";
            const prompt = try std.fmt.allocPrint(self.allocator, "Select an optional dependency for {s}", .{pkg_name});
            defer self.allocator.free(prompt);
            const response = self.dispatcher.raiseQuestion(self.io(), .{
                .question = prompt,
                .question_type = @backingInt(libalpm.QuestionType.select_optional_dependencies),
                .options = names.items,
                .provider_options = options.items,
            });
            var selected_names: std.ArrayList([]const u8) = .empty;
            defer selected_names.deinit(self.allocator);
            for (response.selected_indices) |index| {
                if (index >= names.items.len) continue;
                try selected_names.append(self.allocator, names.items[index]);
            }
            if (response.selected_indices.len == 0) {
                if (response.pkg) |selected| try selected_names.append(self.allocator, selected);
            }

            for (selected_names.items) |selected| {
                const selected_z = try self.allocator.dupeSentinel(u8, selected, 0);
                defer self.allocator.free(selected_z);
                if (rawLibalpm.alpm_find_satisfier(rawLibalpm.alpm_db_get_pkgcache(rawLibalpm.alpm_get_localdb(self.handle)), selected_z.ptr) != null) continue;
                var node = sync_databases;
                while (node != null) : (node = node.*.next) {
                    const db_data: ?*anyopaque = node.*.data;
                    const db_ptr: *rawLibalpm.alpm_db_t = @ptrCast(@alignCast(db_data orelse continue));
                    const database = libalpm.Database.from(db_ptr) orelse continue;
                    if (!database.allowUsage(.install)) continue;
                    const selected_pkg = rawLibalpm.alpm_find_satisfier(rawLibalpm.alpm_db_get_pkgcache(db_ptr), selected_z.ptr) orelse continue;
                    var already_scheduled = false;
                    for (packages.items) |scheduled| {
                        if (scheduled == selected_pkg) {
                            already_scheduled = true;
                            break;
                        }
                    }
                    if (!already_scheduled) {
                        try packages.append(self.allocator, selected_pkg);
                        if (libalpm.str(rawLibalpm.alpm_pkg_get_name(selected_pkg))) |resolved_name|
                            try optional_names.append(self.allocator, resolved_name);
                    }
                    break;
                }
            }
        }

        // Starts transaction impleentation
        var trans_flags = trans_flags_arg;
        if (trans_flags.dbonly) trans_flags.nodeps = true;
        if (rawLibalpm.alpm_trans_init(self.handle, @bitCast(trans_flags.to_trans_flag())) != 0) {
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), null) catch {};
            return TransactionError.TransInitFailed;
        }
        defer _ = rawLibalpm.alpm_trans_release(self.handle);

        for (packages.items) |pkg| {
            if (rawLibalpm.alpm_add_pkg(self.handle, pkg) == 0) continue;
            if (rawLibalpm.alpm_errno(self.handle) == rawLibalpm.ALPM_ERR_TRANS_DUP_TARGET) continue;
            return TransactionError.PrepareFailed;
        }
        // Explicit repository choices must be queued before automatic upgrades.
        if (system_upgrade and rawLibalpm.alpm_sync_sysupgrade(self.handle, 0) != 0) {
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), null) catch {};
            return TransactionError.UpdateFetchFailed;
        }
        var data: [*c]rawLibalpm.alpm_list_t = null;
        if (rawLibalpm.alpm_trans_prepare(self.handle, &data) != 0) {
            if (build_request) |request| if (request.issues) |output| {
                if (rawLibalpm.alpm_errno(self.handle) == rawLibalpm.ALPM_ERR_UNSATISFIED_DEPS) {
                    var issues: std.ArrayList(build_transaction.Issue) = .empty;
                    var node = data;
                    while (node != null) : (node = node.*.next) {
                        const missing: *rawLibalpm.alpm_depmissing_t = @ptrCast(@alignCast(node.*.data orelse continue));
                        const text = rawLibalpm.alpm_dep_compute_string(missing.depend);
                        defer if (text != null) std.c.free(text);
                        try issues.append(request.allocator, .{
                            .requirement = try request.allocator.dupe(u8, spanC(text) orelse "unknown"),
                            .requiredBy = try request.allocator.dupe(u8, spanC(missing.target) orelse "unknown"),
                            .code = "unsatisfied_dependency",
                        });
                    }
                    output.* = try issues.toOwnedSlice(request.allocator);
                } else if (rawLibalpm.alpm_errno(self.handle) == rawLibalpm.ALPM_ERR_CONFLICTING_DEPS) {
                    var issues: std.ArrayList(build_transaction.Issue) = .empty;
                    var node = data;
                    while (node != null) : (node = node.*.next) {
                        const conflict = libalpm.PackageConflict.from(node.*.data orelse continue) orelse continue;
                        const text = rawLibalpm.alpm_dep_compute_string(conflict.ptr.reason);
                        defer if (text != null) std.c.free(text);
                        try issues.append(request.allocator, .{
                            .requirement = try request.allocator.dupe(u8, spanC(text) orelse "unknown"),
                            .requiredBy = try request.allocator.dupe(u8, conflict.packageOne().name() orelse "unknown"),
                            .code = "conflicting_dependencies",
                        });
                    }
                    output.* = try issues.toOwnedSlice(request.allocator);
                }
            };

            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), data) catch {};
            return TransactionError.PrepareFailed;
        }
        if (build_request) |request| {
            if (rawLibalpm.alpm_trans_get_remove(self.handle) != null) return error.DependencyPlanMismatch;
            var snapshots: std.ArrayList(build_transaction.Package) = .empty;
            var node = rawLibalpm.alpm_trans_get_add(self.handle);
            while (node != null) : (node = node.*.next) {
                const ptr: *rawLibalpm.alpm_pkg_t = @ptrCast(@alignCast(node.*.data orelse continue));
                const package = libalpm.Package{ .ptr = ptr };
                try snapshots.append(request.allocator, try build_transaction.fromOwned(request.allocator, try package.toOwned(request.allocator, .{}), libalpm.str(rawLibalpm.alpm_pkg_get_sha256sum(ptr))));
            }
            try request.finish(try snapshots.toOwnedSlice(request.allocator));
            if (request.output != null) return;
        }
        if (self.preparedInstallIsEmpty()) return;
        if (!system_upgrade or package_names.len != 0)
            try self.confirmPreparedInstall(packages.items, optional_names.items, trans_flags, system_upgrade);
        try self.predownloadPreparedPackages(trans_flags);

        // The prepare error list does not belong to the commit call.
        data = null;
        if (rawLibalpm.alpm_trans_commit(self.handle, &data) != 0) {
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), data) catch {};
            return TransactionError.CommitFailed;
        }
        const local_db = rawLibalpm.alpm_get_localdb(self.handle);
        if (!trans_flags.downloadonly) for (optional_names.items) |name| {
            const installed = rawLibalpm.alpm_db_get_pkg(local_db, name.ptr) orelse continue;
            _ = rawLibalpm.alpm_pkg_set_reason(installed, rawLibalpm.ALPM_PKG_REASON_DEPEND);
        };
    }

    pub fn remove_packages(self: *Manager, packages_names: [][:0]const u8, flags: TransFlag, keep_optional_dependencis: bool) TransactionError!void {
        return self.remove_packages_with_confirmation(packages_names, flags, keep_optional_dependencis, .required);
    }

    pub const RemovalConfirmation = contract.RemovalConfirmation;

    /// `already_approved` is reserved for cleanup covered by an enclosing
    /// operation's approval. Interactive remove commands must use `required`.
    pub fn remove_packages_with_confirmation(self: *Manager, packages_names: [][:0]const u8, flags: TransFlag, keep_optional_dependencis: bool, confirmation: RemovalConfirmation) TransactionError!void {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .remove, if (packages_names.len == 0) null else packages_names[0]);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        if (packages_names.len == 0) return TransactionError.NoPackageFound;

        for (self.config.hold_packages.items) |hold_pkg| {
            for (packages_names) |pkg| {
                if (std.ascii.eqlIgnoreCase(hold_pkg, pkg)) {
                    const prompt = try std.fmt.allocPrint(self.allocator, "Are you sure you want to remove {s}? It is listed as a held package.", .{pkg});
                    defer self.allocator.free(prompt);
                    const response = self.askYesNo(self.io(), @backingInt(libalpm.QuestionType.remove_packages), prompt);
                    if (!response) {
                        self.dispatcher.raiseError(.{ .message = "Removal cancelled because permission to remove held packages was declined." });
                        return TransactionError.PrepareFailed;
                    }
                }
            }
        }

        const local_db = rawLibalpm.alpm_get_localdb(self.handle);
        var package_pointers: std.ArrayList(*rawLibalpm.alpm_pkg_t) = .empty;
        defer package_pointers.deinit(self.allocator);
        for (packages_names) |pkg| {
            // Check for regular package
            const package = rawLibalpm.alpm_db_get_pkg(local_db, pkg.ptr) orelse {
                // Check for group name
                const group_ptr = rawLibalpm.alpm_db_get_group(local_db, pkg.ptr) orelse {
                    const satisfier = rawLibalpm.alpm_find_satisfier(rawLibalpm.alpm_db_get_pkgcache(local_db), pkg.ptr) orelse {
                        const message = std.fmt.allocPrint(self.allocator, "Could not remove \"{s}\" because it is not installed. Check the package name and try again.", .{pkg}) catch return TransactionError.OutOfMemory;
                        defer self.allocator.free(message);
                        self.dispatcher.raiseError(.{ .message = message });
                        return TransactionError.NoPackageFound;
                    };
                    package_pointers.append(self.allocator, satisfier) catch {
                        return TransactionError.OutOfMemory;
                    };
                    continue;
                };
                const group = libalpm.AlpmPackageGroup{ .ptr = group_ptr };
                var packages = group.packages();

                while (packages.next()) |package| {
                    package_pointers.append(self.allocator, package.ptr) catch {
                        return TransactionError.OutOfMemory;
                    };
                }
                continue;
            };

            package_pointers.append(self.allocator, package) catch {
                return TransactionError.OutOfMemory;
            };
        }

        const requested_count = package_pointers.items.len;
        if (!keep_optional_dependencis) {
            const current_count = package_pointers.items.len;
            var package_index: usize = 0;
            while (package_index < current_count) : (package_index += 1) {
                const package = libalpm.Package{ .ptr = package_pointers.items[package_index] };
                var optional_deps = package.optional_depends();
                while (optional_deps.next()) |deps| {
                    const dep_name = deps.name() orelse continue;
                    // looks for local package, then the satisfier, continues on if failes to find.
                    const local_ptr = rawLibalpm.alpm_db_get_pkg(local_db, dep_name.ptr) orelse rawLibalpm.alpm_find_satisfier(rawLibalpm.alpm_db_get_pkgcache(local_db), dep_name.ptr) orelse {
                        const message = try std.fmt.allocPrint(self.allocator, "Could not find {0f} in the local package database; it was skipped. Check the installed-package list before retrying.", .{diagnostics.safe(dep_name)});
                        defer self.allocator.free(message);
                        self.dispatcher.raiseInformational(.{
                            .event_type = libalpm.EventType.failed_optional_dependency_operation,
                            .message = message,
                        });
                        continue;
                    };
                    const local_pkg = libalpm.Package{ .ptr = local_ptr };
                    // checks reason and continues loop if explicit
                    const pkg_reason = local_pkg.install_reason();
                    if (pkg_reason == libalpm.PackageReason.Explicit) {
                        const message = try std.fmt.allocPrint(self.allocator, "Package {s} is explicit. Skipping...", .{dep_name});
                        defer self.allocator.free(message);
                        self.dispatcher.raiseInformational(.{
                            .event_type = libalpm.EventType.package_explicit,
                            .message = message,
                        });
                        continue;
                    }

                    // checks if package is still in use by other applications
                    var required_by = local_pkg.required_by();
                    var still_required: bool = false;
                    while (required_by.next()) |package_name| {
                        const requiring_package = rawLibalpm.alpm_db_get_pkg(local_db, package_name.ptr) orelse {
                            // continuing on as this package is not installed and we can ignore.
                            continue;
                        };
                        if (std.mem.findScalar(
                            *rawLibalpm.alpm_pkg_t,
                            package_pointers.items[0..current_count],
                            requiring_package,
                        ) != null) continue;
                        const message = try std.fmt.allocPrint(self.allocator, "Found {s} is still needed. Skipping removal...", .{package_name});
                        defer self.allocator.free(message);
                        self.dispatcher.raiseInformational(.{ .event_type = libalpm.EventType.failed_optional_dependency_operation, .message = message });
                        still_required = true;
                        break;
                    }
                    // skips optional dependency removal as the package is still required
                    if (still_required) {
                        continue;
                    }
                    const package_name = package.name() orelse "unknown package";
                    const message = try std.fmt.allocPrint(self.allocator, "Found {s} is unneeded after removal. queuing for removal", .{package_name});
                    defer self.allocator.free(message);
                    self.dispatcher.raiseInformational(.{ .event_type = libalpm.EventType.optdep_removal, .message = message });
                    package_pointers.append(self.allocator, local_ptr) catch return TransactionError.OutOfMemory;
                }
            }
        }

        var trans_flags = flags;
        if (trans_flags.dbonly) trans_flags.nodeps = true;

        if (rawLibalpm.alpm_trans_init(self.handle, @bitCast(trans_flags.to_trans_flag())) != 0) {
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), null) catch {};
            return TransactionError.TransInitFailed;
        }
        defer _ = rawLibalpm.alpm_trans_release(self.handle);

        for (package_pointers.items) |pkg_ptr| {
            if (rawLibalpm.alpm_remove_pkg(self.handle, pkg_ptr) == 0) continue;
            const errno = rawLibalpm.alpm_errno(self.handle);
            const reason = libalpm.str(rawLibalpm.alpm_strerror(errno)) orelse
                "libalpm did not provide an error description.";
            const name = libalpm.str(rawLibalpm.alpm_pkg_get_name(pkg_ptr)) orelse
                "unknown package";

            const message = std.fmt.allocPrint(
                self.allocator,
                "Could not add {0f} to the removal transaction. {1f}",
                .{ diagnostics.safe(name), diagnostics.safe(reason) },
            ) catch {
                self.dispatcher.raiseError(.{
                    .message = "Could not add the requested package to the removal transaction.",
                });
                return TransactionError.RemovalFailed;
            };
            defer self.allocator.free(message);

            self.dispatcher.raiseError(.{ .message = message });
            return TransactionError.RemovalFailed;
        }

        var data: [*c]rawLibalpm.alpm_list_t = null;
        if (rawLibalpm.alpm_trans_prepare(self.handle, &data) != 0) {
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), data) catch {};
            return TransactionError.PrepareFailed;
        }
        if (confirmation == .required) {
            try self.confirmPreparedRemoval(
                package_pointers.items[0..requested_count],
                package_pointers.items[requested_count..],
            );
        }
        try self.checkOperationCancelled();
        if (rawLibalpm.alpm_trans_commit(self.handle, &data) != 0) {
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), data) catch {};
            return TransactionError.CommitFailed;
        }
    }

    /// Performs a full system upgrade and then checks the running system for
    /// processes and services which still use replaced libraries. The returned
    /// report is owned by the caller and must be deinitialized.
    pub fn sync_system_update(self: *Manager, flags: TransFlag) TransactionError!RestartReport {
        return self.sync_system_update_with_packages(&.{}, flags);
    }

    pub fn sync_system_update_with_packages(self: *Manager, targets: [][:0]const u8, flags: TransFlag) TransactionError!RestartReport {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .update, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();

        // This is first before updating so it can bail before database is downloaded
        if (self.detected_cachyos) {
            const update_notice = cachyos.UpdateNotice.init(self.allocator, self.io());
            if (!update_notice.check(self.environ, &self.dispatcher)) return RestartReport.empty(self.allocator);
        }
        if (!self.databases_synced) self.sync(true) catch return TransactionError.SyncDbFailed;

        self.package_download = true;

        const check_restarts = !flags.dbonly and !flags.downloadonly and
            std.mem.eql(u8, self.config.root_directory, "/");
        // Capture the on-disk identity of every shared object currently mapped
        // by a process before the transaction replaces files. The restart
        // check only treats libraries whose identity changed as stale.
        var library_state_snapshot: ?restart_checks.LibrarySnapshot = if (check_restarts)
            restart_checks.LibrarySnapshot.capture(self.io(), self.allocator, "/proc") catch null
        else
            null;
        defer if (library_state_snapshot) |*captured| captured.deinit();

        // repositoryTransaction releases the database lock before restart checks.
        try self.repositoryTransaction(targets, flags, null, true);
        if (!check_restarts) return RestartReport.empty(self.allocator);
        return self.checkForRequiredRestarts(.{
            .policy = if (library_state_snapshot != null) self.config.restart_policy else contract.RestartPolicy.report,
            .defer_apply = self.defer_restarts,
            .library_snapshot = if (library_state_snapshot) |*captured| captured else null,
        }) catch TransactionError.OutOfMemory;
    }

    /// Detects stale runtime state and restarts mapped systemd services. File
    /// access races and permission failures under procfs are non-fatal and are
    /// reflected by `process_scan_complete`/`skipped_processes`. Allocation is
    /// the only error because restart command failures belong in the report.
    fn checkForRequiredRestarts(self: *Manager, options: RestartCheckOptions) error{OutOfMemory}!RestartReport {
        return restart_checks.check(self, options);
    }

    pub fn update_package_reason(self: *Manager, pkg_name: [:0]const u8, reason: libalpm.PackageReason) TransactionError!void {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .configure, pkg_name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        const local_database = rawLibalpm.alpm_get_localdb(self.handle) orelse return TransactionError.DatabaseReadFailed;
        const pkg = rawLibalpm.alpm_db_get_pkg(local_database, pkg_name) orelse return TransactionError.PackageFetchFailed;
        if (rawLibalpm.alpm_pkg_set_reason(pkg, @intCast(@backingInt(reason))) != 0) return TransactionError.SetReasonFailed;
    }

    pub fn install_local_packages(self: *Manager, paths: []const []const u8, flags: TransFlag) TransactionError!void {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .install, if (paths.len == 0) null else paths[0]);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        if (paths.len == 0) return TransactionError.NoPackageFound;

        var package_ptrs: std.ArrayList(libalpm.Package) = .empty;
        defer package_ptrs.deinit(self.allocator);
        const sig_level = rawLibalpm.ALPM_SIG_PACKAGE_OPTIONAL | rawLibalpm.ALPM_SIG_DATABASE_OPTIONAL;
        for (paths) |path| {
            const path_z = self.allocator.dupeSentinel(u8, path, 0) catch {
                for (package_ptrs.items) |pkg| _ = rawLibalpm.alpm_pkg_free(pkg.ptr);
                return TransactionError.OutOfMemory;
            };
            defer self.allocator.free(path_z);

            var temp_pkg: ?*rawLibalpm.alpm_pkg_t = null;
            if (rawLibalpm.alpm_pkg_load(self.handle, path_z.ptr, @intFromBool(true), sig_level, &temp_pkg) != 0 or temp_pkg == null) {
                const errno = rawLibalpm.alpm_errno(self.handle);
                if (temp_pkg) |pkg| _ = rawLibalpm.alpm_pkg_free(pkg);
                for (package_ptrs.items) |pkg| _ = rawLibalpm.alpm_pkg_free(pkg.ptr);
                self.handleErrorMessage(@intCast(errno), null) catch {};
                return TransactionError.PackageLoadFailed;
            }
            package_ptrs.append(self.allocator, .{ .ptr = temp_pkg.? }) catch {
                _ = rawLibalpm.alpm_pkg_free(temp_pkg);
                for (package_ptrs.items) |pkg| _ = rawLibalpm.alpm_pkg_free(pkg.ptr);
                return TransactionError.OutOfMemory;
            };
        }

        if (rawLibalpm.alpm_trans_init(self.handle, @bitCast(flags.to_trans_flag())) != 0) {
            for (package_ptrs.items) |pkg| _ = rawLibalpm.alpm_pkg_free(pkg.ptr);
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), null) catch {};
            return TransactionError.TransInitFailed;
        }
        defer _ = rawLibalpm.alpm_trans_release(self.handle);

        for (package_ptrs.items, 0..) |pkg, index| {
            if (rawLibalpm.alpm_add_pkg(self.handle, pkg.ptr) != 0) {
                const errno = rawLibalpm.alpm_errno(self.handle);
                _ = rawLibalpm.alpm_pkg_free(pkg.ptr);
                if (errno == rawLibalpm.ALPM_ERR_TRANS_DUP_TARGET) {
                    self.handleInformationMessage(libalpm.EventType.failed_add_local_package);
                    continue;
                }
                for (package_ptrs.items[index + 1 ..]) |remaining_pkg| _ = rawLibalpm.alpm_pkg_free(remaining_pkg.ptr);
                self.handleErrorMessage(@intCast(errno), null) catch {};
                return TransactionError.PackageAddFailed;
            }
        }

        var data: [*c]rawLibalpm.alpm_list_t = null;
        if (rawLibalpm.alpm_trans_prepare(self.handle, &data) != 0) {
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), data) catch {
                // drop here has now use
            };
            return TransactionError.PrepareFailed;
        }

        if (self.preparedInstallIsEmpty()) return;
        try self.predownloadPreparedPackages(flags);

        data = null;
        if (rawLibalpm.alpm_trans_commit(self.handle, &data) != 0) {
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), data) catch {
                // Abandon hope all yee who enter here
            };
            return TransactionError.CommitFailed;
        }
    }

    /// Prevents transaction hooks from running, persisting across handle
    /// refreshes that re-initialize libalpm and re-apply the configuration.
    /// Hook directories are replaced with a nonexistent path because
    /// clearing the list falls back to libalpm's compiled-in default
    /// directory. Intended for hermetic tests and initial root provisioning,
    /// which must not execute host system hooks in a foreign or empty root.
    pub fn disable_transaction_hooks(self: *Manager) void {
        self.hooks_disabled = true;
        if (self.handle) |handle| {
            self.replaceHookDirsWithSentinel(handle);
        }
    }

    const no_hooks_sentinel_dir: [:0]const u8 = "/nonexistent/shelly-no-hooks";

    fn replaceHookDirsWithSentinel(self: *Manager, handle: libalpm.Handle) void {
        _ = self;
        const list = rawLibalpm.alpm_list_add(null, @ptrCast(@constCast(no_hooks_sentinel_dir.ptr))) orelse return;
        _ = rawLibalpm.alpm_option_set_hookdirs(handle, list);
    }

    pub fn get_package_from_provides(self: *Manager, provides: [:0]const u8) QueryError![:0]const u8 {
        if (self.handle == null) return QueryError.NoHandle;
        var operation_scope = OperationScope.init(self, .search, provides);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        var sync_dbs = rawLibalpm.alpm_get_syncdbs(self.handle);
        while (sync_dbs != null) : (sync_dbs = sync_dbs.*.next) {
            const db_ptr = sync_dbs.*.data orelse continue;
            const db: libalpm.Database = libalpm.Database.from(db_ptr) orelse continue;
            if (!db.allowUsage(.install)) continue;
            const pkg_cache = db.package_cache();
            const satisfier = rawLibalpm.alpm_find_satisfier(pkg_cache, provides.ptr) orelse continue;
            const pkg = libalpm.Package.from(satisfier) orelse continue;
            return pkg.name() orelse return QueryError.PkgNotFound;
        }
        return QueryError.PkgNotFound;
    }

    pub fn is_dependency_satisfied_by_installed_packages(self: *Manager, dependency: [:0]const u8) QueryError!bool {
        if (self.handle == null) return QueryError.NoHandle;
        var operation_scope = OperationScope.init(self, .search, dependency);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        const local_db = rawLibalpm.alpm_get_localdb(self.handle);
        const db = libalpm.Database.from(local_db.?) orelse return QueryError.DbNotFound;
        _ = rawLibalpm.alpm_find_satisfier(db.package_cache(), dependency) orelse return false;
        return true;
    }

    pub fn find_remote_satisfier_for_dependency(self: *Manager, dependency: [:0]const u8) QueryError![:0]const u8 {
        var returned_error: ?anyerror = null;
        if (self.handle == null) return trackReturnError(error.NoHandle, &returned_error);
        var operation_scope = OperationScope.init(self, .search, dependency);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        // A repository miss lets callers continue with AUR resolution. Preserve
        // PkgNotFound for control flow without emitting a fatal operation event.
        errdefer {
            const err = returned_error.?;
            if (err != error.PkgNotFound) operation_scope.fail();
        }
        try trackReturnError(self.checkOperationCancelled(), &returned_error);
        return trackReturnError((try trackReturnError(self.find_remote_satisfier_for_dependency_details(dependency), &returned_error)).real_name, &returned_error);
    }

    /// Finds a remote dependency satisfier and reports whether the match was
    /// made through a `provides` entry instead of the package's real name.
    /// PkgNotFound is an expected lookup miss and does not emit a failure event.
    pub fn find_remote_satisfier_for_dependency_details(
        self: *Manager,
        dependency: [:0]const u8,
    ) QueryError!DependencySatisfier {
        var returned_error: ?anyerror = null;
        if (self.handle == null) return trackReturnError(error.NoHandle, &returned_error);
        var operation_scope = OperationScope.init(self, .search, dependency);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer {
            const err = returned_error.?;
            if (err != error.PkgNotFound) operation_scope.fail();
        }
        try trackReturnError(self.checkOperationCancelled(), &returned_error);
        const requested_name = dependencyName(dependency);

        // Search every configured repository for a literal package before
        // considering providers. Calling alpm_find_satisfier independently on
        // each database lets a provider shadow a literal package in that cache
        // or a later repository (for example, gcc-go's `provides=go` shadowing
        // the real `go` package).
        const parsed_dependency = rawLibalpm.alpm_dep_from_string(dependency.ptr) orelse
            return trackReturnError(error.PkgNotFound, &returned_error);
        defer rawLibalpm.alpm_dep_free(parsed_dependency);
        const requested_name_z = self.allocator.dupeSentinel(u8, requested_name, 0) catch
            return trackReturnError(error.OutOfMemory, &returned_error);
        defer self.allocator.free(requested_name_z);

        var sync_dbs = rawLibalpm.alpm_get_syncdbs(self.handle);
        while (sync_dbs != null) : (sync_dbs = sync_dbs.*.next) {
            const db_ptr = sync_dbs.*.data orelse continue;
            const db = libalpm.Database.from(db_ptr) orelse continue;
            if (!db.allowUsage(.install)) continue;
            const pkg_ptr = rawLibalpm.alpm_db_get_pkg(db.ptr, requested_name_z.ptr) orelse continue;
            if (!literalPackageSatisfiesDependency(pkg_ptr, parsed_dependency)) continue;
            const pkg = libalpm.Package.from(pkg_ptr) orelse continue;
            return .{
                .real_name = pkg.name() orelse continue,
                .via_provides = false,
            };
        }

        // No satisfying literal exists in any configured repository. Preserve
        // the historical first-provider behavior as a separate second pass.
        sync_dbs = rawLibalpm.alpm_get_syncdbs(self.handle);
        while (sync_dbs != null) : (sync_dbs = sync_dbs.*.next) {
            const db_ptr = sync_dbs.*.data orelse continue;
            const db = libalpm.Database.from(db_ptr) orelse continue;
            if (!db.allowUsage(.install)) continue;
            const pkg_cache = db.package_cache();
            const satisfier = rawLibalpm.alpm_find_satisfier(pkg_cache, dependency) orelse continue;
            const pkg = libalpm.Package.from(satisfier) orelse continue;
            const real_name = pkg.name() orelse continue;
            return .{
                .real_name = real_name,
                .via_provides = !std.mem.eql(u8, real_name, requested_name),
            };
        }
        return trackReturnError(error.PkgNotFound, &returned_error);
    }

    pub fn install_dependencies_only(self: *Manager, package_name: [:0]const u8, include_make_deps: bool, flags: TransFlag) TransactionError!void {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .install, package_name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        const local_db = rawLibalpm.alpm_get_localdb(self.handle);
        var deps_to_install: std.ArrayList(libalpm.Dependency) = .empty;
        defer deps_to_install.deinit(self.allocator);
        const pkg_ptr = rawLibalpm.alpm_db_get_pkg(local_db, package_name) orelse find_pkg: {
            var sync_dbs = rawLibalpm.alpm_get_syncdbs(self.handle);
            while (sync_dbs != null) : (sync_dbs = sync_dbs.*.next) {
                const db = libalpm.Database.from(sync_dbs.*.data.?) orelse continue;
                if (!db.allowUsage(.install)) continue;
                const sync_pkg = rawLibalpm.alpm_db_get_pkg(db.ptr, package_name) orelse continue;
                break :find_pkg sync_pkg;
            }
            return TransactionError.NoPackageFound;
        };
        const pkg = libalpm.Package.from(pkg_ptr) orelse return TransactionError.PackageFetchFailed;
        var dependencies = pkg.depends();
        while (dependencies.next()) |dep| {
            deps_to_install.append(self.allocator, dep) catch return TransactionError.OutOfMemory;
        }
        if (include_make_deps) {
            var make_dependencies = pkg.make_depends();
            while (make_dependencies.next()) |dep| {
                deps_to_install.append(self.allocator, dep) catch return TransactionError.OutOfMemory;
            }
        }

        var pkgs_to_install: std.ArrayList([:0]const u8) = .empty;
        defer {
            for (pkgs_to_install.items) |pkg_name| {
                self.allocator.free(pkg_name);
            }
            pkgs_to_install.deinit(self.allocator);
        }

        for (deps_to_install.items) |dep| {
            const dep_string = dep.computed_dependency_string(self.allocator) orelse continue;
            errdefer self.allocator.free(dep_string);
            pkgs_to_install.append(self.allocator, dep_string) catch return TransactionError.OutOfMemory;
        }
        if (pkgs_to_install.items.len > 0) {
            self.install_packages(pkgs_to_install.items, flags) catch |err| return err;
        }
    }

    pub fn update_packages(self: *Manager, package_list: [][:0]const u8, flags: libalpm.TransFlag) TransactionError!void {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .update, if (package_list.len == 0) null else package_list[0]);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        self.sync(false) catch |err| return err;
        var sync_databases = rawLibalpm.alpm_get_syncdbs(self.handle);
        var usable_sync_databases: [*c]rawLibalpm.alpm_list_t = null;
        defer rawLibalpm.alpm_list_free(usable_sync_databases);

        while (sync_databases != null) : (sync_databases = sync_databases.*.next) {
            const db_data = sync_databases.*.data orelse continue;
            const database = libalpm.Database.from(db_data) orelse continue;

            if (!database.allowUsage(.upgrade)) continue;

            const updated = rawLibalpm.alpm_list_add(
                usable_sync_databases,
                @ptrCast(database.ptr),
            );
            if (updated == null) return TransactionError.OutOfMemory;

            usable_sync_databases = updated;
        }
        const local_db = rawLibalpm.alpm_get_localdb(self.handle);

        var trans_flags = flags;
        if (trans_flags.dbonly) trans_flags.nodeps = true;

        if (rawLibalpm.alpm_trans_init(self.handle, @bitCast(trans_flags.to_trans_flag())) != 0) {
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), null) catch {};
            return TransactionError.TransInitFailed;
        }
        defer _ = rawLibalpm.alpm_trans_release(self.handle);

        for (package_list) |pkg_name| {
            const pkg_ptr = rawLibalpm.alpm_db_get_pkg(local_db, pkg_name) orelse continue;
            const new_pkg_ptr = rawLibalpm.alpm_sync_get_new_version(pkg_ptr, usable_sync_databases) orelse continue;
            if (rawLibalpm.alpm_add_pkg(self.handle, new_pkg_ptr) != 0) {
                return TransactionError.PackageAddFailed;
            }
        }

        var data: [*c]rawLibalpm.alpm_list_t = null;
        if (rawLibalpm.alpm_trans_prepare(self.handle, &data) != 0) {
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), data) catch {
                // drop here has now use
            };
            data = null;
            return TransactionError.PrepareFailed;
        }

        try self.predownloadPreparedPackages(trans_flags);

        data = null;
        if (rawLibalpm.alpm_trans_commit(self.handle, &data) != 0) {
            self.handleErrorMessage(@intCast(rawLibalpm.alpm_errno(self.handle)), data) catch {
                // drop here has now use
            };
            data = null;
            return TransactionError.CommitFailed;
        }
    }

    pub fn purify(self: *Manager, dry_run: bool, shoot_orphans: bool, purge_corruption: bool) TransactionError![][:0]const u8 {
        if (self.handle == null) return TransactionError.NoHandle;
        var operation_scope = OperationScope.init(self, .cleanup, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        var target_names: std.ArrayList([:0]const u8) = .empty;
        errdefer {
            for (target_names.items) |target_name| self.allocator.free(target_name);
            target_names.deinit(self.allocator);
        }
        if (shoot_orphans) {
            const orphans = self.get_orphans(false) catch return TransactionError.OrphanShootFailed;
            defer libalpm.OwnedPackage.deinitSlice(self.allocator, orphans);

            for (orphans) |orphan| {
                const target_name = self.allocator.dupeSentinel(u8, orphan.name() orelse "", 0) catch return TransactionError.OutOfMemory;
                target_names.append(self.allocator, target_name) catch {
                    self.allocator.free(target_name);
                    return TransactionError.OutOfMemory;
                };
            }
            if (!dry_run) {
                self.remove_packages_with_confirmation(target_names.items, TransFlag{
                    .nosave = true,
                    .recurse = true,
                    .unneeded = true,
                }, true, .already_approved) catch |err| {
                    return err;
                };
            }
        }

        if (purge_corruption) {
            var dir = std.Io.Dir.cwd().openDir(self.io(), self.config.cache_directory, .{ .iterate = true }) catch return TransactionError.DirectoryReadFailed;
            defer dir.close(self.io());
            var file_walker = dir.walkSelectively(self.allocator) catch return TransactionError.DirectoryReadFailed;
            defer file_walker.deinit();
            while (file_walker.next(self.io()) catch return TransactionError.DatabaseReadFailed) |entry| {
                if (entry.kind == .directory) {
                    // Pacman creates these sandbox directories before checking
                    // whether anything needs downloading and can leave them
                    // behind, empty or with partial payloads.
                    if (entry.depth() == 1 and isPacmanDownloadDirectory(entry.basename)) {
                        const name = self.allocator.dupeSentinel(u8, entry.basename, 0) catch return TransactionError.OutOfMemory;
                        target_names.append(self.allocator, name) catch {
                            self.allocator.free(name);
                            return TransactionError.OutOfMemory;
                        };
                        if (!dry_run) {
                            entry.dir.deleteTree(self.io(), entry.basename) catch return TransactionError.RemovalFailed;
                        }
                        continue;
                    }
                    file_walker.enter(self.io(), entry) catch return TransactionError.DirectoryReadFailed;
                    continue;
                }
                if (entry.kind != .file) continue;
                if (std.mem.indexOf(u8, entry.basename, ".pkg.tar") == null) continue;
                if (std.mem.endsWith(u8, entry.basename, ".sig")) continue;
                const full_path_z = std.fs.path.joinZ(
                    self.allocator,
                    &.{ self.config.cache_directory, entry.path },
                ) catch return TransactionError.OutOfMemory;
                defer self.allocator.free(full_path_z);
                var pkg_ptr: ?*rawLibalpm.alpm_pkg_t = null;
                const sig_level = (libalpm.SigLevel{ .package_optional = true, .database_optional = true }).to_sig_level();
                const pkg_load = rawLibalpm.alpm_pkg_load(self.handle, full_path_z, @intFromBool(false), sig_level, &pkg_ptr);
                _ = rawLibalpm.alpm_pkg_free(pkg_ptr);
                if (pkg_load != -1) continue;

                const name = self.allocator.dupeSentinel(u8, entry.basename, 0) catch return TransactionError.OutOfMemory;
                target_names.append(self.allocator, name) catch {
                    self.allocator.free(name);
                    return TransactionError.OutOfMemory;
                };
                if (!dry_run) {
                    std.Io.Dir.cwd().deleteFile(self.io(), full_path_z) catch |err| switch (err) {
                        error.FileNotFound => {}, // Already deleted
                        else => return TransactionError.RemovalFailed,
                    };
                }
            }
        }

        return target_names.toOwnedSlice(self.allocator);
    }

    pub fn is_package_installed(self: *Manager, package_name: [:0]const u8) bool {
        if (self.handle == null) return false;
        var operation_scope = OperationScope.init(self, .search, package_name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        if (self.operation_context) |context| {
            if (context.isCancelled()) {
                operation_scope.finish(.cancelled);
                return false;
            }
        }
        const local_db = rawLibalpm.alpm_get_localdb(self.handle);
        const pkg = rawLibalpm.alpm_db_get_pkg(local_db, package_name);
        return pkg != null;
    }

    pub fn ignore_package(self: *Manager, package_name: []const u8) IgnorePackageError!void {
        var operation_scope = OperationScope.init(self, .configure, package_name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try configuration.Configuration.add_ignore_package(
            &self.config,
            self.io(),
            self.allocator,
            self.config_path,
            package_name,
        );
    }

    pub fn ignore_packages(self: *Manager, package_names: []const []const u8) IgnorePackageError!void {
        var operation_scope = OperationScope.init(self, .configure, if (package_names.len == 0) null else package_names[0]);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try configuration.Configuration.add_ignore_packages(
            &self.config,
            self.io(),
            self.allocator,
            self.config_path,
            package_names,
        );
    }

    pub fn unignore_package(self: *Manager, package_name: []const u8) IgnorePackageError!void {
        var operation_scope = OperationScope.init(self, .configure, package_name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try configuration.Configuration.remove_ignore_package(
            &self.config,
            self.io(),
            self.allocator,
            self.config_path,
            package_name,
        );
    }

    pub fn unignore_packages(self: *Manager, package_names: []const []const u8) IgnorePackageError!void {
        var operation_scope = OperationScope.init(self, .configure, if (package_names.len == 0) null else package_names[0]);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try configuration.Configuration.remove_ignore_packages(
            &self.config,
            self.io(),
            self.allocator,
            self.config_path,
            package_names,
        );
    }

    /// Returns a normalized list whose strings are borrowed from `self.config`.
    /// The caller must deinitialize the returned list, but must not free its items.
    pub fn get_ignored_packages(self: *Manager) IgnorePackageError!std.ArrayList([:0]const u8) {
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        return configuration.Configuration.get_ignored_packages(&self.config, self.allocator);
    }

    pub fn hold_package(self: *Manager, package_name: []const u8) HoldPackageError!void {
        var operation_scope = OperationScope.init(self, .configure, package_name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try configuration.Configuration.add_hold_package(
            &self.config,
            self.io(),
            self.allocator,
            self.config_path,
            package_name,
        );
    }

    pub fn hold_packages(self: *Manager, package_names: []const []const u8) HoldPackageError!void {
        var operation_scope = OperationScope.init(self, .configure, if (package_names.len == 0) null else package_names[0]);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try configuration.Configuration.add_hold_packages(
            &self.config,
            self.io(),
            self.allocator,
            self.config_path,
            package_names,
        );
    }

    pub fn unhold_package(self: *Manager, package_name: []const u8) HoldPackageError!void {
        var operation_scope = OperationScope.init(self, .configure, package_name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try configuration.Configuration.remove_hold_package(
            &self.config,
            self.io(),
            self.allocator,
            self.config_path,
            package_name,
        );
    }

    pub fn unhold_packages(self: *Manager, package_names: []const []const u8) HoldPackageError!void {
        var operation_scope = OperationScope.init(self, .configure, if (package_names.len == 0) null else package_names[0]);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try configuration.Configuration.remove_hold_packages(
            &self.config,
            self.io(),
            self.allocator,
            self.config_path,
            package_names,
        );
    }

    /// Returns a normalized list whose strings are borrowed from `self.config`.
    /// The caller must deinitialize the returned list, but must not free its items.
    pub fn get_held_packages(self: *Manager) HoldPackageError!std.ArrayList([:0]const u8) {
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        return configuration.Configuration.get_held_packages(&self.config, self.allocator);
    }

    /// Adds a repository to the configuration and appends its `[name]` section
    /// to the config file. `sig_level` and `usage` are raw config strings such
    /// as "Required DatabaseOptional" and "Sync Search"; empty strings omit the
    /// directive and keep the `Repository` defaults.
    pub fn add_repository(
        self: *Manager,
        name: []const u8,
        servers: []const []const u8,
        sig_level: []const u8,
        usage: []const u8,
    ) RepositoryError!void {
        var operation_scope = OperationScope.init(self, .configure, name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try configuration.Configuration.add_repository(
            &self.config,
            self.io(),
            self.allocator,
            self.config_path,
            name,
            servers,
            sig_level,
            usage,
        );
    }

    /// Removes every repository named `name` from the configuration and deletes
    /// its section from the config file. Unknown names leave everything untouched.
    pub fn remove_repository(
        self: *Manager,
        name: []const u8,
    ) RepositoryError!void {
        var operation_scope = OperationScope.init(self, .configure, name);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try configuration.Configuration.remove_repository(
            &self.config,
            self.io(),
            self.allocator,
            self.config_path,
            name,
        );
    }

    /// Returns repository names borrowed from the parsed configuration in
    /// declaration order. Deinitialize the list, but do not free its items.
    pub fn get_repository_names(self: *Manager) QueryError!std.ArrayList([]const u8) {
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        return configuration.Configuration.get_repository_names(&self.config, self.allocator);
    }

    /// Finds a parsed repository by its exact ALPM database name.
    pub fn find_configured_repository(
        self: *const Manager,
        name: []const u8,
    ) ?*const configuration.Configuration.Repository {
        return configuration.Configuration.find_repository(&self.config, name);
    }

    /// Returns cache directories currently configured on the libalpm handle.
    /// Strings are borrowed from libalpm; deinitialize only the returned list.
    pub fn get_configured_cache_directories(self: *Manager) QueryError!std.ArrayList([:0]const u8) {
        if (self.handle == null) return QueryError.NoHandle;
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();

        var result: std.ArrayList([:0]const u8) = .empty;
        errdefer result.deinit(self.allocator);

        var directories = rawLibalpm.alpm_option_get_cachedirs(self.handle);
        while (directories != null) : (directories = directories.*.next) {
            const data = directories.*.data orelse continue;
            const directory = libalpm.str(@as([*c]const u8, @ptrCast(data))) orelse continue;
            result.append(self.allocator, directory) catch return QueryError.OutOfMemory;
        }
        return result;
    }

    pub fn get_cache_directories(self: *Manager) QueryError!std.ArrayList([:0]const u8) {
        if (self.handle == null) return QueryError.NoHandle;
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        return self.get_configured_cache_directories();
    }

    /// Compares package versions using libalpm semantics. Returns a negative
    /// value when `a < b`, zero when equal, and a positive value when `a > b`.
    pub fn compare_package_versions(a: [:0]const u8, b: [:0]const u8) c_int {
        return rawLibalpm.alpm_pkg_vercmp(a.ptr, b.ptr);
    }

    pub fn version_compare(a: [:0]const u8, b: [:0]const u8) c_int {
        return compare_package_versions(a, b);
    }

    /// Reports whether the initialized host was detected as CachyOS.
    pub fn is_cachyos(self: *const Manager) bool {
        return self.detected_cachyos;
    }

    pub fn get_allowed_architecture(self: *Manager) QueryError![][:0]const u8 {
        if (self.handle == null) return QueryError.NoHandle;
        var operation_scope = OperationScope.init(self, .search, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        var arches = rawLibalpm.alpm_option_get_architectures(self.handle);
        var arch_list: std.ArrayList([:0]const u8) = .empty;
        errdefer {
            for (arch_list.items) |owned_arch| {
                self.allocator.free(owned_arch);
            }
            arch_list.deinit(self.allocator);
        }

        while (arches != null) : (arches = arches.*.next) {
            const data = arches.*.data orelse continue;
            const arch: [:0]const u8 =
                std.mem.span(@as([*c]const u8, @ptrCast(data)));
            const owned_arch = self.allocator.dupeSentinel(u8, arch, 0) catch return QueryError.OutOfMemory;
            arch_list.append(self.allocator, owned_arch) catch
                {
                    self.allocator.free(owned_arch);
                    return QueryError.OutOfMemory;
                };
        }
        return arch_list.toOwnedSlice(self.allocator);
    }

    fn get_orphans(self: *Manager, remove_optional_for: bool) TransactionError![]libalpm.OwnedPackage {
        // TODO: implement A <-> B circular dependency removal
        if (self.handle == null) return TransactionError.NoHandle;
        const local_db = rawLibalpm.alpm_get_localdb(self.handle);
        var pkgs_list = rawLibalpm.alpm_db_get_pkgcache(local_db) orelse return TransactionError.DatabaseReadFailed;
        var orphans: std.ArrayList(libalpm.OwnedPackage) = .empty;
        errdefer {
            libalpm.OwnedPackage.deinitItems(self.allocator, orphans.items);
            orphans.deinit(self.allocator);
        }
        while (pkgs_list != null) : (pkgs_list = pkgs_list.*.next) {
            const pkg = libalpm.Package.from(pkgs_list.*.data.?) orelse continue;
            if (pkg.install_reason() == .Explicit) continue;
            var required_by = pkg.required_by();
            var bool_required_by = false;
            while (required_by.next()) |_| {
                bool_required_by = true;
                break;
            }
            if (!remove_optional_for) {
                var optional_for = pkg.optional_for();
                while (optional_for.next()) |_| {
                    bool_required_by = true;
                    break;
                }
            }
            if (bool_required_by) continue;
            var owned_package = libalpm.OwnedPackage.init(self.allocator, pkg) catch return TransactionError.OutOfMemory;
            orphans.append(self.allocator, owned_package) catch {
                owned_package.deinit(self.allocator);
                return TransactionError.OutOfMemory;
            };
        }
        return orphans.toOwnedSlice(self.allocator) catch return TransactionError.OutOfMemory;
    }

    // Determines if a single package is available for optional dependency install.
    fn get_opt_depend_if_available(self: *Manager, pkg_name: [:0]const u8) TransactionError!bool {
        if (self.handle == null) return TransactionError.NoHandle;
        const sync_database = rawLibalpm.alpm_get_syncdbs(self.handle);
        var sync_dbs = sync_database;
        // Essentially same as above but iterates just for a single package name
        // Discarding the results as we don't need them here and it removes unnecessary allocations.
        while (sync_dbs != null) : (sync_dbs = sync_dbs.*.next) {
            const db_data: ?*anyopaque = sync_dbs.*.data;
            const db: *rawLibalpm.alpm_db_t = @ptrCast(@alignCast(db_data orelse continue));
            const database = libalpm.Database.from(db) orelse continue;
            if (!database.allowUsage(.install)) continue;
            if (rawLibalpm.alpm_db_get_pkg(db, pkg_name.ptr) != null) return true;
            if (rawLibalpm.alpm_db_get_group(db, pkg_name.ptr) != null) return true;
            if (rawLibalpm.alpm_find_satisfier(rawLibalpm.alpm_db_get_pkgcache(db), pkg_name.ptr) != null) return true;
        }
        return false;
    }

    pub fn refresh(self: *Manager) TransactionError!void {
        var operation_scope = OperationScope.init(self, .sync, null);
        operation_scope.attach();
        defer operation_scope.finish(.success);
        errdefer operation_scope.fail();
        try self.checkOperationCancelled();
        if (self.handle != null) {
            const refresh_result = rawLibalpm.alpm_release(self.handle);
            if (refresh_result != 0) {
                self.dispatcher.raiseError(.{
                    .message = "Could not close the package database before reloading it.",
                });
                return TransactionError.RefreshFailed;
            }
            self.handle = null;
        }

        self.sync_dbs.clearRetainingCapacity();

        var err2: rawLibalpm.alpm_errno_t = 0;
        self.handle = rawLibalpm.alpm_initialize(self.config.root_directory, self.config.database_path, &err2);
        if (self.handle == null) {
            var message_buffer: [512]u8 = undefined;
            const message = std.fmt.bufPrint(
                &message_buffer,
                "Could not reopen the package database while refreshing package state. {0f}",
                .{diagnostics.safe(std.mem.span(rawLibalpm.alpm_strerror(err2)))},
            ) catch "Could not reopen the package database while refreshing package state.";
            self.dispatcher.raiseError(.{ .message = message });
            return TransactionError.RefreshFailed;
        }

        self.applyConfig(self.config) catch {
            // Do not leave a usable handle with default host hooks if the
            // target-only configuration could not be restored.
            _ = rawLibalpm.alpm_release(self.handle);
            self.handle = null;
            return TransactionError.RefreshFailed;
        };
        self.setupCallbacks();
    }

    /// Returns owned names of packages that require `packageName` in the named
    /// database. The caller owns both the returned slice and every name in it.
    pub fn get_required_packages(self: *Manager, packageName: []const u8, databaseName: []const u8) TransactionError![][]const u8 {
        if (self.handle == null) return TransactionError.NoHandle;
        if (databaseName.len == 0 or packageName.len == 0) return TransactionError.NoPackageFound;
        var required_names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (required_names.items) |item| self.allocator.free(item);
            required_names.deinit(self.allocator);
        }

        const db: libalpm.Database = if (std.ascii.eqlIgnoreCase(databaseName, "local")) blk: {
            const local_db = rawLibalpm.alpm_get_localdb(self.handle) orelse return TransactionError.DatabaseReadFailed;
            break :blk .{ .ptr = local_db };
        } else blk: {
            var dbs = rawLibalpm.alpm_get_syncdbs(self.handle);
            while (dbs != null) : (dbs = dbs.*.next) {
                const data = dbs.*.data orelse continue;
                const sync_db = libalpm.Database.from(data) orelse continue;
                const name = sync_db.name() orelse continue;
                if (std.ascii.eqlIgnoreCase(databaseName, name)) break :blk sync_db;
            }
            return TransactionError.DatabaseReadFailed;
        };

        var pkgs = db.packages();
        while (pkgs.next()) |pkg| {
            const pkg_name = pkg.name() orelse continue;
            if (std.ascii.eqlIgnoreCase(pkg_name, packageName)) {
                const required_by = rawLibalpm.alpm_pkg_compute_requiredby(pkg.ptr);
                defer {
                    rawLibalpm.alpm_list_free_inner(required_by, rawLibalpm.free);
                    rawLibalpm.alpm_list_free(required_by);
                }
                var node = required_by;
                while (node != null) : (node = node.*.next) {
                    const data = node.*.data orelse continue;
                    const req_by = std.mem.span(@as([*c]const u8, @ptrCast(data)));
                    const owned_name = self.allocator.dupe(u8, req_by) catch return TransactionError.OutOfMemory;
                    required_names.append(self.allocator, owned_name) catch {
                        self.allocator.free(owned_name);
                        return TransactionError.OutOfMemory;
                    };
                }
                break;
            }
        }
        return required_names.toOwnedSlice(self.allocator) catch return TransactionError.OutOfMemory;
    }

    fn download_database(
        self: *Manager,
        download_session: *downloader.DownloadSession,
        database_name: []const u8,
        urls: std.ArrayList([]const u8),
        sync_directory: []const u8,
        force_download: bool,
        signature_policy: DatabaseSignaturePolicy,
    ) downloader.DownloadError!void {
        var download_config = databaseDownloadConfiguration(
            urls.items.len,
            self.download_address_family_policy,
        );
        if (self.config.disable_download_timeout) {
            download_config.timeout_in_seconds = 0;
            download_config.response_header_timeout_in_seconds = 0;
            download_config.response_body_timeout_in_seconds = 0;
        }
        var downloader_instance = download_session.downloader(download_config);
        defer downloader_instance.deinit();
        downloader_instance.quiet = true;
        if (self.dispatcher.operation) |operation| downloader_instance.setParentOperation(operation) else downloader_instance.setOperationContext(self.operation_context);
        downloader_instance.setEventCallback(onDownloadEvent, self);
        const dest = std.fmt.allocPrint(self.allocator, "{s}/{s}.db", .{ sync_directory, database_name }) catch return;
        defer self.allocator.free(dest);
        const sig_dest = std.fmt.allocPrint(self.allocator, "{s}.sig", .{dest}) catch return;
        defer self.allocator.free(sig_dest);

        var download_scope = MirrorDownloadScope.init(self, dest);
        defer download_scope.finish();
        download_scope.attach(&downloader_instance);

        var last_failure: ?downloader.DownloadError = null;
        for (urls.items) |url_base| {
            const db_url = std.fmt.allocPrint(self.allocator, "{s}/{s}.db", .{ url_base, database_name }) catch continue;
            defer self.allocator.free(db_url);

            download_scope.beginAttempt();
            const database_updated = switch (downloader_instance.downloadToFile(db_url, dest, force_download)) {
                .succes => true,
                .skipped => false,
                .failure => |err| {
                    if (err == downloader.DownloadError.Cancelled) return err;
                    last_failure = err;
                    continue;
                },
            };

            if (signature_policy == .disabled) {
                // A replaced unsigned database must not retain a signature for
                // its predecessor. An unchanged database can keep its existing
                // sibling because libalpm will not inspect it under this policy.
                if (database_updated) std.Io.Dir.cwd().deleteFile(self.io(), sig_dest) catch {};
                download_scope.succeed();
                return;
            }

            const sig_url = std.fmt.allocPrint(self.allocator, "{s}.sig", .{db_url}) catch return;
            defer self.allocator.free(sig_url);
            downloader_instance.quiet = true;
            const signature_result = downloader_instance.downloadToFile(sig_url, sig_dest, if (database_updated) force_download else false);
            downloader_instance.quiet = false;
            switch (signature_result) {
                .succes, .skipped => {
                    download_scope.succeed();
                    return;
                },
                .failure => |err| {
                    if (err == downloader.DownloadError.Cancelled) return err;
                    if (err == downloader.DownloadError.NotFound and signature_policy == .optional) {
                        // Optional means an absent signature is accepted, not
                        // that available signatures should be discarded.
                        std.Io.Dir.cwd().deleteFile(self.io(), sig_dest) catch {};
                        download_scope.succeed();
                        return;
                    }
                    last_failure = err;
                    // Do not leave a freshly downloaded database paired with a
                    // stale signature while trying the next mirror.
                    if (database_updated) {
                        std.Io.Dir.cwd().deleteFile(self.io(), dest) catch {};
                        std.Io.Dir.cwd().deleteFile(self.io(), sig_dest) catch {};
                    }
                    continue;
                },
            }
        }
        const final_error = last_failure orelse downloader.DownloadError.FailedDownload;
        self.reportAllMirrorsFailed(database_name, final_error);
        return final_error;
    }

    fn databaseSignaturePolicy(level: i32) DatabaseSignaturePolicy {
        if (level & rawLibalpm.ALPM_SIG_DATABASE == 0) return .disabled;
        if (level & rawLibalpm.ALPM_SIG_DATABASE_OPTIONAL != 0) return .optional;
        return .required;
    }

    /// Report an empty transaction before confirmation, downloads, or commit.
    fn preparedInstallIsEmpty(self: *Manager) bool {
        if (rawLibalpm.alpm_trans_get_add(self.handle) != null or
            rawLibalpm.alpm_trans_get_remove(self.handle) != null) return false;
        self.dispatcher.raiseInformational(.{
            .event_type = .nothing_to_do,
            .message = "Nothing to install.",
        });
        return true;
    }

    fn confirmPreparedRemoval(
        self: *Manager,
        requested_packages: []const *rawLibalpm.alpm_pkg_t,
        optional_packages: []const *rawLibalpm.alpm_pkg_t,
    ) TransactionError!void {
        const operation = self.dispatcher.operation orelse return;
        var plan_packages: std.ArrayList(operation_api.TransactionPackage) = .empty;
        defer plan_packages.deinit(self.allocator);

        var total_removed: ?u64 = 0;
        var net_installed: ?i64 = 0;
        var packages = rawLibalpm.alpm_trans_get_remove(self.handle);
        while (packages != null) : (packages = packages.*.next) {
            const data = packages.*.data orelse continue;
            const package = libalpm.Package{ .ptr = @ptrCast(@alignCast(data)) };
            const name = package.name() orelse "unknown";
            const installed_size = nonNegativeSize(package.install_size());
            total_removed = addOptionalSize(total_removed, installed_size);
            net_installed = addOptionalDelta(net_installed, if (installed_size != null)
                std.math.sub(i64, 0, package.install_size()) catch null
            else
                null);

            // Prepared removal entries can be copies of the local DB packages.
            const role: operation_api.TransactionPackageRole = if (containsPackageName(requested_packages, name))
                .requested
            else if (containsPackageName(optional_packages, name))
                .optional_dependency
            else
                .dependency;
            try plan_packages.append(self.allocator, .{
                .name = name,
                .version = package.version(),
                .source = .local,
                .role = role,
                .installed_size = installed_size,
            });
        }
        if (plan_packages.items.len == 0) return;

        var answer = operation.ask(.{
            .kind = .confirm_transaction,
            .prompt = "Proceed with package removal?",
            .transaction_plan = .{
                .action = .remove,
                .packages = plan_packages.items,
                .total_installed_size = total_removed,
                .net_installed_size = net_installed,
            },
            .default_response = .accepted,
        }) catch |err| switch (err) {
            error.Cancelled => return TransactionError.Cancelled,
            else => return TransactionError.OutOfMemory,
        };
        defer answer.deinit(self.allocator);
        if (answer.response == .accepted) return;
        operation.context.cancel();
        return TransactionError.Cancelled;
    }

    fn containsPackageName(packages: []const *rawLibalpm.alpm_pkg_t, name: []const u8) bool {
        for (packages) |ptr| {
            const candidate = (libalpm.Package{ .ptr = ptr }).name() orelse continue;
            if (std.mem.eql(u8, candidate, name)) return true;
        }
        return false;
    }

    fn confirmPreparedInstall(
        self: *Manager,
        requested_packages: []const *rawLibalpm.alpm_pkg_t,
        optional_names: []const [:0]const u8,
        trans_flags: TransFlag,
        system_upgrade: bool,
    ) TransactionError!void {
        const operation = self.dispatcher.operation orelse return;

        var plan_packages: std.ArrayList(operation_api.TransactionPackage) = .empty;
        defer plan_packages.deinit(self.allocator);

        var total_download: ?u64 = 0;
        var total_installed: ?u64 = 0;
        var net_installed: ?i64 = 0;
        const local_db = rawLibalpm.alpm_get_localdb(self.handle);
        var packages = rawLibalpm.alpm_trans_get_add(self.handle);
        while (packages != null) : (packages = packages.*.next) {
            const data = packages.*.data orelse continue;
            const package = libalpm.Package{ .ptr = @ptrCast(@alignCast(data)) };
            const name = package.name() orelse "unknown";
            const download_size = nonNegativeSize(package.download_size());
            const installed_size = nonNegativeSize(package.install_size());

            total_download = addOptionalSize(total_download, download_size);
            total_installed = addOptionalSize(total_installed, installed_size);

            const old_size: i64 = if (rawLibalpm.alpm_db_get_pkg(local_db, name.ptr)) |local_package|
                (libalpm.Package{ .ptr = local_package }).install_size()
            else
                0;
            net_installed = addOptionalDelta(
                net_installed,
                std.math.sub(i64, package.install_size(), old_size) catch null,
            );

            try plan_packages.append(self.allocator, .{
                .name = name,
                .version = package.version(),
                .repository = package.repository(),
                .source = .repository,
                .role = preparedPackageRole(
                    name,
                    requested_packages,
                    optional_names,
                    trans_flags.alldeps,
                ),
                .download_size = download_size,
                .installed_size = installed_size,
            });
        }

        var answer = operation.ask(.{
            .kind = .confirm_transaction,
            .prompt = if (system_upgrade) "Proceed with the system upgrade and requested packages?" else "Proceed with package installation?",
            .transaction_plan = .{
                .action = if (system_upgrade) .update else .install,
                .packages = plan_packages.items,
                .total_download_size = total_download,
                .total_installed_size = total_installed,
                .net_installed_size = net_installed,
            },
            .default_response = .accepted,
        }) catch |err| switch (err) {
            error.Cancelled => return TransactionError.Cancelled,
            else => return TransactionError.OutOfMemory,
        };
        defer answer.deinit(self.allocator);
        if (answer.response == .accepted) return;

        operation.context.cancel();
        return TransactionError.Cancelled;
    }

    fn predownloadPreparedPackages(self: *Manager, trans_flags: TransFlag) TransactionError!void {
        self.unexpected_fetch_reported.store(false, .release);
        // Inspect actual archives even for DBONLY: repository metadata may omit
        // extensions, and libalpm must not silently discard migration semantics.
        try self.download_prepared_packages();
        if (trans_flags.downloadonly) return;
        var packages = rawLibalpm.alpm_trans_get_add(self.handle);
        while (packages != null) : (packages = packages.*.next) {
            const data = packages.*.data orelse continue;
            const package = libalpm.Package{ .ptr = @ptrCast(@alignCast(data)) };
            const path = if (rawLibalpm.alpm_pkg_get_origin(package.ptr) == rawLibalpm.ALPM_PKG_FROM_SYNCDB)
                try std.fs.path.join(self.allocator, &.{ self.config.cache_directory, package.file_name() })
            else
                try self.allocator.dupe(u8, package.file_name());
            defer self.allocator.free(path);
            var archive = @import("Shelly_Rlpm").Package.loadArchive(self.allocator, path, .{}) catch |err| {
                if (err == error.UnsupportedMigrationVersion) return error.MigrationRequiresRlpm;
                return error.PackageLoadFailed;
            };
            defer archive.deinit();
            for (archive.xdata) |value| {
                if (std.mem.startsWith(u8, value.name, @import("Shelly_Rlpm").Migration.metadata_prefix)) {
                    self.dispatcher.raiseError(.{ .message = diagnostics.cause(error.MigrationRequiresRlpm) });
                    return error.MigrationRequiresRlpm;
                }
            }
        }
    }

    fn stalePartSweep(self: *Manager, max_age: std.Io.Duration) void {
        var cache_directories = self.get_cache_directories() catch return;
        defer cache_directories.deinit(self.allocator);

        for (cache_directories.items) |cache_directory| {
            stalePartSweepDirectory(self.allocator, self.io(), cache_directory, max_age);
        }
    }

    fn download_prepared_packages(self: *Manager) TransactionError!void {
        const PackageJob = struct {
            package: libalpm.Package,
            database: libalpm.Database,
        };
        var jobs: std.ArrayList(PackageJob) = .empty;
        defer jobs.deinit(self.allocator);

        var failed = false;
        var packages = rawLibalpm.alpm_trans_get_add(self.handle);

        while (packages != null) : (packages = packages.*.next) {
            const data = packages.*.data orelse continue;
            const package = libalpm.Package{ .ptr = @ptrCast(@alignCast(data)) };

            // File-origin packages are already available at their caller-supplied
            // path. Only dependencies selected from a sync database need to be
            // copied into libalpm's package cache before commit.
            if (rawLibalpm.alpm_pkg_get_origin(package.ptr) != rawLibalpm.ALPM_PKG_FROM_SYNCDB) continue;

            const database = package.database() orelse {
                failed = true;
                continue;
            };

            jobs.append(self.allocator, .{ .package = package, .database = database }) catch
                return TransactionError.OutOfMemory;
        }
        // Empty upgrades and local-only installs have no download batch. Keep
        // archive migration validation in predownloadPreparedPackages active.
        if (jobs.items.len == 0) {
            if (failed) return TransactionError.UpdateFetchFailed;
            return;
        }
        self.dispatcher.notifyDownload(.{ .name = "", .state = .batch_start });
        self.stalePartSweep(std.Io.Duration.fromSeconds(500));
        const Batch = struct {
            manager: *Manager,
            jobs: []const PackageJob,

            fn execute(batch: @This(), index: usize) !void {
                try batch.manager.checkOperationCancelled();
                const job = batch.jobs[index];
                try batch.manager.download_package(job.package, job.database);
            }
        };
        download_queue.run(self.io(), self.parallel_download_count, jobs.items.len, Batch{
            .manager = self,
            .jobs = jobs.items,
        }, Batch.execute) catch |err| switch (err) {
            error.Cancelled => return TransactionError.Cancelled,
            error.DownloadFailed => failed = true,
        };

        if (failed) return TransactionError.UpdateFetchFailed;
    }

    fn download_package(self: *Manager, package: libalpm.Package, database: libalpm.Database) downloader.DownloadError!void {
        var download_config = mirrorDownloadConfiguration(
            databasePackageServerCount(database),
            self.download_address_family_policy,
        );
        if (self.config.disable_download_timeout) {
            download_config.timeout_in_seconds = 0;
            download_config.response_header_timeout_in_seconds = 0;
            download_config.response_body_timeout_in_seconds = 0;
        }
        var downloader_instance = downloader.CoreDownloader.init(self.allocator, self.io(), download_config);
        defer downloader_instance.deinit();
        downloader_instance.quiet = true;
        if (self.dispatcher.operation) |operation| downloader_instance.setParentOperation(operation) else downloader_instance.setOperationContext(self.operation_context);
        downloader_instance.setEventCallback(onDownloadEvent, self);
        const dest = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.config.cache_directory, package.file_name() }) catch return error.FileError;
        defer self.allocator.free(dest);
        const sig_dest = std.fmt.allocPrint(self.allocator, "{s}.sig", .{dest}) catch return error.FileError;
        defer self.allocator.free(sig_dest);

        var download_scope = MirrorDownloadScope.init(self, dest);
        defer download_scope.finish();
        download_scope.attach(&downloader_instance);

        const signature_level = libalpm.SigLevel.from_sig_level(@bitCast(database.sigLevel()));
        const signature_may_be_missing = !signature_level.package or signature_level.package_optional or
            rawLibalpm.alpm_pkg_get_base64_sig(package.ptr) != null;
        var last_failure: ?downloader.DownloadError = null;
        for ([_]@TypeOf(database.servers()){ database.cacheServers(), database.servers() }) |list| {
            var urls = list;
            while (urls.next()) |url| {
                const file_url = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ url, package.file_name() }) catch return downloader.DownloadError.InvalidUrl;
                defer self.allocator.free(file_url);

                download_scope.beginAttempt();
                var pair_complete = false;
                defer if (!pair_complete) {
                    std.Io.Dir.cwd().deleteFile(self.io(), dest) catch {};
                    std.Io.Dir.cwd().deleteFile(self.io(), sig_dest) catch {};
                };
                switch (downloader_instance.downloadToFile(file_url, dest, true)) {
                    .succes => {
                        // Never retain a signature from a previous package or mirror.
                        std.Io.Dir.cwd().deleteFile(self.io(), sig_dest) catch |err| switch (err) {
                            error.FileNotFound => {},
                            else => return error.FileError,
                        };
                        const sig_url = std.fmt.allocPrint(self.allocator, "{s}.sig", .{file_url}) catch return downloader.DownloadError.InvalidUrl;
                        defer self.allocator.free(sig_url);
                        downloader_instance.quiet = true;
                        const signature_result = downloader_instance.downloadToFile(sig_url, sig_dest, true);
                        switch (signature_result) {
                            .succes => {},
                            .skipped => {
                                last_failure = error.FailedDownload;
                                continue;
                            },
                            .failure => |err| {
                                if (err == error.Cancelled) return err;
                                if (err != error.NotFound or !signature_may_be_missing) {
                                    last_failure = err;
                                    // Retry the whole pair on the next mirror. The
                                    // forced package download must not reuse bytes
                                    // from the mirror whose signature failed.
                                    continue;
                                }
                            },
                        }
                        pair_complete = true;
                        download_scope.succeed();
                        return;
                    },
                    .failure => |err| {
                        if (err == downloader.DownloadError.Cancelled) return err;
                        last_failure = err;
                        continue;
                    },
                    .skipped => continue,
                }
            }
        }
        const final_error = last_failure orelse downloader.DownloadError.FailedDownload;
        self.reportAllMirrorsFailed(package.file_name(), final_error);
        return final_error;
    }

    fn reportAllMirrorsFailed(self: *Manager, subject: []const u8, err: downloader.DownloadError) void {
        const message = downloader.failureMessage(self.allocator, .{
            .event_type = .Error,
            .destination_path = subject,
            .download_error = err,
        }) catch {
            self.dispatcher.raiseError(.{ .message = "Could not download the required files from any configured mirror. Check your internet connection and try again." });
            return;
        };
        defer self.allocator.free(message);
        self.dispatcher.raiseError(.{ .message = message });
    }

    pub fn io(self: *Manager) std.Io {
        return self.threaded.io();
    }

    fn checkOperationCancelled(self: *Manager) error{Cancelled}!void {
        if (self.dispatcher.operation) |operation| try operation.checkCancelled();
        if (self.operation_context) |context| {
            if (context.isCancelled()) return error.Cancelled;
        }
    }

    pub fn deinit(self: *Manager) void {
        const allocator = self.allocator;
        if (self.handle) |h| _ = libalpm.alpm.alpm_release(h);
        self.handle = null;
        self.is_initialized = false;
        self.sync_dbs.deinit(self.allocator);
        self.config.deinitialize();
        allocator.free(self.config_path);
        self.dispatcher.deinit();
        self.threaded.deinit();
        allocator.destroy(self);
    }

    fn setupCallbacks(self: *Manager) void {
        const h = self.handle;

        if (self.root_hooks_only)
            self.check("log_callback", rawLibalpm.alpm_option_set_logcb(h, provisioningLogCallback, self));
        _ = rawLibalpm.alpm_option_set_progresscb(h, progressCallback, self);
        _ = rawLibalpm.alpm_option_set_eventcb(h, eventCallback, self);
        _ = rawLibalpm.alpm_option_set_questioncb(h, questionCallback, self);
        _ = rawLibalpm.alpm_option_set_fetchcb(h, fetchCallback, self);
    }

    fn applyConfig(self: *Manager, config: configuration.Configuration.Config) !void {
        const h = self.handle;

        for (config.ignore_package.items) |pkg_name| {
            self.check("ignore_package", rawLibalpm.alpm_option_add_ignorepkg(h, pkg_name.ptr));
        }

        for (config.ignore_group.items) |group_name| {
            self.check("ignore_group", rawLibalpm.alpm_option_add_ignoregroup(h, group_name.ptr));
        }

        if (self.hooks_disabled) {
            self.replaceHookDirsWithSentinel(h);
        } else {
            // The resolved configuration is authoritative, including an empty list.
            var directories: ?*rawLibalpm.alpm_list_t = null;
            defer rawLibalpm.alpm_list_free(directories);
            for (config.hook_directory.items) |path| {
                if (rawLibalpm.alpm_list_append(&directories, @ptrCast(@constCast(path.ptr))) == null)
                    return error.OutOfMemory;
            }
            if (rawLibalpm.alpm_option_set_hookdirs(h, directories) != 0)
                return error.HookConfigurationFailed;
        }

        self.check("gpgdir", rawLibalpm.alpm_option_set_gpgdir(h, config.gpg_directory.ptr));

        if (config.signature_level != 0) {
            self.check("default_sig_level", rawLibalpm.alpm_option_set_default_siglevel(h, @intCast(config.signature_level)));
            self.check("local_file_sig_level", rawLibalpm.alpm_option_set_local_file_siglevel(h, @intCast(config.local_file_signature_level)));
        }
        self.check("remote_file_sig_level", rawLibalpm.alpm_option_set_remote_file_siglevel(h, @intCast(config.remote_file_signature_level)));

        const cache_dirs = if (config.cache_directories.items.len != 0) config.cache_directories.items else &.{config.cache_directory};
        for (cache_dirs) |dir| self.check("cachedir", rawLibalpm.alpm_option_add_cachedir(h, dir.ptr));
        for (config.no_upgrade.items) |pattern| self.check("noupgrade", rawLibalpm.alpm_option_add_noupgrade(h, pattern.ptr));
        for (config.no_extract.items) |pattern| self.check("noextract", rawLibalpm.alpm_option_add_noextract(h, pattern.ptr));
        for (config.assume_installed.items) |text| {
            const dep = rawLibalpm.alpm_dep_from_string(text.ptr) orelse return error.InvalidAssumedDependency;
            defer rawLibalpm.alpm_dep_free(dep);
            self.check("assumeinstalled", rawLibalpm.alpm_option_add_assumeinstalled(h, dep));
        }
        self.parallel_download_count = config.parallel_downloads orelse self.parallel_download_count;
        self.check("parallel_downloads", rawLibalpm.alpm_option_set_parallel_downloads(h, self.parallel_download_count));
        self.check("download_timeout", rawLibalpm.alpm_option_set_disable_dl_timeout(h, @intFromBool(config.disable_download_timeout)));
        self.check("syslog", rawLibalpm.alpm_option_set_usesyslog(h, @intFromBool(config.use_system_log)));

        if (config.log_file.len != 0) {
            self.check("logfile", rawLibalpm.alpm_option_set_logfile(h, config.log_file.ptr));
        }

        self.check("check_space", rawLibalpm.alpm_option_set_checkspace(h, @as(c_int, if (config.check_space) 1 else 0)));

        var architecture_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer architecture_arena.deinit();
        const architectures = try architecture_utils.expand(architecture_arena.allocator(), config.architectures.items, config.architecture);
        const resolved_arch_z = try architecture_arena.allocator().dupeSentinel(u8, architectures.items[0], 0);
        for (architectures.items) |architecture| {
            const value = try architecture_arena.allocator().dupeSentinel(u8, architecture, 0);
            self.check("add_arch", rawLibalpm.alpm_option_add_architecture(h, value.ptr));
        }

        var registered_arches: std.ArrayList([]const u8) = .empty;
        defer {
            for (registered_arches.items) |a| self.allocator.free(a);
            registered_arches.deinit(self.allocator);
        }

        for (architectures.items) |architecture| {
            const owned_name = try self.allocator.dupe(u8, architecture);
            errdefer self.allocator.free(owned_name);
            try registered_arches.append(self.allocator, owned_name);
        }

        for (config.repositories.items) |repo| {
            self.registerRepository(repo, resolved_arch_z, &registered_arches);
        }
    }

    fn check(self: *Manager, what: [:0]const u8, ret: c_int) void {
        if (ret != 0) {
            std.log.warn("Could not apply package database setting '{0f}'. {1f}", .{ diagnostics.safe(what), diagnostics.safe(std.mem.span(rawLibalpm.alpm_strerror(rawLibalpm.alpm_errno(self.handle)))) });
        }
    }

    fn resolveArchitecture(architecture: []const u8) []const u8 {
        var it = std.mem.tokenizeScalar(u8, architecture, ' ');
        const first = it.next() orelse "auto";
        if (std.ascii.eqlIgnoreCase(first, "auto")) {
            return switch (builtin.cpu.arch) {
                .x86_64 => "x86_64",
                .aarch64 => "aarch64",
                else => "x86_64",
            };
        }
        return first;
    }

    fn registerRepository(
        self: *Manager,
        repo: configuration.Configuration.Repository,
        resolved_arch: []const u8,
        registered_arches: *std.ArrayList([]const u8),
    ) void {
        const use_default: u32 = @bitCast((libalpm.SigLevel{ .use_default = true }).to_sig_level());
        // An explicit `SigLevel = Never` parses to 0 and must reach libalpm
        // unchanged; only the use_default sentinel inherits the global policy.
        const effective_sig: c_int = if (repo.sig_level == use_default)
            @intCast(self.config.signature_level)
        else
            @intCast(repo.sig_level);

        // alpm copies the treename, so a temporary null-terminated name is fine.
        const name_z = self.allocator.dupeSentinel(u8, repo.name, 0) catch return;
        defer self.allocator.free(name_z);

        const db = rawLibalpm.alpm_register_syncdb(self.handle, name_z.ptr, effective_sig) orelse {
            std.log.err("Could not register repository {0f} with the package database. {1f}", .{ diagnostics.safe(repo.name), diagnostics.safe(std.mem.span(rawLibalpm.alpm_strerror(rawLibalpm.alpm_errno(self.handle)))) });
            return;
        };

        if (repo.usage != 0) {
            self.check("db_set_usage", rawLibalpm.alpm_db_set_usage(db, @intCast(repo.usage)));
        }

        for (repo.servers.items) |server| {
            self.registerMicroArchitectures(server, resolved_arch, registered_arches);

            const resolved = self.resolveServer(server, repo.name, resolved_arch) orelse continue;
            defer self.allocator.free(resolved);
            self.check("db_add_server", rawLibalpm.alpm_db_add_server(db, resolved.ptr));
        }

        for (repo.cache_servers.items) |server| {
            const resolved = self.resolveServer(server, repo.name, resolved_arch) orelse continue;
            defer self.allocator.free(resolved);
            self.check("db_add_cache_server", rawLibalpm.alpm_db_add_cache_server(db, resolved.ptr));
        }
        self.sync_dbs.append(self.allocator, .{ .ptr = db }) catch {};
    }

    fn registerMicroArchitectures(
        self: *Manager,
        server: []const u8,
        resolved_arch: []const u8,
        registered_arches: *std.ArrayList([]const u8),
    ) void {
        const marker = "$arch";
        const marker_idx = std.mem.indexOf(u8, server, marker) orelse return;
        const after = server[marker_idx + marker.len ..];
        const suffix_end = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
        const suffix = after[0..suffix_end];

        const v_idx = std.mem.indexOfScalar(u8, suffix, 'v') orelse return;
        const level = std.fmt.parseInt(u8, suffix[v_idx + 1 ..], 10) catch return;

        var i: u8 = level;
        while (i >= 2) : (i -= 1) {
            const arch_name = std.fmt.allocPrint(self.allocator, "{s}_v{d}", .{ resolved_arch, i }) catch return;

            var already = false;
            for (registered_arches.items) |a| {
                if (std.mem.eql(u8, a, arch_name)) {
                    already = true;
                    break;
                }
            }
            if (already) {
                self.allocator.free(arch_name);
                continue;
            }

            const arch_z = self.allocator.dupeSentinel(u8, arch_name, 0) catch {
                self.allocator.free(arch_name);
                return;
            };
            defer self.allocator.free(arch_z);

            self.check("add_arch", rawLibalpm.alpm_option_add_architecture(self.handle, arch_z.ptr));
            registered_arches.append(self.allocator, arch_name) catch self.allocator.free(arch_name);
        }
    }

    fn resolveServer(self: *Manager, template: []const u8, repo_name: []const u8, resolved_arch: []const u8) ?[:0]const u8 {
        const step1 = std.mem.replaceOwned(u8, self.allocator, template, "$repo", repo_name) catch return null;
        defer self.allocator.free(step1);
        const step2 = std.mem.replaceOwned(u8, self.allocator, step1, "$arch", resolved_arch) catch return null;
        defer self.allocator.free(step2);
        return self.allocator.dupeSentinel(u8, step2, 0) catch null;
    }

    // libalpm invokes an external fetch callback even when a prepared artifact
    // is already cached. Validate that predownload populated the directory and
    // report the file as current; never perform network or filesystem writes
    // from this callback.
    fn fetchCallback(
        ctx: ?*anyopaque,
        url: [*c]const u8,
        local_path: [*c]const u8,
        force: c_int,
    ) callconv(.c) c_int {
        _ = force;
        if (ctx == null or url == null or local_path == null) return -1;

        const self: *Manager = @ptrCast(@alignCast(ctx.?));
        const file_name = fetchUrlBasename(std.mem.span(url)) orelse {
            self.reportUnexpectedFetch();
            return -1;
        };
        const cached_path = std.fs.path.join(
            self.allocator,
            &.{ std.mem.span(local_path), file_name },
        ) catch {
            self.reportUnexpectedFetch();
            return -1;
        };
        defer self.allocator.free(cached_path);

        std.Io.Dir.cwd().access(self.io(), cached_path, .{}) catch {
            // A missing detached signature is not a missing package: libalpm
            // tolerates it for optional siglevels and reports its own error
            // when signatures are required. Only report a real predownload
            // gap when the archive itself is absent (issue 2331).
            if (std.mem.endsWith(u8, file_name, ".sig") and file_name.len > ".sig".len) {
                const archive_path = std.fs.path.join(
                    self.allocator,
                    &.{ std.mem.span(local_path), file_name[0 .. file_name.len - ".sig".len] },
                ) catch {
                    self.reportUnexpectedFetch();
                    return -1;
                };
                defer self.allocator.free(archive_path);
                std.Io.Dir.cwd().access(self.io(), archive_path, .{}) catch {
                    self.reportUnexpectedFetch();
                    return -1;
                };
                return -1;
            }
            self.reportUnexpectedFetch();
            return -1;
        };
        return 1;
    }

    fn reportUnexpectedFetch(self: *Manager) void {
        if (self.unexpected_fetch_reported.swap(true, .acq_rel)) return;
        self.dispatcher.raiseError(.{
            .message = "Could not continue the installation because a prepared package is missing from the package cache. Retry the operation so Shelly can prepare the download again.",
        });
    }

    fn fetchUrlBasename(url: []const u8) ?[]const u8 {
        var end = url.len;
        if (std.mem.indexOfScalar(u8, url, '?')) |index| end = @min(end, index);
        if (std.mem.indexOfScalar(u8, url, '#')) |index| end = @min(end, index);
        const path = url[0..end];
        const slash = std.mem.lastIndexOfScalar(u8, path, '/');
        const file_name = if (slash) |index| path[index + 1 ..] else path;
        if (file_name.len == 0 or
            std.mem.eql(u8, file_name, ".") or
            std.mem.eql(u8, file_name, "..")) return null;
        return file_name;
    }

    fn onDownloadEvent(ctx: ?*anyopaque, event: downloader.DownloadEvent) void {
        const self: *Manager = @ptrCast(@alignCast(ctx));
        self.handleDownloadEvent(event) catch return;
    }

    fn handleDownloadEvent(
        self: *Manager,
        event: downloader.DownloadEvent,
    ) TransactionError!void {
        const path = event.destination_path orelse "";

        switch (event.event_type) {
            .Start => {
                const message = std.fmt.allocPrint(
                    self.allocator,
                    "Retrieving package: {s}",
                    .{std.fs.path.basename(path)},
                ) catch return TransactionError.OutOfMemory;

                defer self.allocator.free(message);

                self.dispatcher.raiseInformational(.{
                    .event_type = .pkg_retrieve_start,
                    .message = message,
                });
            },

            .Progress => if (event.progress) |p| {
                // CoreDownloader forwards rich byte progress to the logical
                // download operation. Retain this fallback only for legacy
                // callers that do not attach a common operation.
                if (self.dispatcher.operation == null) {
                    self.dispatcher.raiseProgress(.{
                        .progress_type = if (std.mem.endsWith(u8, path, ".db") or std.mem.endsWith(u8, path, ".db.sig")) 101 else 100,
                        .pkg_name = std.fs.path.basename(path),
                        .percent = p.percent,
                        .howmany = 1,
                        .current = 1,
                    });
                }
            },

            .Complete => {
                const message = std.fmt.allocPrint(
                    self.allocator,
                    "Package retrieval completed: {s}",
                    .{std.fs.path.basename(path)},
                ) catch return TransactionError.OutOfMemory;

                defer self.allocator.free(message);

                self.dispatcher.raiseInformational(.{
                    .event_type = .pkg_retrieve_done,
                    .message = message,
                });
            },

            .Error => {
                if (event.download_error) |err| if (err == error.Cancelled) return;
                const message = downloader.failureMessage(self.allocator, event) catch return TransactionError.OutOfMemory;
                defer self.allocator.free(message);
                self.dispatcher.raiseError(.{ .message = message });
            },

            .Skipped => {},
        }
    }

    fn progressCallback(
        ctx: ?*anyopaque,
        progress: rawLibalpm.alpm_progress_t,
        pkg: [*c]const u8,
        percent: c_int,
        howmany: usize,
        current: usize,
    ) callconv(.c) void {
        const self: *Manager = @ptrCast(@alignCast(ctx));
        self.dispatcher.raiseProgress(.{
            .progress_type = @intCast(progress),
            .pkg_name = spanC(pkg),
            .percent = percent,
            .howmany = @intCast(howmany),
            .current = @intCast(current),
        });
    }

    fn eventCallback(
        ctx: ?*anyopaque,
        event: [*c]rawLibalpm.alpm_event_t,
    ) callconv(.c) void {
        const self: *Manager = @ptrCast(@alignCast(ctx));

        self.handleEvent(event) catch return;
    }

    // Use the translated C callback's va_list type so this follows the target
    // ABI on both x86_64 and aarch64.
    const LogCallback = @typeInfo(@typeInfo(rawLibalpm.alpm_cb_log).optional.child).pointer.child;
    const LogArguments = @typeInfo(LogCallback).@"fn".param_types[3].?;

    fn provisioningLogCallback(
        ctx: ?*anyopaque,
        level: rawLibalpm.alpm_loglevel_t,
        format: [*c]const u8,
        args: LogArguments,
    ) callconv(.c) void {
        const self: *Manager = @ptrCast(@alignCast(ctx.?));
        if (level & (rawLibalpm.ALPM_LOG_ERROR | rawLibalpm.ALPM_LOG_WARNING) == 0) return;
        var buffer: [4096]u8 = undefined;
        const length = rawLibalpm.vsnprintf(&buffer, buffer.len, format, args);
        const message = if (length < 0)
            "Could not format the package setup diagnostic."
        else
            buffer[0..@min(@as(usize, @intCast(length)), buffer.len - 1)];
        self.handleProvisioningLog(level, message);
    }

    fn handleProvisioningLog(self: *Manager, level: rawLibalpm.alpm_loglevel_t, message: []const u8) void {
        if (level & rawLibalpm.ALPM_LOG_ERROR != 0) {
            // PostTransaction hook failures do not make alpm_trans_commit fail.
            // A fresh build root must not be used after incomplete setup.
            self.package_setup_failed = true;
            var buffer: [4608]u8 = undefined;
            const detail = if (self.active_hook) |hook|
                std.fmt.bufPrint(&buffer, "{s}: {s}", .{ hook, message }) catch message
            else
                message;
            self.dispatcher.raiseError(.{ .message = detail });
        } else if (level & rawLibalpm.ALPM_LOG_WARNING != 0) {
            self.dispatcher.raiseScriptlet(.{ .line = message });
        }
    }

    fn handleEvent(
        self: *Manager,
        event: [*c]rawLibalpm.alpm_event_t,
    ) TransactionError!void {
        if (event == null) return;
        const type_value: u32 = @intCast(event.*.type);
        if (type_value < rawLibalpm.ALPM_EVENT_CHECKDEPS_START or type_value > rawLibalpm.ALPM_EVENT_HOOK_RUN_DONE) return;

        const event_type = libalpm.EventType.from_libalpm(@intCast(type_value));
        switch (event_type) {
            .scriptlet_info => {
                const line = spanC(event.*.scriptlet_info.line) orelse return;
                if (line.len != 0) self.dispatcher.raiseScriptlet(.{ .line = line });
            },
            .package_operation_start => {
                const operation = event.*.package_operation;

                const action = packageAction(operation.operation) orelse return;
                const pkg = (if (action == .remove) operation.oldpkg else operation.newpkg) orelse return;
                const name = libalpm.str(rawLibalpm.alpm_pkg_get_name(pkg)) orelse return;
                const version = libalpm.str(rawLibalpm.alpm_pkg_get_version(pkg)) orelse return;
                const old_version = if (operation.oldpkg) |old| libalpm.str(rawLibalpm.alpm_pkg_get_version(old)) else null;
                const message = native_output.packageMessage(self.allocator, action, name, version, old_version) catch return TransactionError.OutOfMemory;

                defer self.allocator.free(message);

                self.dispatcher.raiseInformational(.{
                    .event_type = event_type,
                    .message = message,
                });
            },
            .package_operation_done => {
                const operation = event.*.package_operation;
                const pkg = (if (operation.operation == rawLibalpm.ALPM_PACKAGE_REMOVE)
                    operation.oldpkg
                else
                    operation.newpkg) orelse return;
                const name = libalpm.str(rawLibalpm.alpm_pkg_get_name(pkg)) orelse return;
                const code = (packageAction(operation.operation) orelse return).completionCode();
                self.dispatcher.raiseInformational(.{
                    .event_type = event_type,
                    .message = native_output.information(.package_operation_done).?,
                    .package_name = name,
                    .code = code,
                });
            },
            .hook_run_start => {
                const hook = event.*.hook_run;
                const name = spanC(hook.name);
                self.active_hook = name;
                const description = spanC(hook.desc);
                var message_buffer: [512]u8 = undefined;
                const message = native_output.hookMessage(&message_buffer, name, description, hook.position, hook.total);

                self.dispatcher.raiseHook(.{
                    .name = name,
                    .description = message,
                    .position = @intCast(hook.position),
                    .total = @intCast(hook.total),
                });

                self.dispatcher.raiseInformational(.{
                    .event_type = event_type,
                    .message = message,
                });
            },
            .hook_run_done => {
                self.active_hook = null;
                self.handleInformationMessage(event_type);
            },
            .pacnew_created => self.dispatcher.raisePacnew(.{
                .file = spanC(event.*.pacnew_created.file),
            }),
            .pacsave_created => {
                const pacsave = event.*.pacsave_created;
                const pkg_name = if (pacsave.oldpkg) |pkg|
                    (libalpm.Package{ .ptr = pkg }).name()
                else
                    null;
                self.dispatcher.raisePacsave(.{
                    .pkg_name = pkg_name,
                    .file = spanC(pacsave.file),
                });
            },
            else => self.handleInformationMessage(event_type),
        }
    }
    fn packageAction(value: rawLibalpm.alpm_package_operation_t) ?native_output.PackageAction {
        return switch (value) {
            rawLibalpm.ALPM_PACKAGE_INSTALL => .install,
            rawLibalpm.ALPM_PACKAGE_UPGRADE => .upgrade,
            rawLibalpm.ALPM_PACKAGE_DOWNGRADE => .downgrade,
            rawLibalpm.ALPM_PACKAGE_REINSTALL => .reinstall,
            rawLibalpm.ALPM_PACKAGE_REMOVE => .remove,
            else => null,
        };
    }
    fn handleInformationMessage(self: *Manager, event_type: libalpm.EventType) void {
        const message = native_output.information(event_type) orelse return;

        self.dispatcher.raiseInformational(.{
            .event_type = event_type,
            .message = message,
        });
    }

    fn questionCallback(ctx: ?*anyopaque, question: [*c]rawLibalpm.alpm_question_t) callconv(.c) void {
        const self: *Manager = @ptrCast(@alignCast(ctx));
        const manager_io = self.io();

        const data: *anyopaque = @ptrCast(question);
        const qtype: c_int = @intCast(question.*.type);

        var buf: [512]u8 = undefined;

        switch (libalpm.QuestionType.fromQuestionType(question.*.type)) {
            .install_ignore => {
                const q = libalpm.InstallIgnoredQuestion.from(data).?;
                const text = std.fmt.bufPrint(&buf, "Install ignored package: {s}?", .{
                    q.package().name() orelse "unknown",
                }) catch "Install ignored package?";
                q.confirm_install(self.askYesNo(manager_io, qtype, text));
            },
            .replace_package => {
                const q = libalpm.ReplacePackageQuestion.from(data).?;
                const old_pkg = q.old_package();
                const new_pkg = q.new_package();
                const text = std.fmt.bufPrint(&buf, "Replace {s}-{s} with {s}-{s}?", .{
                    old_pkg.name() orelse "unknown",
                    old_pkg.version() orelse "?",
                    new_pkg.name() orelse "unknown",
                    new_pkg.version() orelse "?",
                }) catch "Replace package?";
                q.confirm_replace(self.askYesNo(manager_io, qtype, text));
            },
            .conflict_package => {
                const q = libalpm.ConflictQuestion.from(data).?;
                const conflict = q.conflict();
                const pkg_one = conflict.packageOne();
                const pkg_two = conflict.packageTwo();

                const package_one_name = pkg_one.name() orelse "unknown";
                const package_one_version = pkg_one.version() orelse "?";
                const package_two_name = pkg_two.name() orelse "unknown";
                const package_two_version = pkg_two.version() orelse "?";

                const text = formatConflictQuestion(
                    &buf,
                    package_one_name,
                    package_one_version,
                    package_two_name,
                    package_two_version,
                );

                q.confirm_removal(self.askYesNoWithArguments(
                    manager_io,
                    qtype,
                    text,
                    &.{
                        package_one_name,
                        package_one_version,
                        package_two_name,
                        package_two_version,
                        package_two_name,
                    },
                ));
            },
            .corrupted_package => {
                const q = libalpm.RemoveCorruptedPackagesQuestion.from(data).?;
                const text = std.fmt.bufPrint(&buf, "Corrupted package {s}. Delete?", .{
                    q.filepath(),
                }) catch "Delete the corrupted package file?";
                q.confirm_remove(self.askYesNo(manager_io, qtype, text));
            },
            .remove_packages => {
                const q = libalpm.RemovePackagesQuestion.from(data).?;
                q.skipRemoval(self.askYesNo(
                    manager_io,
                    qtype,
                    "Some packages must be removed to proceed. Skip them instead?",
                ));
            },
            .import_key => {
                const q = libalpm.ImportKeyQuestion.from(data).?;
                const text = std.fmt.bufPrint(&buf, "Import PGP key {s}?", .{
                    q.uid() orelse "unknown",
                }) catch "Import the PGP key?";
                q.import(self.askYesNo(manager_io, qtype, text));
            },
            .select_provider => {
                self.handleSelectProvider(libalpm.SelectProviderQuestion.from(data).?, qtype);
            },
            else => {
                // Leave alpm's default answer (0) untouched.
            },
        }
    }

    fn askYesNo(
        self: *Manager,
        manager_io: std.Io,
        qtype: c_int,
        text: []const u8,
    ) bool {
        return self.askYesNoWithArguments(
            manager_io,
            qtype,
            text,
            &.{},
        );
    }

    fn askYesNoWithArguments(
        self: *Manager,
        manager_io: std.Io,
        qtype: c_int,
        text: []const u8,
        arguments: []const []const u8,
    ) bool {
        const yes_no = [_][]const u8{ "yes", "no" };
        const resp = self.dispatcher.raiseQuestion(manager_io, .{
            .question = text,
            .question_type = qtype,
            .arguments = arguments,
            .options = &yes_no,
        });
        return (resp.answer orelse 0) != 0;
    }

    fn handleSelectProvider(
        self: *Manager,
        q: libalpm.SelectProviderQuestion,
        qtype: c_int,
    ) void {
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(self.allocator);
        var providers: std.ArrayList(events.ProviderOption) = .empty;
        defer providers.deinit(self.allocator);
        var positions: std.ArrayList(c_int) = .empty;
        defer positions.deinit(self.allocator);

        // Providers follow repository priority, so the first copy of a name wins.
        var node = q.ptr.providers;
        var position: c_int = 0;
        next: while (node != null) : ({
            node = node.*.next;
            position += 1;
        }) {
            const item = node.*.data orelse continue;
            const pkg = libalpm.Package{ .ptr = @ptrCast(@alignCast(item)) };
            const pkg_name = pkg.name() orelse continue;
            for (names.items) |seen| if (std.mem.eql(u8, seen, pkg_name)) continue :next;
            positions.append(self.allocator, position) catch break;
            names.append(self.allocator, pkg_name) catch break;
            providers.append(self.allocator, .{
                .name = pkg_name,
                .description = pkg.description() orelse "",
                .is_installed = false,
            }) catch break;
        }
        if (positions.items.len == 1) return q.selected_choice(positions.items[0]);

        var dep_string: [*c]u8 = null;
        defer if (dep_string != null) std.c.free(dep_string);
        const dependency_name: ?[]const u8 = if (q.ptr.depend == null) null else blk: {
            dep_string = rawLibalpm.alpm_dep_compute_string(q.ptr.depend);
            break :blk spanC(dep_string);
        };

        const resp = self.dispatcher.raiseQuestion(self.io(), .{
            .question = "Select a provider",
            .question_type = qtype,
            .options = names.items,
            .provider_options = providers.items,
            .dependency_name = dependency_name,
        });

        const choice = resp.choice orelse 0;
        q.selected_choice(if (choice >= 0 and choice < positions.items.len) positions.items[@intCast(choice)] else choice);
    }

    fn handleErrorMessage(self: *Manager, error_number: c_int, data_ptr: bindings.libalpm.List) !void {
        const error_msg = std.mem.span(rawLibalpm.alpm_strerror(@intCast(error_number)));
        var details: std.ArrayList(u8) = .empty;
        defer details.deinit(self.allocator);

        const max_err = @backingInt(libalpm.Error.SandboxFailed);
        if (error_number < 0 or error_number > max_err) {
            try details.print(self.allocator, "Could not complete the requested operation. libalpm returned an unrecognized error. Include the technical details when reporting this problem. Native error: {0d}.\n", .{error_number});
        } else switch (@as(libalpm.Error, @fromBackingInt(@intCast(error_number)))) {
            .Ok => {},
            .Memory => try details.appendSlice(self.allocator, "Could not complete the requested operation because Shelly ran out of memory. Close other applications and try again.\n"),
            .System => try details.appendSlice(self.allocator, "Could not complete the requested operation because an operating-system operation failed.\n"),
            .BadPerms => try details.appendSlice(self.allocator, "Could not access the package database or required files. Check that you have permission to access them.\n"),
            .NotAFile => try details.appendSlice(self.allocator, "Expected a file. Check the selected path and try again.\n"),
            .NotADir => try details.appendSlice(self.allocator, "Expected a directory. Check the selected path and try again.\n"),
            .WrongArgs => try details.appendSlice(self.allocator, "Could not start the package operation because a required argument is missing or invalid.\n"),
            .DiskSpace => try details.appendSlice(self.allocator, "There is not enough free space to continue. Free up space on the destination filesystem, then try again.\n"),
            .HandleNull => try details.appendSlice(self.allocator, "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details.\n"),
            .HandleNotNull => try details.appendSlice(self.allocator, "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details.\n"),
            .HandleLock => {
                const message = try user_errors.databaseLocked(self.allocator, self.config.database_path);
                defer self.allocator.free(message);
                try details.appendSlice(self.allocator, message);
                try details.appendSlice(self.allocator, "\n");
            },
            .DbOpen => try details.appendSlice(self.allocator, "Could not open the configured package database.\n"),
            .DbCreate => try details.appendSlice(self.allocator, "Could not create the configured package database.\n"),
            .DbNull => try details.appendSlice(self.allocator, "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details.\n"),
            .DbNotNull => try details.appendSlice(self.allocator, "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details.\n"),
            .DbNotFound => try details.appendSlice(self.allocator, "Could not find the configured package database. Check the configured database path and refresh the package lists.\n"),
            .DbInvalid => try details.appendSlice(self.allocator, "Could not read the configured package database because its contents are invalid.\n"),
            .DbInvalidSig => try details.appendSlice(self.allocator, "Could not verify the repository database signature. Refresh the package signing keys and package lists. If verification still fails, contact the repository.\n"),
            .DbVersion => try details.appendSlice(self.allocator, "Could not read the configured package database because its format version is unsupported. Check that Shelly and libalpm are compatible with this database.\n"),
            .DbWrite => try details.appendSlice(self.allocator, "Could not write the configured package database.\n"),
            .DbRemove => try details.appendSlice(self.allocator, "Could not remove the configured package database.\n"),
            .ServerBadUrl => try details.appendSlice(self.allocator, "The server address configured for the selected repository is invalid. Correct the repository URL and retry.\n"),
            .ServerNone => try details.appendSlice(self.allocator, "The selected repository has no configured download server. Add a valid server to its configuration and retry.\n"),
            .TransNotNull => try details.appendSlice(self.allocator, "Could not start the requested operation because another package transaction is active. Wait for it to finish and try again.\n"),
            .TransNull => try details.appendSlice(self.allocator, "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details.\n"),
            .TransDupTarget => try details.appendSlice(self.allocator, "Could not prepare the transaction because the requested package was added more than once. Review the selected targets and retry.\n"),
            .TransDupFilename => try details.appendSlice(self.allocator, "Could not prepare the transaction because the selected file was added more than once. Review the selected package archives and retry.\n"),
            .TransNotInitialized => try details.appendSlice(self.allocator, "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details.\n"),
            .TransNotPrepared => try details.appendSlice(self.allocator, "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details.\n"),
            .TransAbort => try details.appendSlice(self.allocator, "The package transaction was stopped before completion.\n"),
            .TransType => try details.appendSlice(self.allocator, "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details.\n"),
            .TransNotLocked => try details.appendSlice(self.allocator, "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details.\n"),
            .TransHookFailed => try details.appendSlice(self.allocator, "A package hook failed during the build. Review the hook output and the transaction results before retrying.\n"),
            .PkgNotFound => try details.appendSlice(self.allocator, "Could not find the requested package in the selected package sources. Check the package name or search for it in another source.\n"),
            .PkgIgnored => try details.appendSlice(self.allocator, "The selected package was skipped because it is ignored by the package-manager configuration. Review the ignore setting before choosing to include it.\n"),
            .PkgInvalid => try details.appendSlice(self.allocator, "Could not read the selected package archive because it is invalid. Obtain a complete archive or rebuild the package.\n"),
            .PkgInvalidChecksum => try details.appendSlice(self.allocator, "The selected package archive does not match its expected checksum. Download it again; if verification still fails, contact the package source.\n"),
            .PkgInvalidSig => try details.appendSlice(self.allocator, "Could not verify the package signature. Refresh the package signing keys and download the package again. If verification still fails, contact the package source.\n"),
            .PkgMissingSig => try details.appendSlice(self.allocator, "The selected package archive has no required signature. Obtain the package signature from its source before installing it.\n"),
            .PkgOpen => try details.appendSlice(self.allocator, "Could not open the selected package archive.\n"),
            .PkgCantRemove => try details.appendSlice(self.allocator, "Could not remove the requested package.\n"),
            .PkgInvalidName => {
                var node = data_ptr;
                while (node != null) : (node = node.?.next) {
                    if (node.?.data) |d| {
                        const s = std.mem.span(@as([*c]const u8, @ptrCast(d)));
                        try details.appendSlice(self.allocator, s);
                        try details.appendSlice(self.allocator, "\n");
                    }
                }
            },
            .PkgInvalidArch => try details.appendSlice(self.allocator, "The selected package targets a different architecture, which is incompatible with this system. Select a compatible build.\n"),
            .SigMissing => try details.appendSlice(self.allocator, "The required signature for the selected path is missing. Obtain the signature from the file source before continuing.\n"),
            .SigInvalid => try details.appendSlice(self.allocator, "Could not verify the signature. Refresh the package signing keys and download the file again. If verification still fails, contact the package source.\n"),
            .UnsatisfiedDeps => {
                if (data_ptr == null) try details.appendSlice(self.allocator, "Could not continue because a required dependency is unavailable. Review the package dependencies and try again.\n");
                var node = data_ptr;
                while (node != null) : (node = node.?.next) {
                    const data = node.?.data orelse continue;
                    const miss: *rawLibalpm.alpm_depmissing_t = @ptrCast(@alignCast(data));
                    const target = spanC(miss.target) orelse "unknown";
                    const dep_str = rawLibalpm.alpm_dep_compute_string(miss.depend);
                    defer if (dep_str != null) std.c.free(dep_str);
                    const dependency = spanC(dep_str) orelse "an unknown dependency";
                    const removing = if (self.dispatcher.operation) |operation| operation.envelope.kind == .remove else false;
                    if (removing) {
                        try details.print(self.allocator, "Could not remove the selected packages because \"{s}\" still requires \"{s}\". Review the dependent packages before continuing.\n", .{ target, dependency });
                    } else if (spanC(miss.causingpkg)) |cause| {
                        try details.print(self.allocator, "Could not install \"{s}\" because it would remove a package that provides \"{s}\", which \"{s}\" requires. Review the affected packages before continuing.\n", .{ cause, dependency, target });
                    } else {
                        try details.print(self.allocator, "Could not install \"{s}\" because it requires \"{s}\", which is unavailable. Refresh the package lists and try again.\n", .{ target, dependency });
                    }
                }
            },
            .ConflictingDeps => {
                if (data_ptr == null) try details.appendSlice(self.allocator, "The selected packages cannot be installed together. Review which packages you want to keep before continuing.\n");
                var node = data_ptr;
                while (node != null) : (node = node.?.next) {
                    const data = node.?.data orelse continue;
                    const conflict = bindings.libalpm.PackageConflict.from(data) orelse continue;
                    const pkg1_name = conflict.packageOne().name() orelse "unknown";
                    const pkg2_name = conflict.packageTwo().name() orelse "unknown";
                    if (conflict.ptr.reason) |rp| {
                        const computed = rawLibalpm.alpm_dep_compute_string(rp);
                        defer if (computed != null) std.c.free(computed);
                        try details.print(self.allocator, "\"{s}\" cannot be installed alongside \"{s}\" (conflict: {s}). Review which package you want to keep before continuing.\n", .{ pkg1_name, pkg2_name, std.mem.span(computed) });
                    } else {
                        try details.print(self.allocator, "\"{s}\" cannot be installed alongside \"{s}\". Review which package you want to keep before continuing.\n", .{ pkg1_name, pkg2_name });
                    }
                }
            },
            .FileConflicts => {
                if (data_ptr == null) try details.appendSlice(self.allocator, "Could not install the selected packages because their files conflict. Review the conflicting files before replacing or removing them.\n");
                var node = data_ptr;
                while (node != null) : (node = node.?.next) {
                    const data = node.?.data orelse continue;
                    const fc: *rawLibalpm.alpm_fileconflict_t = @ptrCast(@alignCast(data));
                    const target = spanC(fc.target) orelse "unknown";
                    const file = spanC(fc.file) orelse "";
                    if (fc.type == rawLibalpm.ALPM_FILECONFLICT_TARGET) {
                        try details.print(self.allocator, "\"{s}\" and \"{s}\" both install \"{s}\". Review which package you want to keep before continuing.\n", .{ target, spanC(fc.ctarget) orelse "another package", file });
                    } else {
                        try details.print(self.allocator, "Could not install \"{s}\" because \"{s}\" already exists. Check which package owns this file before replacing or removing it.\n", .{ target, file });
                    }
                }
            },
            .DownloadFailed => try details.appendSlice(self.allocator, "Could not download the required files. Check your internet connection and try again. If the problem continues, the server may be unavailable.\n"),
            .Gpgme => try details.appendSlice(self.allocator, "Could not verify the signature because the signing service failed.\n"),
            .ExternalDownload => try details.appendSlice(self.allocator, "Could not download the selected file using the configured download command. Review the downloader output and configuration.\n"),
            .SandboxFailed => try details.appendSlice(self.allocator, "Could not apply the package download sandbox.\n"),
        }

        const full_error = try std.fmt.allocPrint(self.allocator, "{f}\nDatabase path: {f}\n\nTechnical details: libalpm ({d}): {f}", .{ diagnostics.safe(details.items), diagnostics.safe(self.config.database_path), error_number, diagnostics.safe(error_msg) });
        defer self.allocator.free(full_error);
        self.dispatcher.raiseError(.{ .message = full_error, .native_code = error_number });
    }

    fn spanC(ptr: [*c]const u8) ?[]const u8 {
        if (ptr == null) return null;
        return std.mem.span(ptr);
    }
};

fn databaseServerCount(database: libalpm.Database) usize {
    var count: usize = 0;
    var servers = database.servers();
    while (servers.next() != null) count += 1;
    return count;
}

fn syncDatabaseDirectory(io: std.Io, path: []const u8) !void {
    // Zig uses O_PATH for non-iterable directory handles on Linux, and fsync
    // rejects those descriptors. Request a normal readable directory handle.
    var directory = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer directory.close(io);

    // File and directory handles share the same native representation. Borrow
    // the directory descriptor for one fsync without transferring ownership.
    const directory_file: std.Io.File = .{
        .handle = directory.handle,
        .flags = .{ .nonblocking = false },
    };
    try directory_file.sync(io);
}

/// Matches pacman's `download-XXXXXX` sandbox directory template (a fixed
/// prefix plus six alphanumeric characters).
fn isPacmanDownloadDirectory(name: []const u8) bool {
    const prefix = "download-";
    if (name.len != prefix.len + 6 or !std.mem.startsWith(u8, name, prefix)) return false;
    for (name[prefix.len..]) |byte| if (!std.ascii.isAlphanumeric(byte)) return false;
    return true;
}

fn stalePartSweepDirectory(
    allocator: std.mem.Allocator,
    io: std.Io,
    cache_directory: []const u8,
    max_age: std.Io.Duration,
) void {
    var dir = std.Io.Dir.cwd().openDir(io, cache_directory, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = dir.walk(allocator) catch return;
    defer walker.deinit();

    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    while (walker.next(io) catch return) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.indexOf(u8, entry.path, ".part.") == null) continue;

        const stat = dir.statFile(io, entry.path, .{}) catch continue;
        if (stat.mtime.nanoseconds > now) continue;
        const age_ns = now - stat.mtime.nanoseconds;
        if (age_ns < max_age.nanoseconds) continue;
        dir.deleteFile(io, entry.path) catch {};
    }
}

fn formatConflictQuestion(
    buf: []u8,
    package_one_name: []const u8,
    package_one_version: []const u8,
    package_two_name: []const u8,
    package_two_version: []const u8,
) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "{s}-{s} conflicts with {s}-{s}. Remove {s}?",
        .{
            package_one_name,
            package_one_version,
            package_two_name,
            package_two_version,
            package_two_name,
        },
    ) catch "Remove the conflicting package?";
}

fn mirrorDownloadConfiguration(
    configured_server_count: usize,
    address_family_policy: downloader.AddressFamilyPolicy,
) downloader.DownloadConfiguration {
    return .{
        .user_agent = "Shelly-ALPM/3",
        .timeout_in_seconds = if (configured_server_count == 1)
            single_server_setup_timeout_seconds
        else
            multi_server_setup_timeout_seconds,
        .address_family_policy = address_family_policy,
        // A failed candidate should immediately advance to the next mirror.
        .max_retries = if (configured_server_count == 1)
            2
        else
            0,
        .retry_delay_secs = 1,
    };
}

fn databaseDownloadConfiguration(
    configured_server_count: usize,
    address_family_policy: downloader.AddressFamilyPolicy,
) downloader.DownloadConfiguration {
    var config = mirrorDownloadConfiguration(configured_server_count, address_family_policy);
    config.file_durability = .caller_managed;
    config.final_permissions = database_file_permissions;
    return config;
}

test "package signature failures retry the complete mirror pair (issue 2034)" {
    const Case = struct {
        policy: []const u8 = "Required DatabaseNever",
        first_missing: bool = false,
        second_fails: bool = false,
        embedded: bool = false,
        cancel: bool = false,
        expected_error: ?downloader.DownloadError = null,
        expected_attempts: usize = 2,
    };
    const cases = [_]Case{
        .{}, // A non-file signature produces FileError after the package succeeds.
        .{ .first_missing = true }, // Required signature missing on first mirror.
        .{ .second_fails = true, .expected_error = error.FileError },
        .{ .first_missing = true, .second_fails = true, .expected_error = error.NotFound },
        .{ .policy = "Optional DatabaseNever", .first_missing = true, .expected_attempts = 1 },
        .{ .policy = "Never", .first_missing = true, .expected_attempts = 1 },
        .{ .embedded = true, .first_missing = true, .expected_attempts = 1 },
        .{ .cancel = true, .expected_error = error.Cancelled, .expected_attempts = 1 },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const io = testing.io;
        var temporary = testing.tmpDir(.{});
        defer temporary.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path_length = try temporary.dir.realPath(io, &path_buffer);
        const root = path_buffer[0..path_length];
        for ([_][]const u8{ "db/sync", "cache", "first", "second" }) |directory|
            try temporary.dir.createDirPath(io, directory);

        const filename = "fixture-1-1-any.pkg.tar.zst";
        const signature = filename ++ ".sig";
        try temporary.dir.writeFile(io, .{ .sub_path = "first/" ++ filename, .data = "first mirror archive" });
        try temporary.dir.writeFile(io, .{ .sub_path = "second/" ++ filename, .data = "second mirror archive" });
        if (!case.first_missing) try temporary.dir.createDirPath(io, "first/" ++ signature);
        if (!case.second_fails) {
            try temporary.dir.writeFile(io, .{ .sub_path = "second/" ++ signature, .data = "second mirror signature" });
        } else if (!case.first_missing) {
            try temporary.dir.createDirPath(io, "second/" ++ signature);
        }
        // A failed attempt and an allowed missing signature must both clear this.
        try temporary.dir.writeFile(io, .{ .sub_path = "cache/" ++ signature, .data = "stale signature" });

        {
            var file = try temporary.dir.createFile(io, "db/sync/fixture.db", .{});
            defer file.close(io);
            var buffer: [4096]u8 = undefined;
            var writer = file.writer(io, &buffer);
            var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
            const desc = "%FILENAME%\n" ++ filename ++ "\n\n%NAME%\nfixture\n\n%VERSION%\n1-1\n\n%ARCH%\nany\n\n";
            try tar.writeFileBytes("fixture-1-1/desc", if (case.embedded)
                desc ++ "%PGPSIG%\nZmFrZQ==\n\n"
            else
                desc, .{ .mode = 0o644 });
            try tar.finishPedantically();
            try writer.interface.flush();
        }
        const config = try std.fmt.allocPrint(allocator, "[options]\nArchitecture = auto\nSigLevel = {s}\nDBPath = {s}/db\nCacheDir = {s}/cache\n" ++
            "[fixture]\nServer = file://{s}/first\nServer = file://{s}/second\n", .{ case.policy, root, root, root, root });
        try temporary.dir.writeFile(io, .{ .sub_path = "pacman.conf", .data = config });
        const config_path = try std.fmt.allocPrint(allocator, "{s}/pacman.conf", .{root});
        const mgr = try Manager.init(testing.allocator, testing.environ, .{ .config_path = config_path });
        defer mgr.deinit();
        const db = rawLibalpm.alpm_get_syncdbs(mgr.handle).*.data.?;
        const database: libalpm.Database = .{ .ptr = @ptrCast(@alignCast(db)) };
        const package: libalpm.Package = .{ .ptr = rawLibalpm.alpm_db_get_pkg(database.ptr, "fixture") orelse return error.MissingFixture };
        const Observer = struct {
            attempts: usize = 0,
            completed: usize = 0,
            failed: usize = 0,
            context: ?*operation_api.OperationContext,
            fn receive(data: ?*anyopaque, event: events.DownloadUpdate) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                switch (event.state) {
                    .started, .retry => self.attempts += 1,
                    .completed => self.completed += 1,
                    .failed => self.failed += 1,
                    .progress => if (self.context) |context| {
                        context.cancel();
                    },
                    else => {},
                }
            }
        };
        var context = operation_api.OperationContext.init(testing.allocator, mgr.io());
        defer context.deinit();
        mgr.setOperationContext(&context);
        var observer: Observer = .{ .context = if (case.cancel) &context else null };
        _ = try mgr.dispatcher.addDownloadHandler(.{ .function = Observer.receive, .data = &observer });
        var errors: ErrorCapture = .{};
        _ = try mgr.dispatcher.addErrorHandler(.{ .function = captureError, .data = &errors });
        // Exercise actual downloads without committing these deliberately fake archives.
        if (case.expected_error) |expected| {
            try testing.expectError(expected, mgr.download_package(package, database));
            try testing.expectEqual(@as(usize, 0), observer.completed);
            try testing.expectEqual(@as(usize, 1), observer.failed);
            try testing.expectError(error.FileNotFound, temporary.dir.access(io, "cache/" ++ filename, .{}));
            try testing.expectError(error.FileNotFound, temporary.dir.access(io, "cache/" ++ signature, .{}));
            if (!case.cancel) try testing.expect(errors.len != 0);
        } else {
            try mgr.download_package(package, database);
            try testing.expectEqual(@as(usize, 1), observer.completed);
            try testing.expectEqual(@as(usize, 0), observer.failed);
            try testing.expectEqual(@as(usize, 0), errors.len);
            const archive_bytes = try temporary.dir.readFileAlloc(io, "cache/" ++ filename, allocator, .limited(1024));
            try testing.expectEqualStrings(if (case.expected_attempts == 2) "second mirror archive" else "first mirror archive", archive_bytes);
            if (case.expected_attempts == 2) {
                const signature_bytes = try temporary.dir.readFileAlloc(io, "cache/" ++ signature, allocator, .limited(1024));
                try testing.expectEqualStrings("second mirror signature", signature_bytes);
            } else {
                try testing.expectError(error.FileNotFound, temporary.dir.access(io, "cache/" ++ signature, .{}));
            }
        }
        try testing.expectEqual(case.expected_attempts, observer.attempts);
    }
}

test "single-server repositories receive a three second setup timeout" {
    const config = mirrorDownloadConfiguration(1, .prefer_ipv4);
    try std.testing.expectEqual(single_server_setup_timeout_seconds, config.timeout_in_seconds);
    try std.testing.expectEqual(@as(u32, 30), config.response_header_timeout_in_seconds);
    try std.testing.expectEqual(@as(u8, 2), config.max_retries);
    try std.testing.expectEqual(@as(u32, 1), config.retry_delay_secs);
    try std.testing.expectEqual(downloader.AddressFamilyPolicy.prefer_ipv4, config.address_family_policy);
    try std.testing.expectEqual(downloader.FileDurability.sync_before_rename, config.file_durability);
}

test "multi-mirror repositories receive a one second setup timeout" {
    for ([_]usize{ 0, 2, 8 }) |server_count| {
        const config = mirrorDownloadConfiguration(server_count, .ipv4_only);
        try std.testing.expectEqual(multi_server_setup_timeout_seconds, config.timeout_in_seconds);
        try std.testing.expectEqual(@as(u32, 30), config.response_header_timeout_in_seconds);
        try std.testing.expectEqual(@as(u8, 0), config.max_retries);
        try std.testing.expectEqual(@as(u32, 1), config.retry_delay_secs);
        try std.testing.expectEqual(downloader.AddressFamilyPolicy.ipv4_only, config.address_family_policy);
        try std.testing.expectEqual(downloader.FileDurability.sync_before_rename, config.file_durability);
    }
}

test "database downloads defer file durability to the batch barrier" {
    const config = databaseDownloadConfiguration(4, .prefer_ipv4);
    try std.testing.expectEqual(downloader.FileDurability.caller_managed, config.file_durability);
    try std.testing.expectEqual(@as(u32, 0o644), config.final_permissions.?.toMode() & 0o7777);
}

test "database batch barrier synchronizes its directory" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_length = try temporary.dir.realPath(io, &path_buffer);
    try syncDatabaseDirectory(io, path_buffer[0..path_length]);
}

test "stale part sweep removes only expired partial downloads" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(io, "nested");

    const old_part = "nested/package.pkg.tar.zst.part.old";
    const fresh_part = "package.pkg.tar.zst.part.fresh";
    const old_complete = "package.pkg.tar.zst";
    for ([_][]const u8{ old_part, fresh_part, old_complete }) |path| {
        var file = try temporary.dir.createFile(io, path, .{});
        file.close(io);
    }

    const now = std.Io.Timestamp.now(io, .real);
    const old_timestamp = now.subDuration(std.Io.Duration.fromSeconds(600));
    try temporary.dir.setTimestamps(io, old_part, .{ .modify_timestamp = .{ .new = old_timestamp } });
    try temporary.dir.setTimestamps(io, old_complete, .{ .modify_timestamp = .{ .new = old_timestamp } });

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_length = try temporary.dir.realPath(io, &path_buffer);
    stalePartSweepDirectory(
        std.testing.allocator,
        io,
        path_buffer[0..path_length],
        std.Io.Duration.fromSeconds(500),
    );

    try std.testing.expectError(error.FileNotFound, temporary.dir.statFile(io, old_part, .{}));
    _ = try temporary.dir.statFile(io, fresh_part, .{});
    _ = try temporary.dir.statFile(io, old_complete, .{});
}

test "process-wide address-family default is configurable" {
    const previous = Manager.defaultDownloadAddressFamilyPolicy();
    defer Manager.setDefaultDownloadAddressFamilyPolicy(previous);

    Manager.setDefaultDownloadAddressFamilyPolicy(.ipv6_only);
    try std.testing.expectEqual(
        downloader.AddressFamilyPolicy.ipv6_only,
        Manager.defaultDownloadAddressFamilyPolicy(),
    );
}

/// Tracks one logical package or database download across all mirror attempts.
/// Individual attempts remain quiet, while callers still receive a correlated
/// download lifecycle and can cancel before any network work begins.
const MirrorDownloadScope = struct {
    manager: *Manager,
    subject: []const u8,
    bytes: u64 = 0,
    total: ?u64 = null,
    attempts: usize = 0,
    unchanged: bool = false,
    operation: ?operation_api.Operation = null,
    successful: bool = false,

    fn init(manager: *Manager, subject: []const u8) MirrorDownloadScope {
        manager.dispatcher.notifyDownload(.{ .name = std.fs.path.basename(subject), .state = .started });
        if (manager.dispatcher.operation) |parent| {
            return .{ .manager = manager, .subject = subject, .operation = parent.child(.{
                .backend = .download,
                .kind = .download,
                .subject = subject,
            }) };
        }
        if (manager.operation_context) |context| {
            return .{ .manager = manager, .subject = subject, .operation = context.begin(.{
                .backend = .download,
                .kind = .download,
                .subject = subject,
            }) };
        }
        return .{ .manager = manager, .subject = subject };
    }

    fn attach(self: *MirrorDownloadScope, downloader_instance: *downloader.CoreDownloader) void {
        if (self.operation) |*operation| downloader_instance.setParentOperation(operation);
        downloader_instance.setEventCallback(observe, self);
    }

    fn observe(data: ?*anyopaque, event: downloader.DownloadEvent) void {
        const self: *MirrorDownloadScope = @ptrCast(@alignCast(data.?));
        self.manager.handleDownloadEvent(event) catch {};
        if (!std.mem.eql(u8, event.destination_path orelse "", self.subject)) return;
        const name = std.fs.path.basename(self.subject);
        if (event.retrying) |resuming| {
            self.manager.dispatcher.notifyDownload(.{ .name = name, .state = .retry, .resuming = resuming });
            if (!resuming) {
                self.bytes = 0;
                self.total = null;
            }
        }
        if (event.progress) |progress| {
            self.bytes = progress.bytes_downloaded;
            self.total = if (progress.bytes_total == 0) null else progress.bytes_total;
            self.manager.dispatcher.notifyDownload(.{ .name = name, .state = .progress, .bytes = self.bytes, .total = self.total });
        }
        if (event.event_type == .Skipped) self.unchanged = true;
    }

    fn beginAttempt(self: *MirrorDownloadScope) void {
        // HTTP errors can occur before the transport emits Start. Mirror
        // attempts must therefore be observed at the caller's boundary.
        if (self.attempts != 0) self.manager.dispatcher.notifyDownload(.{ .name = std.fs.path.basename(self.subject), .state = .retry });
        self.attempts += 1;
        self.unchanged = false;
        self.bytes = 0;
        self.total = null;
    }

    fn succeed(self: *MirrorDownloadScope) void {
        self.successful = true;
    }

    fn finish(self: *MirrorDownloadScope) void {
        self.manager.dispatcher.notifyDownload(.{ .name = std.fs.path.basename(self.subject), .state = if (!self.successful) .failed else if (self.unchanged) .unchanged else .completed, .bytes = self.bytes, .total = self.total });
        if (self.operation) |*operation| {
            const status: operation_api.CompletionStatus = if (operation.isCancelled())
                .cancelled
            else if (self.successful)
                .success
            else
                .failed;
            operation.finish(status);
        }
    }
};

const OperationScope = struct {
    manager: *Manager,
    operation: ?operation_api.Operation = null,
    previous: ?*operation_api.Operation = null,
    cancellation_subscription: ?operation_api.SubscriptionId = null,
    attached: bool = false,
    initial_error_generation: usize,

    fn init(manager: *Manager, kind: operation_api.OperationKind, subject: ?[]const u8) OperationScope {
        var scope: OperationScope = .{
            .manager = manager,
            .previous = manager.dispatcher.operation,
            .initial_error_generation = manager.dispatcher.errorGeneration(),
        };
        if (scope.previous) |parent| {
            scope.operation = parent.child(.{ .backend = .alpm, .kind = kind, .subject = subject });
        } else if (manager.operation_context) |context| {
            scope.operation = context.begin(.{ .backend = .alpm, .kind = kind, .subject = subject });
        }
        return scope;
    }

    fn attach(self: *OperationScope) void {
        if (self.operation) |*operation| {
            self.manager.dispatcher.setOperation(operation);
            self.cancellation_subscription = operation.context.subscribeCancellation(.{
                .function = interruptTransaction,
                .data = self.manager,
            }) catch null;
        }
        self.attached = true;
    }

    fn fail(self: *OperationScope) void {
        if (self.operation) |*operation| {
            if (!operation.isCancelled() and
                self.manager.dispatcher.errorGeneration() == self.initial_error_generation)
            {
                self.manager.dispatcher.raiseError(.{ .message = "Could not complete the package operation." });
            }
        }
        const status: operation_api.CompletionStatus = if (self.operation) |*operation|
            if (operation.isCancelled()) .cancelled else .failed
        else
            .failed;
        self.finish(status);
    }

    fn finish(self: *OperationScope, status: operation_api.CompletionStatus) void {
        if (self.operation) |*operation| {
            if (self.cancellation_subscription) |subscription| {
                _ = operation.context.unsubscribeCancellation(subscription);
                self.cancellation_subscription = null;
            }
            operation.finish(status);
        }
        if (self.attached) {
            self.manager.dispatcher.setOperation(self.previous);
            self.attached = false;
        }
    }

    fn interruptTransaction(data: ?*anyopaque) void {
        const manager: *Manager = @ptrCast(@alignCast(data orelse return));
        if (manager.handle) |handle| _ = rawLibalpm.alpm_trans_interrupt(handle);
    }
};

test "OperationScope does not duplicate a detailed ALPM error" {
    const Capture = struct {
        failures: usize = 0,
        last_message: []const u8 = "",

        fn event(data: ?*anyopaque, value: operation_api.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            switch (value) {
                .failure => |failure| {
                    self.failures += 1;
                    self.last_message = failure.message;
                },
                else => {},
            }
        }
    };

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var context = operation_api.OperationContext.init(testing.allocator, threaded.io());
    defer context.deinit();
    var capture: Capture = .{};
    const subscription = try context.subscribe(.{ .function = Capture.event, .data = &capture });
    defer _ = context.unsubscribe(subscription);

    var manager: Manager = undefined;
    manager.handle = null;
    manager.dispatcher = events.Dispatcher.init(testing.allocator);
    defer manager.dispatcher.deinit();
    manager.operation_context = &context;

    var scope = OperationScope.init(&manager, .install, "example");
    scope.attach();
    manager.dispatcher.raiseError(.{ .message = "detailed ALPM failure" });
    scope.fail();

    try testing.expectEqual(@as(usize, 1), capture.failures);
    try testing.expectEqualStrings("detailed ALPM failure", capture.last_message);
}

test "OperationScope emits one generic ALPM error when no detail was reported" {
    const Capture = struct {
        failures: usize = 0,
        last_message: []const u8 = "",

        fn event(data: ?*anyopaque, value: operation_api.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            switch (value) {
                .failure => |failure| {
                    self.failures += 1;
                    self.last_message = failure.message;
                },
                else => {},
            }
        }
    };

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var context = operation_api.OperationContext.init(testing.allocator, threaded.io());
    defer context.deinit();
    var capture: Capture = .{};
    const subscription = try context.subscribe(.{ .function = Capture.event, .data = &capture });
    defer _ = context.unsubscribe(subscription);

    var manager: Manager = undefined;
    manager.handle = null;
    manager.dispatcher = events.Dispatcher.init(testing.allocator);
    defer manager.dispatcher.deinit();
    manager.operation_context = &context;

    var scope = OperationScope.init(&manager, .install, "example");
    scope.attach();
    scope.fail();

    try testing.expectEqual(@as(usize, 1), capture.failures);
    try testing.expectEqualStrings("Could not complete the package operation.", capture.last_message);
}

test "OperationScope turns best-effort ALPM failures into contextual recoverable errors" {
    const Capture = struct {
        failures: usize = 0,
        contextual: bool = false,
        recoverable: bool = false,

        fn event(data: ?*anyopaque, value: operation_api.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            switch (value) {
                .failure => |failure| {
                    self.failures += 1;
                    self.contextual = std.mem.eql(
                        u8,
                        failure.message,
                        "Failed to remove build-only dependencies: Could not complete the package operation.",
                    );
                    self.recoverable = failure.recoverable;
                },
                else => {},
            }
        }
    };

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var context = operation_api.OperationContext.init(testing.allocator, threaded.io());
    defer context.deinit();
    var capture: Capture = .{};
    const subscription = try context.subscribe(.{ .function = Capture.event, .data = &capture });
    defer _ = context.unsubscribe(subscription);

    var manager: Manager = undefined;
    manager.handle = null;
    manager.dispatcher = events.Dispatcher.init(testing.allocator);
    defer manager.dispatcher.deinit();
    manager.operation_context = &context;

    var recoverable_errors = manager.dispatcher.beginRecoverableErrors("Failed to remove build-only dependencies");
    defer recoverable_errors.deinit();
    var scope = OperationScope.init(&manager, .remove, "build-tool");
    scope.attach();
    scope.fail();

    try testing.expectEqual(@as(usize, 1), capture.failures);
    try testing.expect(capture.contextual);
    try testing.expect(capture.recoverable);
}

test "nested OperationScopes do not duplicate a detailed ALPM error" {
    const Capture = struct {
        failures: usize = 0,
        last_message: []const u8 = "",

        fn event(data: ?*anyopaque, value: operation_api.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            switch (value) {
                .failure => |failure| {
                    self.failures += 1;
                    self.last_message = failure.message;
                },
                else => {},
            }
        }
    };

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var context = operation_api.OperationContext.init(testing.allocator, threaded.io());
    defer context.deinit();
    var capture: Capture = .{};
    const subscription = try context.subscribe(.{ .function = Capture.event, .data = &capture });
    defer _ = context.unsubscribe(subscription);

    var manager: Manager = undefined;
    manager.handle = null;
    manager.dispatcher = events.Dispatcher.init(testing.allocator);
    defer manager.dispatcher.deinit();
    manager.operation_context = &context;

    var parent = OperationScope.init(&manager, .update, null);
    parent.attach();
    var child = OperationScope.init(&manager, .sync, null);
    child.attach();
    manager.dispatcher.raiseError(.{ .message = "nested detailed ALPM failure" });
    child.fail();
    parent.fail();

    try testing.expectEqual(@as(usize, 1), capture.failures);
    try testing.expectEqualStrings("nested detailed ALPM failure", capture.last_message);
}

fn stringBefore(_: void, lhs: []u8, rhs: []u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

fn dependencyName(dependency: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, dependency, "<>=") orelse dependency.len;
    return std.mem.trim(u8, dependency[0..end], " \t\r\n");
}

fn literalPackageSatisfiesDependency(
    package: *rawLibalpm.alpm_pkg_t,
    dependency: *rawLibalpm.alpm_depend_t,
) bool {
    if (dependency.mod == rawLibalpm.ALPM_DEP_MOD_ANY) return true;
    const package_version = rawLibalpm.alpm_pkg_get_version(package) orelse return false;
    const dependency_version = dependency.version orelse return false;
    const comparison = rawLibalpm.alpm_pkg_vercmp(package_version, dependency_version);
    return switch (dependency.mod) {
        rawLibalpm.ALPM_DEP_MOD_EQ => comparison == 0,
        rawLibalpm.ALPM_DEP_MOD_GE => comparison >= 0,
        rawLibalpm.ALPM_DEP_MOD_LE => comparison <= 0,
        rawLibalpm.ALPM_DEP_MOD_GT => comparison > 0,
        rawLibalpm.ALPM_DEP_MOD_LT => comparison < 0,
        else => false,
    };
}

fn nonNegativeSize(value: i64) ?u64 {
    if (value < 0) return null;
    return @intCast(value);
}

fn addOptionalSize(total: ?u64, value: ?u64) ?u64 {
    return std.math.add(u64, total orelse return null, value orelse return null) catch null;
}

fn addOptionalDelta(total: ?i64, value: ?i64) ?i64 {
    return std.math.add(i64, total orelse return null, value orelse return null) catch null;
}

fn preparedPackageRole(
    name: []const u8,
    requested_packages: []const *rawLibalpm.alpm_pkg_t,
    optional_names: []const [:0]const u8,
    all_dependencies: bool,
) operation_api.TransactionPackageRole {
    for (optional_names) |optional_name|
        if (std.mem.eql(u8, name, optional_name)) return .optional_dependency;
    if (all_dependencies) return .dependency;
    for (requested_packages) |requested| {
        const requested_name = libalpm.str(rawLibalpm.alpm_pkg_get_name(requested)) orelse continue;
        if (std.mem.eql(u8, name, requested_name)) return .requested;
    }
    return .dependency;
}

const testing = std.testing;

test "public ALPM query helpers expose typed results" {
    _ = Manager.get_repository_names;
    _ = Manager.find_configured_repository;
    _ = Manager.get_configured_cache_directories;
    _ = Manager.get_cache_directories;
    _ = Manager.find_remote_satisfier_for_dependency_details;
    _ = DependencySatisfier;
}

test "compare_package_versions uses libalpm ordering" {
    try testing.expect(Manager.compare_package_versions("1.0-1", "2.0-1") < 0);
    try testing.expectEqual(@as(c_int, 0), Manager.compare_package_versions("2.0-1", "2.0-1"));
    try testing.expect(Manager.compare_package_versions("2.0-2", "2.0-1") > 0);
    try testing.expect(Manager.compare_package_versions("10.0-1", "2.0-1") > 0);
}

test "dependencyName strips constraints used to detect provides matches" {
    try testing.expectEqualStrings("python", dependencyName("python>=3.10"));
    try testing.expectEqualStrings("libgl", dependencyName("libgl"));
    try testing.expectEqualStrings("virtual-feature", dependencyName("  virtual-feature = 2  "));
}

test "is_cachyos exposes the detected manager state" {
    var manager: Manager = undefined;
    manager.detected_cachyos = false;
    try testing.expect(!manager.is_cachyos());
    manager.detected_cachyos = true;
    try testing.expect(manager.is_cachyos());
}

test "restart parsing identifies deleted shared libraries and system services" {
    try testing.expect(restart_checks.hasDeletedSharedLibrary(
        "7f00-7f01 r-xp 00000000 00:00 42 /usr/lib/libdemo.so.1 (deleted)\n",
    ));
    try testing.expect(!restart_checks.hasDeletedSharedLibrary(
        "7f00-7f01 r-xp 00000000 00:00 42 /usr/lib/libdemo.so.1\n" ++
            "7f02-7f03 r-xp 00000000 00:00 43 /usr/bin/demo (deleted)\n",
    ));
    try testing.expectEqualStrings(
        "demo.service",
        restart_checks.serviceFromCgroup("0::/system.slice/system-demo.slice/demo.service/tasks\n").?,
    );
    try testing.expect(restart_checks.serviceFromCgroup("0::/user.slice/session-1.scope\n") == null);
    try testing.expect(restart_checks.isCriticalRestartProcess("systemd"));
    try testing.expect(restart_checks.isCriticalRestartProcess("dbus-broker"));
    try testing.expect(!restart_checks.isCriticalRestartProcess("demo"));
}

test "restart report detects kernels and records structured service results" {
    const anchor: u8 = 0;
    const root = try std.fmt.allocPrint(testing.allocator, "/tmp/shelly-restart-test-{x}", .{@intFromPtr(&anchor)});
    defer testing.allocator.free(root);
    std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};

    const proc_root = try std.fs.path.join(testing.allocator, &.{ root, "proc" });
    defer testing.allocator.free(proc_root);
    const modules_root = try std.fs.path.join(testing.allocator, &.{ root, "modules" });
    defer testing.allocator.free(modules_root);
    const kernel_dir = try std.fs.path.join(testing.allocator, &.{ modules_root, "6.12.1-test" });
    defer testing.allocator.free(kernel_dir);
    const kernel_parent = try std.fs.path.join(testing.allocator, &.{ proc_root, "sys", "kernel" });
    defer testing.allocator.free(kernel_parent);
    const process_dir = try std.fs.path.join(testing.allocator, &.{ proc_root, "123" });
    defer testing.allocator.free(process_dir);
    const kernel_file = try std.fs.path.join(testing.allocator, &.{ kernel_parent, "osrelease" });
    defer testing.allocator.free(kernel_file);
    const maps_file = try std.fs.path.join(testing.allocator, &.{ process_dir, "maps" });
    defer testing.allocator.free(maps_file);
    const comm_file = try std.fs.path.join(testing.allocator, &.{ process_dir, "comm" });
    defer testing.allocator.free(comm_file);
    const cgroup_file = try std.fs.path.join(testing.allocator, &.{ process_dir, "cgroup" });
    defer testing.allocator.free(cgroup_file);

    try std.Io.Dir.cwd().createDirPath(testing.io, kernel_parent);
    try std.Io.Dir.cwd().createDirPath(testing.io, process_dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, modules_root);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = kernel_file, .data = "6.12.1-test\n" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = maps_file,
        .data = "7f00-7f01 r-xp 00000000 00:00 0 /usr/lib/libdemo.so.1 (deleted)\n",
    });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = comm_file, .data = "demo\n" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = cgroup_file,
        .data = "0::/system.slice/system-demo.slice/demo.service\n",
    });

    var manager: Manager = undefined;
    manager.allocator = testing.allocator;
    manager.threaded = .init(testing.allocator, .{});
    defer manager.threaded.deinit();

    var reboot_report = try manager.checkForRequiredRestarts(.{
        .proc_root = proc_root,
        .modules_root = modules_root,
        .systemctl_path = "/bin/false",
        .policy = .automatic,
    });
    defer reboot_report.deinit();
    try testing.expectEqualStrings("6.12.1-test", reboot_report.running_kernel.?);
    try testing.expectEqual(false, reboot_report.running_kernel_modules_present.?);
    try testing.expect(reboot_report.needs_reboot);
    try testing.expect(reboot_report.process_scan_complete);
    try testing.expectEqual(@as(usize, 1), reboot_report.affected_processes.len);
    try testing.expectEqual(@as(u32, 123), reboot_report.affected_processes[0].pid);
    try testing.expectEqualStrings("demo", reboot_report.affected_processes[0].command.?);
    try testing.expectEqualStrings("demo.service", reboot_report.affected_processes[0].service.?);
    try testing.expectEqual(@as(usize, 1), reboot_report.affected_services.len);
    try testing.expectEqualStrings("demo.service", reboot_report.affected_services[0]);
    try testing.expectEqual(@as(usize, 0), reboot_report.failures.len);

    try std.Io.Dir.cwd().createDirPath(testing.io, kernel_dir);
    var failure_report = try manager.checkForRequiredRestarts(.{
        .proc_root = proc_root,
        .modules_root = modules_root,
        .systemctl_path = "/bin/false",
        .policy = .automatic,
    });
    defer failure_report.deinit();
    try testing.expect(!failure_report.needs_reboot);
    try testing.expectEqual(true, failure_report.running_kernel_modules_present.?);
    try testing.expectEqual(@as(usize, 0), failure_report.restarted_services.len);
    try testing.expectEqual(@as(usize, 1), failure_report.failures.len);
    try testing.expectEqualStrings("demo.service", failure_report.failures[0].service);
    try testing.expectEqual(ServiceRestartFailureKind.exit_status, failure_report.failures[0].kind);
    try testing.expectEqual(@as(?u8, 1), failure_report.failures[0].exit_code);

    var spawn_failure_report = try manager.checkForRequiredRestarts(.{
        .proc_root = proc_root,
        .modules_root = modules_root,
        .systemctl_path = "/definitely/missing/systemctl",
        .policy = .automatic,
    });
    defer spawn_failure_report.deinit();
    try testing.expectEqual(@as(usize, 1), spawn_failure_report.failures.len);
    try testing.expectEqual(ServiceRestartFailureKind.spawn, spawn_failure_report.failures[0].kind);
    try testing.expect(spawn_failure_report.failures[0].exit_code == null);

    const fake_systemctl = try std.fs.path.join(testing.allocator, &.{ root, "systemctl" });
    defer testing.allocator.free(fake_systemctl);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = fake_systemctl,
        .data = "#!/bin/sh\nif [ \"$1\" = show ]; then\n  printf 'demo.service\\n'\n  exit 0\nfi\nexit 0\n",
    });
    {
        // Close the writable handle before execution to avoid ETXTBSY on Linux.
        var fake_systemctl_file = try std.Io.Dir.cwd().openFile(testing.io, fake_systemctl, .{ .mode = .read_write });
        defer fake_systemctl_file.close(testing.io);
        try fake_systemctl_file.setPermissions(testing.io, .fromMode(0o755));
    }

    var success_report = try manager.checkForRequiredRestarts(.{
        .proc_root = proc_root,
        .modules_root = modules_root,
        .systemctl_path = fake_systemctl,
        .policy = .automatic,
    });
    defer success_report.deinit();
    try testing.expect(!success_report.needs_reboot);
    try testing.expectEqual(@as(usize, 1), success_report.restarted_services.len);
    try testing.expectEqualStrings("demo.service", success_report.restarted_services[0]);
    try testing.expectEqual(@as(usize, 0), success_report.failures.len);
}

// ---------------------------------------------------------------------------
// spanC
// ---------------------------------------------------------------------------

test "spanC returns null for a null pointer" {
    try testing.expect(Manager.spanC(null) == null);
}

test "spanC spans a null-terminated C string" {
    const c: [*c]const u8 = "package";
    const span = Manager.spanC(c) orelse return error.TestUnexpectedNull;
    try testing.expectEqualStrings("package", span);
    try testing.expectEqual(@as(usize, 7), span.len);
}

test "spanC spans an empty C string" {
    const c: [*c]const u8 = "";
    const span = Manager.spanC(c) orelse return error.TestUnexpectedNull;
    try testing.expectEqualStrings("", span);
    try testing.expectEqual(@as(usize, 0), span.len);
}

// ---------------------------------------------------------------------------
// resolveArchitecture
// ---------------------------------------------------------------------------

fn expectedAutoArch() []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => "x86_64",
    };
}

test "resolveArchitecture returns an explicit architecture verbatim" {
    try testing.expectEqualStrings("x86_64", Manager.resolveArchitecture("x86_64"));
    try testing.expectEqualStrings("aarch64", Manager.resolveArchitecture("aarch64"));
}

test "resolveArchitecture resolves 'auto' to the host architecture" {
    try testing.expectEqualStrings(expectedAutoArch(), Manager.resolveArchitecture("auto"));
}

test "resolveArchitecture treats 'auto' case-insensitively" {
    try testing.expectEqualStrings(expectedAutoArch(), Manager.resolveArchitecture("AUTO"));
    try testing.expectEqualStrings(expectedAutoArch(), Manager.resolveArchitecture("Auto"));
}

test "resolveArchitecture falls back to 'auto' for empty input" {
    try testing.expectEqualStrings(expectedAutoArch(), Manager.resolveArchitecture(""));
    // Whitespace-only input tokenizes to nothing and also falls back.
    try testing.expectEqualStrings(expectedAutoArch(), Manager.resolveArchitecture("   "));
}

test "resolveArchitecture uses only the first token" {
    try testing.expectEqualStrings("x86_64", Manager.resolveArchitecture("x86_64 aarch64"));
    // A leading space is skipped by the tokenizer.
    try testing.expectEqualStrings("i686", Manager.resolveArchitecture(" i686 x86_64"));
}

test "resolveArchitecture passes unknown architectures through" {
    try testing.expectEqualStrings("riscv64", Manager.resolveArchitecture("riscv64"));
}

// ---------------------------------------------------------------------------
// resolveServer
// ---------------------------------------------------------------------------

test "resolveServer substitutes $repo and $arch" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;

    const resolved = mgr.resolveServer("https://mirror/$repo/os/$arch", "core", "x86_64") orelse
        return error.TestUnexpectedNull;
    defer mgr.allocator.free(resolved);

    try testing.expectEqualStrings("https://mirror/core/os/x86_64", resolved);
    // The result must be null-terminated for the C API.
    try testing.expectEqual(@as(u8, 0), resolved[resolved.len]);
}

test "resolveServer substitutes only $repo when $arch is absent" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;

    const resolved = mgr.resolveServer("https://mirror/$repo/os", "extra", "x86_64") orelse
        return error.TestUnexpectedNull;
    defer mgr.allocator.free(resolved);

    try testing.expectEqualStrings("https://mirror/extra/os", resolved);
}

test "resolveServer substitutes only $arch when $repo is absent" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;

    const resolved = mgr.resolveServer("https://mirror/os/$arch", "core", "aarch64") orelse
        return error.TestUnexpectedNull;
    defer mgr.allocator.free(resolved);

    try testing.expectEqualStrings("https://mirror/os/aarch64", resolved);
}

test "resolveServer leaves a template without markers unchanged" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;

    const resolved = mgr.resolveServer("https://mirror/static/os", "core", "x86_64") orelse
        return error.TestUnexpectedNull;
    defer mgr.allocator.free(resolved);

    try testing.expectEqualStrings("https://mirror/static/os", resolved);
}

test "resolveServer replaces every occurrence of each marker" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;

    const resolved = mgr.resolveServer("$repo/$arch/$repo/$arch", "core", "x86_64") orelse
        return error.TestUnexpectedNull;
    defer mgr.allocator.free(resolved);

    try testing.expectEqualStrings("core/x86_64/core/x86_64", resolved);
}

test "resolveServer returns null and releases intermediates on allocation failure" {
    for (0..3) |fail_index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{
            .fail_index = fail_index,
        });
        var mgr: Manager = undefined;
        mgr.allocator = failing.allocator();

        try testing.expect(mgr.resolveServer(
            "https://mirror/$repo/os/$arch",
            "core",
            "x86_64",
        ) == null);
        try testing.expect(failing.has_induced_failure);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "fetchCallback accepts prepared cache entries and rejects missing artifacts" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();
    mgr.threaded = .init(testing.allocator, .{});
    defer mgr.threaded.deinit();
    mgr.unexpected_fetch_reported = .init(false);

    var capture = ErrorCapture{};
    _ = try mgr.dispatcher.addErrorHandler(.{
        .function = captureError,
        .data = @ptrCast(&capture),
    });

    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var absolute_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const absolute_length = try temporary.dir.realPath(testing.io, &absolute_buffer);
    const cache_path = try testing.allocator.dupeSentinel(u8, absolute_buffer[0..absolute_length], 0);
    defer testing.allocator.free(cache_path);
    var cached_file = try temporary.dir.createFile(testing.io, "prepared.pkg.tar.zst", .{});
    cached_file.close(testing.io);

    try testing.expectEqual(@as(c_int, 1), Manager.fetchCallback(
        @ptrCast(&mgr),
        "https://example.invalid/prepared.pkg.tar.zst?mirror=primary",
        cache_path.ptr,
        0,
    ));
    try testing.expectEqual(@as(usize, 0), capture.len);

    // A missing detached signature for a cached archive is left to libalpm's
    // siglevel policy and must not raise a missing-package error (issue 2331).
    try testing.expectEqual(@as(c_int, -1), Manager.fetchCallback(
        @ptrCast(&mgr),
        "https://example.invalid/prepared.pkg.tar.zst.sig?mirror=primary",
        cache_path.ptr,
        0,
    ));
    try testing.expectEqual(@as(usize, 0), capture.len);

    // A missing signature whose archive is also absent is a real predownload gap.
    try testing.expectEqual(@as(c_int, -1), Manager.fetchCallback(
        @ptrCast(&mgr),
        "https://example.invalid/absent.pkg.tar.zst.sig",
        cache_path.ptr,
        0,
    ));
    try testing.expectEqual(@as(usize, 1), capture.count);

    try testing.expectEqual(@as(c_int, -1), Manager.fetchCallback(
        @ptrCast(&mgr),
        null,
        "/tmp",
        0,
    ));
    try testing.expectEqual(@as(c_int, -1), Manager.fetchCallback(
        @ptrCast(&mgr),
        "https://example.invalid/package",
        null,
        0,
    ));
    try testing.expectEqual(@as(c_int, -1), Manager.fetchCallback(
        null,
        "https://example.invalid/package",
        "/tmp",
        0,
    ));
    try testing.expectEqual(@as(c_int, -1), Manager.fetchCallback(
        @ptrCast(&mgr),
        "https://example.invalid/missing.pkg.tar.zst",
        cache_path.ptr,
        0,
    ));
    try testing.expectEqual(@as(c_int, -1), Manager.fetchCallback(
        @ptrCast(&mgr),
        "https://backup.example.invalid/still-missing.pkg.tar.zst",
        cache_path.ptr,
        0,
    ));
    try testing.expectEqualStrings(
        "Could not continue the installation because a prepared package is missing from the package cache. Retry the operation so Shelly can prepare the download again.",
        capture.text(),
    );
    try testing.expectEqual(@as(usize, 1), capture.count);
}

// ---------------------------------------------------------------------------
// check
// ---------------------------------------------------------------------------

test "check is a no-op for a success return code" {
    var mgr: Manager = undefined;
    mgr.handle = null;
    // ret == 0 means success: check must return without touching the handle.
    mgr.check("noop", 0);
}

// ---------------------------------------------------------------------------
// progressCallback
// ---------------------------------------------------------------------------

test "progressCallback dispatches a progress event with the forwarded args" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var cap = ProgressCapture{};
    _ = mgr.dispatcher.addProgressHandler(.{
        .function = captureProgress,
        .data = @ptrCast(&cap),
    }) catch unreachable;

    Manager.progressCallback(@ptrCast(&mgr), 2, "pkg", 42, 7, 3);

    const args = cap.args orelse return error.TestFailed;
    try testing.expectEqual(@as(c_int, 2), args.progress_type);
    try testing.expectEqual(@as(c_int, 42), args.percent);
    try testing.expectEqual(@as(c_ulong, 7), args.howmany);
    try testing.expectEqual(@as(c_ulong, 3), args.current);
    try testing.expectEqualStrings("pkg", args.pkg_name orelse return error.TestFailed);
}

test "progressCallback forwards a null package name as null" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var cap = ProgressCapture{};
    _ = mgr.dispatcher.addProgressHandler(.{
        .function = captureProgress,
        .data = @ptrCast(&cap),
    }) catch unreachable;

    Manager.progressCallback(@ptrCast(&mgr), 0, null, 0, 0, 0);

    const args = cap.args orelse return error.TestFailed;
    try testing.expect(args.pkg_name == null);
}

// ---------------------------------------------------------------------------
// handleInformationMessage + eventCallback
// ---------------------------------------------------------------------------

test "handleInformationMessage emits a known informational description" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var cap = InfoCapture{};
    _ = mgr.dispatcher.addInformationalHandler(.{
        .function = captureInfo,
        .data = @ptrCast(&cap),
    }) catch unreachable;
    defer cap.deinit(testing.allocator);

    mgr.handleInformationMessage(.transaction_start);

    const args = cap.args orelse return error.TestFailed;
    try testing.expectEqual(libalpm.EventType.transaction_start, args.event_type);
    try testing.expectEqualStrings("Starting transaction...", args.message);
}

test "handleInformationMessage ignores specialized event types" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var cap = InfoCapture{};
    _ = mgr.dispatcher.addInformationalHandler(.{
        .function = captureInfo,
        .data = @ptrCast(&cap),
    }) catch unreachable;
    defer cap.deinit(testing.allocator);

    mgr.handleInformationMessage(.scriptlet_info);

    try testing.expect(cap.args == null);
}

test "handleInformationMessage ignores application-only event types" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var cap = InfoCapture{};
    _ = try mgr.dispatcher.addInformationalHandler(.{
        .function = captureInfo,
        .data = @ptrCast(&cap),
    });
    defer cap.deinit(testing.allocator);
    mgr.handleInformationMessage(.download_start);
    mgr.handleInformationMessage(.validation_failed);
    mgr.handleInformationMessage(.rollback_complete);

    try testing.expect(cap.args == null);
}

test "handleInformationMessage emits every generic informational description" {
    const Case = struct {
        event_type: libalpm.EventType,
        message: []const u8,
    };
    const cases = [_]Case{
        .{ .event_type = .checkdeps_start, .message = "Checking dependencies..." },
        .{ .event_type = .checkdeps_done, .message = "Dependency check finished." },
        .{ .event_type = .fileconflicts_start, .message = "Checking for file conflicts..." },
        .{ .event_type = .fileconflicts_done, .message = "File conflict check finished." },
        .{ .event_type = .resolvedeps_start, .message = "Resolving dependencies..." },
        .{ .event_type = .resolvedeps_done, .message = "Dependency resolution finished." },
        .{ .event_type = .interconflicts_start, .message = "Checking for package conflicts..." },
        .{ .event_type = .interconflicts_done, .message = "Package conflict check finished." },
        .{ .event_type = .transaction_start, .message = "Starting transaction..." },
        .{ .event_type = .transaction_done, .message = "Transaction completed." },
        .{ .event_type = .integrity_start, .message = "Checking package integrity..." },
        .{ .event_type = .integrity_done, .message = "Package integrity check finished." },
        .{ .event_type = .load_start, .message = "Loading packages..." },
        .{ .event_type = .load_done, .message = "Packages loaded." },
        .{ .event_type = .db_retrieve_start, .message = "Retrieving database..." },
        .{ .event_type = .db_retrieve_done, .message = "Database retrieved." },
        .{ .event_type = .db_retrieve_failed, .message = "Could not download the selected repository database." },
        .{ .event_type = .pkg_retrieve_start, .message = "Retrieving package..." },
        .{ .event_type = .pkg_retrieve_done, .message = "Package retrieved." },
        .{ .event_type = .pkg_retrieve_failed, .message = "Could not download the requested package." },
        .{ .event_type = .diskspace_start, .message = "Checking disk space..." },
        .{ .event_type = .diskspace_done, .message = "Disk space check finished." },
        .{ .event_type = .optdep_removal, .message = "Removing optional dependencies..." },
        .{ .event_type = .database_missing, .message = "The selected repository database is missing. Refresh the configured package databases and try again." },
        .{ .event_type = .keyring_start, .message = "Checking keyring..." },
        .{ .event_type = .keyring_done, .message = "Keyring check finished." },
        .{ .event_type = .key_download_start, .message = "Downloading key..." },
        .{ .event_type = .key_download_done, .message = "Key download finished." },
        .{ .event_type = .hook_start, .message = "Running hooks..." },
        .{ .event_type = .hook_done, .message = "Finished running hooks." },
        .{ .event_type = .hook_run_done, .message = "Finished running hook." },
        .{ .event_type = .failed_optional_dependency_operation, .message = "Could not remove the selected optional dependency." },
        .{ .event_type = .package_explicit, .message = "Package marked as explicitly installed." },
        .{ .event_type = .failed_add_local_package, .message = "Could not add the selected local package archive to the transaction." },
    };

    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var cap = InfoCapture{};
    defer cap.deinit(testing.allocator);
    _ = try mgr.dispatcher.addInformationalHandler(.{
        .function = captureInfo,
        .data = @ptrCast(&cap),
    });

    for (cases) |case| {
        cap.args = null;
        mgr.handleInformationMessage(case.event_type);
        const args = cap.args orelse return error.TestExpectedEqual;
        try testing.expectEqual(case.event_type, args.event_type);
        try testing.expectEqualStrings(case.message, args.message);
    }
}

test "eventCallback dispatches the informational message for an event type" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var cap = InfoCapture{};
    _ = mgr.dispatcher.addInformationalHandler(.{
        .function = captureInfo,
        .data = @ptrCast(&cap),
    }) catch unreachable;
    defer cap.deinit(testing.allocator);
    var ev: rawLibalpm.alpm_event_t = .{ .type = @intCast(rawLibalpm.ALPM_EVENT_TRANSACTION_START) };
    Manager.eventCallback(@ptrCast(&mgr), &ev);

    const args = cap.args orelse return error.TestFailed;
    try testing.expectEqual(libalpm.EventType.transaction_start, args.event_type);
    try testing.expectEqualStrings("Starting transaction...", args.message);
}

test "eventCallback dispatches scriptlet output to the scriptlet handlers" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var cap = ScriptletCapture{};
    _ = mgr.dispatcher.addScriptletHandler(.{
        .function = captureScriptlet,
        .data = @ptrCast(&cap),
    }) catch unreachable;

    var ev: rawLibalpm.alpm_event_t = .{ .scriptlet_info = .{
        .type = @intCast(rawLibalpm.ALPM_EVENT_SCRIPTLET_INFO),
        .line = "Running post-install script",
    } };
    Manager.eventCallback(@ptrCast(&mgr), &ev);

    const args = cap.args orelse return error.TestFailed;
    try testing.expectEqualStrings("Running post-install script", args.line);
}

test "eventCallback formats and dispatches hook progress" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var cap = HookCapture{};
    _ = mgr.dispatcher.addHookHandler(.{
        .function = captureHook,
        .data = @ptrCast(&cap),
    }) catch unreachable;

    var ev: rawLibalpm.alpm_event_t = .{ .hook_run = .{
        .type = @intCast(rawLibalpm.ALPM_EVENT_HOOK_RUN_START),
        .name = "update-cache.hook",
        .desc = "Updating package cache",
        .position = 2,
        .total = 4,
    } };
    Manager.eventCallback(@ptrCast(&mgr), &ev);

    try testing.expectEqualStrings("(2/4) Updating package cache", cap.text());
    try testing.expectEqual(@as(c_ulong, 2), cap.position);
    try testing.expectEqual(@as(c_ulong, 4), cap.total);
}

test "eventCallback dispatches pacnew and pacsave paths" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var pacnew_cap = PacnewCapture{};
    var pacsave_cap = PacsaveCapture{};
    _ = mgr.dispatcher.addPacnewHandler(.{
        .function = capturePacnew,
        .data = @ptrCast(&pacnew_cap),
    }) catch unreachable;
    _ = mgr.dispatcher.addPacsaveHandler(.{
        .function = capturePacsave,
        .data = @ptrCast(&pacsave_cap),
    }) catch unreachable;

    var pacnew_event: rawLibalpm.alpm_event_t = .{ .pacnew_created = .{
        .type = @intCast(rawLibalpm.ALPM_EVENT_PACNEW_CREATED),
        .file = "/etc/example.conf.pacnew",
    } };
    Manager.eventCallback(@ptrCast(&mgr), &pacnew_event);

    var pacsave_event: rawLibalpm.alpm_event_t = .{ .pacsave_created = .{
        .type = @intCast(rawLibalpm.ALPM_EVENT_PACSAVE_CREATED),
        .file = "/etc/example.conf.pacsave",
    } };
    Manager.eventCallback(@ptrCast(&mgr), &pacsave_event);

    try testing.expectEqualStrings("/etc/example.conf.pacnew", pacnew_cap.file orelse return error.TestFailed);
    try testing.expect(pacsave_cap.pkg_name == null);
    try testing.expectEqualStrings("/etc/example.conf.pacsave", pacsave_cap.file orelse return error.TestFailed);
}

test "eventCallback ignores null out-of-range and empty scriptlet events" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var info_cap = InfoCapture{};
    defer info_cap.deinit(testing.allocator);
    var scriptlet_cap = ScriptletCapture{};
    _ = try mgr.dispatcher.addInformationalHandler(.{
        .function = captureInfo,
        .data = @ptrCast(&info_cap),
    });
    _ = try mgr.dispatcher.addScriptletHandler(.{
        .function = captureScriptlet,
        .data = @ptrCast(&scriptlet_cap),
    });

    Manager.eventCallback(@ptrCast(&mgr), null);

    var out_of_range: rawLibalpm.alpm_event_t = .{ .type = 0 };
    Manager.eventCallback(@ptrCast(&mgr), &out_of_range);

    var empty_scriptlet: rawLibalpm.alpm_event_t = .{ .scriptlet_info = .{
        .type = @intCast(rawLibalpm.ALPM_EVENT_SCRIPTLET_INFO),
        .line = "",
    } };
    Manager.eventCallback(@ptrCast(&mgr), &empty_scriptlet);

    try testing.expect(info_cap.args == null);
    try testing.expect(scriptlet_cap.args == null);
}

test "eventCallback ignores event values above the libalpm range" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var cap = InfoCapture{};
    _ = try mgr.dispatcher.addInformationalHandler(.{
        .function = captureInfo,
        .data = @ptrCast(&cap),
    });
    defer cap.deinit(testing.allocator);

    var event: rawLibalpm.alpm_event_t = .{
        .type = @intCast(rawLibalpm.ALPM_EVENT_HOOK_RUN_DONE + 1),
    };
    Manager.eventCallback(@ptrCast(&mgr), &event);

    try testing.expect(cap.args == null);
}

test "eventCallback forwards nullable pacnew and pacsave payloads" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var pacnew_cap = PacnewCapture{};
    var pacsave_cap = PacsaveCapture{};
    _ = try mgr.dispatcher.addPacnewHandler(.{
        .function = capturePacnew,
        .data = @ptrCast(&pacnew_cap),
    });
    _ = try mgr.dispatcher.addPacsaveHandler(.{
        .function = capturePacsave,
        .data = @ptrCast(&pacsave_cap),
    });

    var pacnew: rawLibalpm.alpm_event_t = .{ .pacnew_created = .{
        .type = @intCast(rawLibalpm.ALPM_EVENT_PACNEW_CREATED),
        .file = null,
    } };
    Manager.eventCallback(@ptrCast(&mgr), &pacnew);

    var pacsave: rawLibalpm.alpm_event_t = .{ .pacsave_created = .{
        .type = @intCast(rawLibalpm.ALPM_EVENT_PACSAVE_CREATED),
        .oldpkg = null,
        .file = null,
    } };
    Manager.eventCallback(@ptrCast(&mgr), &pacsave);

    try testing.expect(pacnew_cap.file == null);
    try testing.expect(pacsave_cap.pkg_name == null);
    try testing.expect(pacsave_cap.file == null);
}

test "eventCallback falls back from hook description to name and generic text" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var cap = HookCapture{};
    _ = try mgr.dispatcher.addHookHandler(.{
        .function = captureHook,
        .data = @ptrCast(&cap),
    });

    var named: rawLibalpm.alpm_event_t = .{ .hook_run = .{
        .type = @intCast(rawLibalpm.ALPM_EVENT_HOOK_RUN_START),
        .name = "named-hook",
        .desc = null,
        .position = 1,
        .total = 2,
    } };
    Manager.eventCallback(@ptrCast(&mgr), &named);
    try testing.expectEqualStrings("(1/2) named-hook", cap.text());

    var generic: rawLibalpm.alpm_event_t = .{ .hook_run = .{
        .type = @intCast(rawLibalpm.ALPM_EVENT_HOOK_RUN_START),
        .name = null,
        .desc = null,
        .position = 2,
        .total = 2,
    } };
    Manager.eventCallback(@ptrCast(&mgr), &generic);
    try testing.expectEqualStrings("(2/2) Running hook...", cap.text());
}

test "onDownloadEvent translates start progress and completion events" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var info_cap = InfoCapture{};
    defer info_cap.deinit(testing.allocator);
    var progress_cap = ProgressCapture{};
    _ = try mgr.dispatcher.addInformationalHandler(.{
        .function = captureInfo,
        .data = @ptrCast(&info_cap),
    });
    _ = try mgr.dispatcher.addProgressHandler(.{
        .function = captureProgress,
        .data = @ptrCast(&progress_cap),
    });

    Manager.onDownloadEvent(@ptrCast(&mgr), .{
        .event_type = .Start,
        .destination_path = "/tmp/example.pkg.tar.zst",
    });
    var info = info_cap.args orelse return error.TestFailed;
    try testing.expectEqual(libalpm.EventType.pkg_retrieve_start, info.event_type);
    try testing.expectEqualStrings("Retrieving package: example.pkg.tar.zst", info_cap.message orelse return error.TestFailed);

    Manager.onDownloadEvent(@ptrCast(&mgr), .{
        .event_type = .Progress,
        .destination_path = "/tmp/example.pkg.tar.zst",
        .progress = .{
            .bytes_downloaded = 50,
            .bytes_total = 100,
            .percent = 50,
            .speed_bytes_per_sec = 25,
        },
    });
    const progress = progress_cap.args orelse return error.TestFailed;
    try testing.expectEqualStrings("example.pkg.tar.zst", progress.pkg_name orelse return error.TestFailed);
    try testing.expectEqual(@as(c_int, 50), progress.percent);
    try testing.expectEqual(@as(c_ulong, 1), progress.howmany);
    try testing.expectEqual(@as(c_ulong, 1), progress.current);

    Manager.onDownloadEvent(@ptrCast(&mgr), .{
        .event_type = .Complete,
        .destination_path = "/tmp/example.pkg.tar.zst",
    });
    info = info_cap.args orelse return error.TestFailed;
    try testing.expectEqual(libalpm.EventType.pkg_retrieve_done, info.event_type);
    try testing.expectEqualStrings("Package retrieval completed: example.pkg.tar.zst", info_cap.message orelse return error.TestFailed);
}

test "onDownloadEvent does not duplicate progress when a common operation is attached" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var context = operation_api.OperationContext.init(testing.allocator, threaded.io());
    defer context.deinit();
    var operation = context.begin(.{ .backend = .alpm, .kind = .update });
    defer operation.finish(.success);
    mgr.dispatcher.setOperation(&operation);

    var progress_cap = ProgressCapture{};
    _ = try mgr.dispatcher.addProgressHandler(.{
        .function = captureProgress,
        .data = @ptrCast(&progress_cap),
    });
    Manager.onDownloadEvent(@ptrCast(&mgr), .{
        .event_type = .Progress,
        .destination_path = "/tmp/example.pkg.tar.zst",
        .progress = .{
            .bytes_downloaded = 50,
            .bytes_total = 100,
            .percent = 50,
            .speed_bytes_per_sec = 25,
        },
    });

    try testing.expect(progress_cap.args == null);
}

test "onDownloadEvent reports concrete and fallback errors and ignores skipped events" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var error_cap = ErrorCapture{};
    var info_cap = InfoCapture{};
    defer info_cap.deinit(testing.allocator);

    _ = try mgr.dispatcher.addErrorHandler(.{
        .function = captureError,
        .data = @ptrCast(&error_cap),
    });
    _ = try mgr.dispatcher.addInformationalHandler(.{
        .function = captureInfo,
        .data = @ptrCast(&info_cap),
    });

    Manager.onDownloadEvent(@ptrCast(&mgr), .{
        .event_type = .Error,
        .download_error = downloader.DownloadError.NetworkError,
    });
    try testing.expect(std.mem.indexOf(u8, error_cap.text(), "Technical details: NetworkError") != null);

    Manager.onDownloadEvent(@ptrCast(&mgr), .{ .event_type = .Error });
    try testing.expect(std.mem.startsWith(u8, error_cap.text(), "Could not download"));

    error_cap.len = 0;
    Manager.onDownloadEvent(@ptrCast(&mgr), .{
        .event_type = .Skipped,
        .destination_path = "/tmp/skipped.pkg.tar.zst",
    });
    try testing.expectEqual(@as(usize, 0), error_cap.len);
    try testing.expect(info_cap.args == null);
}

test "onDownloadEvent handles missing paths and missing progress payloads" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var info_cap = InfoCapture{};
    defer info_cap.deinit(testing.allocator);
    var progress_cap = ProgressCapture{};
    _ = try mgr.dispatcher.addInformationalHandler(.{
        .function = captureInfo,
        .data = @ptrCast(&info_cap),
    });
    _ = try mgr.dispatcher.addProgressHandler(.{
        .function = captureProgress,
        .data = @ptrCast(&progress_cap),
    });

    Manager.onDownloadEvent(@ptrCast(&mgr), .{ .event_type = .Start });
    const info = info_cap.args orelse return error.TestFailed;
    try testing.expectEqual(libalpm.EventType.pkg_retrieve_start, info.event_type);
    try testing.expectEqualStrings("Retrieving package: ", info_cap.message orelse return error.TestFailed);

    Manager.onDownloadEvent(@ptrCast(&mgr), .{ .event_type = .Progress });
    try testing.expect(progress_cap.args == null);
}

test "database signature policy distinguishes disabled optional and required" {
    try testing.expectEqual(DatabaseSignaturePolicy.disabled, Manager.databaseSignaturePolicy(0));
    try testing.expectEqual(DatabaseSignaturePolicy.required, Manager.databaseSignaturePolicy(rawLibalpm.ALPM_SIG_DATABASE));
    try testing.expectEqual(DatabaseSignaturePolicy.optional, Manager.databaseSignaturePolicy(
        rawLibalpm.ALPM_SIG_DATABASE | rawLibalpm.ALPM_SIG_DATABASE_OPTIONAL,
    ));
}

// ---------------------------------------------------------------------------
// askYesNo
// ---------------------------------------------------------------------------

test "askYesNo returns true for a non-zero answer" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const tio = threaded.io();

    var ctx = AskResponder{ .disp = &mgr.dispatcher, .io = tio, .answer = 1 };
    _ = mgr.dispatcher.addQuestionHandler(.{
        .function = askResponder,
        .data = @ptrCast(&ctx),
    }) catch unreachable;

    try testing.expect(mgr.askYesNo(tio, 0, "proceed?"));
}

test "askYesNo returns false for a zero answer" {
    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const tio = threaded.io();

    var ctx = AskResponder{ .disp = &mgr.dispatcher, .io = tio, .answer = 0 };
    _ = mgr.dispatcher.addQuestionHandler(.{
        .function = askResponder,
        .data = @ptrCast(&ctx),
    }) catch unreachable;

    try testing.expect(!mgr.askYesNo(tio, 0, "proceed?"));
}

test "askYesNo maps shared confirmation responses" {
    const CommonResponder = struct {
        response: operation_api.QuestionResponse,

        fn answer(data: ?*anyopaque, question: operation_api.Question) operation_api.QuestionResponse {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            testing.expect(question.kind == .confirmation) catch unreachable;
            return self.response;
        }
    };

    var mgr: Manager = undefined;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const tio = threaded.io();
    var context = operation_api.OperationContext.init(testing.allocator, tio);
    defer context.deinit();
    var responder: CommonResponder = .{ .response = .accepted };
    context.setQuestionHandler(.{ .function = CommonResponder.answer, .data = &responder });
    var operation = context.begin(.{ .backend = .alpm, .kind = .install });
    defer operation.finish(.success);
    mgr.dispatcher.setOperation(&operation);

    const question_type = @backingInt(libalpm.QuestionType.install_ignore);
    try testing.expect(mgr.askYesNo(tio, question_type, "proceed?"));
    responder.response = .declined;
    try testing.expect(!mgr.askYesNo(tio, question_type, "proceed?"));
}

test "questionCallback applies affirmative answers to simple libalpm questions" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();
    mgr.threaded = .init(testing.allocator, .{});
    defer mgr.threaded.deinit();

    var responder = AskResponder{
        .disp = &mgr.dispatcher,
        .io = mgr.io(),
        .answer = 1,
    };
    _ = try mgr.dispatcher.addQuestionHandler(.{
        .function = askResponder,
        .data = @ptrCast(&responder),
    });

    var corrupted: rawLibalpm.alpm_question_t = .{ .corrupted = .{
        .type = rawLibalpm.ALPM_QUESTION_CORRUPTED_PKG,
        .filepath = "/tmp/corrupt.pkg.tar.zst",
    } };
    Manager.questionCallback(@ptrCast(&mgr), &corrupted);
    try testing.expectEqual(@as(c_int, 1), corrupted.corrupted.remove);

    var remove: rawLibalpm.alpm_question_t = .{ .remove_pkgs = .{
        .type = rawLibalpm.ALPM_QUESTION_REMOVE_PKGS,
    } };
    Manager.questionCallback(@ptrCast(&mgr), &remove);
    try testing.expectEqual(@as(c_int, 1), remove.remove_pkgs.skip);

    var import_key: rawLibalpm.alpm_question_t = .{ .import_key = .{
        .type = rawLibalpm.ALPM_QUESTION_IMPORT_KEY,
        .uid = "Shelly Test Key",
    } };
    Manager.questionCallback(@ptrCast(&mgr), &import_key);
    try testing.expectEqual(@as(c_int, 1), import_key.import_key.import);
}

test "conflict question identifies the package to remove" {
    var buf: [512]u8 = undefined;

    const text = formatConflictQuestion(
        &buf,
        "qemu-common",
        "11.1.0-1",
        "qemu-block-gluster",
        "11.0.2-4",
    );
    try testing.expectEqualStrings(
        "qemu-common-11.1.0-1 conflicts with qemu-block-gluster-11.0.2-4. Remove qemu-block-gluster?",
        text,
    );
}

test "questionCallback keeps unknown answers and applies selected provider choices" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();
    mgr.threaded = .init(testing.allocator, .{});
    defer mgr.threaded.deinit();

    var unknown: rawLibalpm.alpm_question_t = .{ .any = .{
        .type = 0,
        .answer = 7,
    } };
    Manager.questionCallback(@ptrCast(&mgr), &unknown);
    try testing.expectEqual(@as(c_int, 7), unknown.any.answer);

    var responder = ChoiceResponder{
        .disp = &mgr.dispatcher,
        .io = mgr.io(),
        .choice = 3,
    };
    _ = try mgr.dispatcher.addQuestionHandler(.{
        .function = choiceResponder,
        .data = @ptrCast(&responder),
    });

    var provider: rawLibalpm.alpm_question_t = .{ .select_provider = .{
        .type = rawLibalpm.ALPM_QUESTION_SELECT_PROVIDER,
        .providers = null,
        .depend = null,
    } };
    Manager.questionCallback(@ptrCast(&mgr), &provider);
    try testing.expectEqual(@as(c_int, 3), provider.select_provider.use_index);
}

test "questionCallback defaults provider selection to the first entry without handlers" {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();
    mgr.threaded = .init(testing.allocator, .{});
    defer mgr.threaded.deinit();

    var provider: rawLibalpm.alpm_question_t = .{ .select_provider = .{
        .type = rawLibalpm.ALPM_QUESTION_SELECT_PROVIDER,
        .use_index = 9,
        .providers = null,
        .depend = null,
    } };
    Manager.questionCallback(@ptrCast(&mgr), &provider);

    try testing.expectEqual(@as(c_int, 0), provider.select_provider.use_index);
}

// ---------------------------------------------------------------------------
// handleErrorMessage
// ---------------------------------------------------------------------------

fn newErrorManager() Manager {
    var mgr: Manager = undefined;
    mgr.allocator = testing.allocator;
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    mgr.config.database_path = "/var/lib/pacman/";
    return mgr;
}

test "handleErrorMessage emits a known error description" {
    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();

    var cap = ErrorCapture{};
    _ = mgr.dispatcher.addErrorHandler(.{
        .function = captureError,
        .data = @ptrCast(&cap),
    }) catch unreachable;

    try mgr.handleErrorMessage(@backingInt(libalpm.Error.Memory), null);

    try testing.expect(std.mem.indexOf(u8, cap.text(), "Could not complete the requested operation because Shelly ran out of memory. Close other applications and try again.") != null);
}

test "handleErrorMessage emits the expected database lock error" {
    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();

    var cap = ErrorCapture{};
    _ = try mgr.dispatcher.addErrorHandler(.{
        .function = captureError,
        .data = @ptrCast(&cap),
    });

    try mgr.handleErrorMessage(@backingInt(libalpm.Error.HandleLock), null);

    try testing.expect(std.mem.startsWith(u8, cap.text(), "Could not start the package operation because the package database is locked."));
    try testing.expect(std.mem.indexOf(u8, cap.text(), "Lock file: /var/lib/pacman/db.lck") != null);
    try testing.expect(std.mem.indexOf(u8, cap.text(), "sudo rm -- '/var/lib/pacman/db.lck'") != null);
    try testing.expect(std.mem.indexOf(u8, cap.text(), "If no package manager is running") != null);
}

test "handleErrorMessage handles the Ok error without details" {
    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();

    var cap = ErrorCapture{};
    _ = mgr.dispatcher.addErrorHandler(.{
        .function = captureError,
        .data = @ptrCast(&cap),
    }) catch unreachable;

    try mgr.handleErrorMessage(@backingInt(libalpm.Error.Ok), null);

    // Ok produces no extra detail line, but the strerror header is still emitted.
    try testing.expect(cap.len != 0);
}

test "handleErrorMessage reports an out-of-range error number as unknown" {
    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();

    var cap = ErrorCapture{};
    _ = mgr.dispatcher.addErrorHandler(.{
        .function = captureError,
        .data = @ptrCast(&cap),
    }) catch unreachable;

    try mgr.handleErrorMessage(9999, null);

    try testing.expect(std.mem.indexOf(u8, cap.text(), "Native error: 9999") != null);
}

test "handleErrorMessage propagates allocation failures without dispatching" {
    for (0..2) |fail_index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{
            .fail_index = fail_index,
        });
        var mgr = newErrorManager();
        defer mgr.dispatcher.deinit();
        mgr.allocator = failing.allocator();

        var cap = ErrorCapture{};
        _ = try mgr.dispatcher.addErrorHandler(.{
            .function = captureError,
            .data = @ptrCast(&cap),
        });

        try testing.expectError(
            error.OutOfMemory,
            mgr.handleErrorMessage(@backingInt(libalpm.Error.Memory), null),
        );
        try testing.expectEqual(@as(usize, 0), cap.len);
        try testing.expect(failing.has_induced_failure);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "handleErrorMessage tolerates a null list for list-based errors" {
    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();

    var cap = ErrorCapture{};
    _ = mgr.dispatcher.addErrorHandler(.{
        .function = captureError,
        .data = @ptrCast(&cap),
    }) catch unreachable;

    // These branches walk `data_ptr`; a null list means the loop body never
    // runs, so only the strerror header is emitted and nothing crashes.
    try mgr.handleErrorMessage(@backingInt(libalpm.Error.UnsatisfiedDeps), null);
    try testing.expect(cap.len != 0);

    cap.len = 0;
    try mgr.handleErrorMessage(@backingInt(libalpm.Error.ConflictingDeps), null);
    try testing.expect(cap.len != 0);

    cap.len = 0;
    try mgr.handleErrorMessage(@backingInt(libalpm.Error.FileConflicts), null);
    try testing.expect(cap.len != 0);

    cap.len = 0;
    try mgr.handleErrorMessage(@backingInt(libalpm.Error.PkgInvalidName), null);
    try testing.expect(cap.len != 0);
}

test "handleErrorMessage includes invalid package names from a populated list" {
    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();

    var cap = ErrorCapture{};
    _ = try mgr.dispatcher.addErrorHandler(.{
        .function = captureError,
        .data = @ptrCast(&cap),
    });

    var invalid_name = [_:0]u8{ 'b', 'a', 'd', ' ', 'n', 'a', 'm', 'e' };
    var node: rawLibalpm.alpm_list_t = .{
        .data = @ptrCast(&invalid_name),
    };

    try mgr.handleErrorMessage(@backingInt(libalpm.Error.PkgInvalidName), &node);

    try testing.expect(std.mem.indexOf(u8, cap.text(), "bad name\n") != null);
}

test "handleErrorMessage formats populated unsatisfied dependency details" {
    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();

    var cap = ErrorCapture{};
    _ = try mgr.dispatcher.addErrorHandler(.{
        .function = captureError,
        .data = @ptrCast(&cap),
    });

    var dependency: rawLibalpm.alpm_depend_t = .{
        .name = @ptrCast(@constCast("libexample")),
        .version = @ptrCast(@constCast("2")),
        .mod = @intCast(rawLibalpm.ALPM_DEP_MOD_GE),
    };
    var missing: rawLibalpm.alpm_depmissing_t = .{
        .target = @ptrCast(@constCast("target-package")),
        .depend = &dependency,
    };
    var node: rawLibalpm.alpm_list_t = .{
        .data = @ptrCast(&missing),
    };

    try mgr.handleErrorMessage(@backingInt(libalpm.Error.UnsatisfiedDeps), &node);

    try testing.expect(std.mem.indexOf(
        u8,
        cap.text(),
        "Could not install \"target-package\" because it requires \"libexample>=2\", which is unavailable.",
    ) != null);
}

test "handleErrorMessage formats populated file conflict details" {
    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();

    var cap = ErrorCapture{};
    _ = try mgr.dispatcher.addErrorHandler(.{
        .function = captureError,
        .data = @ptrCast(&cap),
    });

    var conflict: rawLibalpm.alpm_fileconflict_t = .{
        .target = @ptrCast(@constCast("target-package")),
        .type = @intCast(rawLibalpm.ALPM_FILECONFLICT_FILESYSTEM),
        .file = @ptrCast(@constCast("/usr/bin/example")),
    };
    var node: rawLibalpm.alpm_list_t = .{
        .data = @ptrCast(&conflict),
    };

    try mgr.handleErrorMessage(@backingInt(libalpm.Error.FileConflicts), &node);

    try testing.expect(std.mem.indexOf(
        u8,
        cap.text(),
        "Could not install \"target-package\" because \"/usr/bin/example\" already exists. Check which package owns this file before replacing or removing it.\n",
    ) != null);
}

test "handleDownloadEvent returns out of memory when message allocation fails" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{
        .fail_index = 0,
    });

    var mgr: Manager = undefined;
    mgr.allocator = failing.allocator();
    mgr.dispatcher = events.Dispatcher.init(testing.allocator);
    defer mgr.dispatcher.deinit();

    try testing.expectError(
        TransactionError.OutOfMemory,
        mgr.handleDownloadEvent(.{
            .event_type = .Start,
            .destination_path = "/tmp/example.pkg.tar.zst",
        }),
    );

    try testing.expect(failing.has_induced_failure);
}

test "handleErrorMessage emits descriptions for every scalar libalpm error" {
    const Case = struct {
        err: libalpm.Error,
        detail: []const u8,
    };
    const cases = [_]Case{
        .{ .err = .Memory, .detail = "Could not complete the requested operation because Shelly ran out of memory. Close other applications and try again." },
        .{ .err = .System, .detail = "Could not complete the requested operation because an operating-system operation failed." },
        .{ .err = .BadPerms, .detail = "Could not access the package database or required files. Check that you have permission to access them." },
        .{ .err = .NotAFile, .detail = "Expected a file. Check the selected path and try again." },
        .{ .err = .NotADir, .detail = "Expected a directory. Check the selected path and try again." },
        .{ .err = .WrongArgs, .detail = "Could not start the package operation because a required argument is missing or invalid." },
        .{ .err = .DiskSpace, .detail = "There is not enough free space" },
        .{ .err = .HandleNull, .detail = "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details." },
        .{ .err = .HandleNotNull, .detail = "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details." },
        .{ .err = .HandleLock, .detail = "Lock file: /var/lib/pacman/db.lck" },
        .{ .err = .DbOpen, .detail = "Could not open the configured package database." },
        .{ .err = .DbCreate, .detail = "Could not create the configured package database." },
        .{ .err = .DbNull, .detail = "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details." },
        .{ .err = .DbNotNull, .detail = "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details." },
        .{ .err = .DbNotFound, .detail = "Could not find the configured package database. Check the configured database path and refresh the package lists." },
        .{ .err = .DbInvalid, .detail = "Could not read the configured package database because its contents are invalid." },
        .{ .err = .DbInvalidSig, .detail = "Could not verify the repository database signature. Refresh the package signing keys and package lists. If verification still fails, contact the repository." },
        .{ .err = .DbVersion, .detail = "Could not read the configured package database because its format version is unsupported. Check that Shelly and libalpm are compatible with this database." },
        .{ .err = .DbWrite, .detail = "Could not write the configured package database." },
        .{ .err = .DbRemove, .detail = "Could not remove the configured package database." },
        .{ .err = .ServerBadUrl, .detail = "The server address configured for the selected repository is invalid. Correct the repository URL and retry." },
        .{ .err = .ServerNone, .detail = "The selected repository has no configured download server. Add a valid server to its configuration and retry." },
        .{ .err = .TransNotNull, .detail = "Could not start the requested operation because another package transaction is active. Wait for it to finish and try again." },
        .{ .err = .TransNull, .detail = "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details." },
        .{ .err = .TransDupTarget, .detail = "Could not prepare the transaction because the requested package was added more than once. Review the selected targets and retry." },
        .{ .err = .TransDupFilename, .detail = "Could not prepare the transaction because the selected file was added more than once. Review the selected package archives and retry." },
        .{ .err = .TransNotInitialized, .detail = "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details." },
        .{ .err = .TransNotPrepared, .detail = "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details." },
        .{ .err = .TransAbort, .detail = "The package transaction was stopped before completion." },
        .{ .err = .TransType, .detail = "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details." },
        .{ .err = .TransNotLocked, .detail = "Could not continue the requested operation because the package transaction is in an unexpected internal state. Restart the operation; if it fails again, report the technical details." },
        .{ .err = .TransHookFailed, .detail = "A package hook failed during the build. Review the hook output and the transaction results before retrying." },
        .{ .err = .PkgNotFound, .detail = "Could not find the requested package in the selected package sources. Check the package name or search for it in another source." },
        .{ .err = .PkgIgnored, .detail = "The selected package was skipped because it is ignored by the package-manager configuration. Review the ignore setting before choosing to include it." },
        .{ .err = .PkgInvalid, .detail = "Could not read the selected package archive because it is invalid. Obtain a complete archive or rebuild the package." },
        .{ .err = .PkgInvalidChecksum, .detail = "The selected package archive does not match its expected checksum. Download it again; if verification still fails, contact the package source." },
        .{ .err = .PkgInvalidSig, .detail = "Could not verify the package signature. Refresh the package signing keys and download the package again. If verification still fails, contact the package source." },
        .{ .err = .PkgMissingSig, .detail = "The selected package archive has no required signature. Obtain the package signature from its source before installing it." },
        .{ .err = .PkgOpen, .detail = "Could not open the selected package archive." },
        .{ .err = .PkgCantRemove, .detail = "Could not remove the requested package." },
        .{ .err = .PkgInvalidArch, .detail = "The selected package targets a different architecture, which is incompatible with this system. Select a compatible build." },
        .{ .err = .SigMissing, .detail = "The required signature for the selected path is missing. Obtain the signature from the file source before continuing." },
        .{ .err = .SigInvalid, .detail = "Could not verify the signature. Refresh the package signing keys and download the file again. If verification still fails, contact the package source." },
        .{ .err = .DownloadFailed, .detail = "Could not download the required files. Check your internet connection and try again. If the problem continues, the server may be unavailable." },
        .{ .err = .Gpgme, .detail = "Could not verify the signature because the signing service failed." },
        .{ .err = .ExternalDownload, .detail = "Could not download the selected file using the configured download command. Review the downloader output and configuration." },
        .{ .err = .SandboxFailed, .detail = "Could not apply the package download sandbox." },
    };

    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();

    var cap = ErrorCapture{};
    _ = try mgr.dispatcher.addErrorHandler(.{
        .function = captureError,
        .data = @ptrCast(&cap),
    });

    for (cases) |case| {
        cap.len = 0;
        try mgr.handleErrorMessage(@backingInt(case.err), null);
        try testing.expect(std.mem.indexOf(u8, cap.text(), case.detail) != null);
    }
}

// ---------------------------------------------------------------------------
// Test helpers
// ---------------------------------------------------------------------------

const ProgressCapture = struct {
    args: ?events.ProgressArgs = null,
};

fn captureProgress(data: ?*anyopaque, args: events.ProgressArgs) void {
    const cap: *ProgressCapture = @ptrCast(@alignCast(data));
    cap.args = args;
}

const InfoCapture = struct {
    args: ?events.InformationalArgs = null,
    message: ?[]u8 = null,

    fn deinit(self: *InfoCapture, allocator: std.mem.Allocator) void {
        if (self.message) |message| {
            allocator.free(message);
        }

        self.message = null;
        self.args = null;
    }
};

fn captureInfo(data: ?*anyopaque, args: events.InformationalArgs) void {
    const cap: *InfoCapture = @ptrCast(@alignCast(data));

    if (cap.message) |message| {
        testing.allocator.free(message);
    }

    const message = testing.allocator.dupe(u8, args.message) catch unreachable;

    cap.message = message;
    cap.args = args;
    cap.args.?.message = message;
}

const ScriptletCapture = struct {
    args: ?events.ScriptletArgs = null,
};

fn captureScriptlet(data: ?*anyopaque, args: events.ScriptletArgs) void {
    const cap: *ScriptletCapture = @ptrCast(@alignCast(data));
    cap.args = args;
}

const HookCapture = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    position: c_ulong = 0,
    total: c_ulong = 0,

    fn text(self: *const HookCapture) []const u8 {
        return self.buf[0..self.len];
    }
};

fn captureHook(data: ?*anyopaque, args: events.HookArgs) void {
    const cap: *HookCapture = @ptrCast(@alignCast(data));
    if (args.description) |description| {
        cap.len = @min(description.len, cap.buf.len);
        @memcpy(cap.buf[0..cap.len], description[0..cap.len]);
    }
    cap.position = args.position;
    cap.total = args.total;
}

const PacnewCapture = struct {
    file: ?[]const u8 = null,
};

fn capturePacnew(data: ?*anyopaque, args: events.PacnewArgs) void {
    const cap: *PacnewCapture = @ptrCast(@alignCast(data));
    cap.file = args.file;
}

const PacsaveCapture = struct {
    pkg_name: ?[]const u8 = null,
    file: ?[]const u8 = null,
};

fn capturePacsave(data: ?*anyopaque, args: events.PacsaveArgs) void {
    const cap: *PacsaveCapture = @ptrCast(@alignCast(data));
    cap.pkg_name = args.pkg_name;
    cap.file = args.file;
}

const ErrorCapture = struct {
    buf: [2048]u8 = undefined,
    len: usize = 0,
    count: usize = 0,
    err: ?anyerror = null,

    fn text(self: *const ErrorCapture) []const u8 {
        return self.buf[0..self.len];
    }
};

fn captureError(data: ?*anyopaque, args: events.ErrorArgs) void {
    const cap: *ErrorCapture = @ptrCast(@alignCast(data));
    cap.count += 1;
    const n = @min(args.message.len, cap.buf.len);
    @memcpy(cap.buf[0..n], args.message[0..n]);
    cap.len = n;
}

const AskResponder = struct {
    disp: *events.Dispatcher,
    io: std.Io,
    answer: c_int,
};

fn askResponder(data: ?*anyopaque, args: events.QuestionArgs) void {
    _ = args;
    const ctx: *AskResponder = @ptrCast(@alignCast(data));
    ctx.disp.respond(ctx.io, .{ .answer = ctx.answer, .pkg = null, .choice = null });
}

const ChoiceResponder = struct {
    disp: *events.Dispatcher,
    io: std.Io,
    choice: c_int,
};

fn choiceResponder(data: ?*anyopaque, args: events.QuestionArgs) void {
    _ = args;
    const ctx: *ChoiceResponder = @ptrCast(@alignCast(data));
    ctx.disp.respond(ctx.io, .{ .choice = ctx.choice });
}

test "ALPM init path overrides replace parsed host paths for target provisioning" {
    const arena = try testing.allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(testing.allocator);
    var config = try configuration.Configuration.Config.initialize_with_defaults(arena);
    defer config.deinitialize();

    try applyInitPathOverrides(&config, .{
        .root_directory = "/target",
        .database_path = "/target/var/lib/pacman",
        .cache_directory = "/target/var/cache/pacman/pkg",
        .log_file = "/target/var/log/pacman.log",
        .gpg_directory = "/target/etc/pacman.d/gnupg",
        .root_hooks_only = true,
    });

    try testing.expectEqualStrings("/target", config.root_directory);
    try testing.expectEqualStrings("/target/var/lib/pacman", config.database_path);
    try testing.expectEqualStrings("/target/var/cache/pacman/pkg", config.cache_directory);
    try testing.expectEqualStrings("/target/var/log/pacman.log", config.log_file);
    try testing.expectEqualStrings("/target/etc/pacman.d/gnupg", config.gpg_directory);
    try testing.expectEqual(@as(usize, 2), config.hook_directory.items.len);
    try testing.expectEqualStrings("/target" ++ @import("paths").system_hooks, config.hook_directory.items[0]);
    try testing.expectEqualStrings("/target" ++ @import("paths").admin_hooks, config.hook_directory.items[1]);
}

test "ALPM init path overrides widen provisioning hooks for Arch rlpm builds" {
    const arena = try testing.allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(testing.allocator);
    var config = try configuration.Configuration.Config.initialize_with_defaults(arena);
    defer config.deinitialize();

    try applyInitPathOverrides(&config, .{
        .backend = .rlpm,
        .root_directory = "/target",
        .root_hooks_only = true,
    });

    const expected = @import("paths").provisioningHookDirectories(true);
    try testing.expectEqual(expected.len, config.hook_directory.items.len);
    for (expected, config.hook_directory.items) |directory, actual| {
        const rooted = try std.fmt.allocPrint(arena.allocator(), "/target{s}", .{directory});
        try testing.expectEqualStrings(rooted, actual);
    }
}

test "ALPM init path overrides honor explicit provisioning hook directories verbatim" {
    const arena = try testing.allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(testing.allocator);
    var config = try configuration.Configuration.Config.initialize_with_defaults(arena);
    defer config.deinitialize();

    const explicit = [_][]const u8{ "/custom/one", "/custom/two" };
    try applyInitPathOverrides(&config, .{
        .backend = .rlpm,
        .root_directory = "/target",
        .root_hooks_only = true,
        .hook_directories = &explicit,
    });

    try testing.expectEqual(@as(usize, 2), config.hook_directory.items.len);
    try testing.expectEqualStrings("/target/custom/one", config.hook_directory.items[0]);
    try testing.expectEqualStrings("/target/custom/two", config.hook_directory.items[1]);
}

test "provisioning log errors retain the hook name and mark setup incomplete" {
    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();
    mgr.package_setup_failed = false;
    mgr.active_hook = "72-texlive-fmtutil.hook";
    var cap = ErrorCapture{};
    _ = try mgr.dispatcher.addErrorHandler(.{ .function = captureError, .data = &cap });
    mgr.handleProvisioningLog(rawLibalpm.ALPM_LOG_WARNING, "a harmless warning");
    try testing.expect(!mgr.package_setup_failed);
    mgr.handleProvisioningLog(rawLibalpm.ALPM_LOG_ERROR, "command failed to execute correctly");
    try testing.expect(mgr.package_setup_failed);
    try testing.expectEqualStrings("72-texlive-fmtutil.hook: command failed to execute correctly", cap.text());
}

test "database lock error uses the configured database directory" {
    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();
    mgr.config.database_path = "/custom/pacman database/";
    var cap = ErrorCapture{};
    _ = try mgr.dispatcher.addErrorHandler(.{ .function = captureError, .data = @ptrCast(&cap) });
    try mgr.handleErrorMessage(@backingInt(libalpm.Error.HandleLock), null);
    try testing.expect(std.mem.indexOf(u8, cap.text(), "Lock file: /custom/pacman database/db.lck") != null);
    try testing.expect(std.mem.indexOf(u8, cap.text(), "sudo rm -- '/custom/pacman database/db.lck'") != null);
    try testing.expect(std.mem.indexOf(u8, cap.text(), "/var/lib/pacman") == null);
}

test "dependency errors explain the dependent package during removal" {
    var mgr = newErrorManager();
    defer mgr.dispatcher.deinit();
    var context = operation_api.OperationContext.init(testing.allocator, std.testing.io);
    defer context.deinit();
    var operation = context.begin(.{ .backend = .alpm, .kind = .remove, .subject = "libexample" });
    defer operation.finish(.failed);
    mgr.dispatcher.operation = &operation;
    var cap = ErrorCapture{};
    _ = try mgr.dispatcher.addErrorHandler(.{ .function = captureError, .data = @ptrCast(&cap) });
    var dependency: rawLibalpm.alpm_depend_t = .{
        .name = @ptrCast(@constCast("libexample")),
        .mod = @intCast(rawLibalpm.ALPM_DEP_MOD_ANY),
    };
    var missing: rawLibalpm.alpm_depmissing_t = .{
        .target = @ptrCast(@constCast("installed-app")),
        .depend = &dependency,
    };
    var node: rawLibalpm.alpm_list_t = .{ .data = @ptrCast(&missing) };
    try mgr.handleErrorMessage(@backingInt(libalpm.Error.UnsatisfiedDeps), &node);
    try testing.expect(std.mem.indexOf(u8, cap.text(), "Could not remove the selected packages because \"installed-app\" still requires \"libexample\"") != null);
    try testing.expect(std.mem.indexOf(u8, cap.text(), "Could not install") == null);
}

fn databasePackageServerCount(database: libalpm.Database) usize {
    var count = databaseServerCount(database);
    var servers = database.cacheServers();
    while (servers.next() != null) count += 1;
    return count;
}
