const std = @import("std");
const backend_selection = @import("backend.zig");
const configuration = @import("configuration.zig");
const mapped_libraries = @import("mapped_libraries.zig");
const operation_api = @import("operation_context");
const libalpm = @import("types.zig");

pub const RestartPolicy = @import("restart_policy.zig").RestartPolicy;
pub const ConfigError = error{
    InitFailed,
    RegisterDbFailed,
};

pub const InitError = error{
    InitFailed,
    RegisterDbFailed,
    ConfigParseFailed,
    BackendUnavailable,
    InvalidBackend,
    InvalidPreviewRoot,
    InvalidLocalDatabaseEntry,
};
pub const TransactionError = error{
    DependencyPlanMismatch,
    MigrationRequiresRlpm,
    NoHandle,
    TransInitFailed,
    PrepareFailed,
    CommitFailed,
    UnsatisfiedDeps,
    ConflictingDeps,
    FileConflicts,
    SyncDbFailed,
    PackageFetchFailed,
    DatabaseReadFailed,
    RefreshFailed,
    OutOfMemory,
    NoPackageFound,
    RemovalFailed,
    UpdateFetchFailed,
    SetReasonFailed,
    PackageLoadFailed,
    PackageAddFailed,
    OrphanShootFailed,
    DirectoryReadFailed,
    Cancelled,
};

pub const QueryError = error{ DbNotFound, PkgNotFound, NoHandle, OutOfMemory, Cancelled };
pub const ReverseDependencyOptions = libalpm.ReverseDependencyOptions;

pub const IgnorePackageError = configuration.IgnorePackageError;
pub const HoldPackageError = configuration.HoldPackageError;
pub const RepositoryError = configuration.RepositoryError;

/// A package that satisfies a dependency in a configured sync database.
/// `real_name` is borrowed from the selected backend and remains valid until
/// the manager refreshes or is deinitialized.
pub const DependencySatisfier = struct {
    real_name: [:0]const u8,
    via_provides: bool,
};

/// Why restarting a systemd service failed after a system upgrade.
pub const ServiceRestartFailureKind = enum {
    spawn,
    exit_status,
    terminated,
};

/// A process which still has a deleted shared library mapped into its address
/// space. All strings are owned by the containing `RestartReport`.
pub const AffectedProcess = struct {
    pid: u32,
    command: ?[]u8,
    service: ?[]u8,

    pub fn deinit(self: *AffectedProcess, allocator: std.mem.Allocator) void {
        if (self.command) |command| allocator.free(command);
        if (self.service) |service| allocator.free(service);
        self.* = undefined;
    }
};

/// Why an affected service was not restarted automatically.
pub const RestartSkipReason = enum {
    /// Restarting the unit would terminate the invoking session or the system
    /// bus, so the caller must decide when to restart it.
    session_critical,
    /// The unit was not active, so restarting it would start a stopped or
    /// oneshot unit instead of refreshing a running process.
    inactive,

    pub fn label(self: RestartSkipReason) []const u8 {
        return switch (self) {
            .session_critical => "session-critical",
            .inactive => "inactive",
        };
    }
};

/// An affected service left untouched by automatic restarts.
pub const SkippedService = struct {
    service: []u8,
    reason: RestartSkipReason,

    pub fn deinit(self: *SkippedService, allocator: std.mem.Allocator) void {
        allocator.free(self.service);
        self.* = undefined;
    }
};

/// A structured failure returned when `systemctl restart` could not restart a
/// service. `exit_code` is populated only when systemctl exited normally.
pub const ServiceRestartFailure = struct {
    service: []u8,
    kind: ServiceRestartFailureKind,
    exit_code: ?u8,
    message: []u8,

    pub fn deinit(self: *ServiceRestartFailure, allocator: std.mem.Allocator) void {
        allocator.free(self.service);
        allocator.free(self.message);
        self.* = undefined;
    }
};

/// Owned restart information collected immediately after a successful system
/// upgrade. Call `deinit` when the report is no longer needed.
pub const RestartReport = struct {
    allocator: std.mem.Allocator,
    /// Null when `/proc/sys/kernel/osrelease` could not be read.
    running_kernel: ?[]u8,
    /// Null when the running kernel or module directory could not be inspected.
    running_kernel_modules_present: ?bool,
    needs_reboot: bool,
    /// A user-session manager or user bus is stale. Logging out restarts it;
    /// the system itself does not need to reboot.
    needs_session_restart: bool,
    policy: RestartPolicy,
    process_scan_complete: bool,
    skipped_processes: usize,
    affected_processes: []AffectedProcess,
    affected_services: [][]u8,
    restarted_services: [][]u8,
    skipped_services: []SkippedService,
    failures: []ServiceRestartFailure,

    pub fn empty(allocator: std.mem.Allocator) RestartReport {
        return .{
            .allocator = allocator,
            .running_kernel = null,
            .running_kernel_modules_present = null,
            .needs_reboot = false,
            .needs_session_restart = false,
            .policy = .automatic,
            .process_scan_complete = false,
            .skipped_processes = 0,
            .affected_processes = &.{},
            .affected_services = &.{},
            .restarted_services = &.{},
            .skipped_services = &.{},
            .failures = &.{},
        };
    }

    pub fn deinit(self: *RestartReport) void {
        if (self.running_kernel) |running_kernel| self.allocator.free(running_kernel);
        for (self.affected_processes) |*process| process.deinit(self.allocator);
        if (self.affected_processes.len != 0) self.allocator.free(self.affected_processes);
        for (self.affected_services) |service| self.allocator.free(service);
        if (self.affected_services.len != 0) self.allocator.free(self.affected_services);
        for (self.restarted_services) |service| self.allocator.free(service);
        if (self.restarted_services.len != 0) self.allocator.free(self.restarted_services);
        for (self.skipped_services) |*service| service.deinit(self.allocator);
        if (self.skipped_services.len != 0) self.allocator.free(self.skipped_services);
        for (self.failures) |*failure| failure.deinit(self.allocator);
        if (self.failures.len != 0) self.allocator.free(self.failures);
        self.* = undefined;
    }
};

pub const RestartCheckOptions = struct {
    proc_root: []const u8 = "/proc",
    modules_root: []const u8 = "/usr/lib/modules",
    systemctl_path: []const u8 = "systemctl",
    policy: RestartPolicy = .automatic,
    /// When true with an automatic policy, `check` only records the affected
    /// services and never invokes systemctl. The caller applies the restarts
    /// later with `applyAutomaticRestarts`, e.g. after other upgrade phases
    /// that still need the network have completed.
    defer_apply: bool = false,
    /// Libraries mapped before the transaction. When present, only libraries
    /// whose on-disk inode changed since capture are considered stale, so old
    /// deleted mappings do not cause restarts on unrelated transactions.
    library_snapshot: ?*const mapped_libraries.LibrarySnapshot = null,
};

/// Options for applying deferred service restarts to a `RestartReport`.
pub const RestartApplyOptions = struct {
    systemctl_path: []const u8 = "systemctl",
};

pub const InitOptions = struct {
    backend: ?backend_selection.Backend = null,
    config_path: ?[]const u8 = null,
    /// Captures the effective source configuration before private path overrides.
    /// The fingerprint is taken from the same parsed object used by this manager.
    configuration_digest: ?*[64]u8 = null,
    /// Replaces the configured list. Empty disables hook discovery; null uses configuration.
    hook_directories: ?[]const []const u8 = null,
    use_root: bool = false,
    temp_root_path: ?[]const u8 = null,
    operation_context: ?*operation_api.OperationContext = null,
    /// Explicit native package paths used when provisioning a new root. These are
    /// applied after parsing pacman.conf so repository and signature policy is
    /// retained while all mutable transaction state stays under the target.
    root_directory: ?[]const u8 = null,
    database_path: ?[]const u8 = null,
    cache_directory: ?[]const u8 = null,
    log_file: ?[]const u8 = null,
    gpg_directory: ?[]const u8 = null,
    /// Read only the target root's hooks, including hooks installed by the
    /// current transaction. Host HookDir entries must not reach provisioning.
    root_hooks_only: bool = false,
    /// RLPM host executable with internal worker dispatch; null re-executes self.
    worker_executable: ?[]const u8 = null,
    /// Package names to ignore during the upgrade without modifying pacman.conf.
    ignore_packages: ?[]const []const u8 = null,
};

pub fn applyInitPathOverrides(
    config: *configuration.Configuration.Config,
    options: InitOptions,
) std.mem.Allocator.Error!void {
    const allocator = config.arena.allocator();
    if (options.configuration_digest) |destination| {
        const digest = @import("build_plan.zig").configurationDigest(allocator, config) catch return error.OutOfMemory;
        @memcpy(destination, digest);
    }
    if (options.root_directory) |value|
        config.root_directory = try allocator.dupeSentinel(u8, value, 0);
    if (options.database_path) |value|
        config.database_path = try allocator.dupeSentinel(u8, value, 0);
    if (options.cache_directory) |value| {
        config.cache_directory = try allocator.dupeSentinel(u8, value, 0);
        config.cache_directories.clearRetainingCapacity();
        try config.cache_directories.append(allocator, config.cache_directory);
    }
    if (options.log_file) |value|
        config.log_file = try allocator.dupeSentinel(u8, value, 0);
    if (options.gpg_directory) |value|
        config.gpg_directory = try allocator.dupeSentinel(u8, value, 0);
    if (options.hook_directories) |directories| {
        config.hook_directory.clearRetainingCapacity();
        for (directories) |path|
            try config.hook_directory.append(allocator, try allocator.dupeSentinel(u8, path, 0));
    }
    if (options.root_hooks_only) {
        config.hook_directory.clearRetainingCapacity();
        const defaults = @import("paths").provisioningHookDirectories(options.backend == .rlpm);
        for (options.hook_directories orelse defaults) |directory| {
            const relative = std.mem.trimStart(u8, directory, "/");
            const path = try std.fs.path.join(allocator, &.{ config.root_directory, relative });
            try config.hook_directory.append(allocator, try allocator.dupeSentinel(u8, path, 0));
        }
    }
    if (options.ignore_packages) |packages| {
        for (packages) |package_name| {
            if (package_name.len == 0) continue;
            var duplicate = false;
            for (config.ignore_package.items) |existing| {
                if (std.mem.eql(u8, existing, package_name)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) {
                const owned = try allocator.dupeSentinel(u8, package_name, 0);
                try config.ignore_package.append(allocator, owned);
            }
        }
    }
}

pub const RemovalConfirmation = enum { required, already_approved };
