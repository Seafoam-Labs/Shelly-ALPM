//! Operation-scoped systemd-nspawn backend for `shelly build --isolated`.
//!
//! Reviewed host inputs are materialized in a root-owned staging tree. The
//! checkout, host home, host package database, and runtime sockets are never
//! bind mounted into the container.

const std = @import("std");
const diagnostics = @import("diagnostics");
const PackageManager = @import("PackageManager");
const build_root = PackageManager.Manager.bootstrap.build_root;

pub const build_uid = "1000";
pub const build_user = "shelly-build";
pub const guest_source = "/build/source";
pub const guest_artifacts = "/build/artifacts";

/// Package identity retained from native backend validation. Filenames are kept
/// separately from package names because archive naming is not an API.
pub const ValidatedArtifact = struct {
    package_name: []u8,
    filename: []u8,

    pub fn deinit(self: ValidatedArtifact, allocator: std.mem.Allocator) void {
        allocator.free(self.package_name);
        allocator.free(self.filename);
    }
};

pub fn deinitValidatedArtifacts(allocator: std.mem.Allocator, artifacts: []ValidatedArtifact) void {
    for (artifacts) |artifact| artifact.deinit(allocator);
    allocator.free(artifacts);
}

pub const ExportedArtifact = struct {
    package_name: []u8,
    path: []u8,

    pub fn deinit(self: ExportedArtifact, allocator: std.mem.Allocator) void {
        allocator.free(self.package_name);
        allocator.free(self.path);
    }
};

pub fn deinitExportedArtifacts(allocator: std.mem.Allocator, artifacts: []ExportedArtifact) void {
    for (artifacts) |artifact| artifact.deinit(allocator);
    allocator.free(artifacts);
}
const guest_executable_relative = "usr/local/libexec/shelly/shelly";
pub const guest_executable = "/" ++ guest_executable_relative;
const source_keys_relative = "usr/local/libexec/shelly/source-keys.asc";
pub const guest_source_keys = "/" ++ source_keys_relative;

const operation_parent = "/var/lib/shelly/build-roots/v1/operations";

const BootstrapOutputContext = struct {
    operation: *const PackageManager.Operation,
    stage: []const u8 = "build.isolation.bootstrap",

    fn handle(data: ?*anyopaque, stream: PackageManager.process_runner.StreamKind, line: []const u8) void {
        const self: *BootstrapOutputContext = @ptrCast(@alignCast(data.?));
        self.operation.status(
            if (stream == .stderr) .warning else .information,
            line,
            self.stage,
            null,
        );
    }
};

/// One `name => target` dependency entry from ldd output. Only bare sonames
/// are returned: path-like names such as the ld-linux interpreter line can
/// never be staged into the guest's usr/lib. Resolved targets lose their
/// trailing load address so the path is usable directly.
const RuntimeEntry = struct {
    name: []const u8,
    target: []const u8,
};

fn parseRuntimeEntry(value: []const u8) ?RuntimeEntry {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    const separator = std.mem.indexOf(u8, trimmed, " => ") orelse return null;
    const name = trimmed[0..separator];
    var target = trimmed[separator + 4 ..];
    if (name.len == 0 or target.len == 0) return null;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
    if (target[0] == '/') {
        const address = std.mem.indexOf(u8, target, " (") orelse target.len;
        target = target[0..address];
    }
    return .{ .name = name, .target = target };
}

/// Collects ldd output for runtime validation and private-library staging.
/// The flags drive validation errors; the collected names and resolutions
/// let staging copy host-resolved DSOs that the guest package profile lacks.
const RuntimeCapture = struct {
    operation: *const PackageManager.Operation,
    allocator: std.mem.Allocator,
    missing: bool = false,
    forbidden: bool = false,
    static: bool = false,
    missing_names: std.ArrayList([]const u8) = .empty,
    resolutions: std.ArrayList(ResolvedLibrary) = .empty,

    const ResolvedLibrary = struct {
        name: []const u8,
        path: []const u8,
    };

    fn deinit(self: *RuntimeCapture) void {
        for (self.missing_names.items) |name| self.allocator.free(name);
        self.missing_names.deinit(self.allocator);
        for (self.resolutions.items) |library| {
            self.allocator.free(library.name);
            self.allocator.free(library.path);
        }
        self.resolutions.deinit(self.allocator);
    }

    fn resolvedPath(self: *const RuntimeCapture, name: []const u8) ?[]const u8 {
        for (self.resolutions.items) |library| {
            if (std.mem.eql(u8, library.name, name)) return library.path;
        }
        return null;
    }

    fn record(self: *RuntimeCapture, entry: RuntimeEntry) void {
        if (std.mem.startsWith(u8, entry.target, "not found")) {
            const name = self.allocator.dupe(u8, entry.name) catch return;
            self.missing_names.append(self.allocator, name) catch {
                self.allocator.free(name);
            };
        } else if (entry.target[0] == '/') {
            const name = self.allocator.dupe(u8, entry.name) catch return;
            const path = self.allocator.dupe(u8, entry.target) catch {
                self.allocator.free(name);
                return;
            };
            self.resolutions.append(self.allocator, .{ .name = name, .path = path }) catch {
                self.allocator.free(name);
                self.allocator.free(path);
            };
        }
    }

    fn line(data: ?*anyopaque, _: PackageManager.process_runner.StreamKind, value: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(data.?));
        self.static = self.static or std.mem.indexOf(u8, value, "not a dynamic executable") != null or std.mem.indexOf(u8, value, "statically linked") != null;
        const missing = std.mem.indexOf(u8, value, "not found") != null;
        const forbidden = std.mem.indexOf(u8, value, "libalpm.so") != null;
        self.missing = self.missing or missing;
        self.forbidden = self.forbidden or forbidden;
        if (missing or forbidden) self.operation.status(.warning, value, "build.isolation.runtime", null);
        if (parseRuntimeEntry(value)) |entry| self.record(entry);
    }
};

pub const Root = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    operation_path: []u8,
    root_path: []u8,
    source_path: []u8,
    artifact_path: []u8,
    retain_on_failure: bool = false,
    succeeded: bool = false,

    pub fn create(allocator: std.mem.Allocator, io: std.Io) !Root {
        try createPrivateDirectory(io, operation_parent);

        var random: [16]u8 = undefined;
        io.random(&random);
        const suffix = std.fmt.bytesToHex(random, .lower);
        const operation_path = try std.fmt.allocPrint(
            allocator,
            "{s}/{s}",
            .{ operation_parent, suffix },
        );
        errdefer allocator.free(operation_path);
        try validateOperationPath(operation_path);
        errdefer std.Io.Dir.cwd().deleteTree(io, operation_path) catch {};
        try createPrivateDirectory(io, operation_path);

        const root_path = try std.fs.path.join(allocator, &.{ operation_path, "root" });
        errdefer allocator.free(root_path);
        const source_path = try std.fs.path.join(allocator, &.{ root_path, "build/source" });
        errdefer allocator.free(source_path);
        const artifact_path = try std.fs.path.join(allocator, &.{ root_path, "build/artifacts" });
        errdefer allocator.free(artifact_path);
        try createGuestLayout(allocator, io, root_path);
        try std.Io.Dir.cwd().createDirPath(io, source_path);
        try std.Io.Dir.cwd().createDirPath(io, artifact_path);
        const marker_path = try std.fs.path.join(allocator, &.{ root_path, PackageManager.Manager.bootstrap.marker_name });
        defer allocator.free(marker_path);
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = marker_path,
            .data = "managed by shelly isolated build\n",
            .flags = .{ .permissions = .fromMode(0o600) },
        });

        return .{
            .allocator = allocator,
            .io = io,
            .operation_path = operation_path,
            .root_path = root_path,
            .source_path = source_path,
            .artifact_path = artifact_path,
        };
    }

    pub fn deinit(self: *Root) void {
        if (self.succeeded or !self.retain_on_failure)
            std.Io.Dir.cwd().deleteTree(self.io, self.operation_path) catch {};
        self.allocator.free(self.artifact_path);
        self.allocator.free(self.source_path);
        self.allocator.free(self.root_path);
        self.allocator.free(self.operation_path);
        self.* = undefined;
    }

    /// Bootstraps a clean Arch root through Shelly's selected native backend. The
    /// helper process is isolated in a private mount/PID namespace so package
    /// scriptlets receive the standard virtual filesystems without introducing
    /// mounts into the coordinator's namespace.
    pub fn bootstrap(
        self: *Root,
        environ: std.process.Environ,
        executable: []const u8,
        extra_packages: []const []const u8,
        config_path: ?[]const u8,
        operation: *const PackageManager.Operation,
    ) !void {
        return self.bootstrapImpl(environ, executable, extra_packages, config_path, null, operation);
    }

    pub fn bootstrapPlanned(self: *Root, environ: std.process.Environ, executable: []const u8, config_path: ?[]const u8, plan: []const u8, operation: *const PackageManager.Operation) !void {
        return self.bootstrapImpl(environ, executable, &.{}, config_path, plan, operation);
    }

    fn bootstrapImpl(self: *Root, environ: std.process.Environ, executable: []const u8, extra_packages: []const []const u8, config_path: ?[]const u8, plan: ?[]const u8, operation: *const PackageManager.Operation) !void {
        try self.validateRuntimeAt(environ, operation, executable);
        const Configuration = PackageManager.Manager.configuration.Configuration;
        var config = try (if (config_path != null) &Configuration.parseStrict else &Configuration.parse)(
            self.allocator,
            self.io,
            config_path orelse PackageManager.paths.config_file,
        );
        defer config.deinitialize();
        if (plan) |bytes| {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const parsed = try std.json.parseFromSlice(PackageManager.Manager.build_plan.Plan, a, bytes, .{});
            try parsed.value.validate(a);
            const digest = try PackageManager.Manager.build_plan.configurationDigest(a, &config);
            if (!std.mem.eql(u8, digest, parsed.value.configurationDigest)) return error.DependencyPlanMismatch;
        }
        const argv = try shellystrapArgumentsWithConfig(
            self.allocator,
            executable,
            self.root_path,
            extra_packages,
            config_path,
            config.gpg_directory,
        );
        defer self.allocator.free(argv);
        var planned_arguments: std.ArrayList([]const u8) = .empty;
        defer planned_arguments.deinit(self.allocator);
        const plan_path = try std.fs.path.join(self.allocator, &.{ self.operation_path, "dependency-plan.json" });
        defer self.allocator.free(plan_path);
        if (plan) |bytes| {
            try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = plan_path, .data = bytes, .flags = .{ .permissions = .fromMode(0o600) } });
            for (argv) |argument| {
                if (std.mem.eql(u8, argument, "--")) try planned_arguments.appendSlice(self.allocator, &.{ "--dependency-plan", plan_path });
                try planned_arguments.append(self.allocator, argument);
            }
        }
        var output_context: BootstrapOutputContext = .{ .operation = operation };
        const exit_code = try PackageManager.process_runner.runStreamingWithEnvironmentOperation(
            self.allocator,
            self.io,
            environ,
            if (plan != null) planned_arguments.items else argv,
            null,
            null,
            .{ .function = BootstrapOutputContext.handle, .data = &output_context },
            operation,
        );
        try checkIsolatedExit(operation, .bootstrap, exit_code);

        const marker_path = try self.rootJoin(PackageManager.Manager.bootstrap.marker_name);
        defer self.allocator.free(marker_path);
        std.Io.Dir.cwd().deleteFile(self.io, marker_path) catch {};

        const root_argument = try std.fmt.allocPrint(self.allocator, "--root={s}", .{self.root_path});
        defer self.allocator.free(root_argument);
        try self.runCancellable(environ, &.{
            "/usr/bin/systemd-sysusers",
            root_argument,
            "--inline",
            "g shelly-build 1000",
            "--inline",
            "u shelly-build 1000:1000 \"Shelly build user\" /home/shelly-build /usr/bin/bash",
        }, operation, .setup);

        const home_path = try self.rootJoin("home/shelly-build");
        defer self.allocator.free(home_path);
        const work_path = try self.rootJoin("build/work");
        defer self.allocator.free(work_path);
        const sources_path = try self.rootJoin("build/sources");
        defer self.allocator.free(sources_path);
        const logs_path = try self.rootJoin("build/logs");
        defer self.allocator.free(logs_path);
        try std.Io.Dir.cwd().createDirPath(self.io, home_path);
        try self.prepareExecutableDirectory();
        try std.Io.Dir.cwd().createDirPath(self.io, work_path);
        try std.Io.Dir.cwd().createDirPath(self.io, sources_path);
        try std.Io.Dir.cwd().createDirPath(self.io, logs_path);
        try self.runCancellable(environ, &.{
            "/usr/bin/chown",
            "-R",
            "--",
            "1000:1000",
            self.source_path,
            self.artifact_path,
            work_path,
            sources_path,
            logs_path,
            home_path,
        }, operation, .setup);
    }

    /// Materializes only byte-exact inputs accepted by the host review. This
    /// avoids carrying unrelated checkout state or build caches into the
    /// guest, and makes the guest digest check independent of copy timing.
    pub fn stageReviewedInputs(
        self: *Root,
        environ: std.process.Environ,
        pkgbuild_contents: []const u8,
        reviewed_files: anytype,
        operation: *const PackageManager.Operation,
    ) !void {
        try self.writeReviewedInput("PKGBUILD", pkgbuild_contents, 0o644);
        for (reviewed_files) |file|
            try self.writeReviewedInput(file.name, file.contents, file.permissions);
        try self.runCancellable(environ, &.{
            "/usr/bin/chown",
            "-R",
            "--",
            "1000:1000",
            self.source_path,
        }, operation, .setup);
    }

    fn writeReviewedInput(
        self: *Root,
        name: []const u8,
        contents: []const u8,
        permissions: u32,
    ) !void {
        try validateReviewedInputPath(name);
        const path = try std.fs.path.join(self.allocator, &.{ self.source_path, name });
        defer self.allocator.free(path);
        if (std.fs.path.dirname(path)) |parent|
            try std.Io.Dir.cwd().createDirPath(self.io, parent);
        const file = try std.Io.Dir.cwd().createFile(self.io, path, .{
            .permissions = .fromMode(0o600),
        });
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, contents);
        // Permissions are part of the review digest and must survive umask.
        try file.setPermissions(self.io, .fromMode(permissions & 0o777));
    }

    pub fn stageExecutable(self: *Root, executable: []const u8) !void {
        // nspawn mounts a fresh tmpfs on /run, so coordinator payloads staged
        // there would be hidden before execve(). /usr/local remains part of
        // the operation-scoped root and is not exported from the guest.
        try self.prepareExecutableDirectory();
        const destination = try self.rootJoin(guest_executable_relative);
        defer self.allocator.free(destination);
        try std.Io.Dir.copyFile(.cwd(), executable, .cwd(), destination, self.io, .{});
        try std.Io.Dir.cwd().setFilePermissions(self.io, destination, .fromMode(0o755), .{});
    }

    /// Stage private runtime DSOs that the clean root's package profile cannot
    /// provide. The staged executable is a byte-exact copy of the host
    /// coordinator, so a soname the guest lacks (the vendored libarchive-shelly
    /// library, for example) must come from the host's resolved closure. Copies
    /// land in usr/lib, matching the packaged layout, so the guest loader
    /// resolves them without environment changes.
    ///
    /// Staging repeats until a guest pass stages nothing new: while a private
    /// DSO is "not found", ldd cannot enumerate its dependencies, so each staged
    /// library can reveal further missing sonames that only the next pass can
    /// see. validateRuntime remains the authoritative check after staging.
    pub fn stageRuntimeLibraries(
        self: *Root,
        environ: std.process.Environ,
        host_executable: []const u8,
        operation: *const PackageManager.Operation,
    ) !void {
        if (comptime !build_root.rlpm_only) return;
        var host_capture: RuntimeCapture = .{ .operation = operation, .allocator = self.allocator };
        defer host_capture.deinit();
        // ldd exits nonzero when the closure is incomplete; staging only needs
        // the parsed entries, and validateRuntime reports any final failure.
        _ = try PackageManager.process_runner.runStreamingWithEnvironmentOperation(
            self.allocator,
            self.io,
            environ,
            &.{ "/usr/bin/env", "LC_ALL=C", "/usr/bin/ldd", host_executable },
            null,
            null,
            .{ .function = RuntimeCapture.line, .data = &host_capture },
            operation,
        );
        try operation.checkCancelled();

        var staged: std.ArrayList([]const u8) = .empty;
        defer {
            for (staged.items) |name| self.allocator.free(name);
            staged.deinit(self.allocator);
        }
        while (true) {
            var guest_capture: RuntimeCapture = .{ .operation = operation, .allocator = self.allocator };
            defer guest_capture.deinit();
            _ = try PackageManager.process_runner.runStreamingWithEnvironmentOperation(
                self.allocator,
                self.io,
                environ,
                &.{ "/usr/bin/chroot", self.root_path, "/usr/bin/env", "LC_ALL=C", "/usr/bin/ldd", guest_executable },
                null,
                null,
                .{ .function = RuntimeCapture.line, .data = &guest_capture },
                operation,
            );
            try operation.checkCancelled();
            if (!try self.stageMissingRuntimePass(&host_capture, &guest_capture, &staged, operation)) break;
        }
    }

    /// Copies one pass of guest-missing sonames that the host closure resolves
    /// and that have not been staged yet, returning whether anything new was
    /// staged. A false result ends the staging loop; sonames the host cannot
    /// resolve stay missing for validateRuntime to report.
    fn stageMissingRuntimePass(
        self: *Root,
        host_capture: *const RuntimeCapture,
        guest_capture: *const RuntimeCapture,
        staged: *std.ArrayList([]const u8),
        operation: *const PackageManager.Operation,
    ) !bool {
        var progressed = false;
        for (guest_capture.missing_names.items) |name| {
            if (containsArgument(staged.items, name)) continue;
            const host_path = host_capture.resolvedPath(name) orelse continue;
            const relative = try std.fmt.allocPrint(self.allocator, "usr/lib/{s}", .{name});
            defer self.allocator.free(relative);
            const destination = try self.rootJoin(relative);
            defer self.allocator.free(destination);
            try std.Io.Dir.copyFile(.cwd(), host_path, .cwd(), destination, self.io, .{});
            try std.Io.Dir.cwd().setFilePermissions(self.io, destination, .fromMode(0o755), .{});
            const owned = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(owned);
            try staged.append(self.allocator, owned);
            progressed = true;
            const message = try std.fmt.allocPrint(
                self.allocator,
                "Staged private runtime library {s} from the host closure",
                .{name},
            );
            defer self.allocator.free(message);
            operation.status(.information, message, "build.isolation.runtime", null);
        }
        return progressed;
    }

    pub fn stageSourcePgpKeys(self: *Root, contents: []const u8) !void {
        try self.prepareExecutableDirectory();
        const path = try self.rootJoin(source_keys_relative);
        defer self.allocator.free(path);
        const file = try std.Io.Dir.cwd().createFile(self.io, path, .{ .permissions = .fromMode(0o600) });
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, contents);
        // Public keys are read by the unprivileged guest, outside the reviewed source tree.
        try file.setPermissions(self.io, .fromMode(0o644));
    }

    /// Check the complete dynamic dependency closure inside the guest before
    /// starting the build. Both worker modes use the staged executable.
    pub fn validateRuntime(self: *Root, environ: std.process.Environ, operation: *const PackageManager.Operation) !void {
        try self.validateRuntimeAt(environ, operation, null);
    }

    // Inspect host executables before provisioning, then repeat against guest
    // libraries after staging.
    fn validateRuntimeAt(self: *Root, environ: std.process.Environ, operation: *const PackageManager.Operation, host_executable: ?[]const u8) !void {
        if (comptime !build_root.rlpm_only) return;
        const path = host_executable orelse guest_executable;
        var capture: RuntimeCapture = .{ .operation = operation, .allocator = self.allocator };
        defer capture.deinit();
        const argv: []const []const u8 = if (host_executable != null)
            &.{ "/usr/bin/env", "LC_ALL=C", "/usr/bin/ldd", path }
        else
            &.{ "/usr/bin/chroot", self.root_path, "/usr/bin/env", "LC_ALL=C", "/usr/bin/ldd", path };
        const status = try PackageManager.process_runner.runStreamingWithEnvironmentOperation(
            self.allocator,
            self.io,
            environ,
            argv,
            null,
            null,
            .{ .function = RuntimeCapture.line, .data = &capture },
            operation,
        );
        try operation.checkCancelled();
        if (capture.forbidden) return error.UnexpectedBuildRuntimeDependency;
        if (capture.missing or (status != 0 and !capture.static)) return error.MissingBuildRuntime;
    }

    pub fn writeBuildConfiguration(self: *Root, contents: []const u8) !void {
        const path = try self.rootJoin("etc/shellybuild.conf");
        defer self.allocator.free(path);
        const file = try std.Io.Dir.cwd().createFile(self.io, path, .{
            .permissions = .fromMode(0o600),
        });
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, contents);
        // Creation modes are filtered by umask, and existing files retain
        // their old mode. The unprivileged guest must be able to read both.
        try file.setPermissions(self.io, .fromMode(0o644));
    }

    pub fn run(
        self: *Root,
        environ: std.process.Environ,
        child_arguments: []const []const u8,
        operation: *const PackageManager.Operation,
    ) !void {
        const argv = try nspawnArguments(self.allocator, self.root_path, child_arguments);
        defer self.allocator.free(argv);
        try self.runCancellable(environ, argv, operation, .build);
    }

    pub fn readPkgverChange(self: *Root, original: []const u8) !?[]u8 {
        var directory = try std.Io.Dir.cwd().openDir(self.io, self.source_path, .{ .follow_symlinks = false });
        defer directory.close(self.io);
        const file = try directory.openFile(self.io, "PKGBUILD", .{ .follow_symlinks = false });
        defer file.close(self.io);
        if ((try file.stat(self.io)).kind != .file) return error.InvalidPkgbuildPath;
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(self.io, &buffer);
        const updated = try reader.interface.allocRemaining(self.allocator, .limited(32 * 1024 * 1024));
        defer self.allocator.free(updated);
        return PackageManager.builder.pkgver_update.extractChange(self.allocator, original, updated);
    }

    pub fn exportArtifacts(
        self: *Root,
        destination: []const u8,
        validated_artifacts: []const ValidatedArtifact,
        overwrite: bool,
        owner_uid: std.Io.File.Uid,
        owner_gid: std.Io.File.Gid,
    ) ![]ExportedArtifact {
        var directory = try std.Io.Dir.cwd().openDir(self.io, self.artifact_path, .{ .iterate = true });
        defer directory.close(self.io);
        // The destination must already exist. Opening it once gives every
        // subsequent create/rename a stable directory handle even if an
        // untrusted user concurrently changes the path name.
        var destination_directory = try std.Io.Dir.cwd().openDir(self.io, destination, .{ .iterate = true });
        defer destination_directory.close(self.io);
        var exported: std.ArrayList(ExportedArtifact) = .empty;
        errdefer {
            for (exported.items) |artifact| artifact.deinit(self.allocator);
            exported.deinit(self.allocator);
        }
        for (validated_artifacts) |validated| {
            var random: [16]u8 = undefined;
            self.io.random(&random);
            const suffix = std.fmt.bytesToHex(random, .lower);
            var temporary_name_buffer: [64]u8 = undefined;
            const temporary_name = try std.fmt.bufPrint(
                &temporary_name_buffer,
                ".shelly-export-{s}",
                .{suffix},
            );

            var source = try directory.openFile(self.io, validated.filename, .{});
            var source_open = true;
            defer if (source_open) source.close(self.io);
            var temporary = try destination_directory.createFile(self.io, temporary_name, .{
                .exclusive = true,
                .permissions = .fromMode(0o644),
            });
            var temporary_open = true;
            var temporary_exists = true;
            defer {
                if (temporary_open) temporary.close(self.io);
                if (temporary_exists)
                    destination_directory.deleteFile(self.io, temporary_name) catch {};
            }
            var read_buffer: [64 * 1024]u8 = undefined;
            var reader = source.readerStreaming(self.io, &read_buffer);
            var write_buffer: [64 * 1024]u8 = undefined;
            var writer = temporary.writerStreaming(self.io, &write_buffer);
            _ = try reader.interface.streamRemaining(&writer.interface);
            try writer.interface.flush();
            try temporary.setOwner(self.io, owner_uid, owner_gid);
            // Both descriptors are closed before publication, so a returned
            // artifact is guaranteed to be completely flushed and no guest
            // archive remains open across the atomic rename.
            temporary.close(self.io);
            temporary_open = false;
            source.close(self.io);
            source_open = false;

            if (overwrite) {
                try destination_directory.rename(
                    temporary_name,
                    destination_directory,
                    validated.filename,
                    self.io,
                );
            } else {
                destination_directory.renamePreserve(
                    temporary_name,
                    destination_directory,
                    validated.filename,
                    self.io,
                ) catch |err| switch (err) {
                    error.PathAlreadyExists => return error.ArtifactAlreadyExists,
                    else => return err,
                };
            }
            temporary_exists = false;
            const package_name = try self.allocator.dupe(u8, validated.package_name);
            errdefer self.allocator.free(package_name);
            const path = try std.fs.path.join(self.allocator, &.{ destination, validated.filename });
            try exported.append(self.allocator, .{
                .package_name = package_name,
                .path = path,
            });
        }
        if (exported.items.len == 0) return error.NoBuildArtifacts;
        return exported.toOwnedSlice(self.allocator);
    }

    fn rootJoin(self: *Root, relative: []const u8) ![]u8 {
        return std.fs.path.join(self.allocator, &.{ self.root_path, relative });
    }

    fn prepareExecutableDirectory(self: *Root) !void {
        // Preserve existing bootstrap-managed ancestors, but make newly
        // created ones traversable even under a restrictive coordinator umask.
        for ([_][]const u8{ "usr", "usr/local", "usr/local/libexec", "usr/local/libexec/shelly" }, 0..) |relative, index| {
            const path = try self.rootJoin(relative);
            defer self.allocator.free(path);
            const status = try std.Io.Dir.cwd().createDirPathStatus(self.io, path, .default_dir);
            if (status == .created or index >= 2)
                try std.Io.Dir.cwd().setFilePermissions(self.io, path, .fromMode(0o755), .{});
        }
    }

    fn runCancellable(
        self: *Root,
        environ: std.process.Environ,
        argv: []const []const u8,
        operation: *const PackageManager.Operation,
        stage: IsolatedStage,
    ) !void {
        var output_context: BootstrapOutputContext = .{ .operation = operation, .stage = stage.name() };
        const exit_code = try PackageManager.process_runner.runStreamingWithEnvironmentOperation(
            self.allocator,
            self.io,
            environ,
            argv,
            null,
            null,
            .{ .function = BootstrapOutputContext.handle, .data = &output_context },
            operation,
        );
        try checkIsolatedExit(operation, stage, exit_code);
    }
};

const IsolatedStage = enum {
    bootstrap,
    setup,
    build,

    fn name(self: IsolatedStage) []const u8 {
        return switch (self) {
            .bootstrap => "build.isolation.bootstrap",
            .setup => "build.isolation.setup",
            .build => "build.isolation.execute",
        };
    }
};

fn checkIsolatedExit(operation: *const PackageManager.Operation, stage: IsolatedStage, exit_code: u8) !void {
    if (exit_code == 0) return;
    // Ctrl+C reaches the child too, which can exit before the watcher polls.
    if (exit_code == 130) return error.Cancelled;
    const failure = switch (stage) {
        .bootstrap => if (exit_code == PackageManager.Manager.bootstrap.plan_mismatch_exit_code) error.DependencyPlanMismatch else error.IsolatedBootstrapFailed,
        .setup => error.IsolatedCommandFailed,
        .build => error.IsolatedBuildFailed,
    };
    operation.reportError(failure, diagnostics.cause(failure), stage.name(), exit_code, false);
    return failure;
}

test "isolated command failures preserve the stage and native exit code" {
    const Capture = struct {
        count: usize = 0,
        failure: ?anyerror = null,
        domain: ?[]const u8 = null,
        code: ?i64 = null,

        fn handle(data: ?*anyopaque, event: PackageManager.OperationEvent) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            if (event == .failure) {
                self.count += 1;
                self.failure = event.failure.err;
                self.domain = event.failure.domain;
                self.code = event.failure.native_code;
            }
        }
    };
    var context = PackageManager.OperationContext.init(std.testing.allocator, std.testing.io);
    defer context.deinit();
    var capture: Capture = .{};
    _ = try context.subscribe(.{ .function = Capture.handle, .data = &capture });
    var operation = context.begin(.{ .backend = .aur, .kind = .build, .subject = "fixture" });
    defer operation.finish(.failed);
    try checkIsolatedExit(&operation, .build, 0);
    try std.testing.expectEqual(@as(usize, 0), capture.count);
    try std.testing.expectError(error.Cancelled, checkIsolatedExit(&operation, .bootstrap, 130));
    try std.testing.expectEqual(@as(usize, 0), capture.count);
    try std.testing.expectError(error.IsolatedBuildFailed, checkIsolatedExit(&operation, .build, 23));
    try std.testing.expectEqual(error.IsolatedBuildFailed, capture.failure.?);
    try std.testing.expectEqualStrings("build.isolation.execute", capture.domain.?);
    try std.testing.expectEqual(@as(i64, 23), capture.code.?);
    try std.testing.expectError(error.IsolatedBootstrapFailed, checkIsolatedExit(&operation, .bootstrap, 7));
    try std.testing.expectEqualStrings("build.isolation.bootstrap", capture.domain.?);
    try std.testing.expectEqual(@as(i64, 7), capture.code.?);
    try std.testing.expectError(error.DependencyPlanMismatch, checkIsolatedExit(&operation, .bootstrap, PackageManager.Manager.bootstrap.plan_mismatch_exit_code));
    try std.testing.expectError(error.IsolatedCommandFailed, checkIsolatedExit(&operation, .setup, 2));
    try std.testing.expectEqualStrings("build.isolation.setup", capture.domain.?);
    try std.testing.expectEqual(@as(i64, 2), capture.code.?);
}

fn createPrivateDirectory(io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, path);
    try std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(0o700), .{});
}

fn createGuestLayout(allocator: std.mem.Allocator, io: std.Io, root_path: []const u8) !void {
    // Only guest traversal directories are public. Their enclosing host
    // operation directory remains 0700, and build leaf ownership is set later.
    try std.Io.Dir.cwd().createDirPath(io, root_path);
    try std.Io.Dir.cwd().setFilePermissions(io, root_path, .fromMode(0o755), .{});
    const build_path = try std.fs.path.join(allocator, &.{ root_path, "build" });
    defer allocator.free(build_path);
    try std.Io.Dir.cwd().createDirPath(io, build_path);
    try std.Io.Dir.cwd().setFilePermissions(io, build_path, .fromMode(0o755), .{});
}

/// Constructs the re-exec boundary used instead of pacstrap. All returned
/// strings are borrowed; only the slice itself is owned by the caller.
pub fn shellystrapArguments(
    allocator: std.mem.Allocator,
    executable: []const u8,
    root_path: []const u8,
    extra_packages: []const []const u8,
) ![]const []const u8 {
    return shellystrapArgumentsWithConfig(allocator, executable, root_path, extra_packages, null, PackageManager.paths.keyring);
}

pub fn shellystrapArgumentsWithConfig(
    allocator: std.mem.Allocator,
    executable: []const u8,
    root_path: []const u8,
    extra_packages: []const []const u8,
    config_path: ?[]const u8,
    gpg_directory: []const u8,
) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        "/usr/bin/unshare",
        "--fork",
        "--pid",
        "--mount",
        "--mount-proc",
        "--propagation",
        "private",
        "--kill-child=KILL",
        "--forward-signals",
        executable,
        PackageManager.Manager.bootstrap.wrapper_argument,
        "--backend",
        @tagName(PackageManager.Manager.defaultBackend()),
        "--root",
        root_path,
        "--config",
        config_path orelse PackageManager.paths.config_file,
        "--gpgdir",
        gpg_directory,
        "--",
    });
    const packages_start = argv.items.len;
    try argv.appendSlice(allocator, build_root.packages);
    // Reviewed recipe dependencies can already be part of the bootstrap
    // profile. Submit each exact target once; retain repository qualifiers and
    // version constraints for the backend to validate.
    for (extra_packages) |package| {
        if (!containsArgument(argv.items[packages_start..], package))
            try argv.append(allocator, package);
    }
    return argv.toOwnedSlice(allocator);
}

pub fn nspawnArguments(
    allocator: std.mem.Allocator,
    root_path: []const u8,
    child_arguments: []const []const u8,
) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        "/usr/bin/systemd-nspawn",
        "--settings=no",
        "--register=no",
        "--quiet",
        "--console=pipe",
        "--link-journal=no",
        "--private-users=pick",
        "--private-users-ownership=map",
        "--no-new-privileges=yes",
        "--directory",
        root_path,
        "--uid",
        build_user,
        "--chdir",
        guest_source,
        "--setenv=HOME=/home/shelly-build",
        "--setenv=XDG_CONFIG_HOME=/home/shelly-build/.config",
        "--setenv=XDG_CACHE_HOME=/home/shelly-build/.cache",
        "--setenv=PATH=/usr/local/sbin:/usr/local/bin:/usr/bin",
        guest_executable,
    });
    try argv.appendSlice(allocator, child_arguments);
    return argv.toOwnedSlice(allocator);
}

pub fn validateOperationPath(path: []const u8) !void {
    if (!std.mem.startsWith(u8, path, operation_parent ++ "/"))
        return error.InvalidIsolationPath;
    const suffix = path[operation_parent.len + 1 ..];
    if (suffix.len != 32) return error.InvalidIsolationPath;
    for (suffix) |byte| if (!std.ascii.isHex(byte)) return error.InvalidIsolationPath;
}

pub fn validateReviewedInputPath(path: []const u8) !void {
    if (path.len == 0 or std.fs.path.isAbsolute(path))
        return error.UnsafePkgbuildSourcePath;
    var components = std.fs.path.componentIterator(path);
    var depth: usize = 0;
    while (components.next()) |component| {
        if (std.mem.eql(u8, component.name, ".")) continue;
        if (std.mem.eql(u8, component.name, "..")) {
            if (depth == 0) return error.UnsafePkgbuildSourcePath;
            depth -= 1;
        } else {
            depth += 1;
        }
    }
}

pub fn isPackageArtifact(name: []const u8) bool {
    if (std.mem.endsWith(u8, name, ".sig")) return false;
    const marker = std.mem.indexOf(u8, name, ".pkg.tar.") orelse return false;
    if (marker == 0) return false;
    return true;
}

test "shellystrap invocation uses a private cancellable namespace and native helper" {
    const root_path = "/var/lib/shelly/build-roots/v1/operations/0123456789abcdef0123456789abcdef/root";
    const original = PackageManager.Manager.defaultBackend();
    defer PackageManager.Manager.setDefaultBackend(original) catch unreachable;
    for ([_]PackageManager.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) {
            try std.testing.expectError(error.BackendUnavailable, PackageManager.Manager.setDefaultBackend(backend));
            continue;
        }
        try PackageManager.Manager.setDefaultBackend(backend);
        const argv = try shellystrapArguments(
            std.testing.allocator,
            "/usr/bin/shelly",
            root_path,
            &.{ "cmake", "ninja" },
        );
        defer std.testing.allocator.free(argv);

        try std.testing.expectEqualStrings("/usr/bin/unshare", argv[0]);
        try std.testing.expect(containsArgument(argv, "--mount"));
        try std.testing.expect(containsArgument(argv, "--pid"));
        try std.testing.expect(containsArgument(argv, "--mount-proc"));
        try std.testing.expect(containsArgument(argv, @tagName(backend)));
        try std.testing.expect(containsArgument(argv, "private"));
        try std.testing.expect(containsArgument(argv, "--kill-child=KILL"));
        try std.testing.expect(containsArgument(argv, "--forward-signals"));
        try std.testing.expect(containsArgument(argv, PackageManager.Manager.bootstrap.wrapper_argument));
        try std.testing.expect(containsArgument(argv, root_path));
        try std.testing.expectEqual(PackageManager.Manager.libalpm_enabled, containsArgument(argv, "base-devel"));
        if (comptime build_root.rlpm_only) {
            try std.testing.expect(!containsArgument(argv, "base"));
            try std.testing.expect(!containsArgument(argv, "pacman"));
            try std.testing.expect(!containsArgument(argv, "archlinux-keyring"));
            for ([_][]const u8{ "gcc", "systemd", "gnupg", "libarchive", "curl", "sqlite" }) |name|
                try std.testing.expect(containsArgument(argv, name));
        }
        try std.testing.expect(containsArgument(argv, "cmake"));
        try std.testing.expect(containsArgument(argv, "ninja"));
        try std.testing.expect(!containsArgument(argv, "/usr/bin/pacstrap"));
    }
}

test "shellystrap merges overlapping recipe dependencies without dropping target constraints" {
    const argv = try shellystrapArguments(
        std.testing.allocator,
        "/usr/bin/shelly",
        "/var/lib/shelly/build-roots/v1/operations/fixture/root",
        &.{ "git", "pkgconf", "gettext", "ca-certificates", "cmake", "cmake", "git>=2", "testing/git" },
    );
    defer std.testing.allocator.free(argv);
    const packages = for (argv, 0..) |argument, index| {
        if (std.mem.eql(u8, argument, "--")) break argv[index + 1 ..];
    } else unreachable;
    for (packages, 0..) |package, index|
        try std.testing.expect(!containsArgument(packages[0..index], package));
    for (build_root.packages) |package|
        try std.testing.expect(containsArgument(packages, package));
    for ([_][]const u8{ "git", "pkgconf", "gettext", "ca-certificates", "cmake", "git>=2", "testing/git" }) |package|
        try std.testing.expect(containsArgument(packages, package));
}

test "nspawn invocation is unprivileged namespaced and contains no host binds" {
    const argv = try nspawnArguments(
        std.testing.allocator,
        "/var/lib/shelly/build-roots/v1/operations/0123456789abcdef0123456789abcdef/root",
        &.{ "build", "--coordinator-child", "/build/source/PKGBUILD" },
    );
    defer std.testing.allocator.free(argv);
    try std.testing.expectEqualStrings("/usr/bin/systemd-nspawn", argv[0]);
    try std.testing.expect(containsArgument(argv, "--private-users=pick"));
    try std.testing.expect(containsArgument(argv, "--private-users-ownership=map"));
    try std.testing.expect(containsArgument(argv, "shelly-build"));
    try std.testing.expect(containsArgument(argv, guest_executable));
    try std.testing.expect(!std.mem.startsWith(u8, guest_executable, "/run/"));
    for (argv) |argument| {
        try std.testing.expect(!std.mem.startsWith(u8, argument, "--bind"));
        try std.testing.expect(!std.mem.eql(u8, argument, "makepkg"));
    }
}

fn containsArgument(arguments: []const []const u8, wanted: []const u8) bool {
    for (arguments) |argument|
        if (std.mem.eql(u8, argument, wanted)) return true;
    return false;
}

test "runtime dependency parsing keeps bare sonames and strips load addresses" {
    const resolved = parseRuntimeEntry("\tlibarchive-shelly.so.13 => /usr/lib/libarchive-shelly.so.13 (0x00007f00)").?;
    try std.testing.expectEqualStrings("libarchive-shelly.so.13", resolved.name);
    try std.testing.expectEqualStrings("/usr/lib/libarchive-shelly.so.13", resolved.target);

    const missing = parseRuntimeEntry("\tlibarchive-shelly.so.13 => not found").?;
    try std.testing.expectEqualStrings("libarchive-shelly.so.13", missing.name);
    try std.testing.expectEqualStrings("not found", missing.target);

    const bare = parseRuntimeEntry("libfoo.so.1 => /usr/lib/libfoo.so.1").?;
    try std.testing.expectEqualStrings("/usr/lib/libfoo.so.1", bare.target);

    try std.testing.expect(parseRuntimeEntry("\tlinux-vdso.so.1 (0x00007f00)") == null);
    try std.testing.expect(parseRuntimeEntry("\t/lib64/ld-linux-x86-64.so.2 => /usr/lib64/ld-linux-x86-64.so.2 (0x00007f00)") == null);
    try std.testing.expect(parseRuntimeEntry("statically linked") == null);
    try std.testing.expect(parseRuntimeEntry("not a dynamic executable") == null);
    try std.testing.expect(parseRuntimeEntry("\t.. => /usr/lib/evil") == null);
    try std.testing.expect(parseRuntimeEntry("\tfoo/../bar.so => /usr/lib/bar.so") == null);
    try std.testing.expect(parseRuntimeEntry("\t => /usr/lib/noname.so") == null);
}

test "runtime capture collects missing sonames and host resolutions for staging" {
    const allocator = std.testing.allocator;
    // record() never touches the operation; only the line callback reports.
    var capture: RuntimeCapture = .{ .operation = undefined, .allocator = allocator };
    defer capture.deinit();
    capture.record(parseRuntimeEntry("\tlibarchive-shelly.so.13 => /usr/lib/libarchive-shelly.so.13 (0x00007f00)").?);
    capture.record(parseRuntimeEntry("\tlibprivate.so.1 => not found").?);
    capture.record(parseRuntimeEntry("\tlibarchive-shelly.so.13 => not found").?);
    try std.testing.expectEqual(@as(usize, 2), capture.missing_names.items.len);
    try std.testing.expectEqualStrings("libprivate.so.1", capture.missing_names.items[0]);
    try std.testing.expectEqualStrings("libarchive-shelly.so.13", capture.missing_names.items[1]);
    try std.testing.expectEqualStrings("/usr/lib/libarchive-shelly.so.13", capture.resolvedPath("libarchive-shelly.so.13").?);
    try std.testing.expect(capture.resolvedPath("libprivate.so.1") == null);
}

test "runtime staging covers transitive private dependencies across passes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const parent = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(parent);
    var root = try permissionTestRoot(parent);
    defer root.deinit();

    var context = PackageManager.OperationContext.init(allocator, io);
    defer context.deinit();
    var operation = context.begin(.{ .backend = .aur, .kind = .build, .subject = "fixture" });
    defer operation.finish(.failed);

    // Host closure: a private DSO plus its own transitive dependency.
    try temporary.dir.writeFile(io, .{ .sub_path = "libarchive-shelly.so.13", .data = "vendored archive\n" });
    try temporary.dir.writeFile(io, .{ .sub_path = "libb2.so.1", .data = "blake2\n" });
    const archive_host = try temporary.dir.realPathFileAlloc(io, "libarchive-shelly.so.13", allocator);
    defer allocator.free(archive_host);
    const b2_host = try temporary.dir.realPathFileAlloc(io, "libb2.so.1", allocator);
    defer allocator.free(b2_host);
    var host: RuntimeCapture = .{ .operation = &operation, .allocator = allocator };
    defer host.deinit();
    host.record(.{ .name = "libarchive-shelly.so.13", .target = archive_host });
    host.record(.{ .name = "libb2.so.1", .target = b2_host });

    const lib_path = try root.rootJoin("usr/lib");
    defer allocator.free(lib_path);
    try std.Io.Dir.cwd().createDirPath(io, lib_path);
    var guest_lib = try std.Io.Dir.cwd().openDir(io, lib_path, .{});
    defer guest_lib.close(io);

    var staged: std.ArrayList([]const u8) = .empty;
    defer {
        for (staged.items) |name| allocator.free(name);
        staged.deinit(allocator);
    }

    // Pass 1: only the private DSO is visible; ldd cannot enumerate its
    // dependencies while the library itself is missing.
    var first: RuntimeCapture = .{ .operation = &operation, .allocator = allocator };
    defer first.deinit();
    first.record(parseRuntimeEntry("\tlibarchive-shelly.so.13 => not found").?);
    try std.testing.expect(try root.stageMissingRuntimePass(&host, &first, &staged, &operation));
    try expectStagedInput(guest_lib, "libarchive-shelly.so.13", "vendored archive\n", 0o755);

    // Pass 2: the staged DSO exposes its dependency. Already-staged names are
    // skipped even if a later ldd pass still reports them missing.
    try guest_lib.writeFile(io, .{ .sub_path = "libarchive-shelly.so.13", .data = "sentinel\n" });
    var second: RuntimeCapture = .{ .operation = &operation, .allocator = allocator };
    defer second.deinit();
    second.record(parseRuntimeEntry("\tlibarchive-shelly.so.13 => not found").?);
    second.record(parseRuntimeEntry("\tlibb2.so.1 => not found").?);
    try std.testing.expect(try root.stageMissingRuntimePass(&host, &second, &staged, &operation));
    try expectStagedInput(guest_lib, "libb2.so.1", "blake2\n", 0o755);
    try expectStagedInput(guest_lib, "libarchive-shelly.so.13", "sentinel\n", 0o755);

    // Pass 3: nothing newly resolvable remains, so the loop terminates even
    // though an unresolvable soname is still missing; validateRuntime reports it.
    var third: RuntimeCapture = .{ .operation = &operation, .allocator = allocator };
    defer third.deinit();
    third.record(parseRuntimeEntry("\tlibb2.so.1 => not found").?);
    third.record(parseRuntimeEntry("\tlibghost.so.1 => not found").?);
    try std.testing.expect(!try root.stageMissingRuntimePass(&host, &third, &staged, &operation));
    try std.testing.expectEqual(@as(usize, 2), staged.items.len);
}

test "operation paths are restricted to random children of the managed parent" {
    try validateOperationPath("/var/lib/shelly/build-roots/v1/operations/0123456789abcdef0123456789abcdef");
    try std.testing.expectError(error.InvalidIsolationPath, validateOperationPath("/"));
    try std.testing.expectError(error.InvalidIsolationPath, validateOperationPath("/var/lib/shelly/build-roots/v1/operations/../host"));
}

test "isolated pkgver guest transport rejects unrelated edits and symlinks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const source_path = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(source_path);
    var root: Root = .{
        .allocator = allocator,
        .io = io,
        .operation_path = source_path,
        .root_path = source_path,
        .source_path = source_path,
        .artifact_path = source_path,
    };
    const original = "pkgname=demo\npkgver=1\npkgrel=7\narch=('any')\npackage() { :; }\n";
    const updated = try PackageManager.builder.pkgver_update.render(allocator, original, "r2.gabc");
    defer allocator.free(updated);
    try temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = updated });
    const version = (try root.readPkgverChange(original)).?;
    defer allocator.free(version);
    try std.testing.expectEqualStrings("r2.gabc", version);
    try temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = original ++ "# unrelated edit\n" });
    try std.testing.expectError(error.ReviewedPkgbuildChanged, root.readPkgverChange(original));
    try temporary.dir.deleteFile(io, "PKGBUILD");
    try temporary.dir.symLink(io, "/etc/passwd", "PKGBUILD", .{});
    try std.testing.expectError(error.SymLinkLoop, root.readPkgverChange(original));
}

test "reviewed input paths cannot escape the staged source root" {
    try validateReviewedInputPath("patches/fix.patch");
    try validateReviewedInputPath("patches/../fix.patch");
    try std.testing.expectError(error.UnsafePkgbuildSourcePath, validateReviewedInputPath("../host"));
    try std.testing.expectError(error.UnsafePkgbuildSourcePath, validateReviewedInputPath("patches/../../host"));
    try std.testing.expectError(error.UnsafePkgbuildSourcePath, validateReviewedInputPath("/etc/passwd"));
}

test "reviewed inputs are materialized with exact bytes and permissions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const source_path = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(source_path);
    const unused = try allocator.dupe(u8, "unused");
    defer allocator.free(unused);
    var root: Root = .{
        .allocator = allocator,
        .io = io,
        .operation_path = unused,
        .root_path = unused,
        .source_path = source_path,
        .artifact_path = unused,
    };

    for ([_]u32{ 0o600, 0o640, 0o644, 0o660, 0o664, 0o750, 0o770 }) |mode| {
        const name = try std.fmt.allocPrint(allocator, "patches/mode-{o}.patch", .{mode});
        defer allocator.free(name);
        try root.writeReviewedInput(name, "reviewed\x00\xff\n", mode);
        try expectStagedInput(temporary.dir, name, "reviewed\x00\xff\n", mode);
    }
    try temporary.dir.writeFile(io, .{ .sub_path = "overwrite.patch", .data = "old longer contents\n" });
    try temporary.dir.setFilePermissions(io, "overwrite.patch", .fromMode(0o770), .{});
    try root.writeReviewedInput("overwrite.patch", "short\n", 0o640);
    try expectStagedInput(temporary.dir, "overwrite.patch", "short\n", 0o640);
    try root.writeReviewedInput("overwrite.patch", "group writable\n", 0o660);
    try expectStagedInput(temporary.dir, "overwrite.patch", "group writable\n", 0o660);
    try std.testing.expectError(
        error.FileNotFound,
        temporary.dir.statFile(io, "unreviewed.cache", .{ .follow_symlinks = false }),
    );
}

fn expectStagedInput(directory: std.Io.Dir, name: []const u8, expected: []const u8, mode: u32) !void {
    const contents = try directory.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings(expected, contents);
    const stat = try directory.statFile(std.testing.io, name, .{ .follow_symlinks = false });
    try std.testing.expectEqual(mode, stat.permissions.toMode() & 0o777);
}

test "staged reviewed inputs preserve the host digest and reject real changes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var host = std.testing.tmpDir(.{});
    defer host.cleanup();
    var guest = std.testing.tmpDir(.{});
    defer guest.cleanup();
    const host_path = try host.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(host_path);
    const guest_path = try guest.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(guest_path);
    const guest_pkgbuild = try std.fs.path.join(allocator, &.{ guest_path, "PKGBUILD" });
    defer allocator.free(guest_pkgbuild);
    const content =
        \\pkgname=staged-review
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('related.txt')
        \\sha256sums=('SKIP')
        \\package() { :; }
    ;
    try host.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
    try host.dir.writeFile(io, .{ .sub_path = "related.txt", .data = "reviewed\n" });
    try host.dir.setFilePermissions(io, "related.txt", .fromMode(0o660), .{});
    var host_build = try (PackageManager.pkgbuild.Parser{ .allocator = allocator, .io = io }).parser_content(content, host_path);
    defer host_build.deinit(allocator);
    var review = try PackageManager.builder.preparePkgbuildReview(allocator, io, host_path, content, &.{host_build});
    defer review.deinit();
    try std.testing.expectEqual(@as(usize, 1), review.reviewed_files.len);
    try std.testing.expectEqual(@as(u32, 0o660), review.reviewed_files[0].permissions);

    var unused: [0]u8 = .{};
    var root: Root = .{
        .allocator = allocator,
        .io = io,
        .operation_path = &unused,
        .root_path = &unused,
        .source_path = guest_path,
        .artifact_path = &unused,
    };
    try root.writeReviewedInput("PKGBUILD", content, 0o644);
    for (review.reviewed_files) |file|
        try root.writeReviewedInput(file.name, file.contents, file.permissions);

    const staged_content = try guest.dir.readFileAlloc(io, "PKGBUILD", allocator, .limited(1024));
    defer allocator.free(staged_content);
    var guest_build = try (PackageManager.pkgbuild.Parser{ .allocator = allocator, .io = io }).parser_content(staged_content, guest_path);
    defer guest_build.deinit(allocator);
    var guest_review = try PackageManager.builder.preparePkgbuildReview(allocator, io, guest_path, staged_content, &.{guest_build});
    defer guest_review.deinit();
    try std.testing.expectEqualSlices(u8, &review.digest, &guest_review.digest);
    try review.verifyCurrent(allocator, io, guest_pkgbuild, guest_path);

    try guest.dir.writeFile(io, .{ .sub_path = "related.txt", .data = "changed\n" });
    try std.testing.expectError(error.ReviewedPkgbuildChanged, review.verifyCurrent(allocator, io, guest_pkgbuild, guest_path));
    try guest.dir.writeFile(io, .{ .sub_path = "related.txt", .data = "reviewed\n" });
    try review.verifyCurrent(allocator, io, guest_pkgbuild, guest_path);
    try guest.dir.setFilePermissions(io, "related.txt", .fromMode(0o640), .{});
    try std.testing.expectError(error.ReviewedPkgbuildChanged, review.verifyCurrent(allocator, io, guest_pkgbuild, guest_path));
    try guest.dir.setFilePermissions(io, "related.txt", .fromMode(0o660), .{});
    try review.verifyCurrent(allocator, io, guest_pkgbuild, guest_path);
    try guest.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content ++ "\n# changed\n" });
    try std.testing.expectError(error.ReviewedPkgbuildChanged, review.verifyCurrent(allocator, io, guest_pkgbuild, guest_path));
}

// Uses the same private-boundary and guest-layout helpers as Root.create,
// without requiring access to the system operation parent.
fn permissionTestRoot(parent: []const u8) !Root {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const operations = try std.fs.path.join(allocator, &.{ parent, "operations" });
    defer allocator.free(operations);
    try createPrivateDirectory(io, operations);
    const operation = try std.fs.path.join(allocator, &.{ operations, "test" });
    errdefer allocator.free(operation);
    try createPrivateDirectory(io, operation);
    const root = try std.fs.path.join(allocator, &.{ operation, "root" });
    errdefer allocator.free(root);
    try createGuestLayout(allocator, io, root);
    const source = try std.fs.path.join(allocator, &.{ root, "build/source" });
    errdefer allocator.free(source);
    try std.Io.Dir.cwd().createDirPath(io, source);
    const artifacts = try std.fs.path.join(allocator, &.{ root, "build/artifacts" });
    errdefer allocator.free(artifacts);
    try std.Io.Dir.cwd().createDirPath(io, artifacts);
    return .{
        .allocator = allocator,
        .io = io,
        .operation_path = operation,
        .root_path = root,
        .source_path = source,
        .artifact_path = artifacts,
    };
}

fn expectMode(path: []const u8, mode: u32) !void {
    const stat = try std.Io.Dir.cwd().statFile(std.testing.io, path, .{});
    try std.testing.expectEqual(mode, stat.permissions.toMode() & 0o7777);
}

test "isolated guest traversal permissions survive restrictive umasks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const parent = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(parent);
    var root = try permissionTestRoot(parent);
    defer root.deinit();
    const executable_contents = "#!/bin/sh\nexit 0\n";
    try temporary.dir.writeFile(io, .{ .sub_path = "builder", .data = executable_contents });
    const executable_path = try temporary.dir.realPathFileAlloc(io, "builder", allocator);
    defer allocator.free(executable_path);
    try root.stageExecutable(executable_path);
    var guest = try std.Io.Dir.cwd().openDir(io, root.root_path, .{});
    defer guest.close(io);
    try expectStagedInput(guest, guest_executable_relative, executable_contents, 0o755);
    try root.writeReviewedInput("nested/reviewed.txt", "reviewed bytes\n", 0o660);

    for ([_][]const u8{ "", "build", "usr", "usr/local", "usr/local/libexec", "usr/local/libexec/shelly" }) |relative| {
        const path = try root.rootJoin(relative);
        defer allocator.free(path);
        try expectMode(path, 0o755);
    }
    try expectMode(root.operation_path, 0o700);
    try expectMode(std.fs.path.dirname(root.operation_path).?, 0o700);

    // Repair owned traversal paths without recursively changing reviewed files
    // or changing the existing bootstrap-managed ancestors.
    for ([_][]const u8{ "", "build", "usr/local/libexec", "usr/local/libexec/shelly" }) |relative| {
        const path = try root.rootJoin(relative);
        defer allocator.free(path);
        try std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(0o700), .{});
    }
    const usr_path = try root.rootJoin("usr");
    defer allocator.free(usr_path);
    try std.Io.Dir.cwd().setFilePermissions(io, usr_path, .fromMode(0o2755), .{});
    const local_path = try root.rootJoin("usr/local");
    defer allocator.free(local_path);
    try std.Io.Dir.cwd().setFilePermissions(io, local_path, .fromMode(0o2755), .{});
    try createGuestLayout(allocator, io, root.root_path);
    try root.prepareExecutableDirectory();
    for ([_][]const u8{ "", "build", "usr/local/libexec", "usr/local/libexec/shelly" }) |relative| {
        const path = try root.rootJoin(relative);
        defer allocator.free(path);
        try expectMode(path, 0o755);
    }
    try expectMode(usr_path, 0o2755);
    try expectMode(local_path, 0o2755);
    try expectMode(root.operation_path, 0o700);
    try expectMode(std.fs.path.dirname(root.operation_path).?, 0o700);
    var source = try std.Io.Dir.cwd().openDir(io, root.source_path, .{});
    defer source.close(io);
    try expectStagedInput(source, "nested/reviewed.txt", "reviewed bytes\n", 0o660);
}

test "isolated configuration permissions survive restrictive umasks and replacement" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const parent = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(parent);
    var root = try permissionTestRoot(parent);
    defer root.deinit();
    var directory = try std.Io.Dir.cwd().openDir(io, root.root_path, .{});
    defer directory.close(io);
    try directory.createDirPath(io, "etc");
    const configuration = "[sandbox]\nenabled = false\n";
    try root.writeBuildConfiguration(configuration);
    try expectStagedInput(directory, "etc/shellybuild.conf", configuration, 0o644);
    try directory.setFilePermissions(io, "etc/shellybuild.conf", .fromMode(0o600), .{});
    const replacement = "[build]\ncheck = false\n";
    try root.writeBuildConfiguration(replacement);
    try expectStagedInput(directory, "etc/shellybuild.conf", replacement, 0o644);
}

test "isolated public source key bundle is readable under restrictive umasks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(path);
    var unused: [0]u8 = .{};
    var root: Root = .{
        .allocator = allocator,
        .io = io,
        .operation_path = &unused,
        .root_path = path,
        .source_path = &unused,
        .artifact_path = &unused,
    };
    try temporary.dir.createDirPath(io, "usr/local/libexec/shelly");
    const keys = @embedFile("fixtures/source-pgp/public.asc");
    try root.stageSourcePgpKeys(keys);
    try expectStagedInput(temporary.dir, source_keys_relative, keys, 0o644);
}

test "artifact export accepts package archives but not detached signatures" {
    try std.testing.expect(isPackageArtifact("demo-1-1-any.pkg.tar.zst"));
    try std.testing.expect(!isPackageArtifact("demo-1-1-any.pkg.tar.zst.sig"));
    try std.testing.expect(!isPackageArtifact("build.log"));
}

test "artifact export returns validated package names and exact final absolute paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(io, "guest");
    try temporary.dir.createDirPath(io, "destination");
    try temporary.dir.writeFile(io, .{
        .sub_path = "guest/demo-1-1-any.pkg.tar.zst",
        .data = "archive bytes",
    });
    const root_path = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_path);
    const artifact_path = try temporary.dir.realPathFileAlloc(io, "guest", allocator);
    defer allocator.free(artifact_path);
    const destination = try temporary.dir.realPathFileAlloc(io, "destination", allocator);
    defer allocator.free(destination);
    var root: Root = .{
        .allocator = allocator,
        .io = io,
        .operation_path = root_path,
        .root_path = root_path,
        .source_path = root_path,
        .artifact_path = artifact_path,
    };
    const validated = [_]ValidatedArtifact{.{
        .package_name = @constCast("demo"),
        .filename = @constCast("demo-1-1-any.pkg.tar.zst"),
    }};
    const exported = try root.exportArtifacts(
        destination,
        &validated,
        false,
        @intCast(std.os.linux.geteuid()),
        @intCast(std.os.linux.getegid()),
    );
    defer deinitExportedArtifacts(allocator, exported);
    try std.testing.expectEqual(@as(usize, 1), exported.len);
    try std.testing.expectEqualStrings("demo", exported[0].package_name);
    const expected = try std.fs.path.join(allocator, &.{ destination, "demo-1-1-any.pkg.tar.zst" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, exported[0].path);
    const contents = try temporary.dir.readFileAlloc(
        io,
        "destination/demo-1-1-any.pkg.tar.zst",
        allocator,
        .limited(1024),
    );
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("archive bytes", contents);
}

test "failed or cancelled isolated roots remove their complete operation directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(io, "operation/root/build/artifacts");
    const operation_path = try temporary.dir.realPathFileAlloc(io, "operation", allocator);
    const root_path = try temporary.dir.realPathFileAlloc(io, "operation/root", allocator);
    const source_path = try std.fs.path.join(allocator, &.{ root_path, "build/source" });
    const artifact_path = try temporary.dir.realPathFileAlloc(io, "operation/root/build/artifacts", allocator);
    var root: Root = .{
        .allocator = allocator,
        .io = io,
        .operation_path = operation_path,
        .root_path = root_path,
        .source_path = source_path,
        .artifact_path = artifact_path,
        .succeeded = false,
    };
    root.deinit();
    try std.testing.expectError(
        error.FileNotFound,
        temporary.dir.access(io, "operation", .{}),
    );
}

test "shellystrap forwards the selected native configuration and keyring" {
    const args = try shellystrapArgumentsWithConfig(std.testing.allocator, "/usr/bin/shelly", "/target", &.{}, "/custom/shelly.conf", "/custom/gnupg");
    defer std.testing.allocator.free(args);
    try std.testing.expect(containsArgument(args, "/custom/shelly.conf"));
    try std.testing.expect(containsArgument(args, "/custom/gnupg"));
    try std.testing.expect(!containsArgument(args, PackageManager.paths.config_file));
}
