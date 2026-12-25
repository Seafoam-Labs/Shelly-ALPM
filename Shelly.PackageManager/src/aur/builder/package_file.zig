//! Package assembly: tidy/strip handling, .PKGINFO/.BUILDINFO writers,
//! install-script and changelog placement, archive creation, and signing.

const std = @import("std");
const diagnostics = @import("diagnostics");
const archive = @import("archive");
const process_runner = @import("../builder.zig");
const install_script = @import("../../pkgbuild/install_script.zig");
const pkgbuild_review = @import("pkgbuild_review.zig");
const package_signer = @import("../../shared/package_signer.zig");
const package_options = @import("package_options");
const metadata = @import("metadata.zig");
const virtual_ownership = @import("virtual_ownership.zig");
const package_permissions = @import("package_permissions.zig");
const steps = @import("steps.zig");
const soname = @import("soname.zig");
const PackageManager = @import("../../alpm/manager.zig").Manager;
const package_types = @import("../../alpm/types.zig");
const PackageBuilder = @import("builder.zig").PackageBuilder;
const BuildArtifact = @import("builder.zig").BuildArtifact;
const PackageBuild = @import("../../pkgbuild/pkgbuild_parser.zig").Pkgbuild;

pub fn preparePackageDirectory(self: *PackageBuilder, package_build: *const PackageBuild) !void {
    const package_name = package_build.pkg_name orelse return error.MissingPackageName;
    self.failure_location = .{ .package_name = package_name, .step_name = "package-cleanup" };
    const pkgdir = try std.fs.path.join(
        self.allocator,
        &.{ self.options.work_directory, "pkg", package_name },
    );
    defer self.allocator.free(pkgdir);
    var parent = try openPackageParent(self);
    defer parent.close(self.io);
    package_permissions.removeTree(self.allocator, self.io, parent, package_name) catch |err| {
        if (err == error.Cancelled) return err;
        reportPackageAccessError(self, "cleaning package directory", pkgdir, err);
        steps.reportUnwritableBuildDirectory(self, pkgdir);
        return error.BuildDirectoryNotWritable;
    };
    parent.createDir(self.io, package_name, .default_dir) catch {
        steps.reportUnwritableBuildDirectory(self, pkgdir);
        return error.BuildDirectoryNotWritable;
    };
}

pub fn cleanPackageTree(self: *PackageBuilder) !void {
    var work = try std.Io.Dir.cwd().openDir(self.io, self.options.work_directory, .{ .follow_symlinks = false });
    defer work.close(self.io);
    try package_permissions.removeTree(self.allocator, self.io, work, "pkg");
}

fn openPackageParent(self: *PackageBuilder) !std.Io.Dir {
    var work = try std.Io.Dir.cwd().openDir(self.io, self.options.work_directory, .{ .follow_symlinks = false });
    defer work.close(self.io);
    work.createDir(self.io, "pkg", .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return work.openDir(self.io, "pkg", .{ .follow_symlinks = false });
}

fn reportPackageAccessError(self: *PackageBuilder, phase: []const u8, path: []const u8, err: anyerror) void {
    const message = std.fmt.allocPrint(self.allocator, "Error {s} at {f}: {s}", .{
        phase, diagnostics.safe(path), @errorName(err),
    }) catch return;
    defer self.allocator.free(message);
    if (self.active_log) |log| log.writeRecord("error", message) catch {};
    if (self.active_operation) |operation|
        operation.reportError(err, message, "build", null, false);
}

/// Applies the small, content-affecting subset of makepkg's tidy phase
/// currently modeled by Shelly. PKGBUILD options override shellybuild.conf
/// options using the same `option`/`!option` convention as makepkg.
fn tidyPackage(self: *PackageBuilder, package_build: *const PackageBuild, pkgdir: []const u8) !void {
    const effective = try metadata.effectivePackageOptions(
        self.allocator,
        self.shellybuild_config.package.options,
        package_build.options orelse &.{},
    );
    defer metadata.freeOwnedStrings(self.allocator, effective);
    if (metadata.optionEnabled(effective, "purge")) {
        var directory = try std.Io.Dir.cwd().openDir(self.io, pkgdir, .{
            .iterate = true,
            .follow_symlinks = false,
        });
        defer directory.close(self.io);
        try purgePackageDirectory(self, directory, "");
    }
    if (!metadata.optionEnabled(effective, "strip")) return;

    var directory = try std.Io.Dir.cwd().openDir(self.io, pkgdir, .{ .iterate = true });
    defer directory.close(self.io);
    var walker = try directory.walk(self.allocator);
    defer walker.deinit();
    while (try walker.next(self.io)) |entry| {
        if (entry.kind != .file) continue;
        if (self.active_operation) |operation| try operation.checkCancelled();
        const stat = try entry.dir.statFile(self.io, entry.basename, .{ .follow_symlinks = false });
        if (stat.permissions.toMode() & 0o200 == 0) continue;

        const path = try std.fs.path.join(self.allocator, &.{ pkgdir, entry.path });
        defer self.allocator.free(path);
        const kind = try stripKind(self.io, path);
        const flags = switch (kind orelse continue) {
            .binary => self.shellybuild_config.package.strip_binaries,
            .shared => self.shellybuild_config.package.strip_shared,
            .static => self.shellybuild_config.package.strip_static,
        };
        // Keep strip's output outside the payload tree. A failed strip may
        // leave partial output, and bundled binaries may target another CPU.
        var random_suffix: [16]u8 = undefined;
        self.io.random(&random_suffix);
        const temporary_directory = try std.fmt.allocPrint(
            self.allocator,
            "{s}/.shelly-strip-{s}",
            .{ self.options.work_directory, std.fmt.bytesToHex(random_suffix, .lower) },
        );
        defer self.allocator.free(temporary_directory);
        try std.Io.Dir.cwd().createDir(self.io, temporary_directory, .fromMode(0o700));
        defer std.Io.Dir.cwd().deleteTree(self.io, temporary_directory) catch {};
        const output_path = try std.fs.path.join(self.allocator, &.{ temporary_directory, "output" });
        defer self.allocator.free(output_path);

        var command: std.ArrayList([]const u8) = .empty;
        defer command.deinit(self.allocator);
        try command.append(self.allocator, "strip");
        for (flags) |flag| try command.append(self.allocator, flag);
        try command.appendSlice(self.allocator, &.{ "-o", output_path, "--" });
        try command.append(self.allocator, path);
        var result = try process_runner.runWithBuildEnvironment(
            self.allocator,
            self.io,
            self.environ,
            command.items,
            null,
            60,
        );
        defer result.deinit(self.allocator);
        if (self.active_operation) |operation| try operation.checkCancelled();
        if (result.exit_code != 0) {
            const warning = try std.fmt.allocPrint(
                self.allocator,
                "Could not strip {0f}; keeping the original file. Review the strip output in the build details.\n\nTechnical details: {1d}; {2f}",
                .{ diagnostics.safe(entry.path), result.exit_code, diagnostics.safe(std.mem.trimEnd(u8, result.stderr, "\r\n")) },
            );
            defer self.allocator.free(warning);
            if (self.active_operation) |operation| {
                var context = steps.StepStreamContext{
                    .operation = operation,
                    .package_name = package_build.pkg_name orelse "",
                    .log = self.active_log,
                };
                steps.forwardStepLine(&context, .stderr, warning);
            } else if (self.active_log) |log| {
                log.writeStream(.stderr, warning);
            }
            if (self.active_log) |log| try log.ensureHealthy();
            continue;
        }

        // Write through the existing inode, as makepkg does, so hardlinks and
        // ownership survive. Only successful strip output reaches the payload.
        var output = try std.Io.Dir.cwd().openFile(self.io, output_path, .{});
        defer output.close(self.io);
        var original = try entry.dir.openFile(self.io, entry.basename, .{ .mode = .write_only });
        defer original.close(self.io);
        var buffer: [64 * 1024]u8 = undefined;
        var offset: u64 = 0;
        while (true) {
            const amount = try output.readPositionalAll(self.io, &buffer, offset);
            if (amount == 0) break;
            try original.writePositionalAll(self.io, buffer[0..amount], offset);
            offset += amount;
        }
        try original.setLength(self.io, offset);
        try original.setPermissions(self.io, stat.permissions);
    }
}

/// Standard makepkg PURGE_TARGETS: path targets are package-root relative,
/// while .packlist and *.pod match non-directory basenames at any depth.
/// Open each directory component without following symlinks, and unlink only
/// basenames relative to its handle so a package link cannot redirect cleanup.
fn purgePackageDirectory(self: *PackageBuilder, directory: std.Io.Dir, relative_path: []const u8) !void {
    var iterator = directory.iterate();
    while (try iterator.next(self.io)) |entry| {
        if (self.active_operation) |operation| try operation.checkCancelled();
        const path = try std.fs.path.join(self.allocator, &.{ relative_path, entry.name });
        defer self.allocator.free(path);
        if (entry.kind == .directory) {
            var child = try directory.openDir(self.io, entry.name, .{
                .iterate = true,
                .follow_symlinks = false,
            });
            defer child.close(self.io);
            try purgePackageDirectory(self, child, path);
        } else if (std.mem.eql(u8, path, "usr/info/dir") or
            std.mem.eql(u8, path, "usr/share/info/dir") or
            std.mem.eql(u8, entry.name, ".packlist") or
            std.mem.endsWith(u8, entry.name, ".pod"))
        {
            try directory.deleteFile(self.io, entry.name);
        }
    }
}

pub fn assemblePackage(self: *PackageBuilder, package_build: *const PackageBuild) !BuildArtifact {
    const package_name = package_build.pkg_name orelse return error.MissingPackageName;
    self.failure_location = .{ .package_name = package_name, .step_name = "package-assembly" };
    try steps.logPhase(self, "package-assembly");
    const full_version = try package_build.get_full_version(self.allocator);
    defer self.allocator.free(full_version);
    if (full_version.len == 0) return error.MissingPackageVersion;

    const package_arch = packageArchitecture(self, package_build);
    const pkgdir = try std.fs.path.join(
        self.allocator,
        &.{ self.options.work_directory, "pkg", package_name },
    );
    defer self.allocator.free(pkgdir);

    var parent = try openPackageParent(self);
    defer parent.close(self.io);
    var access: package_permissions.Access = .{ .allocator = self.allocator, .io = self.io, .operation = self.active_operation, .include_files = true };
    defer {
        access.restore() catch |err| reportPackageAccessError(self, "restoring package permissions", pkgdir, err);
        access.deinit();
    }
    access.prepare(parent, package_name) catch |err| {
        const failed_path = std.fs.path.join(self.allocator, &.{ pkgdir, access.failure_path orelse "" }) catch null;
        defer if (failed_path) |path| self.allocator.free(path);
        reportPackageAccessError(self, "preparing package permissions", failed_path orelse pkgdir, err);
        return err;
    };
    if (self.active_operation) |operation| try operation.checkCancelled();

    if (self.virtual_ownership_tracker) |*tracker| {
        if (try tracker.retainedDevicePath(self.io, pkgdir)) |path| {
            defer self.allocator.free(path);
            const message = try std.fmt.allocPrint(self.allocator, "Cannot package {f}: a temporary mknod placeholder remains. Device nodes in finished packages are unsupported; remove the temporary node in package().", .{diagnostics.safe(path)});
            defer self.allocator.free(message);
            if (self.active_log) |log| try log.writeRecord("error", message);
            if (self.active_operation) |operation|
                operation.reportError(error.PrivilegedPackageOperationUnsupported, message, "build", null, false);
            return error.PrivilegedPackageOperationUnsupported;
        }
    }

    // Resolve inode-attached ownership before tidy tools such as `strip` can
    // replace a file behind the same final package path.
    var owned_virtual_metadata: ?virtual_ownership.OwnedMetadata = if (self.virtual_ownership_tracker) |*tracker|
        if (tracker.hasNonDefaultOwnership())
            try tracker.buildMetadata(self.io, pkgdir)
        else
            null
    else
        null;
    defer if (owned_virtual_metadata) |*owned| owned.deinit();
    var virtual_metadata: archive.VirtualMetadata = if (owned_virtual_metadata) |*owned| owned.view() else .{};
    virtual_metadata.mode_overrides = access.modes.items;

    try tidyPackage(self, package_build, pkgdir);

    var pkgdir_handle = try std.Io.Dir.cwd().openDir(self.io, pkgdir, .{ .iterate = true });
    defer pkgdir_handle.close(self.io);

    const payload_size = try directorySize(self.allocator, self.io, pkgdir_handle);
    const build_date = self.source_date_epoch orelse return error.MissingSourceDateEpoch;
    try writePackageInfo(self, package_build, pkgdir_handle, full_version, package_arch, payload_size, build_date);
    try writeBuildInfo(self, package_build, pkgdir_handle, full_version, package_arch, build_date);
    if (package_build.install_file) |install_file| {
        const reviewed_script = findInstallScript(self, install_file) orelse return error.MissingInstallFile;
        try writeMetadataFile(pkgdir_handle, self.io, ".INSTALL", reviewed_script.contents);
    } else {
        try deleteFileIgnoreMissing(pkgdir_handle, self.io, ".INSTALL");
    }
    if (package_build.changelog_file) |changelog_file| {
        const reviewed_file = findReviewedFile(self, changelog_file) orelse return error.MissingChangelogFile;
        try writeMetadataFile(pkgdir_handle, self.io, ".CHANGELOG", reviewed_file.contents);
    } else {
        try deleteFileIgnoreMissing(pkgdir_handle, self.io, ".CHANGELOG");
    }

    const mtree_path = try std.fs.path.join(self.allocator, &.{ pkgdir, ".MTREE" });
    defer self.allocator.free(mtree_path);
    try deleteFileIgnoreMissing(pkgdir_handle, self.io, ".MTREE");
    try archive.writeMtreeWithMetadata(self.allocator, self.io, pkgdir, mtree_path, virtual_metadata);
    var mtree_file = try pkgdir_handle.openFile(self.io, ".MTREE", .{});
    defer mtree_file.close(self.io);
    try mtree_file.setPermissions(self.io, .fromMode(0o644));

    try std.Io.Dir.cwd().createDirPath(self.io, self.options.package_destination);
    const file_name = try std.fmt.allocPrint(
        self.allocator,
        "{s}-{s}-{s}{s}",
        .{ package_name, full_version, package_arch, self.shellybuild_config.package.extension },
    );
    defer self.allocator.free(file_name);
    const output_path = try std.fs.path.joinZ(
        self.allocator,
        &.{ self.options.package_destination, file_name },
    );
    errdefer self.allocator.free(output_path);
    if (!self.options.overwrite) {
        if (std.Io.Dir.cwd().access(self.io, output_path, .{})) |_| {
            return error.AlreadyBuilt;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    var random_suffix: [8]u8 = undefined;
    self.io.random(&random_suffix);
    const suffix = std.fmt.bytesToHex(random_suffix, .lower);
    const temporary_path = try std.fmt.allocPrint(
        self.allocator,
        "{s}/.shelly-{s}-{s}",
        .{ self.options.package_destination, suffix, file_name },
    );
    defer self.allocator.free(temporary_path);
    errdefer std.Io.Dir.cwd().deleteFile(self.io, temporary_path) catch {};

    {
        var writer = try archive.Writer.initWithOptions(self.allocator, self.io, temporary_path, virtual_metadata, .{
            .compression_level = self.shellybuild_config.package.compression_level,
        });
        defer writer.deinit();
        try writer.addDirectory(pkgdir);
        try writer.finish();
    }

    // Restore before publishing any artifact, and also on every early return.
    try access.restore();

    var temporary_signature_path: ?[]u8 = null;
    defer if (temporary_signature_path) |path| self.allocator.free(path);
    errdefer if (temporary_signature_path) |path| {
        std.Io.Dir.cwd().deleteFile(self.io, path) catch {};
    };
    if (self.options.sign) {
        try steps.logPhase(self, "signing");
        temporary_signature_path = try std.fmt.allocPrint(
            self.allocator,
            "{s}.sig",
            .{temporary_path},
        );
        try signPackageArchive(self, temporary_path, temporary_signature_path.?);
    }

    try std.Io.Dir.cwd().rename(temporary_path, std.Io.Dir.cwd(), output_path, self.io);
    errdefer if (self.options.sign) {
        std.Io.Dir.cwd().deleteFile(self.io, output_path) catch {};
    };
    if (self.options.sign) {
        const output_signature_path = try std.fmt.allocPrint(
            self.allocator,
            "{s}.sig",
            .{output_path},
        );
        defer self.allocator.free(output_signature_path);
        errdefer std.Io.Dir.cwd().deleteFile(self.io, output_signature_path) catch {};
        try std.Io.Dir.cwd().rename(
            temporary_signature_path.?,
            std.Io.Dir.cwd(),
            output_signature_path,
            self.io,
        );
    }

    const owned_name = try self.allocator.dupe(u8, package_name);
    errdefer self.allocator.free(owned_name);
    return .{ .path = output_path, .package_name = owned_name };
}

fn signPackageArchive(
    self: *PackageBuilder,
    payload_path: []const u8,
    signature_path: []const u8,
) !void {
    const signer = package_signer.Signer{
        .allocator = self.allocator,
        .io = self.io,
        .environ = self.environ,
        .gnupg_home = self.options.sign_gnupg_home,
    };
    try signer.signDetached(payload_path, signature_path, self.options.sign_key);
}

/// Removes a published archive together with its detached signature, if
/// one exists, so rollbacks never leave orphaned signature files.
pub fn removePublishedArtifact(self: *PackageBuilder, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(self.io, path) catch {};
    const signature_path = std.fmt.allocPrint(self.allocator, "{s}.sig", .{path}) catch return;
    defer self.allocator.free(signature_path);
    std.Io.Dir.cwd().deleteFile(self.io, signature_path) catch {};
}

fn findInstallScript(self: *const PackageBuilder, file_name: []const u8) ?*const install_script.Script {
    for (self.options.install_scripts) |*script| {
        if (std.mem.eql(u8, script.file_name, file_name)) return script;
    }
    return null;
}

pub fn installScriptsMatch(
    self: *const PackageBuilder,
    current_scripts: []const install_script.Script,
) bool {
    if (self.options.install_scripts.len != current_scripts.len) return false;
    for (current_scripts) |current| {
        const reviewed = findInstallScript(self, current.file_name) orelse return false;
        if (!std.mem.eql(u8, reviewed.contents, current.contents)) return false;
    }
    return true;
}

fn findReviewedFile(
    self: *const PackageBuilder,
    file_name: []const u8,
) ?*const pkgbuild_review.ReviewedFile {
    for (self.options.reviewed_files) |*file| {
        if (std.mem.eql(u8, file.name, file_name)) return file;
    }
    return null;
}

pub fn reviewedFilesMatch(
    self: *const PackageBuilder,
    current_files: []const pkgbuild_review.ReviewedFile,
) bool {
    if (self.options.reviewed_files.len != current_files.len) return false;
    for (current_files) |current| {
        const reviewed = findReviewedFile(self, current.name) orelse return false;
        if (!std.mem.eql(u8, reviewed.contents, current.contents)) return false;
        if (reviewed.permissions != current.permissions) return false;
    }
    return true;
}

fn packageArchitecture(self: *const PackageBuilder, package_build: *const PackageBuild) []const u8 {
    if (package_build.arch) |architectures| {
        for (architectures) |architecture| {
            if (std.mem.eql(u8, architecture, "any")) return "any";
        }
    }
    // PACKAGECARCH equivalent: only the artifact is relabelled; the PKGBUILD
    // was evaluated and checked against build.carch.
    return self.shellybuild_config.packageCarch();
}

pub fn packageSupportsArchitecture(
    self: *const PackageBuilder,
    package_build: *const PackageBuild,
) bool {
    const architectures = package_build.arch orelse return true;
    if (architectures.len == 0) return true;
    for (architectures) |architecture| {
        if (std.mem.eql(u8, architecture, "any") or
            std.mem.eql(u8, architecture, self.shellybuild_config.build.carch)) return true;
    }
    return false;
}

fn writePackageInfo(
    self: *PackageBuilder,
    package_build: *const PackageBuild,
    pkgdir: std.Io.Dir,
    full_version: []const u8,
    package_arch: []const u8,
    payload_size: u64,
    build_date: i64,
) !void {
    const package_name = package_build.pkg_name orelse return error.MissingPackageName;
    const package_base = package_build.variables.get("pkgbase") orelse package_name;

    var output: std.Io.Writer.Allocating = .init(self.allocator);
    defer output.deinit();
    const writer = &output.writer;
    try writeKeyValue(self, writer, "pkgname", package_name);
    try writeKeyValue(self, writer, "pkgbase", package_base);
    try writeKeyValue(self, writer, "xdata", if (package_build.is_split) "pkgtype=split" else "pkgtype=pkg");
    try writeKeyValues(self, writer, "xdata", package_build.xdata);
    const migration = @import("Shelly_Rlpm").Migration;
    if (package_build.shelly_migrate) |declarations| {
        try migration.validateDeclarations(self.allocator, declarations);
        for (declarations) |declaration| {
            const value = try std.fmt.allocPrint(self.allocator, "{s}={s}", .{ migration.metadata_key, declaration });
            defer self.allocator.free(value);
            try writeKeyValue(self, writer, "xdata", value);
        }
    }
    try writeKeyValue(self, writer, "pkgver", full_version);
    if (package_build.pkg_desc) |value| try writeDescription(writer, value);
    if (package_build.url) |value| try writeKeyValue(self, writer, "url", value);
    try writer.print("builddate = {d}\n", .{build_date});
    try writeKeyValue(self, writer, "packager", self.shellybuild_config.package.packager);
    try writer.print("size = {d}\n", .{payload_size});
    try writeKeyValue(self, writer, "arch", package_arch);
    try writeKeyValues(self, writer, "license", package_build.license);
    try writeKeyValues(self, writer, "replaces", package_build.replaces);
    try writeKeyValues(self, writer, "group", package_build.groups);
    try writeKeyValues(self, writer, "conflict", package_build.conflicts);
    // Version bare *.so entries from the packaged payload when writing
    // .PKGINFO, as makepkg's libprovides/libdepends step does (see soname.zig).
    const expanded_provides = try soname.expandProvides(self, package_name, pkgdir, package_build.provides);
    defer if (expanded_provides) |entries| soname.freeEntries(self.allocator, entries);
    const expanded_depends = try soname.expandDepends(self, package_name, pkgdir, package_build.depends);
    defer if (expanded_depends) |entries| soname.freeEntries(self.allocator, entries);
    try writeKeyValues(self, writer, "provides", expanded_provides orelse package_build.provides);
    try writeKeyValues(self, writer, "backup", package_build.backup);
    try writeKeyValues(self, writer, "depend", expanded_depends orelse package_build.depends);
    try writeKeyValues(self, writer, "optdepend", package_build.opt_depends);
    try writeKeyValues(self, writer, "makedepend", package_build.make_depends);
    try writeKeyValues(self, writer, "checkdepend", package_build.check_depends);
    try writeMetadataFile(pkgdir, self.io, ".PKGINFO", output.written());
}

fn writeBuildInfo(
    self: *PackageBuilder,
    package_build: *const PackageBuild,
    pkgdir: std.Io.Dir,
    full_version: []const u8,
    package_arch: []const u8,
    build_date: i64,
) !void {
    const package_name = package_build.pkg_name orelse return error.MissingPackageName;
    const package_base = package_build.variables.get("pkgbase") orelse package_name;

    var output: std.Io.Writer.Allocating = .init(self.allocator);
    defer output.deinit();
    const writer = &output.writer;
    try writeKeyValue(self, writer, "format", "2");
    try writeKeyValue(self, writer, "pkgname", package_name);
    try writeKeyValue(self, writer, "pkgbase", package_base);
    try writeKeyValue(self, writer, "pkgver", full_version);
    try writeKeyValue(self, writer, "pkgarch", package_arch);
    const pkgbuild_digest = self.options.pkgbuild_sha256sum orelse
        return error.MissingPkgbuildDigest;
    const pkgbuild_digest_hex = std.fmt.bytesToHex(pkgbuild_digest, .lower);
    try writeKeyValue(self, writer, "pkgbuild_sha256sum", &pkgbuild_digest_hex);
    try writeKeyValue(self, writer, "packager", self.shellybuild_config.package.packager);
    try writer.print("builddate = {d}\n", .{build_date});
    try writeKeyValue(self, writer, "builddir", self.options.work_directory);
    try writeKeyValue(
        self,
        writer,
        "startdir",
        if (self.options.pkgbuild_path) |path|
            std.fs.path.dirname(path) orelse self.options.start_directory
        else
            self.options.start_directory,
    );
    try writeKeyValue(self, writer, "buildtool", "shelly");
    try writeKeyValue(self, writer, "buildtoolver", package_options.version);

    try writeKeyValue(self, writer, "buildenv", if (self.options.run_check) "check" else "!check");
    try writeKeyValue(self, writer, "buildenv", if (self.shellybuild_config.build.ccache) "ccache" else "!ccache");
    try writeKeyValue(self, writer, "buildenv", if (self.shellybuild_config.build.distcc) "distcc" else "!distcc");

    const effective_options = try metadata.effectivePackageOptions(
        self.allocator,
        self.shellybuild_config.package.options,
        package_build.options orelse &.{},
    );
    defer metadata.freeOwnedStrings(self.allocator, effective_options);
    for (effective_options) |value| try writeKeyValue(self, writer, "options", value);

    if (self.options.installed_packages) |installed| {
        for (installed) |value| try writeKeyValue(self, writer, "installed", value);
    } else {
        const installed = try collectInstalledPackages(self.allocator, self.environ, self.options.native_database);
        defer metadata.freeOwnedStrings(self.allocator, installed);
        for (installed) |value| try writeKeyValue(self, writer, "installed", value);
    }
    try writeMetadataFile(pkgdir, self.io, ".BUILDINFO", output.written());
}

const StripKind = enum { binary, shared, static };

fn stripKind(io: std.Io, path: []const u8) !?StripKind {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var header: [20]u8 = undefined;
    const amount = try file.readPositionalAll(io, &header, 0);
    if (amount >= 8 and std.mem.eql(u8, header[0..8], "!<arch>\n")) return .static;
    if (amount < header.len or !std.mem.eql(u8, header[0..4], "\x7fELF")) return null;
    const elf_type: u16 = switch (header[5]) {
        1 => std.mem.readInt(u16, header[16..18], .little),
        2 => std.mem.readInt(u16, header[16..18], .big),
        else => return null,
    };
    return switch (elf_type) {
        1 => if (std.mem.endsWith(u8, path, ".o")) .static else if (std.mem.endsWith(u8, path, ".ko")) .shared else null,
        2 => .binary,
        3 => .shared,
        else => null,
    };
}

fn collectInstalledPackages(
    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    database: @import("builder.zig").BuildDatabase,
) ![][]u8 {
    const manager = try PackageManager.init(allocator, environ, database.initOptions());
    defer manager.deinit();
    const packages = try manager.get_installed_packages();
    defer package_types.OwnedPackage.deinitSlice(allocator, packages);
    var installed: std.ArrayList([]u8) = .empty;
    errdefer {
        for (installed.items) |value| allocator.free(value);
        installed.deinit(allocator);
    }
    for (packages) |package| {
        const name = package.name_value;
        const version = package.version_value;
        const architecture = package.architecture_value orelse continue;
        try installed.append(
            allocator,
            try std.fmt.allocPrint(allocator, "{s}-{s}-{s}", .{ name, version, architecture }),
        );
    }
    std.mem.sort([]u8, installed.items, {}, struct {
        fn before(_: void, left: []u8, right: []u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.before);
    return installed.toOwnedSlice(allocator);
}

fn directorySize(
    allocator: std.mem.Allocator,
    io: std.Io,
    directory: std.Io.Dir,
) !u64 {
    var walker = try directory.walk(allocator);
    defer walker.deinit();

    var size: u64 = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.path, ".PKGINFO") or
            std.mem.eql(u8, entry.path, ".BUILDINFO") or
            std.mem.eql(u8, entry.path, ".MTREE") or
            std.mem.eql(u8, entry.path, ".INSTALL")) continue;
        const stat = try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false });
        size = std.math.add(u64, size, stat.size) catch return error.PackageTooLarge;
    }
    return size;
}

fn writeMetadataFile(
    directory: std.Io.Dir,
    io: std.Io,
    name: []const u8,
    contents: []const u8,
) !void {
    try deleteFileIgnoreMissing(directory, io, name);
    try directory.writeFile(io, .{
        .sub_path = name,
        .data = contents,
        .flags = .{ .permissions = .fromMode(0o644) },
    });
}

fn deleteFileIgnoreMissing(directory: std.Io.Dir, io: std.Io, name: []const u8) !void {
    directory.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn writeKeyValue(self: *PackageBuilder, writer: *std.Io.Writer, key: []const u8, value: []const u8) !void {
    if (value.len == 0) return;
    if (std.mem.indexOfScalar(u8, value, '\n') != null) {
        self.failure_location.rejected_field = key;
        return error.InvalidPackageMetadata;
    }
    try writer.print("{s} = {s}\n", .{ key, value });
}

/// makepkg collapses whitespace runs in pkgdesc to one space and trims the
/// ends, so a description wrapped over several lines remains a single field.
fn writeDescription(writer: *std.Io.Writer, value: []const u8) !void {
    var words = std.mem.tokenizeAny(u8, value, &std.ascii.whitespace);
    const first = words.next() orelse return;
    try writer.print("pkgdesc = {s}", .{first});
    while (words.next()) |word| try writer.print(" {s}", .{word});
    try writer.writeByte('\n');
}

fn writeKeyValues(
    self: *PackageBuilder,
    writer: *std.Io.Writer,
    key: []const u8,
    values: ?[][]const u8,
) !void {
    for (values orelse return) |value| try writeKeyValue(self, writer, key, value);
}

test "BUILDINFO reads selected configuration and database overrides" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(t.io, ".", allocator);
    try temporary.dir.createDirPath(t.io, "selected/local/example-2.0-1");
    try temporary.dir.createDirPath(t.io, "override/local");
    for ([_][]const u8{ "selected", "override" }) |name| {
        const version_file = try std.fmt.allocPrint(allocator, "{s}/local/ALPM_DB_VERSION", .{name});
        try temporary.dir.writeFile(t.io, .{ .sub_path = version_file, .data = "9\n" });
    }
    try temporary.dir.writeFile(t.io, .{
        .sub_path = "selected/local/example-2.0-1/desc",
        .data = "%NAME%\nexample\n\n%VERSION%\n2.0-1\n\n%ARCH%\nany\n\n%REASON%\n0\n\n%VALIDATION%\nnone\n\n",
    });
    try temporary.dir.writeFile(t.io, .{ .sub_path = "selected/local/example-2.0-1/files", .data = "%FILES%\n\n" });
    const config = try std.fmt.allocPrint(allocator, "[options]\nDBPath = {s}/selected\nCacheDir = {s}/cache\nGPGDir = {s}/gnupg\nLogFile = {s}/shelly.log\n", .{ root, root, root, root });
    try temporary.dir.writeFile(t.io, .{ .sub_path = "shelly.conf", .data = config });
    const config_path = try std.fs.path.join(allocator, &.{ root, "shelly.conf" });
    const installed = try collectInstalledPackages(t.allocator, t.environ, .{ .backend = .rlpm, .config_path = config_path });
    defer metadata.freeOwnedStrings(t.allocator, installed);
    try t.expectEqual(@as(usize, 1), installed.len);
    try t.expectEqualStrings("example-2.0-1-any", installed[0]);
    const database_path = try std.fs.path.join(allocator, &.{ root, "override" });
    const overridden = try collectInstalledPackages(t.allocator, t.environ, .{ .backend = .rlpm, .config_path = config_path, .database_path = database_path, .root_directory = root });
    defer metadata.freeOwnedStrings(t.allocator, overridden);
    try t.expectEqual(@as(usize, 0), overridden.len);

    const active = try PackageManager.init(t.allocator, t.environ, .{
        .backend = .rlpm,
        .config_path = config_path,
        .database_path = database_path,
        .root_directory = root,
    });
    defer active.deinit();
    const selection = @import("builder.zig").BuildDatabase.fromManager(active, config_path);
    try t.expectEqual(PackageManager.Backend.rlpm, selection.backend.?);
    try t.expectEqualStrings(root, selection.root_directory.?);
    // A dependency appears after selecting the build database. The later
    // BUILDINFO read must see it without including packages from the other DB.
    try temporary.dir.createDirPath(t.io, "override/local/build-dep-1-1");
    try temporary.dir.writeFile(t.io, .{
        .sub_path = "override/local/build-dep-1-1/desc",
        .data = "%NAME%\nbuild-dep\n\n%VERSION%\n1-1\n\n%ARCH%\nany\n\n%REASON%\n1\n\n%VALIDATION%\nnone\n\n",
    });
    try temporary.dir.writeFile(t.io, .{ .sub_path = "override/local/build-dep-1-1/files", .data = "%FILES%\n\n" });
    const late = try collectInstalledPackages(t.allocator, t.environ, selection);
    defer metadata.freeOwnedStrings(t.allocator, late);
    try t.expectEqual(@as(usize, 1), late.len);
    try t.expectEqualStrings("build-dep-1-1-any", late[0]);

    // A guest chooses its own configuration; its metadata must not include
    // packages from the host configuration used for provisioning.
    const guest_config = try std.fmt.allocPrint(allocator, "[options]\nDBPath = {s}/override\nCacheDir = {s}/cache\nGPGDir = {s}/gnupg\nLogFile = {s}/guest.log\n", .{ root, root, root, root });
    try temporary.dir.writeFile(t.io, .{ .sub_path = "guest.conf", .data = guest_config });
    const guest_config_path = try std.fs.path.join(allocator, &.{ root, "guest.conf" });
    const guest = try collectInstalledPackages(t.allocator, t.environ, .{ .backend = .rlpm, .config_path = guest_config_path });
    defer metadata.freeOwnedStrings(t.allocator, guest);
    try t.expectEqual(@as(usize, 1), guest.len);
    try t.expectEqualStrings("build-dep-1-1-any", guest[0]);
}
