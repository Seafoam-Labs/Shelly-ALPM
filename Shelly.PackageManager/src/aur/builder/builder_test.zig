//! Tests for the AUR PackageBuilder (builder.zig).
//!
//! These tests describe the intended behavior of `PackageBuilder`. They are
//! wired into the module test block in src/root.zig and the aur-test filter
//! list in build.zig.
//!
//! `PackageBuilder.deinit` releases only the builder container. Its parsed
//! PKGBUILDs, requested names, and operation context are borrowed from the
//! caller and remain fixture-owned.

const std = @import("std");
const testing = std.testing;
const builtin = @import("builtin");
const package_options = @import("package_options");

const builder_mod = @import("builder.zig");
const PackageBuilder = builder_mod.PackageBuilder;
const process_runner = @import("../builder.zig");
const pkgbuild_mod = @import("../../pkgbuild/pkgbuild_parser.zig");
const install_script = @import("../../pkgbuild/install_script.zig");
const op_context = @import("operation_context");
const ShellyBuildConfiguration = @import("../shellybuild.zig").ShellyBuildConfiguration;
const archive = @import("archive");
const raw_alpm = @import("../../alpm/bindings.zig").libalpm.alpm;
const source_pgp_verifier = @import("../../shared/source_pgp_verifier.zig");
const source_spec = @import("source_spec.zig");

const source_pgp_fingerprint = "2E37DFCC9287C8A2F84B2519241A5B24548FAC70";
const source_pgp_public_key_base64 = "LS0tLS1CRUdJTiBQR1AgUFVCTElDIEtFWSBCTE9DSy0tLS0tCgptRE1FYW9OTXZ4WUpLd1lCQkFIYVJ3OEJBUWRBM0RFdFI5MXZLRU4zcXVsTmJBWVh2Z2EvRWl5K1VoQTMxeVBKCjcwZGlvbzIwTUZOb1pXeHNlU0JUYjNWeVkyVWdWR1Z6ZENBOGMyOTFjbU5sTFhSbGMzUkFaWGhoYlhCc1pTNXAKYm5aaGJHbGtQb2lRQkJNV0NnQTRGaUVFTGpmZnpKS0h5S0w0U3lVWkpCcGJKRlNQckhBRkFtcURUTDhDR3dNRgpDd2tJQndJR0ZRb0pDQXNDQkJZQ0F3RUNIZ0VDRjRBQUNna1FKQnBiSkZTUHJIQnJnUUVBbVFEdkNMNHZoc01CClgya3Y2V3ZFN1pMVzgyaUZQbkJaR2U1SXpDYWVvdUlCQVBMRC80M2RmbGlxZkVFTzFFZktJQVQ5SjV3cXdldmUKdFRBdXFvVGFRUXNLCj1jbzViCi0tLS0tRU5EIFBHUCBQVUJMSUMgS0VZIEJMT0NLLS0tLS0K";
const source_pgp_signature_base64 = "iHUEABYKAB0WIQQuN9/MkofIovhLJRkkGlskVI+scAUCaoNNkwAKCRAkGlskVI+scBdcAP91A7dSPdze1V9Nmg8WM8/fQ1ok2OdwBK5tSxyvKX4OeQEA16pbB6X6y/DarBoa3OaU5Up21xdPZL1g+3o2i1xztgM=";
const source_pgp_payload_gzip_base64 = "H4sIAAAAAAAAA0ssLclIzSvJTE4sSU1RKEiszMlPTOECACsbVvAWAAAA";
const signed_git_bundle_base64 = "IyB2MiBnaXQgYnVuZGxlCjljYWUwYTE2NWExZGQ2NjdjZWMxN2Y2ODQ4NjAxYWU5Y2EwZGQyMzIgcmVmcy9oZWFkcy9tYWluCgpQQUNLAAAAAgAAAAOdG3icrY/NboJAGEX38xTf3ljHgjAktekoE6RYKr+mSxgHpIAoDIo+fVObdNVl7+6exUmObIWAx0wnhCs8ybJUJSlXVEF2mGt4ync6T2ealvJEUwhKerlvWgj2oqquEDR9ywWEopPw1N3PWIpOvoghqY+VeCgO56Qqds8w1YlmGBgrBMZYxRjxpq4LKcV/uPJj3hU5jL+3YJbtwsbaQGBbLg0jn905AgTFKmJ08eHQBd7ante7xuStbDK7Oe/Xr35ZWlVXxvao4zRaJo3rTnPqLH36yxFw59ZSz1RHhuFvsa2YVlwPnIomji5X3XGWnwrzWX7AOulXtxV/z02D9b13wmtcTeIYQXY5qs4p3AaKFrYzm1nDlRheUF+iiS8onyOYY/+Wo58a5pp/taCsGGTfCvQFaluI2KMCeJwzNDAwMzFRKEiszMlPTGEoCGu5+pP98hNt39nJAtc8/aclPLsLAN9wDr22AXicSywtyUjNK8lMTixJTVEoSKzMyU9M4QIAZowIeN5X7vtMSMeGSu5llThgA/cTIihw";
const signing_pgp_fingerprint = "CE4814F7337B98A2527A32F8FCEBF9274CA93649";
const signing_pgp_secret_key_base64 = "LS0tLS1CRUdJTiBQR1AgUFJJVkFURSBLRVkgQkxPQ0stLS0tLQoKbEZnRWFvUGN4eFlKS3dZQkJBSGFSdzhCQVFkQUpqQVAyRXhlWFBrVDduZTM5R3dCSkhINlpXVkhnRzV0NGNRcApnWlYySENJQUFRRGtVbGVMZXp2U1JTdkdqVHRDclRjcFIxdUhrejVveWFSYWQyeGFRNzE1WkE0eHRFWlRhR1ZzCmJIa2dWR1Z6ZENCVGFXZHVhVzVuSUV0bGVTQW9kR1Z6ZEMxdmJteDVLU0E4YzJobGJHeDVMWE5wWjI0dGRHVnoKZEVCbGVHRnRjR3hsTG1sdWRtRnNhV1EraUpBRUV4WUtBRGdXSVFUT1NCVDNNM3VZb2xKNk12ajg2L2tuVEtrMgpTUVVDYW9QY3h3SWJBd1VMQ1FnSEFnWVZDZ2tJQ3dJRUZnSURBUUllQVFJWGdBQUtDUkQ4Ni9rblRLazJTVGhMCkFQNGhoblkrMW5zUUxRblpkN0Fqb3NlNkwrOHgzbFVJS3NOV2ZlNTVtT2dHZ1FFQWhWckorU2lvVnBLYVduVWwKTkNVU3NTUjVPeEwxV21xZE9QUVNzQ0lYQVFzPQo9WUZ2MgotLS0tLUVORCBQR1AgUFJJVkFURSBLRVkgQkxPQ0stLS0tLQo=";

const ErrorCapture = struct {
    count: usize = 0,

    fn handle(data: ?*anyopaque, event: op_context.Event) void {
        const self: *@This() = @ptrCast(@alignCast(data.?));
        switch (event) {
            .failure => self.count += 1,
            else => {},
        }
    }
};

const CompletionCapture = struct {
    completion: ?op_context.CompletionStatus = null,

    fn handle(data: ?*anyopaque, event: op_context.Event) void {
        const self: *@This() = @ptrCast(@alignCast(data.?));
        switch (event) {
            .completed => |completed| self.completion = completed.status,
            else => {},
        }
    }
};

const StreamCapture = struct {
    stdout_seen: std.atomic.Value(bool) = .init(false),
    stderr_seen: std.atomic.Value(bool) = .init(false),

    fn handle(data: ?*anyopaque, event: op_context.Event) void {
        const self: *@This() = @ptrCast(@alignCast(data.?));
        switch (event) {
            .status => |status| {
                if (std.mem.eql(u8, status.message, "log stdout marker"))
                    self.stdout_seen.store(true, .release);
                if (std.mem.eql(u8, status.message, "log stderr marker"))
                    self.stderr_seen.store(true, .release);
            },
            else => {},
        }
    }
};

const AcceptQuestions = struct {
    fn answer(_: ?*anyopaque, _: op_context.Question) op_context.QuestionResponse {
        return .accepted;
    }
};

const Fixture = struct {
    builder: *PackageBuilder,
    package_builds: []pkgbuild_mod.Pkgbuild,
    requested_names: [][]const u8,
    operation_context: *op_context.OperationContext,
    config: *ShellyBuildConfiguration,
    // Sentinel-terminated: realPathFileAlloc allocates len+1 for the 0 byte,
    // and free() only releases the full allocation when the slice type still
    // carries the sentinel.
    build_dir: [:0]const u8,
    allocator: std.mem.Allocator,
    temporary: std.testing.TmpDir,
    short_gnupg_home: ?[:0]u8 = null,

    /// Parses `pkgbuild_content`, creates a per-test build directory, and
    /// constructs a PackageBuilder around them. The builder borrows parsed
    /// PKGBUILD data and requested names; the fixture owns and releases them.
    ///
    /// The build directory doubles as the parser's base directory so the
    /// makepkg built-ins ($startdir/$srcdir/$pkgdir) expand into it.
    /// `event_handler`, when provided, is subscribed to the operation context
    /// *before* the context is copied into the builder so the builder's copy
    /// (which dispatches during BuildPackage) sees the subscription.
    /// `selected_package_name` selects the split-package member whose
    /// package_<name>() step is extracted; pass null for single packages.
    fn create(
        allocator: std.mem.Allocator,
        pkgbuild_content: []const u8,
        event_handler: ?op_context.EventHandler,
        selected_package_name: ?[]const u8,
    ) !Fixture {
        const io = testing.io;

        var temporary = std.testing.tmpDir(.{});
        errdefer temporary.cleanup();
        const build_dir = try temporary.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(build_dir);
        // sources_prepared means the caller supplies makepkg's $srcdir.
        try temporary.dir.createDirPath(io, "src");

        var parser = pkgbuild_mod.PkgbuildParser{
            .allocator = allocator,
            .io = io,
            .selected_package_name = selected_package_name,
        };
        var info = try parser.parser_content(pkgbuild_content, build_dir);
        errdefer info.deinit(allocator);

        const operation_context = try allocator.create(op_context.OperationContext);
        errdefer allocator.destroy(operation_context);
        operation_context.* = op_context.OperationContext.init(allocator, io);
        errdefer operation_context.deinit();

        if (event_handler) |handler| {
            _ = try operation_context.subscribe(handler);
        }

        const config = try ShellyBuildConfiguration.initFromBuffers(allocator, null, null);
        errdefer config.deinit();

        const package_builds = try allocator.alloc(pkgbuild_mod.Pkgbuild, 1);
        errdefer allocator.free(package_builds);
        package_builds[0] = info;
        const requested_names = try allocator.alloc([]const u8, 1);
        errdefer allocator.free(requested_names);
        requested_names[0] = try allocator.dupe(u8, info.pkg_name orelse "");
        var pkgbuild_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(pkgbuild_content, &pkgbuild_digest, .{});
        const builder = try PackageBuilder.init(
            allocator,
            package_builds,
            operation_context,
            config.*,
            requested_names,
            .{
                .run_check = true,
                .overwrite = true,
                .clean_after_success = false,
                .skip_source_pgp_verification = true,
                .start_directory = build_dir,
                .work_directory = build_dir,
                .package_destination = build_dir,
                .source_destination = build_dir,
                .log_destination = build_dir,
                .sources_prepared = true,
                .reviewed_pkgbuild_digest = @as([std.crypto.hash.sha2.Sha256.digest_length]u8, @splat(0)),
                .pkgbuild_sha256sum = pkgbuild_digest,
                .installed_packages = &.{"base-1-1-any"},
            },
            testing.environ,
            io,
        );

        return .{
            .builder = builder,
            .package_builds = package_builds,
            .requested_names = requested_names,
            .operation_context = operation_context,
            .config = config,
            .build_dir = build_dir,
            .allocator = allocator,
            .temporary = temporary,
        };
    }

    fn createMany(
        allocator: std.mem.Allocator,
        pkgbuild_content: []const u8,
        requested: []const []const u8,
        event_handler: ?op_context.EventHandler,
    ) !Fixture {
        const io = testing.io;
        var temporary = std.testing.tmpDir(.{});
        errdefer temporary.cleanup();
        const build_dir = try temporary.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(build_dir);
        // sources_prepared means the caller supplies makepkg's $srcdir.
        try temporary.dir.createDirPath(io, "src");

        const package_builds = try allocator.alloc(pkgbuild_mod.Pkgbuild, requested.len);
        var parsed_count: usize = 0;
        errdefer {
            for (package_builds[0..parsed_count]) |*package_build| package_build.deinit(allocator);
            allocator.free(package_builds);
        }
        for (requested, package_builds) |requested_name, *package_build| {
            package_build.* = try (pkgbuild_mod.PkgbuildParser{
                .allocator = allocator,
                .io = io,
                .selected_package_name = requested_name,
            }).parser_content(pkgbuild_content, build_dir);
            parsed_count += 1;
        }

        const operation_context = try allocator.create(op_context.OperationContext);
        errdefer allocator.destroy(operation_context);
        operation_context.* = op_context.OperationContext.init(allocator, io);
        errdefer operation_context.deinit();
        if (event_handler) |handler| _ = try operation_context.subscribe(handler);
        const config = try ShellyBuildConfiguration.initFromBuffers(allocator, null, null);
        errdefer config.deinit();
        const requested_names = try allocator.alloc([]const u8, requested.len);
        var duped_names: usize = 0;
        errdefer {
            for (requested_names[0..duped_names]) |name| allocator.free(name);
            allocator.free(requested_names);
        }
        for (requested, requested_names) |name, *slot| {
            slot.* = try allocator.dupe(u8, name);
            duped_names += 1;
        }
        var pkgbuild_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(pkgbuild_content, &pkgbuild_digest, .{});
        const builder = try PackageBuilder.init(
            allocator,
            package_builds,
            operation_context,
            config.*,
            requested_names,
            .{
                .run_check = true,
                .overwrite = true,
                .clean_after_success = false,
                .skip_source_pgp_verification = true,
                .start_directory = build_dir,
                .work_directory = build_dir,
                .package_destination = build_dir,
                .source_destination = build_dir,
                .log_destination = build_dir,
                .sources_prepared = true,
                .reviewed_pkgbuild_digest = @as([std.crypto.hash.sha2.Sha256.digest_length]u8, @splat(0)),
                .pkgbuild_sha256sum = pkgbuild_digest,
                .installed_packages = &.{"base-1-1-any"},
            },
            testing.environ,
            io,
        );

        return .{
            .builder = builder,
            .package_builds = package_builds,
            .requested_names = requested_names,
            .operation_context = operation_context,
            .config = config,
            .build_dir = build_dir,
            .allocator = allocator,
            .temporary = temporary,
        };
    }

    fn destroy(self: *Fixture) void {
        // Release borrowed inputs before destroying the builder container.
        // The testing allocator catches omissions.
        for (self.package_builds) |*package_build| package_build.deinit(self.allocator);
        self.allocator.free(self.package_builds);
        for (self.requested_names) |name| self.allocator.free(name);
        self.allocator.free(self.requested_names);
        self.builder.deinit();
        self.config.deinit();
        self.operation_context.deinit();
        self.allocator.destroy(self.operation_context);
        if (self.short_gnupg_home) |path| {
            std.Io.Dir.cwd().deleteFile(testing.io, path) catch {};
            self.allocator.free(path);
        }
        self.allocator.free(self.build_dir);
        self.temporary.cleanup();
    }
};

fn printPackageTree(
    allocator: std.mem.Allocator,
    io: std.Io,
    package_directory: []const u8,
) !void {
    var directory = try std.Io.Dir.cwd().openDir(io, package_directory, .{ .iterate = true });
    defer directory.close(io);

    var walker = try directory.walk(allocator);
    defer walker.deinit();

    std.debug.print("[builder-test] staged package tree: {s}\n", .{package_directory});
    while (try walker.next(io)) |entry| {
        const stat = try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false });
        const mode = stat.permissions.toMode() & 0o7777;
        std.debug.print(
            "[builder-test]   {s: <13} {o:0>4} {s}\n",
            .{ @tagName(entry.kind), mode, entry.path },
        );
    }
}

fn readPackageEntry(
    allocator: std.mem.Allocator,
    package_path: []const u8,
    entry_name: []const u8,
) ![]u8 {
    var reader = try archive.Reader.init(allocator, package_path);
    defer reader.deinit();
    while (try reader.next()) |entry| {
        if (!std.mem.eql(u8, entry.path, entry_name)) continue;
        var buffer: [256 * 1024]u8 = undefined;
        const amount = try reader.readPrefix(&buffer);
        return allocator.dupe(u8, buffer[0..amount]);
    }
    return error.MissingPackageEntry;
}

fn readOnlyBuildLog(allocator: std.mem.Allocator, io: std.Io, directory_path: []const u8) ![]u8 {
    var directory = try std.Io.Dir.cwd().openDir(io, directory_path, .{ .iterate = true });
    defer directory.close(io);
    var iterator = directory.iterate();
    var found: ?[]u8 = null;
    defer if (found) |path| allocator.free(path);
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".log")) continue;
        if (found != null) return error.MultipleBuildLogs;
        found = try std.fs.path.join(allocator, &.{ directory_path, entry.name });
    }
    const path = found orelse return error.MissingBuildLog;
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
}

fn readPkgInfo(allocator: std.mem.Allocator, package_path: []const u8) ![]u8 {
    return readPackageEntry(allocator, package_path, ".PKGINFO");
}

fn runTestCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    working_directory: ?[]const u8,
) !void {
    var result = try process_runner.run(allocator, io, argv, working_directory, null);
    defer result.deinit(allocator);
    if (result.exit_code != 0) {
        std.debug.print("builder fixture command failed ({d}): {s}\n", .{ result.exit_code, result.stderr });
        return error.FixtureCommandFailed;
    }
}

fn writeBase64Fixture(
    allocator: std.mem.Allocator,
    io: std.Io,
    directory: std.Io.Dir,
    sub_path: []const u8,
    encoded: []const u8,
) !void {
    const decoded_size = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
    const decoded = try allocator.alloc(u8, decoded_size);
    defer allocator.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, encoded);
    try directory.writeFile(io, .{ .sub_path = sub_path, .data = decoded });
}

/// Creates the small ar-plus-tar structure used by Debian binary packages.
/// Keeping it local makes source-extraction tests independent of upstream
/// downloads while exercising the same nested data.tar.xz flow as binary AUR
/// recipes such as visual-studio-code-bin.
fn writeDebFixture(fixture: *Fixture, sub_path: []const u8) !void {
    const allocator = fixture.allocator;
    const io = testing.io;
    try fixture.temporary.dir.createDirPath(io, "deb-fixture");
    try fixture.temporary.dir.writeFile(io, .{
        .sub_path = "deb-fixture/debian-binary",
        .data = "2.0\n",
    });

    const fixture_directory = try std.fs.path.join(
        allocator,
        &.{ fixture.build_dir, "deb-fixture" },
    );
    defer allocator.free(fixture_directory);
    const control_archive = try std.fs.path.join(
        allocator,
        &.{ fixture_directory, "control.tar.xz" },
    );
    defer allocator.free(control_archive);
    const data_archive = try std.fs.path.join(
        allocator,
        &.{ fixture_directory, "data.tar.xz" },
    );
    defer allocator.free(data_archive);
    const deb_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, sub_path });
    defer allocator.free(deb_path);

    try archive.writeFixture(allocator, control_archive, .xz, &.{});
    try archive.writeFixture(allocator, data_archive, .xz, &.{
        .{ .path = "usr/share/deb-source-demo/payload", .contents = "from deb\n" },
    });
    try runTestCommand(
        allocator,
        io,
        &.{ "/usr/bin/ar", "rc", deb_path, "debian-binary", "control.tar.xz", "data.tar.xz" },
        fixture_directory,
    );
}

fn prepareSourcePgpHome(fixture: *Fixture) ![:0]u8 {
    const allocator = fixture.allocator;
    const io = testing.io;
    try fixture.temporary.dir.createDir(io, "gnupg", .fromMode(0o700));
    try writeBase64Fixture(
        allocator,
        io,
        fixture.temporary.dir,
        "source-test-public.asc",
        source_pgp_public_key_base64,
    );
    const actual_home = try fixture.temporary.dir.realPathFileAlloc(io, "gnupg", allocator);
    defer allocator.free(actual_home);
    const short_home_text = try std.fmt.allocPrint(
        allocator,
        "/tmp/sg-{s}",
        .{std.fs.path.basename(fixture.build_dir)},
    );
    defer allocator.free(short_home_text);
    const short_home = try allocator.dupeSentinel(u8, short_home_text, 0);
    errdefer allocator.free(short_home);
    try std.Io.Dir.cwd().symLink(io, actual_home, short_home, .{});
    fixture.short_gnupg_home = short_home;
    const home = try allocator.dupeSentinel(u8, short_home, 0);
    errdefer allocator.free(home);
    const public_key = try fixture.temporary.dir.realPathFileAlloc(io, "source-test-public.asc", allocator);
    defer allocator.free(public_key);
    try runTestCommand(allocator, io, &.{
        "/usr/bin/gpg",
        "--homedir",
        home,
        "--batch",
        "--no-autostart",
        "--import",
        public_key,
    }, null);
    return home;
}

/// Prepares an isolated GNUPGHOME that holds the test signing key pair so
/// PackageBuilder can create detached package signatures. The returned home
/// is a short path because GnuPG agent sockets have a length limit.
fn prepareSigningPgpHome(fixture: *Fixture) ![:0]u8 {
    const allocator = fixture.allocator;
    const io = testing.io;
    try fixture.temporary.dir.createDir(io, "gnupg", .fromMode(0o700));
    try writeBase64Fixture(
        allocator,
        io,
        fixture.temporary.dir,
        "signing-test-secret.asc",
        signing_pgp_secret_key_base64,
    );
    const actual_home = try fixture.temporary.dir.realPathFileAlloc(io, "gnupg", allocator);
    defer allocator.free(actual_home);
    const short_home_text = try std.fmt.allocPrint(
        allocator,
        "/tmp/sk-{s}",
        .{std.fs.path.basename(fixture.build_dir)},
    );
    defer allocator.free(short_home_text);
    const short_home = try allocator.dupeSentinel(u8, short_home_text, 0);
    errdefer allocator.free(short_home);
    try std.Io.Dir.cwd().symLink(io, actual_home, short_home, .{});
    const home = try allocator.dupeSentinel(u8, short_home, 0);
    errdefer allocator.free(home);
    const secret_key = try fixture.temporary.dir.realPathFileAlloc(io, "signing-test-secret.asc", allocator);
    defer allocator.free(secret_key);
    try runTestCommand(allocator, io, &.{
        "/usr/bin/gpg",
        "--homedir",
        home,
        "--batch",
        "--import",
        secret_key,
    }, null);
    fixture.short_gnupg_home = short_home;
    return home;
}

test "PackageBuilder signs published packages with the configured signing key" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=signing-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/signing-demo"
        \\  printf 'signed payload\n' > "$pkgdir/usr/share/signing-demo/data"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();
    const gnupg_home = try prepareSigningPgpHome(&fixture);
    defer allocator.free(gnupg_home);
    fixture.builder.options.sign = true;
    fixture.builder.shellybuild_config.package.compression_level = .maximum;
    fixture.builder.options.sign_key = signing_pgp_fingerprint;
    fixture.builder.options.sign_gnupg_home = gnupg_home;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);

    const signature_path = try std.fmt.allocPrint(allocator, "{s}.sig", .{artifacts[0].path});
    defer allocator.free(signature_path);
    try std.Io.Dir.cwd().access(io, signature_path, .{});

    const verifier = source_pgp_verifier.Verifier{
        .allocator = allocator,
        .io = io,
        .environ = testing.environ,
        .gnupg_home = gnupg_home,
    };
    var verification = try verifier.verifyDetached(
        signature_path,
        artifacts[0].path,
        &.{signing_pgp_fingerprint},
    );
    defer verification.deinit(allocator);
    try testing.expectEqualStrings(signing_pgp_fingerprint, verification.primary_fingerprint);
    try testing.expectEqual(source_pgp_verifier.Warning.none, verification.warning);

    const log = try readOnlyBuildLog(allocator, io, fixture.build_dir);
    defer allocator.free(log);
    try testing.expect(std.mem.indexOf(u8, log, "[phase] signing") != null);
    try testing.expect(std.mem.indexOf(u8, log, "[compression] preset 5 (maximum), zstd level 19") != null);

    // Terminate the gpg-agent daemon spawned during signing so it does not
    // outlive the fixture and interfere with teardown.
    var kill = try process_runner.run(allocator, io, &.{ "/usr/bin/gpgconf", "--homedir", gnupg_home, "--kill", "gpg-agent" }, null, null);
    defer kill.deinit(allocator);
}

test "PackageBuilder signs the package carch artifact under its relabelled name" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=signing-carch-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/signing-carch-demo"
        \\  printf 'signed v3 payload\n' > "$pkgdir/usr/share/signing-carch-demo/data"
        \\}
    , null, null);
    defer fixture.destroy();
    const gnupg_home = try prepareSigningPgpHome(&fixture);
    defer allocator.free(gnupg_home);
    fixture.builder.options.sign = true;
    fixture.builder.options.sign_key = signing_pgp_fingerprint;
    fixture.builder.options.sign_gnupg_home = gnupg_home;
    fixture.builder.shellybuild_config.package.carch = "x86_64_v3";

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try expectPackageArchitecture(allocator, artifacts[0], "/signing-carch-demo-1-1-x86_64_v3.pkg.tar.zst", "x86_64_v3");

    // The detached signature sits next to, and verifies, the v3 archive; no
    // archive or signature under the build.carch name is published.
    const signature_path = try std.fmt.allocPrint(allocator, "{s}.sig", .{artifacts[0].path});
    defer allocator.free(signature_path);
    try std.Io.Dir.cwd().access(io, signature_path, .{});
    for ([_][]const u8{ "signing-carch-demo-1-1-x86_64.pkg.tar.zst", "signing-carch-demo-1-1-x86_64.pkg.tar.zst.sig" }) |name| {
        const stale = try std.fs.path.join(allocator, &.{ fixture.build_dir, name });
        defer allocator.free(stale);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, stale, .{}));
    }

    const verifier = source_pgp_verifier.Verifier{
        .allocator = allocator,
        .io = io,
        .environ = testing.environ,
        .gnupg_home = gnupg_home,
    };
    var verification = try verifier.verifyDetached(
        signature_path,
        artifacts[0].path,
        &.{signing_pgp_fingerprint},
    );
    defer verification.deinit(allocator);
    try testing.expectEqualStrings(signing_pgp_fingerprint, verification.primary_fingerprint);
    try testing.expectEqual(source_pgp_verifier.Warning.none, verification.warning);

    var kill = try process_runner.run(allocator, io, &.{ "/usr/bin/gpgconf", "--homedir", gnupg_home, "--kill", "gpg-agent" }, null, null);
    defer kill.deinit(allocator);
}

test "PackageBuilder compression presets apply to every split package" {
    const allocator = testing.allocator;
    const content =
        \\pkgname=('compression-demo' 'compression-docs')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package_compression-demo() {
        \\  install -dm755 "$pkgdir/usr/share/demo"
        \\  printf 'main payload\n' > "$pkgdir/usr/share/demo/data"
        \\}
        \\package_compression-docs() {
        \\  install -dm755 "$pkgdir/usr/share/demo"
        \\  printf 'documentation\n' > "$pkgdir/usr/share/demo/data"
        \\}
    ;
    for (std.enums.values(archive.compression_policy.Preset)) |preset| {
        var fixture = try Fixture.createMany(allocator, content, &.{ "compression-demo", "compression-docs" }, null);
        defer fixture.destroy();
        fixture.builder.shellybuild_config.package.extension = ".pkg.tar.bz2";
        fixture.builder.shellybuild_config.package.compression_level = preset;
        const artifacts = try fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        try testing.expectEqual(@as(usize, 2), artifacts.len);
        for (artifacts) |artifact| {
            var file = try std.Io.Dir.cwd().openFile(testing.io, artifact.path, .{});
            defer file.close(testing.io);
            var header: [4]u8 = undefined;
            try testing.expectEqual(header.len, try file.readPositionalAll(testing.io, &header, 0));
            const expected = [_][]const u8{ "BZh1", "BZh3", "BZh5", "BZh7", "BZh9" };
            try testing.expectEqualStrings(expected[@backingInt(preset) - 1], &header);
            var reader = try archive.Reader.init(allocator, artifact.path);
            defer reader.deinit();
            var found: usize = 0;
            while (try reader.next()) |entry| {
                if (std.mem.eql(u8, entry.path, "usr/share/demo/data")) {
                    const payload = if (std.mem.eql(u8, artifact.package_name, "compression-demo")) "main payload\n" else "documentation\n";
                    var bytes: [64]u8 = undefined;
                    const count = try reader.readPrefix(&bytes);
                    try testing.expectEqualStrings(payload, bytes[0..count]);
                    found += 1;
                } else if (std.mem.eql(u8, entry.path, ".PKGINFO") or std.mem.eql(u8, entry.path, ".BUILDINFO") or std.mem.eql(u8, entry.path, ".MTREE")) {
                    found += 1;
                }
            }
            try testing.expectEqual(@as(usize, 4), found);
        }
    }
}

test "PackageBuilder fails atomically when the signing key is unavailable" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=signing-failure-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/signing-failure-demo"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.createDir(io, "gnupg", .fromMode(0o700));
    const actual_home = try fixture.temporary.dir.realPathFileAlloc(io, "gnupg", allocator);
    defer allocator.free(actual_home);
    const short_home_text = try std.fmt.allocPrint(
        allocator,
        "/tmp/sk-{s}",
        .{std.fs.path.basename(fixture.build_dir)},
    );
    defer allocator.free(short_home_text);
    const short_home = try allocator.dupeSentinel(u8, short_home_text, 0);
    try std.Io.Dir.cwd().symLink(io, actual_home, short_home, .{});
    fixture.short_gnupg_home = short_home;
    fixture.builder.options.sign = true;
    fixture.builder.options.sign_key = signing_pgp_fingerprint;
    fixture.builder.options.sign_gnupg_home = short_home;
    fixture.builder.shellybuild_config.package.compression_level = .maximum;

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());

    // Signing failures must not leave a published unsigned artifact behind.
    var directory = try std.Io.Dir.cwd().openDir(io, fixture.build_dir, .{ .iterate = true });
    defer directory.close(io);
    var iterator = directory.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .file and process_runner.isPackageArchiveArtifact(entry.name))
            return error.UnexpectedPublishedArtifact;
    }
}

test "PackageBuilder leaves packages unsigned when signing is disabled" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=unsigned-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/unsigned-demo"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const signature_path = try std.fmt.allocPrint(allocator, "{s}.sig", .{artifacts[0].path});
    defer allocator.free(signature_path);
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(io, signature_path, .{}),
    );
}

test "PackageBuilder init keeps the provided collaborators" {
    const allocator = testing.allocator;

    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\arch=('any')
        \\
        \\build() {
        \\  true
        \\}
    , null, null);
    defer fixture.destroy();

    try testing.expectEqual(fixture.allocator, fixture.builder.allocator);
    try testing.expectEqualStrings("demo", fixture.builder.package_builds[0].pkg_name.?);
}

test "non-root builder guard rejects root effective uid" {
    try testing.expectError(
        error.BuilderMustNotRunAsRoot,
        builder_mod.requireNonRootEffectiveUid(0),
    );
    try builder_mod.requireNonRootEffectiveUid(1000);
}

test "PackageBuilder rejects a PKGBUILD changed after review" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{
        .sub_path = "PKGBUILD",
        .data = pkgbuild_content,
    });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;

    try fixture.temporary.dir.writeFile(io, .{
        .sub_path = "PKGBUILD",
        .data = "pkgname=changed\npkgver=1\npkgrel=1\narch=('any')\n",
    });
    try testing.expectError(
        error.ReviewedPkgbuildChanged,
        fixture.builder.BuildPackage(),
    );
}

test "PackageBuilder resolves top-level command substitution before building" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\_greeting="$(printf 'dynamic-resolved')"
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  printf '%s' "$_greeting" > "$pkgdir/usr/share/demo/value"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();

    // The analysis parse records the assignment without evaluating it.
    try testing.expect(fixture.package_builds[0].hasDynamicAssignments());
    try testing.expect(fixture.package_builds[0].variables.get("_greeting") == null);

    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);

    // The builder evaluated the assignment and re-parsed with the value seeded,
    // so the resolved value reaches the package step and lands in the archive.
    const value = try readPackageEntry(allocator, artifacts[0].path, "usr/share/demo/value");
    defer allocator.free(value);
    try testing.expectEqualStrings("dynamic-resolved", value);
    try testing.expectEqualStrings("dynamic-resolved", fixture.package_builds[0].variables.get("_greeting").?);
    try testing.expect(!fixture.package_builds[0].hasDynamicAssignments());
}

test "PackageBuilder resolves issue 1750 source command substitution after review" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=gpu-screen-recorder-ui-git
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\_pkgname="gpu-screen-recorder-ui"
        \\url="https://git.dec05eba.com/gpu-screen-recorder-ui"
        \\_pkgsrc="$_pkgname"
        \\source=("$_pkgsrc"::"git+$(sed 's&//git\.&//repo.&' <<< "$url")")
        \\sha256sums=('SKIP')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/gpu-screen-recorder-ui"
        \\  printf resolved > "$pkgdir/usr/share/gpu-screen-recorder-ui/source-test"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();
    try testing.expectEqual(@as(usize, 2), fixture.package_builds[0].dynamic_source_assignments.len);

    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    try testing.expectEqual(@as(usize, 1), review.findings.len);
    try testing.expect(std.mem.indexOf(u8, review.findings[0].message, "by the builder after this review") != null);
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try testing.expectEqual(@as(usize, 0), fixture.package_builds[0].dynamic_source_assignments.len);
    try testing.expectEqualStrings(
        "gpu-screen-recorder-ui::git+https://repo.dec05eba.com/gpu-screen-recorder-ui",
        fixture.package_builds[0].source.?[0],
    );
    var parsed_source = try source_spec.ParsedSource.parse(
        allocator,
        fixture.package_builds[0].source.?[0],
    );
    defer parsed_source.deinit(allocator);
    try testing.expectEqual(source_spec.SourceKind.git, parsed_source.kind);
    try testing.expectEqualStrings(
        "https://repo.dec05eba.com/gpu-screen-recorder-ui",
        parsed_source.location,
    );
}

test "PackageBuilder evaluates conditional source and checksum arrays atomically" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=generic-integrity-metadata
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\_feature=yes
        \\_disabled=no
        \\_feature_enabled() { [[ "$_feature" = yes ]]; }
        \\source=('base.txt')
        \\b2sums=('SKIP')
        \\if _feature_enabled; then
        \\  source+=('feature.txt')
        \\  b2sums+=('SKIP')
        \\  if [ -e nested.txt ]; then
        \\    source+=('nested.txt')
        \\    b2sums+=('SKIP')
        \\  fi
        \\fi
        \\if [ "$_disabled" = yes ]; then
        \\  source+=('must-not-exist.txt')
        \\  b2sums+=('SKIP')
        \\fi
        \\case "$CARCH" in
        \\  x86_64)
        \\    source+=('architecture.txt')
        \\    b2sums+=('SKIP')
        \\    ;;
        \\esac
        \\[ -n "$pkgver" ] && source+=('version.txt')
        \\[ -n "$pkgver" ] && b2sums+=('SKIP')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/generic-integrity-metadata"
        \\  printf resolved > "$pkgdir/usr/share/generic-integrity-metadata/result"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();
    try testing.expectEqual(@as(usize, 12), fixture.package_builds[0].dynamic_source_assignments.len);
    try testing.expectEqual(@as(usize, 1), fixture.package_builds[0].source.?.len);
    try testing.expectEqual(@as(usize, 1), fixture.package_builds[0].b_2_sums.?.len);

    fixture.operation_context.setQuestionHandler(.{ .function = AcceptQuestions.answer });
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "base.txt", .data = "base\n" });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "feature.txt", .data = "feature\n" });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "nested.txt", .data = "nested\n" });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "architecture.txt", .data = "architecture\n" });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "version.txt", .data = "version\n" });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try testing.expectEqual(@as(usize, 0), fixture.package_builds[0].dynamic_source_assignments.len);
    try testing.expectEqual(@as(usize, 5), fixture.package_builds[0].source.?.len);
    try testing.expectEqual(@as(usize, 5), fixture.package_builds[0].b_2_sums.?.len);
    try testing.expectEqualStrings(
        "version.txt",
        fixture.package_builds[0].source.?[4],
    );
}

test "PackageBuilder preserves issue 1891 defaults after final review and build" {
    const allocator = testing.allocator;
    const content =
        \\VAR_SPECIFIED=value
        \\VAR_FALLBACK=${OTHER_VAR:-defaultvalue}
        \\
        \\pkgname=default-variable-test
        \\pkgver=2.1.4
        \\arch=('x86_64')
        \\
        \\build() {
        \\    echo VAR_SPECIFIED: ${VAR_SPECIFIED}
        \\    echo VAR_FALLBACK: ${VAR_FALLBACK}
        \\    echo Expression on echo: ${OTHER_VAR:-defaultvalue}
        \\}
        \\
        \\package() {
        \\    echo ""
        \\}
    ;
    const Output = struct {
        specified: std.atomic.Value(bool) = .init(false),
        fallback: std.atomic.Value(bool) = .init(false),
        expression: std.atomic.Value(bool) = .init(false),

        fn handle(data: ?*anyopaque, event: op_context.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            if (event == .status) {
                const message = event.status.message;
                if (std.mem.eql(u8, message, "VAR_SPECIFIED: value")) self.specified.store(true, .release);
                if (std.mem.eql(u8, message, "VAR_FALLBACK: defaultvalue")) self.fallback.store(true, .release);
                if (std.mem.eql(u8, message, "Expression on echo: defaultvalue")) self.expression.store(true, .release);
            }
        }
    };
    var output: Output = .{};
    var fixture = try Fixture.create(allocator, content, .{ .function = Output.handle, .data = &output }, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "PKGBUILD", .data = content });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(path);
    fixture.builder.options.pkgbuild_path = path;

    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.success);
    var review = try fixture.builder.prepareFinalReviewWithOperation(&operation);
    defer review.deinit();
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;
    fixture.builder.options.install_scripts = review.install_scripts;
    try testing.expectEqualStrings("defaultvalue", fixture.package_builds[0].variables.get("VAR_FALLBACK").?);

    const artifacts = try fixture.builder.runWithOperation(&operation);
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expect(output.specified.load(.acquire));
    try testing.expect(output.fallback.load(.acquire));
    try testing.expect(output.expression.load(.acquire));
    try testing.expectEqualStrings("defaultvalue", fixture.package_builds[0].variables.get("VAR_FALLBACK").?);
}

test "PackageBuilder preserves issue 1891 shell state across repeated evaluation" {
    const allocator = testing.allocator;
    const content =
        \\pkgname=repeated-shell-state
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\_self=${_self:-fallback}
        \\_empty=''
        \\_empty_default=${_empty:-fallback}
        \\_value=populated
        \\_populated=${_value:-fallback}
        \\_before=${_later:-earlier}
        \\_later=after
        \\_literal='$_value'
        \\_escaped="\$_value"
        \\_chain=$_literal
        \\_command="$(printf '%s' '$_value')"
        \\_unchanged='$_value'
        \\_from_env=${_provided:-fallback}
        \\_append+=piece
        \\_removed=present
        \\unset _removed
        \\_removed_array=(present)
        \\unset _removed_array
        \\_items=('$_value' "$_self")
        \\if [[ $_self = fallback ]]; then
        \\  _items+=('two words')
        \\  _conditional=created
        \\fi
        \\build() {
        \\  [[ $_self = fallback && $_empty_default = fallback && $_populated = populated ]]
        \\  [[ $_before = earlier && $_append = piece && $_conditional = created ]]
        \\  [[ ${_empty+x} = x && -z $_empty ]]
        \\  [[ ! ${_removed+x} && ! ${_removed_array+x} ]]
        \\  [[ $_literal = '$_value' && $_escaped = '$_value' && $_chain = '$_value' && $_command = '$_value' ]]
        \\  [[ $_unchanged = '$_value' && $_from_env = environment ]]
        \\  [[ ${#_items[@]} = 3 && ${_items[0]} = '$_value' && ${_items[1]} = fallback && ${_items[2]} = 'two words' ]]
        \\}
        \\package() {
        \\  [[ $_self = fallback && $_append = piece && ! ${_removed+x} && ! ${_removed_array+x} ]]
        \\  mkdir -p "$pkgdir/usr/share/repeated-shell-state"
        \\  printf '%s\n' "$_chain" > "$pkgdir/usr/share/repeated-shell-state/value"
        \\}
    ;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/usr/bin:/bin");
    try environment.put("_unchanged", "$_value");
    try environment.put("_provided", "environment");
    const environ: std.process.Environ = .{ .block = try environment.createPosixBlock(allocator, .{}) };
    defer environ.block.deinit(allocator);
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    fixture.builder.environ = environ;
    try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "PKGBUILD", .data = content });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(path);
    fixture.builder.options.pkgbuild_path = path;
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.success);
    var first_review = try fixture.builder.prepareFinalReviewWithOperation(&operation);
    defer first_review.deinit();
    var review = try fixture.builder.prepareFinalReviewWithOperation(&operation);
    defer review.deinit();
    try testing.expectEqualSlices(u8, &first_review.digest, &review.digest);
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;
    fixture.builder.options.install_scripts = review.install_scripts;

    const artifacts = try fixture.builder.runWithOperation(&operation);
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const value = try readPackageEntry(allocator, artifacts[0].path, "usr/share/repeated-shell-state/value");
    defer allocator.free(value);
    try testing.expectEqualStrings("$_value\n", value);
    try testing.expect(fixture.package_builds[0].variables.get("_removed") == null);
}

test "PackageBuilder preserves generic shell-created scalar defaults for lifecycle steps" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=generic-shell-defaults
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\: "${_scheduler:=portable}"
        \\: "${_lto=enabled}"
        \\: "${_empty:=}"
        \\: "${_message:=$'line one\nline two'}"
        \\_set_ticks() { : "${_ticks:=250}"; }
        \\_set_ticks
        \\if [[ "$_scheduler" = portable ]]; then
        \\  : "${_preempt:=full}"
        \\fi
        \\_removed=static
        \\unset _removed
        \\unset HOME
        \\prepare() {
        \\  [[ "$_scheduler" = portable ]]
        \\  [[ "$_lto" = enabled ]]
        \\  [[ "$_ticks" = 250 ]]
        \\  [[ "$_preempt" = full ]]
        \\  [[ ${_empty+x} = x ]]
        \\  [[ ! ${_removed+x} ]]
        \\  [[ ! ${HOME+x} ]]
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/generic-shell-defaults"
        \\  printf '%s|%s|%s|%s|%s' "$_scheduler" "$_lto" "$_ticks" "$_preempt" "$_message" > "$pkgdir/usr/share/generic-shell-defaults/value"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();
    try testing.expect(fixture.package_builds[0].variables.get("_scheduler") == null);

    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const value = try readPackageEntry(
        allocator,
        artifacts[0].path,
        "usr/share/generic-shell-defaults/value",
    );
    defer allocator.free(value);
    try testing.expectEqualStrings(
        "portable|enabled|250|full|line one\nline two",
        value,
    );
    try testing.expectEqualStrings("portable", fixture.package_builds[0].variables.get("_scheduler").?);
    try testing.expectEqualStrings("", fixture.package_builds[0].variables.get("_empty").?);
    try testing.expect(fixture.package_builds[0].variables.get("_removed") == null);
    try testing.expect(fixture.package_builds[0].variables.get("HOME") == null);
    try testing.expect(fixture.package_builds[0].variables.get("PATH") == null);
}

test "PackageBuilder preserves top-level Bash option state for lifecycle steps" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=shell-option-state
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\shopt -s extglob
        \\shopt -u checkwinsize
        \\set -o noclobber
        \\set +o braceexpand
        \\prepare() {
        \\  shopt -q extglob
        \\  ! shopt -q checkwinsize
        \\  [[ -o noclobber ]]
        \\  [[ ! -o braceexpand ]]
        \\}
        \\package() {
        \\  shopt -q extglob
        \\  ! shopt -q checkwinsize
        \\  [[ -o noclobber ]]
        \\  [[ ! -o braceexpand ]]
        \\  mkdir -p "$pkgdir/usr/share/shell-option-state"
        \\  printf preserved > "$pkgdir/usr/share/shell-option-state/value"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();

    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const value = try readPackageEntry(
        allocator,
        artifacts[0].path,
        "usr/share/shell-option-state/value",
    );
    defer allocator.free(value);
    try testing.expectEqualStrings("preserved", value);
    try testing.expect(fixture.package_builds[0].variables.get("BASHOPTS") == null);
    try testing.expect(fixture.package_builds[0].variables.get("SHELLOPTS") == null);
}

test "PackageBuilder preserves generic conditional indexed arrays for lifecycle steps" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=generic-shell-arrays
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\_enabled=yes
        \\BUILD_FLAGS=('CC=gcc')
        \\REMOVED_FLAGS=('stale')
        \\COMMAND_FLAGS=("$(printf command-value)")
        \\if [[ "$_enabled" = yes ]]; then
        \\  BUILD_FLAGS=('CC=clang' 'LD=ld.lld' 'LLVM=1' 'LLVM_IAS=1' '' $'line one\nline two')
        \\  EXTRA_FLAGS=('first value' second)
        \\  EMPTY_FLAGS=()
        \\  unset REMOVED_FLAGS
        \\fi
        \\_never_called() { LEAKED_FLAGS=('not top level'); }
        \\prepare() {
        \\  [[ ${#BUILD_FLAGS[@]} = 6 ]]
        \\  [[ "${BUILD_FLAGS[0]}" = CC=clang ]]
        \\  [[ "${BUILD_FLAGS[4]}" = '' ]]
        \\  [[ "${BUILD_FLAGS[5]}" = $'line one\nline two' ]]
        \\  [[ "${EXTRA_FLAGS[*]}" = 'first value second' ]]
        \\  [[ ${#EMPTY_FLAGS[@]} = 0 ]]
        \\  [[ ! ${REMOVED_FLAGS+x} ]]
        \\  [[ ! ${LEAKED_FLAGS+x} ]]
        \\  [[ "${COMMAND_FLAGS[0]}" = command-value ]]
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/generic-shell-arrays"
        \\  printf '%s\n' "${BUILD_FLAGS[@]}" -- "${EXTRA_FLAGS[@]}" --command "${COMMAND_FLAGS[@]}" > "$pkgdir/usr/share/generic-shell-arrays/value"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();

    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const value = try readPackageEntry(
        allocator,
        artifacts[0].path,
        "usr/share/generic-shell-arrays/value",
    );
    defer allocator.free(value);
    try testing.expectEqualStrings(
        "CC=clang\nLD=ld.lld\nLLVM=1\nLLVM_IAS=1\n\nline one\nline two\n--\nfirst value\nsecond\n--command\ncommand-value\n",
        value,
    );
}

test "PackageBuilder remaps shell-resolved split package names by reviewed order" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\: "${_suffix:=stable}"
        \\pkgbase="demo-$_suffix"
        \\pkgname=("$pkgbase" "$pkgbase-docs")
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\prepare() { :; }
        \\package_demo-stable() {
        \\  mkdir -p "$pkgdir/usr/share/demo-stable"
        \\  printf main > "$pkgdir/usr/share/demo-stable/value"
        \\}
        \\package_demo-stable-docs() {
        \\  mkdir -p "$pkgdir/usr/share/doc/demo-stable"
        \\  printf docs > "$pkgdir/usr/share/doc/demo-stable/value"
        \\}
    ;
    const requested = [_][]const u8{ "demo-$_suffix", "demo-$_suffix-docs" };
    var fixture = try Fixture.createMany(allocator, pkgbuild_content, &requested, null);
    defer fixture.destroy();

    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 2), artifacts.len);
    try testing.expectEqualStrings("demo-stable", artifacts[0].package_name);
    try testing.expectEqualStrings("demo-stable-docs", artifacts[1].package_name);
    try testing.expectEqualStrings("demo-stable", fixture.builder.requested_names[0]);
    try testing.expectEqualStrings("demo-stable-docs", fixture.builder.requested_names[1]);
}

test "PackageBuilder builds members added by sandbox-evaluated pkgname" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\: "${_build_addon:=yes}"
        \\pkgbase=dynamic-split
        \\pkgname=("$pkgbase")
        \\pkgname+=("$pkgbase-headers")
        \\[ "$_build_addon" = yes ] && pkgname+=("$pkgbase-addon")
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\_package() {
        \\  mkdir -p "$pkgdir/usr/share/dynamic-split"
        \\  printf main > "$pkgdir/usr/share/dynamic-split/value"
        \\}
        \\_package-headers() {
        \\  mkdir -p "$pkgdir/usr/share/dynamic-split-headers"
        \\  printf headers > "$pkgdir/usr/share/dynamic-split-headers/value"
        \\}
        \\_package-addon() {
        \\  depends=('dynamic-addon-runtime')
        \\  mkdir -p "$pkgdir/usr/share/dynamic-split-addon"
        \\  printf addon > "$pkgdir/usr/share/dynamic-split-addon/value"
        \\}
        \\for _p in "${pkgname[@]}"; do
        \\  eval "package_$_p() {
        \\    $(declare -f "_package${_p#$pkgbase}")
        \\    _package${_p#$pkgbase}
        \\  }"
        \\done
    ;
    const statically_discovered = [_][]const u8{ "dynamic-split", "dynamic-split-headers" };
    var fixture = try Fixture.createMany(allocator, pkgbuild_content, &statically_discovered, null);
    defer fixture.destroy();
    fixture.builder.options.build_all_members = true;

    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 3), artifacts.len);
    try testing.expectEqualStrings("dynamic-split", artifacts[0].package_name);
    try testing.expectEqualStrings("dynamic-split-headers", artifacts[1].package_name);
    try testing.expectEqualStrings("dynamic-split-addon", artifacts[2].package_name);
    try testing.expectEqual(@as(usize, 3), fixture.builder.package_builds.len);
    const addon_info = try readPkgInfo(allocator, artifacts[2].path);
    defer allocator.free(addon_info);
    try testing.expect(std.mem.indexOf(u8, addon_info, "depend = dynamic-addon-runtime\n") != null);
}

test "PackageBuilder explicitly selects a member added by evaluated pkgname" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\: "${_build_addon:=yes}"
        \\pkgbase=dynamic-explicit
        \\pkgname=("$pkgbase")
        \\[ "$_build_addon" = yes ] && pkgname+=("$pkgbase-addon")
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\_package() {
        \\  mkdir -p "$pkgdir/usr/share/dynamic-explicit"
        \\}
        \\_package-addon() {
        \\  mkdir -p "$pkgdir/usr/share/dynamic-explicit-addon"
        \\  printf addon > "$pkgdir/usr/share/dynamic-explicit-addon/value"
        \\}
        \\for _p in "${pkgname[@]}"; do
        \\  eval "package_$_p() {
        \\    $(declare -f "_package${_p#$pkgbase}")
        \\    _package${_p#$pkgbase}
        \\  }"
        \\done
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, "dynamic-explicit");
    defer fixture.destroy();
    allocator.free(fixture.requested_names[0]);
    fixture.requested_names[0] = try allocator.dupe(u8, "dynamic-explicit-addon");

    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try testing.expectEqualStrings("dynamic-explicit-addon", artifacts[0].package_name);
}

test "PackageBuilder rejects an explicitly selected disabled dynamic member" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\_build_addon=no
        \\pkgbase=dynamic-disabled
        \\pkgname=("$pkgbase")
        \\[ "$_build_addon" = yes ] && pkgname+=("$pkgbase-addon")
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\_package() { mkdir -p "$pkgdir/usr/share/dynamic-disabled"; }
        \\_package-addon() { mkdir -p "$pkgdir/usr/share/dynamic-disabled-addon"; }
        \\for _p in "${pkgname[@]}"; do
        \\  eval "package_$_p() {
        \\    $(declare -f "_package${_p#$pkgbase}")
        \\    _package${_p#$pkgbase}
        \\  }"
        \\done
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, "dynamic-disabled");
    defer fixture.destroy();
    allocator.free(fixture.requested_names[0]);
    fixture.requested_names[0] = try allocator.dupe(u8, "dynamic-disabled-addon");

    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
}

test "PackageBuilder requires supplemental review for a dynamically discovered local source" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=dynamic-local-review
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=("$(printf local.patch)")
        \\sha256sums=('SKIP')
        \\package() {
        \\  printf ran > "$startdir/package-ran"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "local.patch", .data = "review me\n" });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    try testing.expectEqual(@as(usize, 0), review.related_files.len);
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "package-ran", .{}));
    fixture.builder.options.review_digest_is_automation = true;
    try testing.expectError(error.ReviewedPkgbuildChanged, fixture.builder.BuildPackage());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "package-ran", .{}));
}

test "PackageBuilder rejects a legacy unwritable package tree" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr"
        \\}
    , null, null);
    defer fixture.destroy();

    try fixture.temporary.dir.createDirPath(io, "pkg/demo");
    try fixture.temporary.dir.setFilePermissions(io, "pkg", .fromMode(0o555), .{});
    defer fixture.temporary.dir.setFilePermissions(io, "pkg", .fromMode(0o755), .{}) catch {};

    try testing.expectError(error.BuildDirectoryNotWritable, fixture.builder.BuildPackage());
}

// These fixtures must run as an ordinary user: root would hide missing access.
test "PackageBuilder replaces a .MTREE link instead of following it" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=mtree-link
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  echo original > "$srcdir/target"
        \\  ln -s "$srcdir/target" "$pkgdir/.MTREE"
        \\}
    , null, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const target = try fixture.temporary.dir.readFileAlloc(testing.io, "src/target", allocator, .limited(4096));
    defer allocator.free(target);
    try testing.expectEqualStrings("original\n", target);
    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    while (try reader.next()) |entry| {
        if (!std.mem.eql(u8, entry.path, ".MTREE")) continue;
        return testing.expectEqual(archive.EntryKind.regular_file, entry.kind);
    }
    return error.TestUnexpectedResult;
}

test "PackageBuilder packages restrictive directories with original archive and MTREE modes" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ "", "options=('!purge' '!strip')" }) |options| {
        const content = try std.fmt.allocPrint(allocator,
            \\pkgname=restricted
            \\pkgver=1
            \\pkgrel=1
            \\arch=('any')
            \\{s}
            \\package() {{
            \\  /bin/sh -c 'install -d -m 0111 "$1/var/lib/snapd/void"' sh "$pkgdir"
            \\  mkdir -p "$pkgdir/locked/nested"
            \\  printf 'payload\n' > "$pkgdir/locked/nested/data"
            \\  ln -s "$startdir/external" "$pkgdir/locked/external-link"
            \\  chown 42:84 "$pkgdir/locked/nested"
            \\  chmod 0000 "$pkgdir/locked/nested"
            \\  chmod 01111 "$pkgdir/locked"
            \\}}
        , .{options});
        defer allocator.free(content);
        var fixture = try Fixture.create(allocator, content, null, null);
        defer fixture.destroy();
        defer @import("package_permissions.zig").removeTree(allocator, io, fixture.temporary.dir, "pkg") catch {};
        try fixture.temporary.dir.createDir(io, "external", .fromMode(0o700));
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "external/keep", .data = "outside" });
        try fixture.temporary.dir.setFilePermissions(io, "external", .fromMode(0o111), .{});
        defer fixture.temporary.dir.setFilePermissions(io, "external", .fromMode(0o700), .{}) catch {};

        // A second successful build must clean the restored restricted tree.
        for (0..2) |_| {
            const artifacts = try fixture.builder.run();
            defer builder_mod.deinitArtifacts(allocator, artifacts);
            const expected = [_]struct { path: []const u8, mode: u32, uid: i64 = 0, gid: i64 = 0 }{
                .{ .path = "var/lib/snapd/void", .mode = 0o111 },
                .{ .path = "locked", .mode = 0o1111 },
                .{ .path = "locked/nested", .mode = 0, .uid = 42, .gid = 84 },
            };
            var reader = try archive.Reader.init(allocator, artifacts[0].path);
            defer reader.deinit();
            var found: usize = 0;
            var saw_external_link = false;
            while (try reader.next()) |entry| {
                if (std.mem.eql(u8, entry.path, "locked/external-link")) {
                    try testing.expectEqual(archive.EntryKind.symbolic_link, entry.kind);
                    saw_external_link = true;
                }
                for (expected) |item| {
                    if (!std.mem.eql(u8, std.mem.trimEnd(u8, entry.path, "/"), item.path)) continue;
                    found += 1;
                    try testing.expectEqual(item.mode, entry.permissions);
                    try testing.expectEqual(item.uid, entry.uid);
                    try testing.expectEqual(item.gid, entry.gid);
                    const staged_path = try std.fs.path.join(allocator, &.{ "pkg/restricted", item.path });
                    defer allocator.free(staged_path);
                    const stat = try fixture.temporary.dir.statFile(io, staged_path, .{});
                    try testing.expectEqual(item.mode, stat.permissions.toMode() & 0o7777);
                }
            }
            try testing.expectEqual(expected.len, found);
            try testing.expect(saw_external_link);
            const external = try fixture.temporary.dir.statFile(io, "external", .{});
            try testing.expectEqual(@as(u32, 0o111), external.permissions.toMode() & 0o7777);
            const outside = try fixture.temporary.dir.readFileAlloc(io, "external/keep", allocator, .unlimited);
            defer allocator.free(outside);
            try testing.expectEqualStrings("outside", outside);
            const data = try readPackageEntry(allocator, artifacts[0].path, "locked/nested/data");
            defer allocator.free(data);
            try testing.expectEqualStrings("payload\n", data);
            const info = try readPkgInfo(allocator, artifacts[0].path);
            defer allocator.free(info);
            try testing.expect(std.mem.indexOf(u8, info, "\nsize = 8\n") != null);

            const mtree_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/restricted/.MTREE" });
            defer allocator.free(mtree_path);
            var gzip = try process_runner.run(allocator, io, &.{ "gzip", "-dc", mtree_path }, null, null);
            defer gzip.deinit(allocator);
            try testing.expectEqual(@as(u8, 0), gzip.exit_code);
            for (expected) |item| {
                const prefix = try std.fmt.allocPrint(allocator, "./{s} ", .{item.path});
                defer allocator.free(prefix);
                var lines = std.mem.splitScalar(u8, gzip.stdout, '\n');
                var saw_mode = false;
                while (lines.next()) |line| {
                    if (!std.mem.startsWith(u8, line, prefix)) continue;
                    var fields = std.mem.tokenizeScalar(u8, line, ' ');
                    while (fields.next()) |field| {
                        if (!std.mem.startsWith(u8, field, "mode=")) continue;
                        try testing.expectEqual(item.mode, try std.fmt.parseInt(u32, field[5..], 8));
                        saw_mode = true;
                    }
                }
                try testing.expect(saw_mode);
            }
        }
    }
}

test "PackageBuilder writes through restrictive modes like makepkg" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const allocator = testing.allocator;
    const probe = std.process.run(allocator, testing.io, .{ .argv = &.{ "/usr/bin/unshare", "--map-current-user", "--keep-caps", "/usr/bin/true" } }) catch return error.SkipZigTest;
    allocator.free(probe.stdout);
    allocator.free(probe.stderr);
    if (probe.term != .exited or probe.term.exited != 0) return error.SkipZigTest;
    var fixture = try Fixture.create(allocator,
        \\pkgname=modes
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$srcdir/icons/hicolor"
        \\  echo icon > "$srcdir/icons/hicolor/icon"
        \\  install -dm644 "$pkgdir/usr/share/icons"
        \\  cp -a "$srcdir/icons" "$pkgdir/usr/share"
        \\  install -dm555 "$pkgdir/readonly"
        \\  echo one > "$pkgdir/readonly/data"
        \\  chmod 444 "$pkgdir/readonly/data"
        \\  echo two >> "$pkgdir/readonly/data"
        \\  install -dm644 "$pkgdir/noexec"
        \\  touch "$pkgdir/noexec/file"
        \\  chown 42:84 "$pkgdir/noexec/file"
        \\}
    , null, null);
    defer fixture.destroy();
    defer @import("package_permissions.zig").removeTree(allocator, testing.io, fixture.temporary.dir, "pkg") catch {};
    const artifacts = try fixture.builder.run();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const expected = [_]struct { path: []const u8, mode: u32, uid: i64 = 0, gid: i64 = 0 }{
        .{ .path = "usr/share/icons", .mode = 0o755 },
        .{ .path = "usr/share/icons/hicolor/icon", .mode = 0o644 },
        .{ .path = "readonly", .mode = 0o555 },
        .{ .path = "readonly/data", .mode = 0o444 },
        .{ .path = "noexec", .mode = 0o644 },
        .{ .path = "noexec/file", .mode = 0o644, .uid = 42, .gid = 84 },
    };
    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    var found: usize = 0;
    while (try reader.next()) |entry| {
        for (expected) |item| {
            if (!std.mem.eql(u8, std.mem.trimEnd(u8, entry.path, "/"), item.path)) continue;
            found += 1;
            try testing.expectEqual(item.mode, entry.permissions);
            try testing.expectEqual(item.uid, entry.uid);
            try testing.expectEqual(item.gid, entry.gid);
        }
    }
    try testing.expectEqual(expected.len, found);
    const data = try readPackageEntry(allocator, artifacts[0].path, "readonly/data");
    defer allocator.free(data);
    try testing.expectEqualStrings("one\ntwo\n", data);
}

test "PackageBuilder packages files without owner read permission" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=unreadable
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  echo secret > "$pkgdir/secret"
        \\  chmod 000 "$pkgdir/secret"
        \\  echo linked > "$pkgdir/first"
        \\  ln "$pkgdir/first" "$pkgdir/second"
        \\  chmod 111 "$pkgdir/first"
        \\  install -m755 /usr/bin/true "$pkgdir/setuid"
        \\  chmod 4311 "$pkgdir/setuid"
        \\}
    , null, null);
    defer fixture.destroy();
    const expected = [_]struct { path: []const u8, mode: u32, data: ?[]const u8 = null }{
        .{ .path = "secret", .mode = 0, .data = "secret\n" },
        .{ .path = "first", .mode = 0o111, .data = "linked\n" },
        .{ .path = "second", .mode = 0o111, .data = "linked\n" },
        .{ .path = "setuid", .mode = 0o4311 },
    };
    // The second build must clean up the restored unreadable files.
    for (0..2) |_| {
        const artifacts = try fixture.builder.run();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        var reader = try archive.Reader.init(allocator, artifacts[0].path);
        defer reader.deinit();
        var found: usize = 0;
        while (try reader.next()) |entry| {
            for (expected) |item| {
                if (!std.mem.eql(u8, entry.path, item.path)) continue;
                found += 1;
                try testing.expectEqual(item.mode, entry.permissions);
            }
        }
        try testing.expectEqual(expected.len, found);
        for (expected) |item| {
            const staged_path = try std.fs.path.join(allocator, &.{ "pkg/unreadable", item.path });
            defer allocator.free(staged_path);
            const stat = try fixture.temporary.dir.statFile(testing.io, staged_path, .{});
            try testing.expectEqual(item.mode, stat.permissions.toMode() & 0o7777);
            const data = try readPackageEntry(allocator, artifacts[0].path, item.path);
            defer allocator.free(data);
            if (item.data) |contents| try testing.expectEqualStrings(contents, data);
        }
    }
}

test "PackageBuilder retries a failed package step with restricted leftovers and logs the cause" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=retry-restricted
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/locked/child"
        \\  echo payload > "$pkgdir/locked/child/file"
        \\  chmod 0000 "$pkgdir/locked/child" "$pkgdir/locked"
        \\  if [ ! -f "$startdir/first-attempt" ]; then
        \\    touch "$startdir/first-attempt"
        \\    return 1
        \\  fi
        \\}
    , null, null);
    defer fixture.destroy();
    defer @import("package_permissions.zig").removeTree(allocator, io, fixture.temporary.dir, "pkg") catch {};
    try testing.expectError(error.StepFailed, fixture.builder.run());
    const log = try readOnlyBuildLog(allocator, io, fixture.build_dir);
    defer allocator.free(log);
    try testing.expect(std.mem.indexOf(u8, log, "retry-restricted: package: StepFailed") != null);
    fixture.builder.options.clean_after_success = true;
    const artifacts = try fixture.builder.run();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const data = try readPackageEntry(allocator, artifacts[0].path, "locked/child/file");
    defer allocator.free(data);
    try testing.expectEqualStrings("payload\n", data);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "pkg", .{}));
}

test "PackageBuilder restores restrictive permissions after assembly failure and retries" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=restricted-failure
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/locked"
        \\  chmod 0000 "$pkgdir/locked"
        \\}
    , null, null);
    defer fixture.destroy();
    defer @import("package_permissions.zig").removeTree(allocator, io, fixture.temporary.dir, "pkg") catch {};
    const output_name = "restricted-failure-1-1-any.pkg.tar.zst";
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = output_name, .data = "existing" });
    fixture.builder.options.overwrite = false;
    try testing.expectError(error.AlreadyBuilt, fixture.builder.run());
    const stat = try fixture.temporary.dir.statFile(io, "pkg/restricted-failure/locked", .{});
    try testing.expectEqual(@as(u32, 0), stat.permissions.toMode() & 0o7777);
    const log = try readOnlyBuildLog(allocator, io, fixture.build_dir);
    defer allocator.free(log);
    try testing.expect(std.mem.indexOf(u8, log, "restricted-failure: package-assembly: AlreadyBuilt") != null);
    const existing = try fixture.temporary.dir.readFileAlloc(io, output_name, allocator, .unlimited);
    defer allocator.free(existing);
    try testing.expectEqualStrings("existing", existing);
    fixture.builder.options.overwrite = true;
    const artifacts = try fixture.builder.run();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
}

test "PackageBuilder restrictive directory modes are isolated between split packages" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const allocator = testing.allocator;
    var fixture = try Fixture.createMany(allocator,
        \\pkgbase=restricted-split
        \\pkgname=('restricted-a' 'restricted-b')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package_restricted-a() {
        \\  install -d -m 0111 "$pkgdir/same"
        \\  chmod 0000 "$pkgdir"
        \\}
        \\package_restricted-b() {
        \\  install -d -m 0755 "$pkgdir/same"
        \\}
    , &.{ "restricted-a", "restricted-b" }, null);
    defer fixture.destroy();
    defer @import("package_permissions.zig").removeTree(allocator, testing.io, fixture.temporary.dir, "pkg") catch {};
    const artifacts = try fixture.builder.run();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 2), artifacts.len);
    for (artifacts, [_]u32{ 0o111, 0o755 }) |artifact, mode| {
        var reader = try archive.Reader.init(allocator, artifact.path);
        defer reader.deinit();
        var found = false;
        while (try reader.next()) |entry| {
            if (!std.mem.eql(u8, std.mem.trimEnd(u8, entry.path, "/"), "same")) continue;
            found = true;
            try testing.expectEqual(mode, entry.permissions);
        }
        try testing.expect(found);
    }
    const root = try fixture.temporary.dir.statFile(testing.io, "pkg/restricted-a", .{});
    try testing.expectEqual(@as(u32, 0), root.permissions.toMode() & 0o7777);
}

test "PackageBuilder rejects retained temporary device nodes" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  mknod "$pkgdir/usr/share/demo/device" c 1 3
        \\}
    , null, null);
    defer fixture.destroy();

    try testing.expectError(
        error.PrivilegedPackageOperationUnsupported,
        fixture.builder.BuildPackage(),
    );
}

test "PackageBuilder external helpers preserve ownership and temporary devices" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\arch=('any')
        \\package() {
        \\  cat > "$srcdir/install-helper.sh" <<'HELPER'
        \\#!/bin/sh
        \\set -e
        \\command -v chown > "$DESTDIR/../../wrapper-path"
        \\install -Dm755 /usr/bin/true "$DESTDIR/usr/bin/fusermount3"
        \\chown root:root "$DESTDIR/usr/bin/fusermount3"
        \\chmod u+s "$DESTDIR/usr/bin/fusermount3"
        \\install -dm700 -g209 "$DESTDIR/etc/cups/ssl"
        \\install -Dm644 -o42 -g84 /dev/null "$DESTDIR/usr/share/demo/owned"
        \\chgrp 50 "$DESTDIR/usr/share/demo/owned"
        \\mkdir -p "$DESTDIR/dev"
        \\mknod "$DESTDIR/dev/fuse" -m 0666 c 10 229
        \\test -e "$DESTDIR/dev/fuse"
        \\test ! -c "$DESTDIR/dev/fuse"
        \\mv "$DESTDIR/dev/fuse" "$DESTDIR/dev/renamed"
        \\ln "$DESTDIR/dev/renamed" "$DESTDIR/dev/linked"
        \\mknod -m600 "$DESTDIR/dev/block" b 8 0
        \\HELPER
        \\  DESTDIR="$pkgdir" /bin/sh "$srcdir/install-helper.sh"
        \\  rm -r "$pkgdir/dev"
        \\  # Replacing a removed placeholder must not inherit its device type.
        \\  mkdir -p "$pkgdir/dev"
        \\  touch "$pkgdir/dev/fuse"
        \\}
    , null, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    var checked: usize = 0;
    while (try reader.next()) |entry| {
        const path = std.mem.trimEnd(u8, entry.path, "/");
        if (std.mem.eql(u8, path, "usr/bin/fusermount3")) {
            checked += 1;
            try testing.expectEqual(@as(i64, 0), entry.uid);
            try testing.expectEqual(@as(i64, 0), entry.gid);
            try testing.expectEqual(@as(u32, 0o4755), entry.permissions);
        } else if (std.mem.eql(u8, path, "usr/share/demo/owned")) {
            checked += 1;
            try testing.expectEqual(@as(i64, 42), entry.uid);
            try testing.expectEqual(@as(i64, 50), entry.gid);
        } else if (std.mem.eql(u8, path, "etc/cups/ssl")) {
            checked += 1;
            try testing.expectEqual(@as(i64, 209), entry.gid);
            try testing.expectEqual(@as(u32, 0o700), entry.permissions);
        } else if (std.mem.eql(u8, path, "dev/fuse")) {
            checked += 1;
            try testing.expectEqual(archive.EntryKind.regular_file, entry.kind);
        }
        try testing.expect(!std.mem.eql(u8, path, "dev/renamed"));
        try testing.expect(!std.mem.eql(u8, path, "dev/linked"));
        try testing.expect(!std.mem.eql(u8, path, "dev/block"));
    }
    try testing.expectEqual(@as(usize, 4), checked);
    const mtree_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/demo/.MTREE" });
    defer allocator.free(mtree_path);
    var gzip = try process_runner.run(allocator, io, &.{ "gzip", "-dc", mtree_path }, null, null);
    defer gzip.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), gzip.exit_code);
    var lines = std.mem.splitScalar(u8, gzip.stdout, '\n');
    var saw_fusermount = false;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "./usr/bin/fusermount3 ")) continue;
        saw_fusermount = true;
        try testing.expect(std.mem.indexOf(u8, line, "uid=0") != null);
        try testing.expect(std.mem.indexOf(u8, line, "gid=0") != null);
        try testing.expect(std.mem.indexOf(u8, line, "mode=4755") != null);
    }
    try testing.expect(saw_fusermount);
    const staged_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/demo/usr/bin/fusermount3" });
    defer allocator.free(staged_path);
    var stat = try process_runner.run(allocator, io, &.{ "stat", "-c", "%u:%g", staged_path }, null, null);
    defer stat.deinit(allocator);
    const expected_owner = try std.fmt.allocPrint(allocator, "{d}:{d}", .{ std.os.linux.geteuid(), std.os.linux.getegid() });
    defer allocator.free(expected_owner);
    try testing.expectEqual(@as(u8, 0), stat.exit_code);
    try testing.expectEqualStrings(expected_owner, std.mem.trim(u8, stat.stdout, " \r\n"));
    const wrapper = try fixture.temporary.dir.readFileAlloc(io, "wrapper-path", allocator, .limited(4096));
    defer allocator.free(wrapper);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, std.mem.trim(u8, wrapper, "\r\n"), .{}));
}

test "PackageBuilder parallel external helpers serialize metadata" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/parallel"
        \\  for i in {1..32}; do
        \\    touch "$pkgdir/usr/share/parallel/$i"
        \\    /bin/sh -ec 'chown "$1:$2" "$3"; chgrp "$2" "$3"' sh "$((40+i))" "$((80+i))" "$pkgdir/usr/share/parallel/$i" &
        \\  done
        \\  wait
        \\}
    , null, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    var checked: usize = 0;
    while (try reader.next()) |entry| {
        if (entry.kind != .regular_file or !std.mem.startsWith(u8, entry.path, "usr/share/parallel/")) continue;
        const index = try std.fmt.parseInt(i64, std.fs.path.basename(entry.path), 10);
        try testing.expectEqual(40 + index, entry.uid);
        try testing.expectEqual(80 + index, entry.gid);
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 32), checked);
}

test "PackageBuilder rejects unsafe external device operations" {
    const allocator = testing.allocator;
    const commands = [_][]const u8{
        "mknod \"$pkgdir/node\" c 10 229; mv \"$pkgdir/node\" \"$pkgdir/renamed\"",
        "mknod \"$pkgdir/node\" c 10 229; ln \"$pkgdir/node\" \"$pkgdir/linked\"; rm \"$pkgdir/node\"",
        "mknod \"$startdir/outside\" c 10 229",
        "ln -s \"$startdir\" \"$pkgdir/escape\"; mknod \"$pkgdir/escape/outside\" c 10 229",
        "touch \"$pkgdir/existing\"; mknod \"$pkgdir/existing\" c 10 229",
        "mknod \"$pkgdir/node\" c nope 229",
        "mknod \"$pkgdir/node\" --mode=invalid c 10 229",
        // External build tools can replace a helper's exit status or ignore it.
        "mknod \"$pkgdir/node\" c nope 229 || exit 1",
        "mknod \"$pkgdir/node\" c nope 229 || true",
        "touch \"$startdir/outside\"; chown 42:84 \"$startdir/outside\"",
    };
    for (commands) |command| {
        const content = try std.fmt.allocPrint(allocator,
            \\pkgname=demo
            \\pkgver=1
            \\arch=('any')
            \\package() {{
            \\  cat > "$srcdir/helper.sh" <<'HELPER'
            \\#!/bin/sh
            \\set -e
            \\pkgdir=$1
            \\startdir=$2
            \\command -v mknod > "$startdir/wrapper-path"
            \\{s}
            \\HELPER
            \\  /bin/sh "$srcdir/helper.sh" "$pkgdir" "$startdir"
            \\}}
        , .{command});
        defer allocator.free(content);
        var fixture = try Fixture.create(allocator, content, null, null);
        defer fixture.destroy();
        try testing.expectError(error.PrivilegedPackageOperationUnsupported, fixture.builder.BuildPackage());
        const wrapper = try fixture.temporary.dir.readFileAlloc(testing.io, "wrapper-path", allocator, .limited(4096));
        defer allocator.free(wrapper);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, std.mem.trim(u8, wrapper, "\r\n"), .{}));
    }
}

test "PackageBuilder simulates root ownership without host chown" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  printf payload > "$pkgdir/usr/share/demo/data"
        \\  chown root:root "$pkgdir/usr/share/demo/data"
        \\  install -o root -g root -m 0644 /dev/null "$pkgdir/usr/share/demo/installed"
        \\}
    , null, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);

    const staged_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/demo/usr/share/demo/data" });
    defer allocator.free(staged_path);
    var stat_result = try process_runner.run(allocator, io, &.{ "stat", "-c", "%u", staged_path }, null, null);
    defer stat_result.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), stat_result.exit_code);
    var expected_uid_buffer: [32]u8 = undefined;
    const expected_uid = try std.fmt.bufPrint(&expected_uid_buffer, "{d}", .{std.os.linux.geteuid()});
    try testing.expectEqualStrings(expected_uid, std.mem.trim(u8, stat_result.stdout, " \t\r\n"));

    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    var saw_data = false;
    var saw_installed = false;
    while (try reader.next()) |entry| {
        if (std.mem.eql(u8, entry.path, "usr/share/demo/data")) saw_data = true;
        if (std.mem.eql(u8, entry.path, "usr/share/demo/installed")) saw_installed = true;
        try testing.expectEqual(@as(i64, 0), entry.uid);
        try testing.expectEqual(@as(i64, 0), entry.gid);
    }
    try testing.expect(saw_data);
    try testing.expect(saw_installed);
}

test "PackageBuilder issue 2025 ownership journal is independent of package locale" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ "C.UTF-8", "comma" }) |locale| {
        const content = try std.fmt.allocPrint(allocator,
            \\pkgname=locale-ownership
            \\pkgver=1
            \\arch=('any')
            \\package() {{
            \\  export LOCPATH="$startdir/locales"
            \\  export LC_ALL={s}
            \\  before=$(/usr/bin/locale decimal_point)
            \\  [[ "$before" = '{s}' ]]
            \\  mkdir -p "$pkgdir/usr/share/demo/tree"
            \\  cd "$pkgdir/usr/share/demo"
            \\  touch root tree/data group helper external
            \\  chown -R root:root "$pkgdir"
            \\  chown root:root root
            \\  chown -R 1000:1000 tree
            \\  chgrp 50 group
            \\  install --owner=42 --group=84 -m644 /dev/null installed
            \\  ln -s tree/data link
            \\  chown -h 43:85 link
            \\  __shelly_record_ownership C 44:86 "$PWD/helper"
            \\  /bin/sh -ec 'chown 45:87 "$1"; chgrp 88 "$1"' sh "$PWD/external"
            \\  [[ "$LC_ALL" = '{s}' ]]
            \\  [[ "$(/usr/bin/locale decimal_point)" = "$before" ]]
            \\}}
        , .{ locale, if (std.mem.eql(u8, locale, "C.UTF-8")) "." else ",", locale });
        defer allocator.free(content);
        var fixture = try Fixture.create(allocator, content, null, null);
        defer fixture.destroy();

        if (std.mem.eql(u8, locale, "comma")) {
            // Minimal CI images omit /usr/share/i18n. Supply both inputs instead
            // of depending on installed locale sources or character maps.
            try fixture.temporary.dir.createDir(io, "locales", .default_dir);
            try fixture.temporary.dir.writeFile(io, .{ .sub_path = "locale-charmap", .data =
                \\<code_set_name> "ASCII"
                \\<mb_cur_min> 1
                \\<mb_cur_max> 1
                \\CHARMAP
                \\<U0000>..<U007F> \x00
                \\END CHARMAP
                \\
            });
            try fixture.temporary.dir.writeFile(io, .{ .sub_path = "locale-numeric", .data =
                \\LC_NUMERIC
                \\decimal_point ","
                \\thousands_sep "."
                \\grouping 3
                \\END LC_NUMERIC
                \\
            });
            var result = try process_runner.run(allocator, io, &.{
                "localedef", "--no-archive", "--quiet", "-c", "-i", "./locale-numeric", "-f", "./locale-charmap", "./locales/comma",
            }, fixture.build_dir, null);
            defer result.deinit(allocator);
            // -c emits default categories for those we omit; localedef returns
            // 1 for those warnings even with --quiet. Real errors still print
            // diagnostics. package() also verifies the loaded decimal point.
            try testing.expect(result.exit_code == 0 or result.exit_code == 1);
            try testing.expectEqualStrings("", result.stderr);
        }

        const artifacts = try fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        const expected = [_]struct { path: []const u8, uid: i64, gid: i64 }{
            .{ .path = "usr/share/demo/root", .uid = 0, .gid = 0 },
            .{ .path = "usr/share/demo/tree/data", .uid = 1000, .gid = 1000 },
            .{ .path = "usr/share/demo/group", .uid = 0, .gid = 50 },
            .{ .path = "usr/share/demo/installed", .uid = 42, .gid = 84 },
            .{ .path = "usr/share/demo/link", .uid = 43, .gid = 85 },
            .{ .path = "usr/share/demo/helper", .uid = 44, .gid = 86 },
            .{ .path = "usr/share/demo/external", .uid = 45, .gid = 88 },
        };
        var reader = try archive.Reader.init(allocator, artifacts[0].path);
        defer reader.deinit();
        var seen = @as([expected.len]bool, @splat(false));
        while (try reader.next()) |entry| {
            for (expected, 0..) |item, index| {
                if (!std.mem.eql(u8, entry.path, item.path)) continue;
                try testing.expectEqual(item.uid, entry.uid);
                try testing.expectEqual(item.gid, entry.gid);
                seen[index] = true;
            }
        }
        const host_owner = try std.fmt.allocPrint(allocator, "{d}:{d}", .{ std.os.linux.geteuid(), std.os.linux.getegid() });
        defer allocator.free(host_owner);
        for (expected, seen) |item, found| {
            try testing.expect(found);
            const staged_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/locale-ownership", item.path });
            defer allocator.free(staged_path);
            var stat = try process_runner.run(allocator, io, &.{ "stat", "-c", "%u:%g", staged_path }, null, null);
            defer stat.deinit(allocator);
            try testing.expectEqual(@as(u8, 0), stat.exit_code);
            try testing.expectEqualStrings(host_owner, std.mem.trim(u8, stat.stdout, " \t\r\n"));
        }
    }
}

test "PackageBuilder issue 2025 journal failures explain the reason in events and logs" {
    const allocator = testing.allocator;
    const cases = [_]struct { command: []const u8, reason: []const u8 }{
        .{ .command = "printf 'broken\\0' >> \"$__shelly_virtual_ownership_log\"", .reason = "InvalidVirtualOwnershipJournal" },
        .{ .command = "chown shelly-owner-that-does-not-exist \"$pkgdir/data\"", .reason = "UnknownVirtualOwner" },
    };
    for (cases) |case| {
        const Capture = struct {
            reason: []const u8,
            seen: bool = false,

            fn handle(data: ?*anyopaque, event: op_context.Event) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                switch (event) {
                    .failure => |failure| {
                        if (std.mem.indexOf(u8, failure.message, "Cannot read package ownership journal") != null and
                            std.mem.indexOf(u8, failure.message, self.reason) != null)
                            self.seen = true;
                    },
                    else => {},
                }
            }
        };
        var capture: Capture = .{ .reason = case.reason };
        const content = try std.fmt.allocPrint(allocator,
            \\pkgname=journal-failure
            \\pkgver=1
            \\arch=('any')
            \\package() {{
            \\  export LC_ALL=C
            \\  touch "$pkgdir/data"
            \\  {s}
            \\}}
        , .{case.command});
        defer allocator.free(content);
        var fixture = try Fixture.create(allocator, content, .{ .function = Capture.handle, .data = &capture }, null);
        defer fixture.destroy();
        try testing.expectError(error.PrivilegedPackageOperationUnsupported, fixture.builder.BuildPackage());
        try testing.expect(capture.seen);
        const log = try readOnlyBuildLog(allocator, testing.io, fixture.build_dir);
        defer allocator.free(log);
        try testing.expect(std.mem.indexOf(u8, log, "[error] Cannot read package ownership journal") != null);
        try testing.expect(std.mem.indexOf(u8, log, case.reason) != null);
    }
}

test "PackageBuilder preserves non-root virtual ownership and special modes" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  touch "$pkgdir/usr/share/demo/data"
        \\  chmod 4755 "$pkgdir/usr/share/demo/data"
        \\  chown 42:84 "$pkgdir/usr/share/demo/data"
        \\  chgrp 50 "$pkgdir/usr/share/demo/data"
        \\  install --mode=2755 --owner=42 -g50 /dev/null "$pkgdir/usr/share/demo/installed"
        \\}
    , null, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);

    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    var saw_data = false;
    var saw_installed = false;
    while (try reader.next()) |entry| {
        if (std.mem.eql(u8, entry.path, "usr/share/demo/data")) {
            saw_data = true;
            try testing.expectEqual(@as(i64, 42), entry.uid);
            try testing.expectEqual(@as(i64, 50), entry.gid);
            try testing.expectEqual(@as(u32, 0o4755), entry.permissions);
        } else if (std.mem.eql(u8, entry.path, "usr/share/demo/installed")) {
            saw_installed = true;
            try testing.expectEqual(@as(i64, 42), entry.uid);
            try testing.expectEqual(@as(i64, 50), entry.gid);
            try testing.expectEqual(@as(u32, 0o2755), entry.permissions);
        } else {
            try testing.expectEqual(@as(i64, 0), entry.uid);
            try testing.expectEqual(@as(i64, 0), entry.gid);
        }
    }
    try testing.expect(saw_data);
    try testing.expect(saw_installed);

    const mtree_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/demo/.MTREE" });
    defer allocator.free(mtree_path);
    var gzip = try process_runner.run(allocator, io, &.{ "gzip", "-dc", mtree_path }, null, null);
    defer gzip.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), gzip.exit_code);
    var lines = std.mem.splitScalar(u8, gzip.stdout, '\n');
    var saw_data_metadata = false;
    var saw_installed_metadata = false;
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "usr/share/demo/data") != null) {
            saw_data_metadata = true;
            try testing.expect(std.mem.indexOf(u8, line, "uid=42") != null);
            try testing.expect(std.mem.indexOf(u8, line, "gid=50") != null);
            try testing.expect(std.mem.indexOf(u8, line, "mode=4755") != null);
        }
        if (std.mem.indexOf(u8, line, "usr/share/demo/installed") != null) {
            saw_installed_metadata = true;
            try testing.expect(std.mem.indexOf(u8, line, "uid=42") != null);
            try testing.expect(std.mem.indexOf(u8, line, "gid=50") != null);
            try testing.expect(std.mem.indexOf(u8, line, "mode=2755") != null);
        }
    }
    try testing.expect(saw_data_metadata);
    try testing.expect(saw_installed_metadata);
}

test "PackageBuilder install option clusters preserve virtual ownership" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\arch=('any')
        \\options=('!strip')
        \\package() {
        \\  install -dm700 -g 209 "$pkgdir/etc/cups/ssl"
        \\  install -dm 700 -g209 "$pkgdir/etc/cups/spaced"
        \\  install -d -m700 --group=209 "$pkgdir/etc/cups/separated"
        \\  install -dg209 -m700 "$pkgdir/etc/cups/clustered" "$pkgdir/etc/cups/multiple"
        \\  install -do42 -g209 -m700 "$pkgdir/etc/cups/owner"
        \\  install -Dm644 -o42 -g209 /dev/null "$pkgdir/usr/share/demo/attached"
        \\  install -Dpo 42 -g209 -m644 /dev/null "$pkgdir/usr/share/demo/next"
        \\  install -Dpt"$pkgdir/usr/share/demo/target" -m644 -o42 -g209 /dev/null
        \\  install -DTm644 -o42 -g209 /dev/null "$pkgdir/usr/share/demo/no-target"
        \\  install -m644 -o42 -g209 /dev/null "$pkgdir/usr/share/demo/backup"
        \\  install -bSog -m644 -o42 -g209 /dev/null "$pkgdir/usr/share/demo/backup"
        \\  cd "$pkgdir"
        \\  install -dm700 -g209 -- -ssl
        \\  # Without ownership requests, preserve options delegated to coreutils.
        \\  install --debug -dm700 -- -g209
        \\}
    , null, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const Expected = struct { path: []const u8, uid: i64 = 0, gid: i64 = 209, mode: u32 = 0o700 };
    const expected = [_]Expected{
        .{ .path = "etc/cups/ssl" },
        .{ .path = "etc/cups/spaced" },
        .{ .path = "etc/cups/separated" },
        .{ .path = "etc/cups/clustered" },
        .{ .path = "etc/cups/multiple" },
        .{ .path = "etc/cups/owner", .uid = 42 },
        .{ .path = "usr/share/demo/attached", .uid = 42, .mode = 0o644 },
        .{ .path = "usr/share/demo/next", .uid = 42, .mode = 0o644 },
        .{ .path = "usr/share/demo/target/null", .uid = 42, .mode = 0o644 },
        .{ .path = "usr/share/demo/no-target", .uid = 42, .mode = 0o644 },
        .{ .path = "usr/share/demo/backup", .uid = 42, .mode = 0o644 },
        .{ .path = "usr/share/demo/backupog", .uid = 42, .mode = 0o644 },
        .{ .path = "-ssl" },
        .{ .path = "-g209", .gid = 0 },
    };

    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    var seen = @as([expected.len]bool, @splat(false));
    while (try reader.next()) |entry| {
        for (expected, 0..) |item, index| {
            if (!std.mem.eql(u8, std.mem.trimEnd(u8, entry.path, "/"), item.path)) continue;
            seen[index] = true;
            try testing.expectEqual(item.uid, entry.uid);
            try testing.expectEqual(item.gid, entry.gid);
            try testing.expectEqual(item.mode, entry.permissions);
        }
    }
    for (seen) |found| try testing.expect(found);

    const mtree_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/demo/.MTREE" });
    defer allocator.free(mtree_path);
    var gzip = try process_runner.run(allocator, io, &.{ "gzip", "-dc", mtree_path }, null, null);
    defer gzip.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), gzip.exit_code);
    for (expected) |item| {
        const prefix = try std.fmt.allocPrint(allocator, "./{s} ", .{item.path});
        defer allocator.free(prefix);
        const metadata = try std.fmt.allocPrint(allocator, "uid={d} gid={d} mode={o}", .{ item.uid, item.gid, item.mode });
        defer allocator.free(metadata);
        var lines = std.mem.splitScalar(u8, gzip.stdout, '\n');
        var found = false;
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, prefix)) continue;
            found = true;
            var fields = std.mem.tokenizeScalar(u8, metadata, ' ');
            while (fields.next()) |field| {
                var actual_fields = std.mem.tokenizeScalar(u8, line, ' ');
                var matched = false;
                while (actual_fields.next()) |actual| {
                    if (std.mem.eql(u8, field, actual)) matched = true;
                }
                try testing.expect(matched);
            }
        }
        try testing.expect(found);

        const staged_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/demo", item.path });
        defer allocator.free(staged_path);
        var stat_result = try process_runner.run(allocator, io, &.{ "stat", "-c", "%u:%g", staged_path }, null, null);
        defer stat_result.deinit(allocator);
        try testing.expectEqual(@as(u8, 0), stat_result.exit_code);
        const host_owner = try std.fmt.allocPrint(allocator, "{d}:{d}", .{ std.os.linux.geteuid(), std.os.linux.getegid() });
        defer allocator.free(host_owner);
        try testing.expectEqualStrings(host_owner, std.mem.trim(u8, stat_result.stdout, " \t\r\n"));
    }
}

test "PackageBuilder install rejects unsupported and malformed ownership options" {
    const allocator = testing.allocator;
    const cases = [_]struct { command: []const u8, diagnostic: []const u8 }{
        .{ .command = "install -dm700 -g", .diagnostic = "install requires an argument for: -g" },
        .{ .command = "install -dm", .diagnostic = "install requires an argument for: -m" },
        .{ .command = "install -do '' \"$pkgdir/rejected\"", .diagnostic = "install requires a nonempty argument for: -o" },
        .{ .command = "install --group= -dm700 \"$pkgdir/rejected\"", .diagnostic = "install requires a nonempty argument for: --group=" },
        .{ .command = "install -dQg209 \"$pkgdir/rejected\"", .diagnostic = "install cannot record ownership with unsupported option: -Q" },
        .{ .command = "install --debug -dg209 \"$pkgdir/rejected\"", .diagnostic = "install cannot record ownership with unsupported option: --debug" },
    };
    for (cases) |case| {
        const Capture = struct {
            expected: []const u8,
            seen: std.atomic.Value(bool) = .init(false),

            fn handle(data: ?*anyopaque, event: op_context.Event) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                switch (event) {
                    .status => |status| {
                        if (std.mem.indexOf(u8, status.message, self.expected) != null)
                            self.seen.store(true, .release);
                    },
                    else => {},
                }
            }
        };
        var capture: Capture = .{ .expected = case.diagnostic };
        const content = try std.fmt.allocPrint(allocator,
            \\pkgname=demo
            \\pkgver=1
            \\arch=('any')
            \\package() {{
            \\  {s}
            \\}}
        , .{case.command});
        defer allocator.free(content);
        var fixture = try Fixture.create(allocator, content, .{ .function = Capture.handle, .data = &capture }, null);
        defer fixture.destroy();
        try testing.expectError(error.PrivilegedPackageOperationUnsupported, fixture.builder.BuildPackage());
        try testing.expect(capture.seen.load(.acquire));
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, "pkg/demo/rejected", .{}));
    }
}

test "PackageBuilder supports Arch xorg-server source package ownership" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgbase=xorg-server
        \\pkgname=('xorg-server-src')
        \\pkgver=1
        \\arch=('any')
        \\build() {
        \\  mkdir -p xorg-server/man
        \\  echo 'manual source' > xorg-server/man/Xserver.man
        \\  echo 'license' > xorg-server/COPYING
        \\  tar czf ${pkgbase}-${pkgver}.tar.gz ${pkgbase}
        \\}
        \\package_xorg-server-src() {
        \\  install -d "${pkgdir}"/usr/src/
        \\  cd "${pkgdir}"/usr/src/
        \\  tar xvf "${srcdir}/${pkgbase}-${pkgver}.tar.gz"
        \\  chown root:root --recursive ${pkgbase}
        \\  install -m644 -Dt "${pkgdir}/usr/share/licenses/${pkgname}" "${pkgbase}"/COPYING
        \\}
    , null, "xorg-server-src");
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    var saw_manual = false;
    var saw_license = false;
    while (try reader.next()) |entry| {
        try testing.expectEqual(@as(i64, 0), entry.uid);
        try testing.expectEqual(@as(i64, 0), entry.gid);
        if (std.mem.eql(u8, entry.path, "usr/src/xorg-server/man/Xserver.man")) saw_manual = true;
        if (std.mem.eql(u8, entry.path, "usr/share/licenses/xorg-server-src/COPYING")) saw_license = true;
    }
    try testing.expect(saw_manual);
    try testing.expect(saw_license);
}

test "PackageBuilder ownership options can follow operands and respect double dash" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=ownership-options
        \\pkgver=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/tree/nested"
        \\  cd "$pkgdir"
        \\  touch tree/nested/data ./--recursive ./-h
        \\  chown 41:81 --recursive tree
        \\  chgrp 82 tree -R
        \\  /bin/sh -ec 'chown 43:83 tree -R; chgrp 84 --recursive tree'
        \\  chown 45:85 -- --recursive -h
        \\  chgrp 86 -- --recursive -h
        \\}
    , null, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    var checked: usize = 0;
    while (try reader.next()) |entry| {
        const path = std.mem.trimEnd(u8, entry.path, "/");
        if (std.mem.eql(u8, path, "tree") or std.mem.startsWith(u8, path, "tree/")) {
            checked += 1;
            try testing.expectEqual(@as(i64, 43), entry.uid);
            try testing.expectEqual(@as(i64, 84), entry.gid);
        } else if (std.mem.eql(u8, path, "--recursive") or std.mem.eql(u8, path, "-h")) {
            checked += 1;
            try testing.expectEqual(@as(i64, 45), entry.uid);
            try testing.expectEqual(@as(i64, 86), entry.gid);
        }
    }
    try testing.expectEqual(@as(usize, 5), checked);
}

test "PackageBuilder virtual ownership follows identities and recursive snapshots" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=identity-demo
        \\pkgver=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/identity/tree"
        \\  touch "$pkgdir/usr/share/identity/renamed"
        \\  chown 41:81 "$pkgdir/usr/share/identity/renamed"
        \\  mv "$pkgdir/usr/share/identity/renamed" "$pkgdir/usr/share/identity/final"
        \\  touch "$pkgdir/usr/share/identity/replaced"
        \\  chown 42:82 "$pkgdir/usr/share/identity/replaced"
        \\  rm "$pkgdir/usr/share/identity/replaced"
        \\  touch "$pkgdir/usr/share/identity/replaced"
        \\  touch "$pkgdir/usr/share/identity/tree/existing"
        \\  chown -R 43:83 "$pkgdir/usr/share/identity/tree"
        \\  touch "$pkgdir/usr/share/identity/tree/later"
        \\  touch "$pkgdir/usr/share/identity/hard"
        \\  ln "$pkgdir/usr/share/identity/hard" "$pkgdir/usr/share/identity/hard-link"
        \\  chown 45:85 "$pkgdir/usr/share/identity/hard"
        \\  touch "$pkgdir/usr/share/identity/symlink-target"
        \\  ln -s symlink-target "$pkgdir/usr/share/identity/symlink"
        \\  chown -h 46:86 "$pkgdir/usr/share/identity/symlink"
        \\}
    , null, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    var checked: usize = 0;
    while (try reader.next()) |entry| {
        const entry_path = std.mem.trimEnd(u8, entry.path, "/");
        if (std.mem.eql(u8, entry_path, "usr/share/identity/final")) {
            checked += 1;
            try testing.expectEqual(@as(i64, 41), entry.uid);
            try testing.expectEqual(@as(i64, 81), entry.gid);
        } else if (std.mem.eql(u8, entry_path, "usr/share/identity/replaced") or
            std.mem.eql(u8, entry_path, "usr/share/identity/tree/later"))
        {
            checked += 1;
            try testing.expectEqual(@as(i64, 0), entry.uid);
            try testing.expectEqual(@as(i64, 0), entry.gid);
        } else if (std.mem.eql(u8, entry_path, "usr/share/identity/tree") or
            std.mem.eql(u8, entry_path, "usr/share/identity/tree/existing"))
        {
            checked += 1;
            try testing.expectEqual(@as(i64, 43), entry.uid);
            try testing.expectEqual(@as(i64, 83), entry.gid);
        } else if (std.mem.eql(u8, entry_path, "usr/share/identity/hard") or
            std.mem.eql(u8, entry_path, "usr/share/identity/hard-link"))
        {
            checked += 1;
            try testing.expectEqual(@as(i64, 45), entry.uid);
            try testing.expectEqual(@as(i64, 85), entry.gid);
        } else if (std.mem.eql(u8, entry_path, "usr/share/identity/symlink")) {
            checked += 1;
            try testing.expectEqual(archive.EntryKind.symbolic_link, entry.kind);
            try testing.expectEqual(@as(i64, 46), entry.uid);
            try testing.expectEqual(@as(i64, 86), entry.gid);
        }
    }
    try testing.expectEqual(@as(usize, 8), checked);
}

test "PackageBuilder isolates virtual ownership between split members" {
    const allocator = testing.allocator;
    const content =
        \\pkgbase=ownership-split
        \\pkgname=('ownership-one' 'ownership-two')
        \\pkgver=1
        \\arch=('any')
        \\package_ownership-one() {
        \\  mkdir -p "$pkgdir/usr/share/ownership"
        \\  touch "$pkgdir/usr/share/ownership/data"
        \\  /bin/sh -ec 'chown 44:84 "$1"; mknod "$2" c 10 229; rm "$2"' sh "$pkgdir/usr/share/ownership/data" "$pkgdir/temporary-node"
        \\}
        \\package_ownership-two() {
        \\  mkdir -p "$pkgdir/usr/share/ownership"
        \\  touch "$pkgdir/usr/share/ownership/data"
        \\}
    ;
    const requested = [_][]const u8{ "ownership-one", "ownership-two" };
    var fixture = try Fixture.createMany(allocator, content, &requested, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    for (artifacts, 0..) |artifact, index| {
        var reader = try archive.Reader.init(allocator, artifact.path);
        defer reader.deinit();
        var saw_data = false;
        while (try reader.next()) |entry| {
            if (!std.mem.eql(u8, entry.path, "usr/share/ownership/data")) continue;
            saw_data = true;
            try testing.expectEqual(@as(i64, if (index == 0) 44 else 0), entry.uid);
            try testing.expectEqual(@as(i64, if (index == 0) 84 else 0), entry.gid);
        }
        try testing.expect(saw_data);
    }
}

test "PackageBuilder rejects malformed virtual ownership" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  install --owner= /dev/null "$pkgdir/usr/share/demo/installed"
        \\}
    , null, null);
    defer fixture.destroy();

    try testing.expectError(
        error.PrivilegedPackageOperationUnsupported,
        fixture.builder.BuildPackage(),
    );
}

test "PackageBuilder rejects unresolved and out-of-package virtual ownership" {
    const allocator = testing.allocator;
    var unresolved = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  touch "$pkgdir/usr/share/demo/data"
        \\  chown shelly-owner-that-does-not-exist "$pkgdir/usr/share/demo/data"
        \\}
    , null, null);
    defer unresolved.destroy();
    try testing.expectError(
        error.PrivilegedPackageOperationUnsupported,
        unresolved.builder.BuildPackage(),
    );

    var outside = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\arch=('any')
        \\package() {
        \\  touch "$startdir/outside"
        \\  chown 42:84 "$startdir/outside"
        \\}
    , null, null);
    defer outside.destroy();
    try testing.expectError(
        error.PrivilegedPackageOperationUnsupported,
        outside.builder.BuildPackage(),
    );
}

test "PackageBuilder runs source-less execution steps inside srcdir" {
    const allocator = testing.allocator;
    const io = testing.io;

    var capture: CompletionCapture = .{};
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1.0
        \\arch=('any')
        \\
        \\build() {
        \\  echo built > build-marker
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\  echo packaged > "$pkgdir/package-marker"
        \\}
    , .{ .function = CompletionCapture.handle, .data = &capture }, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    const artifact = artifacts[0];

    // makepkg enters $srcdir even when the PKGBUILD has no sources.
    try fixture.temporary.dir.access(io, "src/build-marker", .{});
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "build-marker", .{}));
    try fixture.temporary.dir.access(io, "pkg/demo/package-marker", .{});

    // The artifact identifies the built package and owns its storage
    // (deinit above must not free borrowed memory).
    try testing.expectEqualStrings("demo", artifact.package_name);
    try testing.expect(artifact.path.len > 0);
    try testing.expect(std.mem.endsWith(u8, artifact.path, "demo-1.0-any.pkg.tar.zst"));
    try std.Io.Dir.cwd().access(io, artifact.path, .{});

    // The operation completed successfully.
    try testing.expectEqual(op_context.CompletionStatus.success, capture.completion.?);
}

test "PackageBuilder provides makepkg messaging helpers to lifecycle steps" {
    const allocator = testing.allocator;
    const io = testing.io;

    var fixture = try Fixture.create(allocator,
        \\pkgname=messaging-demo
        \\pkgver=1.0
        \\arch=('any')
        \\
        \\build() {
        \\  msg 'building %s' "$pkgname"
        \\  msg2 'compiling'
        \\  plain 'detail line'
        \\  plainerr 'detail on stderr'
        \\  warning 'non-fatal warning'
        \\  error 'non-fatal error message'
        \\  echo built > build-marker
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\  echo packaged > "$pkgdir/package-marker"
        \\}
    , null, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);

    // Like makepkg, error() reports without aborting the step.
    try fixture.temporary.dir.access(io, "src/build-marker", .{});
    try fixture.temporary.dir.access(io, "pkg/messaging-demo/package-marker", .{});
}

test "PackageBuilder emits makepkg-compatible BUILDINFO and MTREE metadata" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=metadata-demo
        \\pkgver=2
        \\pkgrel=3
        \\arch=('any')
        \\options=('!lto' '!debug')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/metadata-demo"
        \\  printf 'artifact payload\n' > "$pkgdir/usr/share/metadata-demo/data"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const build_info = try readPackageEntry(allocator, artifacts[0].path, ".BUILDINFO");
    defer allocator.free(build_info);
    var pkgbuild_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(pkgbuild_content, &pkgbuild_digest, .{});
    const digest_hex = std.fmt.bytesToHex(pkgbuild_digest, .lower);
    const digest_line = try std.fmt.allocPrint(allocator, "pkgbuild_sha256sum = {s}\n", .{digest_hex});
    defer allocator.free(digest_line);
    const buildtool_line = try std.fmt.allocPrint(allocator, "buildtoolver = {s}\n", .{package_options.version});
    defer allocator.free(buildtool_line);
    try testing.expect(std.mem.indexOf(u8, build_info, digest_line) != null);
    try testing.expect(std.mem.indexOf(u8, build_info, buildtool_line) != null);
    try testing.expect(std.mem.indexOf(u8, build_info, "buildenv = !distcc\n") != null);
    try testing.expect(std.mem.indexOf(u8, build_info, "buildenv = (!distcc") == null);
    try testing.expect(std.mem.indexOf(u8, build_info, "options = strip\n") != null);
    try testing.expect(std.mem.indexOf(u8, build_info, "options = !lto\n") != null);
    try testing.expect(std.mem.indexOf(u8, build_info, "installed = base-1-1-any\n") != null);
    try testing.expect(std.mem.indexOf(u8, build_info, "startdir = ") != null);

    const pkg_info = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(pkg_info);
    try testing.expect(std.mem.indexOf(u8, pkg_info, "packager = Unknown Packager\n") != null);

    const mtree_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/metadata-demo/.MTREE" });
    defer allocator.free(mtree_path);
    var gzip = try process_runner.run(allocator, io, &.{ "gzip", "-dc", mtree_path }, null, null);
    defer gzip.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), gzip.exit_code);
    var payload_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("artifact payload\n", &payload_digest, .{});
    const payload_hex = std.fmt.bytesToHex(payload_digest, .lower);
    try testing.expect(std.mem.indexOf(u8, gzip.stdout, &payload_hex) != null);
    try testing.expect(std.mem.indexOf(u8, gzip.stdout, "sha256digest=") != null);
}

test "PackageBuilder BUILDINFO contains packages from the selected native database" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=native-metadata-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/native-metadata-demo"
        \\  printf 'payload\n' > "$pkgdir/usr/share/native-metadata-demo/data"
        \\}
    , null, null);
    defer fixture.destroy();
    const database = try std.fs.path.join(allocator, &.{ fixture.build_dir, "metadata-db" });
    defer allocator.free(database);
    const local = try std.fs.path.join(allocator, &.{ database, "local/build-dep-1-1" });
    defer allocator.free(local);
    try std.Io.Dir.cwd().createDirPath(io, local);
    const version_path = try std.fs.path.join(allocator, &.{ database, "local/ALPM_DB_VERSION" });
    defer allocator.free(version_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = version_path, .data = "9\n" });
    var directory = try std.Io.Dir.cwd().openDir(io, local, .{});
    defer directory.close(io);
    try directory.writeFile(io, .{ .sub_path = "desc", .data = "%NAME%\nbuild-dep\n\n%VERSION%\n1-1\n\n%ARCH%\nany\n\n%REASON%\n1\n\n%VALIDATION%\nnone\n\n" });
    try directory.writeFile(io, .{ .sub_path = "files", .data = "%FILES%\n\n" });
    const config_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "metadata.conf" });
    defer allocator.free(config_path);
    const config = try std.fmt.allocPrint(allocator, "[options]\nDBPath = {s}\nCacheDir = {s}/cache\nGPGDir = {s}/gnupg\nLogFile = {s}/log\n", .{ database, fixture.build_dir, fixture.build_dir, fixture.build_dir });
    defer allocator.free(config);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = config });
    fixture.builder.options.installed_packages = null;
    fixture.builder.options.native_database = .{ .backend = .rlpm, .config_path = config_path };
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const build_info = try readPackageEntry(allocator, artifacts[0].path, ".BUILDINFO");
    defer allocator.free(build_info);
    try testing.expect(std.mem.indexOf(u8, build_info, "installed = build-dep-1-1-any\n") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, build_info, "installed = "));
}

test "PackageBuilder package carch relabels artifacts while PKGBUILD evaluation keeps build carch" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=package-carch-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\depends_x86_64=('carch-dependency')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/package-carch-demo"
        \\  printf '%s\n' "$CARCH" > "$pkgdir/usr/share/package-carch-demo/carch"
        \\}
    , null, null);
    defer fixture.destroy();
    fixture.builder.shellybuild_config.package.carch = "x86_64_v3";

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try testing.expect(std.mem.endsWith(u8, artifacts[0].path, "/package-carch-demo-1-1-x86_64_v3.pkg.tar.zst"));

    const pkg_info = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(pkg_info);
    try testing.expect(std.mem.indexOf(u8, pkg_info, "arch = x86_64_v3\n") != null);
    try testing.expect(std.mem.indexOf(u8, pkg_info, "depend = carch-dependency\n") != null);
    const build_info = try readPackageEntry(allocator, artifacts[0].path, ".BUILDINFO");
    defer allocator.free(build_info);
    try testing.expect(std.mem.indexOf(u8, build_info, "pkgarch = x86_64_v3\n") != null);
    const evaluated_carch = try readPackageEntry(allocator, artifacts[0].path, "usr/share/package-carch-demo/carch");
    defer allocator.free(evaluated_carch);
    try testing.expectEqualStrings("x86_64\n", evaluated_carch);
}

test "PackageBuilder package carch leaves arch any packages untouched" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=package-carch-any-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/package-carch-any-demo"
        \\}
    , null, null);
    defer fixture.destroy();
    fixture.builder.shellybuild_config.package.carch = "x86_64_v3";

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expect(std.mem.endsWith(u8, artifacts[0].path, "/package-carch-any-demo-1-1-any.pkg.tar.zst"));
    const pkg_info = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(pkg_info);
    try testing.expect(std.mem.indexOf(u8, pkg_info, "arch = any\n") != null);
}

fn expectPackageArchitecture(allocator: std.mem.Allocator, artifact: builder_mod.BuildArtifact, file_name: []const u8, architecture: []const u8) !void {
    try testing.expect(std.mem.endsWith(u8, artifact.path, file_name));
    const pkg_info = try readPkgInfo(allocator, artifact.path);
    defer allocator.free(pkg_info);
    const arch_line = try std.fmt.allocPrint(allocator, "arch = {s}\n", .{architecture});
    defer allocator.free(arch_line);
    try testing.expect(std.mem.indexOf(u8, pkg_info, arch_line) != null);
    const build_info = try readPackageEntry(allocator, artifact.path, ".BUILDINFO");
    defer allocator.free(build_info);
    const pkgarch_line = try std.fmt.allocPrint(allocator, "pkgarch = {s}\n", .{architecture});
    defer allocator.free(pkgarch_line);
    try testing.expect(std.mem.indexOf(u8, build_info, pkgarch_line) != null);
}

test "PackageBuilder package carch labels each split member independently" {
    const allocator = testing.allocator;
    const content =
        \\pkgbase=package-carch-split
        \\pkgname=('package-carch-split-bin' 'package-carch-split-data')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\package_package-carch-split-bin() {
        \\  mkdir -p "$pkgdir/usr/bin"
        \\  printf bin > "$pkgdir/usr/bin/package-carch-split"
        \\}
        \\package_package-carch-split-data() {
        \\  arch=('any')
        \\  mkdir -p "$pkgdir/usr/share/package-carch-split"
        \\  printf data > "$pkgdir/usr/share/package-carch-split/data"
        \\}
    ;
    const requested = [_][]const u8{ "package-carch-split-bin", "package-carch-split-data" };
    var fixture = try Fixture.createMany(allocator, content, &requested, null);
    defer fixture.destroy();
    fixture.builder.shellybuild_config.package.carch = "x86_64_v3";

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 2), artifacts.len);
    for (artifacts) |artifact| {
        if (std.mem.eql(u8, artifact.package_name, "package-carch-split-bin")) {
            try expectPackageArchitecture(allocator, artifact, "/package-carch-split-bin-1-1-x86_64_v3.pkg.tar.zst", "x86_64_v3");
        } else {
            try testing.expectEqualStrings("package-carch-split-data", artifact.package_name);
            try expectPackageArchitecture(allocator, artifact, "/package-carch-split-data-1-1-any.pkg.tar.zst", "any");
        }
    }
}

test "PackageBuilder arch support check keeps build carch when package carch is set" {
    // Contract: package.carch only relabels artifacts. A member that declares
    // only the package architecture is unsupported for build.carch and skipped;
    // if the support check ever used packageCarch(), it would be built too.
    const allocator = testing.allocator;
    const content =
        \\pkgbase=package-carch-contract
        \\pkgname=('package-carch-contract-native' 'package-carch-contract-v3-only')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64' 'x86_64_v3')
        \\package_package-carch-contract-native() {
        \\  mkdir -p "$pkgdir/usr/share/native"
        \\}
        \\package_package-carch-contract-v3-only() {
        \\  arch=('x86_64_v3')
        \\  mkdir -p "$pkgdir/usr/share/v3-only"
        \\}
    ;
    const requested = [_][]const u8{ "package-carch-contract-native", "package-carch-contract-v3-only" };
    var fixture = try Fixture.createMany(allocator, content, &requested, null);
    defer fixture.destroy();
    try testing.expectEqualStrings("x86_64", fixture.builder.shellybuild_config.build.carch);
    fixture.builder.shellybuild_config.package.carch = "x86_64_v3";

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try testing.expectEqualStrings("package-carch-contract-native", artifacts[0].package_name);
    try expectPackageArchitecture(allocator, artifacts[0], "/package-carch-contract-native-1-1-x86_64_v3.pkg.tar.zst", "x86_64_v3");
}

test "PackageBuilder SRCDEST keeps auxiliary downloads visible during make install issue 2017" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=srcdest-make-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\prepare() {
        \\  printf fixture > "${SRCDEST:-$PWD}/DRV_WiFi_MTK_MT7925_MT7927_fixture.zip"
        \\}
        \\build() {
        \\  local _zips=("${SRCDEST:-$PWD}"/DRV_WiFi_MTK_MT7925_MT7927*.zip)
        \\  make -C "$startdir" sources DRIVER_ZIP="${_zips[0]}" SRCDIR="$srcdir/_build"
        \\}
        \\package() {
        \\  make -C "$startdir" install SRCDIR="$srcdir/_build" DESTDIR="$pkgdir"
        \\}
    , null, null);
    defer fixture.destroy();
    // The upstream Makefile's phony prerequisite reruns source preparation
    // during install, this time locating the ZIP relative to startdir.
    try fixture.temporary.dir.writeFile(testing.io, .{
        .sub_path = "Makefile",
        .data = "DRIVER_ZIP ?= $(firstword $(wildcard DRV_WiFi_MTK_MT7925_MT7927*.zip))\n" ++
            "STAMP := $(SRCDIR)/.sources-done\n" ++
            ".PHONY: sources install check-version\n" ++
            "check-version:\n\t@true\n" ++
            "sources: $(STAMP)\n" ++
            "$(STAMP): check-version\n" ++
            "\t@test -n \"$(DRIVER_ZIP)\" && test -f \"$(DRIVER_ZIP)\"\n" ++
            "\t@mkdir -p \"$(SRCDIR)\"\n" ++
            "\t@cp \"$(DRIVER_ZIP)\" \"$(SRCDIR)/payload\"\n" ++
            "\t@touch \"$(STAMP)\"\n" ++
            "install: sources\n" ++
            "\t@mkdir -p \"$(DESTDIR)/usr/share/srcdest-make-demo\"\n" ++
            "\t@cp \"$(SRCDIR)/payload\" \"$(DESTDIR)/usr/share/srcdest-make-demo/payload\"\n",
    });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const environ: std.process.Environ = .{ .block = try environment.createPosixBlock(allocator, .{}) };
    defer environ.block.deinit(allocator);
    fixture.builder.environ = environ;
    const artifacts = try fixture.builder.run();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const output = try readPackageEntry(allocator, artifacts[0].path, "usr/share/srcdest-make-demo/payload");
    defer allocator.free(output);
    try testing.expectEqualStrings("fixture", output);
    try fixture.temporary.dir.access(testing.io, "DRV_WiFi_MTK_MT7925_MT7927_fixture.zip", .{});
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, "src/DRV_WiFi_MTK_MT7925_MT7927_fixture.zip", .{}));
}

test "PackageBuilder SRCDEST matches the source cache in metadata SRCINFO and every lifecycle step" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content =
        \\pkgname=srcdest-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\pkgdesc="$SRCDEST"
        \\_record_source_destination() {
        \\  [[ "$SRCDEST" = "$pkgdesc" ]]
        \\  [[ "$(bash -c 'printf %s "$SRCDEST"')" = "$SRCDEST" ]]
        \\  printf '%s\n' "$SRCDEST" >> "$SRCDEST/phases"
        \\}
        \\verify() { _record_source_destination; }
        \\prepare() { _record_source_destination; }
        \\pkgver() { _record_source_destination; printf '1\n'; }
        \\build() { _record_source_destination; }
        \\check() { _record_source_destination; }
        \\package() {
        \\  _record_source_destination
        \\  mkdir -p "$pkgdir/usr/share/srcdest-demo"
        \\  cp "$SRCDEST/phases" "$pkgdir/usr/share/srcdest-demo/phases"
        \\}
    ;
    for ([_]bool{ false, true }) |separate_cache| {
        var fixture = try Fixture.create(allocator, content, null, null);
        defer fixture.destroy();
        var cache = std.testing.tmpDir(.{});
        defer cache.cleanup();
        try cache.dir.createDirPath(io, "source cache 'quoted' $literal");
        const cache_path = try cache.dir.realPathFileAlloc(io, "source cache 'quoted' $literal", allocator);
        defer allocator.free(cache_path);
        const destination = if (separate_cache) cache_path else fixture.build_dir;
        fixture.builder.options.source_destination = destination;
        fixture.builder.options.sources_prepared = false;
        fixture.builder.options.skip_source_pgp_verification = false;
        fixture.builder.options.run_verify = true;
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        try environment.put("SRCDEST", "/inherited/wrong-source-cache");
        const environ: std.process.Environ = .{ .block = try environment.createPosixBlock(allocator, .{}) };
        defer environ.block.deinit(allocator);
        fixture.builder.environ = environ;
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
        const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
        defer allocator.free(path);
        fixture.builder.options.pkgbuild_path = path;
        var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
        defer operation.finish(.success);
        var review = try fixture.builder.prepareFinalReviewWithOperation(&operation);
        defer review.deinit();
        fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
        fixture.builder.options.reviewed_files = review.reviewed_files;
        fixture.builder.options.install_scripts = review.install_scripts;
        var srcinfo: std.Io.Writer.Allocating = .init(allocator);
        defer srcinfo.deinit();
        try fixture.builder.writeSrcinfoWithOperation(&operation, &srcinfo.writer);
        const description = try std.fmt.allocPrint(allocator, "pkgdesc = {s}\n", .{destination});
        defer allocator.free(description);
        try testing.expect(std.mem.indexOf(u8, srcinfo.written(), description) != null);
        const phases_path = try std.fs.path.join(allocator, &.{ destination, "phases" });
        defer allocator.free(phases_path);
        const srcinfo_phases = try std.Io.Dir.cwd().readFileAlloc(io, phases_path, allocator, .unlimited);
        defer allocator.free(srcinfo_phases);
        const expected_srcinfo_phases = try std.fmt.allocPrint(allocator, "{0s}\n{0s}\n{0s}\n", .{destination});
        defer allocator.free(expected_srcinfo_phases);
        try testing.expectEqualStrings(expected_srcinfo_phases, srcinfo_phases);
        try std.Io.Dir.cwd().deleteFile(io, phases_path);
        const artifacts = try fixture.builder.runWithOperation(&operation);
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        const output = try readPackageEntry(allocator, artifacts[0].path, "usr/share/srcdest-demo/phases");
        defer allocator.free(output);
        const expected = try std.fmt.allocPrint(allocator, "{0s}\n{0s}\n{0s}\n{0s}\n{0s}\n{0s}\n", .{destination});
        defer allocator.free(expected);
        try testing.expectEqualStrings(expected, output);
        try testing.expectEqualStrings("/inherited/wrong-source-cache", environ.getPosix("SRCDEST").?);
    }
}

test "PackageBuilder uses configured PATH for metadata SRCINFO and lifecycle steps" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content =
        \\pkgname=path-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\_metadata_path="$PATH"
        \\pkgdesc="$(/usr/bin/env printf)"
        \\build() {
        \\  [[ "$PATH" = "$_metadata_path" ]]
        \\  [[ "$(/usr/bin/env printf)" = 'configured tool' ]]
        \\  status=0
        \\  /usr/bin/env shelly-missing-command-1931 2>/dev/null || status=$?
        \\  [[ "$status" = 127 ]]
        \\}
        \\package() {
        \\  # Packaging prepends private metadata wrappers; configured tools follow.
        \\  [[ "${PATH#*:}" = "$_metadata_path" ]]
        \\  [[ -x "${PATH%%:*}/chown" ]]
        \\  mkdir -p "$pkgdir/usr/share/path-demo"
        \\  /usr/bin/env printf > "$pkgdir/usr/share/path-demo/tool"
        \\}
    ;
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.createDirPath(io, "tools");
    try fixture.temporary.dir.writeFile(io, .{
        .sub_path = "tools/printf",
        .flags = .{ .permissions = .fromMode(0o755) },
        .data = "#!/bin/sh\nprintf '%s' 'configured tool'\n",
    });
    const tools_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "tools" });
    defer allocator.free(tools_path);
    fixture.builder.shellybuild_config.build.extra_path = &.{tools_path};

    // A real inaccessible directory reproduces EACCES without assuming /root
    // has any particular permissions on the host running the suite.
    var blocked = std.testing.tmpDir(.{});
    defer blocked.cleanup();
    const blocked_path = try blocked.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(blocked_path);
    var blocked_directory = try blocked.dir.openDir(io, ".", .{ .iterate = true });
    defer blocked_directory.close(io);
    try blocked_directory.setPermissions(io, .fromMode(0o000));
    defer blocked_directory.setPermissions(io, .fromMode(0o700)) catch {};
    var environment = try testing.environ.createMap(allocator);
    defer environment.deinit();
    const contaminated = try std.fmt.allocPrint(allocator, "/usr/bin:/bin:{s}/bin", .{blocked_path});
    defer allocator.free(contaminated);
    try environment.put("PATH", contaminated);
    const environ: std.process.Environ = .{ .block = try environment.createPosixBlock(allocator, .{}) };
    defer environ.block.deinit(allocator);
    fixture.builder.environ = environ;

    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.success);
    var review = try fixture.builder.prepareFinalReviewWithOperation(&operation);
    defer review.deinit();
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;
    fixture.builder.options.install_scripts = review.install_scripts;
    var srcinfo: std.Io.Writer.Allocating = .init(allocator);
    defer srcinfo.deinit();
    try fixture.builder.writeSrcinfoWithOperation(&operation, &srcinfo.writer);
    try testing.expect(std.mem.indexOf(u8, srcinfo.written(), "pkgdesc = configured tool") != null);
    const artifacts = try fixture.builder.runWithOperation(&operation);
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const output = try readPackageEntry(allocator, artifacts[0].path, "usr/share/path-demo/tool");
    defer allocator.free(output);
    try testing.expectEqualStrings("configured tool", output);
    try testing.expect(std.mem.indexOf(u8, fixture.builder.environ.getPosix("PATH").?, blocked_path) == null);
}

test "PackageBuilder build.env reaches metadata SRCINFO and lifecycle steps" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content =
        \\pkgname=explicit-env-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\pkgdesc="$JAVA_HOME"
        \\options=('!buildflags' '!makeflags' '!lto')
        \\prepare() { printf '%s\n' "$JAVA_HOME" > "$startdir/phases"; }
        \\build() {
        \\  [[ "$BUILD_ENV_LITERAL" = '$HOME/~/$(touch should-not-run); "quoted"' ]]
        \\  [[ ${BUILD_ENV_EMPTY+x} = x && -z $BUILD_ENV_EMPTY ]]
        \\  [[ ! ${CFLAGS+x} && ! ${MAKEFLAGS+x} && ! ${LTOFLAGS+x} ]]
        \\  character='∂'
        \\  [[ ${#character} = 1 ]]
        \\  printf '%s\n' "$JAVA_HOME" >> "$startdir/phases"
        \\}
        \\check() { printf '%s\n' "$JAVA_HOME" >> "$startdir/phases"; }
        \\package() {
        \\  printf '%s\n' "$JAVA_HOME" >> "$startdir/phases"
        \\  mkdir -p "$pkgdir/usr/share/explicit-env-demo"
        \\  cp "$startdir/phases" "$pkgdir/usr/share/explicit-env-demo/phases"
        \\}
    ;
    for ([_]bool{ false, true }) |clean_child| {
        var fixture = try Fixture.create(allocator, content, null, null);
        defer fixture.destroy();
        const configuration = try ShellyBuildConfiguration.initFromBuffers(allocator, null,
            \\[build.env]
            \\JAVA_HOME = '/opt/configured java'
            \\BUILD_ENV_LITERAL = '$HOME/~/$(touch should-not-run); "quoted"'
            \\BUILD_ENV_EMPTY = ''
            \\LANG = 'C'
            \\LC_ALL = 'C.UTF-8'
        );
        defer configuration.deinit();
        fixture.builder.shellybuild_config.build.env = configuration.build.env;
        // Exercise both an inherited user environment and the minimal child
        // environment used after the elevated coordinator drops privileges.
        var environment = if (clean_child) std.process.Environ.Map.init(allocator) else try testing.environ.createMap(allocator);
        defer environment.deinit();
        try environment.put("PATH", "/usr/bin:/bin");
        try environment.put("HOME", fixture.build_dir);
        try environment.put("LANG", "C.UTF-8");
        try environment.put("LC_ALL", "C");
        if (!clean_child) try environment.put("JAVA_HOME", "/inherited/java");
        const environ: std.process.Environ = .{ .block = try environment.createPosixBlock(allocator, .{}) };
        defer environ.block.deinit(allocator);
        fixture.builder.environ = environ;
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
        const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
        defer allocator.free(path);
        fixture.builder.options.pkgbuild_path = path;
        var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
        defer operation.finish(.success);
        var review = try fixture.builder.prepareFinalReviewWithOperation(&operation);
        defer review.deinit();
        fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
        fixture.builder.options.reviewed_files = review.reviewed_files;
        fixture.builder.options.install_scripts = review.install_scripts;
        var srcinfo: std.Io.Writer.Allocating = .init(allocator);
        defer srcinfo.deinit();
        try fixture.builder.writeSrcinfoWithOperation(&operation, &srcinfo.writer);
        try testing.expect(std.mem.indexOf(u8, srcinfo.written(), "pkgdesc = /opt/configured java") != null);
        const artifacts = try fixture.builder.runWithOperation(&operation);
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        const output = try readPackageEntry(allocator, artifacts[0].path, "usr/share/explicit-env-demo/phases");
        defer allocator.free(output);
        try testing.expectEqualStrings("/opt/configured java\n/opt/configured java\n/opt/configured java\n/opt/configured java\n", output);
        try testing.expectEqualStrings("C.UTF-8", environ.getPosix("LANG").?);
        try testing.expectEqualStrings("C", environ.getPosix("LC_ALL").?);
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src/should-not-run", .{}));
    }
}

test "PackageBuilder build.env rejects reserved assignments before PKGBUILD execution" {
    const allocator = testing.allocator;
    const Capture = struct {
        reported: bool = false,
        fn handle(data: ?*anyopaque, event: op_context.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            if (event == .failure and event.failure.err == error.ReservedBuildEnvironmentVariable) {
                self.reported = std.mem.indexOf(u8, event.failure.message, "BASH_ENV") != null and
                    std.mem.indexOf(u8, event.failure.message, "private-value") == null;
            }
        }
    };
    var capture: Capture = .{};
    var fixture = try Fixture.create(allocator,
        \\pkgname=env-rejected
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() { touch "$startdir/executed"; }
    , .{ .function = Capture.handle, .data = &capture }, null);
    defer fixture.destroy();
    // Also validate programmatic configuration that bypasses the TOML parser.
    fixture.builder.shellybuild_config.build.env = &.{.{ .name = "BASH_ENV", .value = "private-value" }};
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.failed);
    try testing.expectError(error.ReservedBuildEnvironmentVariable, fixture.builder.runWithOperation(&operation));
    try testing.expect(capture.reported);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, "executed", .{}));
}

test "PackageBuilder reports invalid configured PATH before executing PKGBUILD" {
    const Capture = struct {
        seen: bool = false,
        fn handle(data: ?*anyopaque, event: op_context.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            if (event == .failure) {
                self.seen = std.mem.indexOf(u8, event.failure.message, "build.extra_path") != null and
                    std.mem.indexOf(u8, event.failure.message, "missing-toolchain-1931") != null;
            }
        }
    };
    var capture: Capture = .{};
    var fixture = try Fixture.create(testing.allocator,
        \\pkgname=bad-path-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\build() { touch "$startdir/executed"; }
        \\package() { :; }
    , .{ .function = Capture.handle, .data = &capture }, null);
    defer fixture.destroy();
    const missing = try std.fs.path.join(testing.allocator, &.{ fixture.build_dir, "missing-toolchain-1931" });
    defer testing.allocator.free(missing);
    fixture.builder.shellybuild_config.build.extra_path = &.{missing};
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.failed);
    try testing.expectError(error.FileNotFound, fixture.builder.runWithOperation(&operation));
    try testing.expect(capture.seen);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, "executed", .{}));
}

test "PackageBuilder exports configured build environment to lifecycle steps" {
    const allocator = testing.allocator;
    const pkgbuild_content =
        \\pkgname=environment-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/environment-demo"
        \\  printf '%s\n' "$CPPFLAGS|$CFLAGS|$CXXFLAGS|$LDFLAGS|$LTOFLAGS|$MAKEFLAGS|$CHOST|$DISTCC_HOSTS|$PATH" > "$pkgdir/usr/share/environment-demo/environment"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();
    fixture.builder.shellybuild_config.build.cppflags = &.{"-D_FORTIFY_SOURCE=3"};
    fixture.builder.shellybuild_config.build.cflags = &.{ "-O3", "-pipe" };
    fixture.builder.shellybuild_config.build.cxxflags = &.{"-O3"};
    fixture.builder.shellybuild_config.build.ldflags = &.{"-Wl,-z,now"};
    fixture.builder.shellybuild_config.build.ltoflags = &.{"-flto=auto"};
    fixture.builder.shellybuild_config.build.makeflags = &.{"-j8"};
    fixture.builder.shellybuild_config.build.distcc_hosts = &.{"builder/8"};
    fixture.builder.shellybuild_config.build.ccache = true;
    fixture.builder.shellybuild_config.build.distcc = true;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const environment = try readPackageEntry(allocator, artifacts[0].path, "usr/share/environment-demo/environment");
    defer allocator.free(environment);
    try testing.expect(std.mem.indexOf(u8, environment, "-D_FORTIFY_SOURCE=3|-O3 -pipe|-O3|-Wl,-z,now|-flto=auto|-j8|x86_64-pc-linux-gnu|builder/8|") != null);
    try testing.expect(std.mem.indexOf(u8, environment, "/usr/lib/ccache/bin:/usr/lib/distcc/bin:") != null);
}

test "PackageBuilder establishes one SOURCE_DATE_EPOCH for PKGBUILD evaluation and metadata" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=source-date-epoch-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\_top_level_epoch="${SOURCE_DATE_EPOCH}"
        \\prepare() {
        \\  test -n "$SOURCE_DATE_EPOCH"
        \\  test "$SOURCE_DATE_EPOCH" = "$_top_level_epoch"
        \\  printf '%s\n' "$SOURCE_DATE_EPOCH" > "$startdir/epochs"
        \\}
        \\pkgver() {
        \\  printf '%s\n' "$SOURCE_DATE_EPOCH" >> "$startdir/epochs"
        \\  printf '1'
        \\}
        \\build() {
        \\  printf '%s\n' "$SOURCE_DATE_EPOCH" >> "$startdir/epochs"
        \\  date -u -d "@${SOURCE_DATE_EPOCH}" '+%Y-%m-%dT%H:%M:%S.000Z' > "$startdir/build-time"
        \\}
        \\check() {
        \\  printf '%s\n' "$SOURCE_DATE_EPOCH" >> "$startdir/epochs"
        \\}
        \\package() {
        \\  printf '%s\n' "$SOURCE_DATE_EPOCH" >> "$startdir/epochs"
        \\  mkdir -p "$pkgdir/usr/share/source-date-epoch-demo"
        \\  cp "$startdir/epochs" "$startdir/build-time" "$pkgdir/usr/share/source-date-epoch-demo/"
        \\}
    ;

    // Use an explicitly empty environment so this exercises Shelly's default
    // instead of inheriting a CI-provided SOURCE_DATE_EPOCH.
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const environ: std.process.Environ = .{
        .block = try environment.createPosixBlock(allocator, .{}),
    };
    defer environ.block.deinit(allocator);

    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();
    fixture.builder.environ = environ;
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.reviewed_files = review.reviewed_files;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);

    const epochs = try readPackageEntry(
        allocator,
        artifacts[0].path,
        "usr/share/source-date-epoch-demo/epochs",
    );
    defer allocator.free(epochs);
    var lines = std.mem.tokenizeScalar(u8, epochs, '\n');
    const epoch = lines.next() orelse return error.MissingSourceDateEpoch;
    _ = try std.fmt.parseInt(i64, epoch, 10);
    var phase_count: usize = 1;
    while (lines.next()) |phase_epoch| : (phase_count += 1)
        try testing.expectEqualStrings(epoch, phase_epoch);
    try testing.expectEqual(@as(usize, 5), phase_count);

    const build_time = try readPackageEntry(
        allocator,
        artifacts[0].path,
        "usr/share/source-date-epoch-demo/build-time",
    );
    defer allocator.free(build_time);
    try testing.expect(build_time.len > 1);

    const expected_builddate = try std.fmt.allocPrint(allocator, "builddate = {s}\n", .{epoch});
    defer allocator.free(expected_builddate);
    const pkg_info = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(pkg_info);
    try testing.expect(std.mem.indexOf(u8, pkg_info, expected_builddate) != null);
    const build_info = try readPackageEntry(allocator, artifacts[0].path, ".BUILDINFO");
    defer allocator.free(build_info);
    try testing.expect(std.mem.indexOf(u8, build_info, expected_builddate) != null);
}

test "PackageBuilder preserves a caller-provided SOURCE_DATE_EPOCH" {
    const allocator = testing.allocator;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("SOURCE_DATE_EPOCH", "1700000000");
    const environ: std.process.Environ = .{
        .block = try environment.createPosixBlock(allocator, .{}),
    };
    defer environ.block.deinit(allocator);

    var fixture = try Fixture.create(allocator,
        \\pkgname=inherited-source-date-epoch
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/inherited-source-date-epoch"
        \\  printf '%s\n' "$SOURCE_DATE_EPOCH" > "$pkgdir/usr/share/inherited-source-date-epoch/epoch"
        \\}
    , null, null);
    defer fixture.destroy();
    fixture.builder.environ = environ;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const epoch = try readPackageEntry(
        allocator,
        artifacts[0].path,
        "usr/share/inherited-source-date-epoch/epoch",
    );
    defer allocator.free(epoch);
    try testing.expectEqualStrings("1700000000\n", epoch);
    const pkg_info = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(pkg_info);
    try testing.expect(std.mem.indexOf(u8, pkg_info, "builddate = 1700000000\n") != null);
}

test "PackageBuilder rejects an invalid SOURCE_DATE_EPOCH before PKGBUILD execution" {
    const allocator = testing.allocator;
    const io = testing.io;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("SOURCE_DATE_EPOCH", "not-a-timestamp");
    const environ: std.process.Environ = .{
        .block = try environment.createPosixBlock(allocator, .{}),
    };
    defer environ.block.deinit(allocator);

    var fixture = try Fixture.create(allocator,
        \\pkgname=invalid-source-date-epoch
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() { touch "$startdir/executed"; }
    , null, null);
    defer fixture.destroy();
    fixture.builder.environ = environ;

    try testing.expectError(error.InvalidSourceDateEpoch, fixture.builder.BuildPackage());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "executed", .{}));
}

test "PackageBuilder honors PKGBUILD build flag make flag and LTO negations" {
    const allocator = testing.allocator;
    const pkgbuild_content =
        \\pkgname=environment-negation-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\options=('!buildflags' '!makeflags' '!lto')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/environment-negation-demo"
        \\  printf '%s\n' "${CPPFLAGS-unset}|${CFLAGS-unset}|${CXXFLAGS-unset}|${LDFLAGS-unset}|${LTOFLAGS-unset}|${MAKEFLAGS-unset}|$CHOST|${DISTCC_HOSTS-unset}" > "$pkgdir/usr/share/environment-negation-demo/environment"
        \\}
    ;
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();
    fixture.builder.shellybuild_config.build.cppflags = &.{"-D_FORTIFY_SOURCE=3"};
    fixture.builder.shellybuild_config.build.cflags = &.{"-O3"};
    fixture.builder.shellybuild_config.build.cxxflags = &.{"-O3"};
    fixture.builder.shellybuild_config.build.ldflags = &.{"-Wl,-z,now"};
    fixture.builder.shellybuild_config.build.ltoflags = &.{"-flto=auto"};
    fixture.builder.shellybuild_config.build.makeflags = &.{"-j8"};

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const environment = try readPackageEntry(allocator, artifacts[0].path, "usr/share/environment-negation-demo/environment");
    defer allocator.free(environment);
    try testing.expectEqualStrings("unset|unset|unset|unset|unset|unset|x86_64-pc-linux-gnu|unset\n", environment);
}

test "PackageBuilder packages exact reviewed install and changelog files" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild_content =
        \\pkgname=install-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\install=install-demo.install
        \\changelog=install-demo.changelog
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/install-demo"
        \\}
    ;
    const script_contents =
        "#!/bin/bash\n" ++
        "banner='preserve me exactly'\n" ++
        "touch \"$startdir/install-script-was-executed\"\n" ++
        "helper() { printf '%s\\n' \"$banner\"; }\n" ++
        "pre_install() { helper \"$1\"; }\n" ++
        "post_install() { true; }\n" ++
        "pre_upgrade() { printf '%s %s\\n' \"$1\" \"$2\"; }\n" ++
        "post_upgrade() { true; }\n" ++
        "pre_remove() { true; }\n" ++
        "post_remove() { true; }\n";
    const changelog_contents = "2026-08-17  Split metadata support\n";

    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = pkgbuild_content });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "install-demo.install", .data = script_contents });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "install-demo.changelog", .data = changelog_contents });
    const pkgbuild_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild_path);
    var review = try builder_mod.preparePkgbuildReview(
        allocator,
        io,
        fixture.build_dir,
        pkgbuild_content,
        fixture.package_builds,
    );
    defer review.deinit();
    try testing.expectEqual(@as(usize, 1), review.install_scripts.len);
    try testing.expectEqual(@as(usize, 2), review.reviewed_files.len);
    inline for (std.meta.tags(install_script.Hook)) |hook|
        try testing.expect(review.install_scripts[0].effectiveHook(hook) != null);

    fixture.builder.options.pkgbuild_path = pkgbuild_path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    var substituted_script = try install_script.Script.init(
        allocator,
        "install-demo.install",
        "post_install() { false; }\n",
    );
    defer substituted_script.deinit(allocator);
    const substituted_scripts = [_]install_script.Script{substituted_script};
    fixture.builder.options.install_scripts = &substituted_scripts;
    try testing.expectError(error.ReviewedPkgbuildChanged, fixture.builder.BuildPackage());
    fixture.builder.options.install_scripts = review.install_scripts;
    fixture.builder.options.reviewed_files = review.reviewed_files;
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectError(
        error.FileNotFound,
        fixture.temporary.dir.access(io, "install-script-was-executed", .{}),
    );

    const packaged_script = try readPackageEntry(allocator, artifacts[0].path, ".INSTALL");
    defer allocator.free(packaged_script);
    try testing.expectEqualStrings(script_contents, packaged_script);
    const packaged_changelog = try readPackageEntry(allocator, artifacts[0].path, ".CHANGELOG");
    defer allocator.free(packaged_changelog);
    try testing.expectEqualStrings(changelog_contents, packaged_changelog);

    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    var saw_install = false;
    var saw_changelog = false;
    while (try reader.next()) |entry| {
        if (std.mem.eql(u8, entry.path, ".INSTALL")) {
            saw_install = true;
            try testing.expectEqual(@as(u32, 0o644), entry.permissions);
        }
        if (std.mem.eql(u8, entry.path, ".CHANGELOG")) {
            saw_changelog = true;
            try testing.expectEqual(@as(u32, 0o644), entry.permissions);
        }
    }
    try testing.expect(saw_install);
    try testing.expect(saw_changelog);
}

test "PackageBuilder purges standard targets before archive metadata generation" {
    const allocator = testing.allocator;
    const targets = [_][]const u8{
        "usr/info/dir",                 "usr/share/info/dir",          ".packlist",
        "usr/lib/perl5/auto/.packlist", "usr/share/perl5/example.pod", ".pod",
    };
    const content =
        \\pkgname=purge-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/info" "$pkgdir/usr/share/info" \
        \\    "$pkgdir/usr/lib/perl5/auto" "$pkgdir/usr/share/perl5"
        \\  for file in usr/info/dir usr/share/info/dir .packlist \
        \\    usr/lib/perl5/auto/.packlist usr/share/perl5/example.pod .pod; do
        \\    printf 'unwanted\n' > "$pkgdir/$file"
        \\  done
        \\  printf 'keep\n' > "$pkgdir/usr/share/info/example.info"
        \\}
    ;
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    for (targets) |path| {
        try testing.expectError(error.MissingPackageEntry, readPackageEntry(allocator, artifacts[0].path, path));
    }
    const kept = try readPackageEntry(allocator, artifacts[0].path, "usr/share/info/example.info");
    defer allocator.free(kept);
    try testing.expectEqualStrings("keep\n", kept);
    const pkg_info = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(pkg_info);
    try testing.expect(std.mem.indexOf(u8, pkg_info, "\nsize = 5\n") != null);
    const mtree_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/purge-demo/.MTREE" });
    defer allocator.free(mtree_path);
    var gzip = try process_runner.run(allocator, testing.io, &.{ "gzip", "-dc", mtree_path }, null, null);
    defer gzip.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), gzip.exit_code);
    for (targets) |path| {
        const mtree_entry = try std.fmt.allocPrint(allocator, "./{s} ", .{path});
        defer allocator.free(mtree_entry);
        try testing.expect(std.mem.indexOf(u8, gzip.stdout, mtree_entry) == null);
    }
    try testing.expect(std.mem.indexOf(u8, gzip.stdout, "./usr/share/info/example.info ") != null);
}

test "PackageBuilder purge honors configuration and PKGBUILD overrides independently of strip" {
    const allocator = testing.allocator;
    const cases = [_]struct {
        configured: []const []const u8,
        overrides: []const u8,
        removed: bool,
    }{
        .{ .configured = &.{"purge"}, .overrides = "options=('!strip')", .removed = true },
        .{ .configured = &.{"purge"}, .overrides = "options=('!purge')", .removed = false },
        .{ .configured = &.{"!purge"}, .overrides = "", .removed = false },
        .{ .configured = &.{}, .overrides = "", .removed = false },
        .{ .configured = &.{"!purge"}, .overrides = "options=('purge' '!strip')", .removed = true },
    };
    for (cases) |case| {
        const content = try std.mem.concat(allocator, u8, &.{
            "pkgname=purge-options\npkgver=1\npkgrel=1\narch=('any')\n",
            case.overrides,
            "\npackage() { mkdir -p \"$pkgdir/usr/share/info\"; printf 'index\\n' > \"$pkgdir/usr/share/info/dir\"; }\n",
        });
        defer allocator.free(content);
        var fixture = try Fixture.create(allocator, content, null, null);
        defer fixture.destroy();
        fixture.builder.shellybuild_config.package.options = case.configured;
        const artifacts = try fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        if (case.removed) {
            try testing.expectError(error.MissingPackageEntry, readPackageEntry(allocator, artifacts[0].path, "usr/share/info/dir"));
        } else {
            const kept = try readPackageEntry(allocator, artifacts[0].path, "usr/share/info/dir");
            defer allocator.free(kept);
            try testing.expectEqualStrings("index\n", kept);
        }
    }
}

test "PackageBuilder purge isolates split package function overrides" {
    const allocator = testing.allocator;
    const content =
        \\pkgname=('purge-keep' 'purge-remove')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\options=('!strip')
        \\payload() {
        \\  mkdir -p "$pkgdir/usr/share/info"
        \\  printf 'index\n' > "$pkgdir/usr/share/info/dir"
        \\}
        \\package_purge-keep() { options=('!purge'); payload; }
        \\package_purge-remove() { payload; }
    ;
    var fixture = try Fixture.createMany(allocator, content, &.{ "purge-keep", "purge-remove" }, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 2), artifacts.len);
    const kept = try readPackageEntry(allocator, artifacts[0].path, "usr/share/info/dir");
    defer allocator.free(kept);
    try testing.expectEqualStrings("index\n", kept);
    try testing.expectError(error.MissingPackageEntry, readPackageEntry(allocator, artifacts[1].path, "usr/share/info/dir"));
}

test "PackageBuilder purge preserves directories unrelated files and external symlink targets" {
    const allocator = testing.allocator;
    const content =
        \\pkgname=purge-links
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\options=('!strip')
        \\package() {
        \\  mkdir -p "$startdir/external" "$pkgdir/usr/share/info" \
        \\    "$pkgdir/keep.pod" "$pkgdir/.packlist" "$pkgdir/other"
        \\  printf 'outside\n' > "$startdir/external/dir"
        \\  printf 'outside\n' > "$startdir/external/external.pod"
        \\  ln -s "$startdir/external" "$pkgdir/usr/info"
        \\  ln -s "$startdir/external" "$pkgdir/external-link"
        \\  ln -s "$startdir/external/dir" "$pkgdir/usr/share/info/dir"
        \\  ln -s "$startdir/external/external.pod" "$pkgdir/link.pod"
        \\  ln -s "$startdir/external" "$pkgdir/directory-link.pod"
        \\  ln -s nonexistent "$pkgdir/dangling.pod"
        \\  for file in keep.pod/data .packlist/data other/dir \
        \\    other/example.pod.bak other/.packlist.bak other/example.POD; do
        \\    printf 'keep\n' > "$pkgdir/$file"
        \\  done
        \\  printf 'remove\n' > "$pkgdir/keep.pod/nested.pod"
        \\}
    ;
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    for ([_][]const u8{
        "usr/share/info/dir", "link.pod", "directory-link.pod", "dangling.pod", "keep.pod/nested.pod",
    }) |path| {
        try testing.expectError(error.MissingPackageEntry, readPackageEntry(allocator, artifacts[0].path, path));
    }
    for ([_][]const u8{
        "keep.pod/data",         ".packlist/data",      "other/dir",
        "other/example.pod.bak", "other/.packlist.bak", "other/example.POD",
    }) |path| {
        const kept = try readPackageEntry(allocator, artifacts[0].path, path);
        defer allocator.free(kept);
        try testing.expectEqualStrings("keep\n", kept);
    }
    for ([_][]const u8{ "external/dir", "external/external.pod" }) |path| {
        const kept = try fixture.temporary.dir.readFileAlloc(testing.io, path, allocator, .unlimited);
        defer allocator.free(kept);
        try testing.expectEqualStrings("outside\n", kept);
    }
    for ([_][]const u8{ "usr/info", "external-link" }) |path| {
        const kept = try readPackageEntry(allocator, artifacts[0].path, path);
        defer allocator.free(kept);
    }
}

test "PackageBuilder strips ELF debug sections unless PKGBUILD disables strip" {
    const allocator = testing.allocator;
    const io = testing.io;
    const common =
        \\pkgname=strip-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\build() {
        \\  printf 'int main(void) { return 0; }\n' > demo.c
        \\  cc -g -o demo demo.c
        \\}
        \\package() {
        \\  install -Dm755 demo "$pkgdir/usr/bin/strip-demo"
        \\  ln "$pkgdir/usr/bin/strip-demo" "$pkgdir/usr/bin/strip-demo-link"
        \\}
    ;
    var stripped_fixture = try Fixture.create(allocator, common, null, null);
    defer stripped_fixture.destroy();
    const stripped_artifacts = try stripped_fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, stripped_artifacts);
    const stripped_path = try std.fs.path.join(allocator, &.{ stripped_fixture.build_dir, "pkg/strip-demo/usr/bin/strip-demo" });
    defer allocator.free(stripped_path);
    var stripped_sections = try process_runner.run(allocator, io, &.{ "readelf", "-S", stripped_path }, null, null);
    defer stripped_sections.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), stripped_sections.exit_code);
    try testing.expect(std.mem.indexOf(u8, stripped_sections.stdout, ".debug_info") == null);
    const stripped_stat = try stripped_fixture.temporary.dir.statFile(io, "pkg/strip-demo/usr/bin/strip-demo", .{});
    const linked_stat = try stripped_fixture.temporary.dir.statFile(io, "pkg/strip-demo/usr/bin/strip-demo-link", .{});
    try testing.expectEqual(stripped_stat.inode, linked_stat.inode);
    try testing.expectEqual(@as(u32, 0o755), stripped_stat.permissions.toMode() & 0o7777);

    const no_strip =
        \\pkgname=strip-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\build() {
        \\  printf 'int main(void) { return 0; }\n' > demo.c
        \\  cc -g -o demo demo.c
        \\}
        \\package() {
        \\  options=('!strip')
        \\  install -Dm755 demo "$pkgdir/usr/bin/strip-demo"
        \\}
    ;
    var unstripped_fixture = try Fixture.create(allocator, no_strip, null, null);
    defer unstripped_fixture.destroy();
    const unstripped_artifacts = try unstripped_fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, unstripped_artifacts);
    const unstripped_path = try std.fs.path.join(allocator, &.{ unstripped_fixture.build_dir, "pkg/strip-demo/usr/bin/strip-demo" });
    defer allocator.free(unstripped_path);
    var unstripped_sections = try process_runner.run(allocator, io, &.{ "readelf", "-S", unstripped_path }, null, null);
    defer unstripped_sections.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), unstripped_sections.exit_code);
    try testing.expect(std.mem.indexOf(u8, unstripped_sections.stdout, ".debug_info") != null);
}

test "PackageBuilder preserves unsupported ELF binaries and reports strip warnings" {
    const allocator = testing.allocator;
    const io = testing.io;
    const WarningCapture = struct {
        seen: bool = false,

        fn handle(data: ?*anyopaque, event: op_context.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            switch (event) {
                .status => |status| {
                    if (std.mem.indexOf(u8, status.message, "Could not strip usr/bin/foreign") != null)
                        self.seen = true;
                },
                else => {},
            }
        }
    };
    var capture = WarningCapture{};
    var fixture = try Fixture.create(allocator,
        \\pkgname=mixed-strip-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\build() {
        \\  printf 'int main(void) { return 0; }\n' > demo.c
        \\  cc -g -o native demo.c
        \\  cp native foreign
        \\  printf '\377\377' | dd of=foreign bs=1 seek=18 conv=notrunc status=none
        \\}
        \\package() {
        \\  install -Dm755 native "$pkgdir/usr/bin/native"
        \\  install -Dm755 foreign "$pkgdir/usr/bin/foreign"
        \\}
    , .{ .function = WarningCapture.handle, .data = &capture }, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const original = try fixture.temporary.dir.readFileAlloc(io, "src/foreign", allocator, .unlimited);
    defer allocator.free(original);
    const packaged = try readPackageEntry(allocator, artifacts[0].path, "usr/bin/foreign");
    defer allocator.free(packaged);
    try testing.expectEqualSlices(u8, original, packaged);
    try testing.expect(capture.seen);
    const log = try readOnlyBuildLog(allocator, io, fixture.build_dir);
    defer allocator.free(log);
    try testing.expect(std.mem.indexOf(u8, log, "Could not strip usr/bin/foreign") != null);
    try testing.expect(std.mem.indexOf(u8, log, "strip:") != null);
    const native_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/mixed-strip-demo/usr/bin/native" });
    defer allocator.free(native_path);
    var sections = try process_runner.run(allocator, io, &.{ "readelf", "-S", native_path }, null, null);
    defer sections.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), sections.exit_code);
    try testing.expect(std.mem.indexOf(u8, sections.stdout, ".debug_info") == null);
}

test "PackageBuilder discards partial output from failed strip commands" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=failed-strip-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/bin"
        \\  printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\076\000original payload' > "$pkgdir/usr/bin/demo"
        \\  cp "$pkgdir/usr/bin/demo" "$startdir/original"
        \\}
    , null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.createDirPath(io, "tools");
    try fixture.temporary.dir.writeFile(io, .{
        .sub_path = "tools/strip",
        .flags = .{ .permissions = .fromMode(0o755) },
        .data =
        \\#!/bin/sh
        \\while [ "$#" -gt 0 ]; do
        \\  if [ "$1" = '-o' ]; then
        \\    shift
        \\    printf 'partial strip output' > "$1"
        \\  fi
        \\  shift
        \\done
        \\echo 'simulated strip failure' >&2
        \\exit 1
        ,
    });
    const tool_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "tools" });
    defer allocator.free(tool_path);
    fixture.builder.shellybuild_config.build.extra_path = &.{tool_path};
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const original = try fixture.temporary.dir.readFileAlloc(io, "original", allocator, .unlimited);
    defer allocator.free(original);
    const packaged = try readPackageEntry(allocator, artifacts[0].path, "usr/bin/demo");
    defer allocator.free(packaged);
    try testing.expectEqualSlices(u8, original, packaged);
    const log = try readOnlyBuildLog(allocator, io, fixture.build_dir);
    defer allocator.free(log);
    try testing.expect(std.mem.indexOf(u8, log, "simulated strip failure") != null);
    var directory = try std.Io.Dir.cwd().openDir(io, fixture.build_dir, .{ .iterate = true });
    defer directory.close(io);
    var iterator = directory.iterate();
    while (try iterator.next(io)) |entry| {
        try testing.expect(!std.mem.startsWith(u8, entry.name, ".shelly-strip-"));
    }
}

test "PackageBuilder expands bare soname provides to versioned entries like makepkg" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=soname-provides-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\provides=('libdemo.so' 'libdemo.so=9-64' 'plain-provider=1')
        \\build() {
        \\  printf 'int demo(void) { return 42; }\n' > demo.c
        \\  cc -shared -fPIC -Wl,-soname,libdemo.so.1 -o libdemo.so.1.0.0 demo.c
        \\}
        \\package() {
        \\  install -Dm755 libdemo.so.1.0.0 "$pkgdir/usr/lib/libdemo.so.1.0.0"
        \\  install -Dm755 libdemo.so.1.0.0 "$pkgdir/usr/lib/libdemo.so.1.0.0.copy"
        \\  ln -s libdemo.so.1.0.0 "$pkgdir/usr/lib/libdemo.so.1"
        \\  ln -s libdemo.so.1 "$pkgdir/usr/lib/libdemo.so"
        \\}
    , null, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const pkginfo = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(pkginfo);
    // Both regular files carry the same soname; the expansion deduplicates.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, pkginfo, "provides = libdemo.so=1-64\n"));
    try testing.expect(std.mem.indexOf(u8, pkginfo, "provides = libdemo.so=9-64\n") != null);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "provides = plain-provider=1\n") != null);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "provides = libdemo.so\n") == null);
}

test "PackageBuilder expands bare soname depends from packaged executables" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=soname-depends-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\depends=('libdemo.so')
        \\build() {
        \\  printf 'int demo(void) { return 42; }\n' > demo.c
        \\  printf 'int demo(void);\nint main(void) { return demo(); }\n' > tool.c
        \\  cc -shared -fPIC -Wl,-soname,libdemo.so.1 -o libdemo.so.1.0.0 demo.c
        \\  ln -s libdemo.so.1.0.0 libdemo.so
        \\  cc -o tool tool.c -L. -ldemo
        \\}
        \\package() {
        \\  install -Dm755 libdemo.so.1.0.0 "$pkgdir/usr/lib/libdemo.so.1.0.0"
        \\  ln -s libdemo.so.1.0.0 "$pkgdir/usr/lib/libdemo.so.1"
        \\  install -Dm755 tool "$pkgdir/usr/bin/soname-depends-demo"
        \\}
    , null, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const pkginfo = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(pkginfo);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "depend = libdemo.so=1-64\n") != null);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "depend = libdemo.so\n") == null);
}

test "PackageBuilder keeps unresolvable bare soname provides and warns like makepkg" {
    const allocator = testing.allocator;
    const WarningCapture = struct {
        missing: bool = false,
        unversioned: bool = false,

        fn handle(data: ?*anyopaque, event: op_context.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            switch (event) {
                .status => |status| {
                    if (std.mem.indexOf(u8, status.message, "Cannot find library listed in 'provides': libabsent.so") != null)
                        self.missing = true;
                    if (std.mem.indexOf(u8, status.message, "Library listed in 'provides' is not versioned: libplain.so") != null)
                        self.unversioned = true;
                },
                else => {},
            }
        }
    };
    var capture = WarningCapture{};
    var fixture = try Fixture.create(allocator,
        \\pkgname=soname-warning-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\provides=('libabsent.so' 'libplain.so')
        \\build() {
        \\  printf 'int plain(void) { return 0; }\n' > plain.c
        \\  cc -shared -fPIC -o libplain.so.1 plain.c
        \\}
        \\package() {
        \\  install -Dm755 libplain.so.1 "$pkgdir/usr/lib/libplain.so.1"
        \\}
    , .{ .function = WarningCapture.handle, .data = &capture }, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const pkginfo = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(pkginfo);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "provides = libabsent.so\n") != null);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "provides = libplain.so\n") != null);
    try testing.expect(capture.missing);
    try testing.expect(capture.unversioned);
    const log = try readOnlyBuildLog(allocator, testing.io, fixture.build_dir);
    defer allocator.free(log);
    try testing.expect(std.mem.indexOf(u8, log, "Cannot find library listed in 'provides': libabsent.so") != null);
    try testing.expect(std.mem.indexOf(u8, log, "Library listed in 'provides' is not versioned: libplain.so") != null);
}

test "PackageBuilder runs local declarations and reviewed helper functions inside package steps" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=qwen-code-bin
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\_target_name() {
        \\  local suffix=cli
        \\  printf '%s-%s' "$pkgname" "$suffix"
        \\}
        \\package() {
        \\  local appdir="$pkgdir/usr/lib/$pkgname"
        \\  mkdir -p "$appdir"
        \\  _target_name > "$appdir/target"
        \\}
    , null, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const target = try fixture.temporary.dir.readFileAlloc(
        io,
        "pkg/qwen-code-bin/usr/lib/qwen-code-bin/target",
        allocator,
        .unlimited,
    );
    defer allocator.free(target);
    try testing.expectEqualStrings("qwen-code-bin-cli", target);
}

test "PackageBuilder accepts b2 checksums and honors noextract" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=cline-cli
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload.tar.gz')
        \\noextract=('payload.tar.gz')
        \\b2sums=('3571ea965605821dbb49046a8de67321531bcefe1bb1d68282eed4ebdaff4f7feb63f710cede300638d3e44f825e3f3e436059d290f4d2749784bf01020f684e')
        \\package() {
        \\  install -Dm644 "$srcdir/payload.tar.gz" "$pkgdir/usr/share/cline-cli/payload.tar.gz"
        \\}
    , null, null);
    defer fixture.destroy();
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");
    try fixture.temporary.dir.writeFile(io, .{
        .sub_path = "payload.tar.gz",
        .data = "opaque archive payload",
    });

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try fixture.temporary.dir.access(io, "src/payload.tar.gz", .{});
    try fixture.temporary.dir.access(io, "pkg/cline-cli/usr/share/cline-cli/payload.tar.gz", .{});
}

test "PackageBuilder Heroic array trimming keeps archives for explicit package extraction" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=heroic-array-demo
        \\pkgver=1
        \\arch=('any')
        \\source=('payload.tar.gz')
        \\noextract=("${source[@]##*/}")
        \\sha256sums=(SKIP)
        \\package() {
        \\  test "${#noextract[@]}" -eq 1
        \\  test "${noextract[0]}" = payload.tar.gz
        \\  test -f "$srcdir/payload.tar.gz"
        \\  test ! -e "$srcdir/payload"
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  tar -xzf "$srcdir/payload.tar.gz" -C "$pkgdir/usr/share/demo"
        \\}
    , null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "payload", .data = "explicitly extracted\n" });
    try runTestCommand(allocator, io, &.{ "tar", "-czf", "payload.tar.gz", "payload" }, fixture.build_dir);
    try fixture.temporary.dir.deleteFile(io, "payload");
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const payload = try readPackageEntry(allocator, artifacts[0].path, "usr/share/demo/payload");
    defer allocator.free(payload);
    try testing.expectEqualStrings("explicitly extracted\n", payload);
}

test "PackageBuilder stages and verifies local sources before build steps" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('helper.sh')
        \\sha256sums=('a9f2d25d1f71f8065e2119e538bde8846570fcdad320388236e99d9e225c290d')
        \\build() {
        \\  test "$(cat "$srcdir/helper.sh")" = reviewed
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  cp "$srcdir/helper.sh" "$pkgdir/usr/share/demo/helper.sh"
        \\}
    , null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "helper.sh", .data = "reviewed\n" });
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try fixture.temporary.dir.access(io, "src/helper.sh", .{});
    try fixture.temporary.dir.access(io, "pkg/demo/usr/share/demo/helper.sh", .{});
}

test "PackageBuilder builds local:// sources shipped beside the PKGBUILD" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=local-protocol-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('local://archivo.txt' 'renamed.txt::local://archivo.txt')
        \\sha256sums=('SKIP' 'SKIP')
        \\build() {
        \\  test "$(cat "$srcdir/archivo.txt")" = testfile
        \\  test "$(cat "$srcdir/renamed.txt")" = testfile
        \\}
        \\package() {
        \\  install -Dm644 "$srcdir/archivo.txt" "$pkgdir/usr/share/local-protocol-demo/archivo.txt"
        \\}
    , null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "archivo.txt", .data = "testfile\n" });
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try fixture.temporary.dir.access(io, "src/archivo.txt", .{});
    try fixture.temporary.dir.access(io, "src/renamed.txt", .{});
    try fixture.temporary.dir.access(io, "pkg/local-protocol-demo/usr/share/local-protocol-demo/archivo.txt", .{});
}

test "PackageBuilder runs verify after integrity checks and before extraction" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=verify-order
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('verified-input.tar.gz::payload.tar.gz')
        \\sha256sums=('SKIP')
        \\_verify_tokens=(alpha beta)
        \\_verify_helper() {
        \\  test "${_verify_tokens[*]}" = "alpha beta"
        \\}
        \\verify() {
        \\  test "$PWD" = "$startdir"
        \\  test -L "$startdir/verified-input.tar.gz"
        \\  test ! -e "$startdir/demo/source.txt"
        \\  test "$pkgver" = 1
        \\  _verify_helper
        \\  printf 'verified\n' > verify-marker
        \\}
        \\prepare() {
        \\  test "$(cat "$startdir/verify-marker")" = verified
        \\  test "$(cat demo/source.txt)" = extracted
        \\  printf 'prepared\n' > prepare-marker
        \\}
        \\pkgver() {
        \\  test "$(cat prepare-marker)" = prepared
        \\  printf '1.1\n'
        \\}
        \\package() {
        \\  install -Dm644 demo/source.txt "$pkgdir/usr/share/verify-order/source.txt"
        \\}
    , null, null);
    defer fixture.destroy();
    const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.tar.gz" });
    defer allocator.free(archive_path);
    try archive.writeFixture(allocator, archive_path, .gzip, &.{
        .{ .path = "demo/source.txt", .contents = "extracted\n" },
    });
    fixture.builder.options.sources_prepared = false;
    fixture.builder.options.skip_source_pgp_verification = false;
    fixture.builder.options.run_verify = true;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try testing.expect(std.mem.indexOf(u8, artifacts[0].path, "verify-order-1.1-1-any") != null);
    try fixture.temporary.dir.access(io, "verify-marker", .{});
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "verified-input.tar.gz", .{}));
    try fixture.temporary.dir.access(io, "src/verified-input.tar.gz", .{});
    try fixture.temporary.dir.access(io, "src/prepare-marker", .{});
    try fixture.temporary.dir.access(io, "pkg/verify-order/usr/share/verify-order/source.txt", .{});
}

test "PackageBuilder verify supports downloaded archives in shared and separate source caches" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_]bool{ false, true }) |separate_cache| {
        var remote = std.testing.tmpDir(.{});
        defer remote.cleanup();
        const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
        defer allocator.free(remote_path);
        const archive_path = try std.fs.path.join(allocator, &.{ remote_path, "payload.tar.gz" });
        defer allocator.free(archive_path);
        try archive.writeFixture(allocator, archive_path, .gzip, &.{
            .{ .path = "demo/source.txt", .contents = "extracted\n" },
        });
        const payload = try remote.dir.readFileAlloc(io, "payload.tar.gz", allocator, .unlimited);
        defer allocator.free(payload);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(payload, &digest, .{});
        const checksum = try std.fmt.allocPrint(allocator, "{s}  downloaded.tar.gz\n", .{std.fmt.bytesToHex(digest, .lower)});
        defer allocator.free(checksum);
        try remote.dir.writeFile(io, .{ .sub_path = "payload.sha256", .data = checksum });
        const pkgbuild = try std.fmt.allocPrint(allocator,
            \\pkgname=verify-download
            \\pkgver=1
            \\pkgrel=1
            \\arch=('any')
            \\source=('downloaded.tar.gz::file://{s}/payload.tar.gz' 'file://{s}/payload.sha256')
            \\sha256sums=('SKIP' 'SKIP')
            \\verify() {{
            \\  test "$PWD" = "$startdir"
            \\  test ! -e demo/source.txt
            \\  sha256sum -c payload.sha256
            \\  printf 'verified\n' >> verify-count
            \\}}
            \\package() {{
            \\  install -Dm644 demo/source.txt "$pkgdir/usr/share/verify-download/source.txt"
            \\}}
        , .{ remote_path, remote_path });
        defer allocator.free(pkgbuild);
        var fixture = try Fixture.create(allocator, pkgbuild, null, null);
        defer fixture.destroy();
        fixture.builder.options.sources_prepared = false;
        fixture.builder.options.skip_source_pgp_verification = false;
        fixture.builder.options.run_verify = true;
        // A /./ alias must also be recognized as the shared cache directory.
        const cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, if (separate_cache) "cache" else "." });
        defer allocator.free(cache);
        fixture.builder.options.source_destination = cache;
        const cached_path = try std.fs.path.join(allocator, &.{ cache, "downloaded.tar.gz" });
        defer allocator.free(cached_path);
        for (0..2) |attempt| {
            const artifacts = try fixture.builder.run();
            defer builder_mod.deinitArtifacts(allocator, artifacts);
            try testing.expectEqual(@as(usize, 1), artifacts.len);
            try fixture.temporary.dir.access(io, "pkg/verify-download/usr/share/verify-download/source.txt", .{});
            const cached = try std.Io.Dir.cwd().statFile(io, cached_path, .{ .follow_symlinks = false });
            try testing.expectEqual(.file, cached.kind);
            if (separate_cache)
                try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "downloaded.tar.gz", .{}));
            if (attempt == 0) {
                // The second build must succeed using only cached downloads.
                try remote.dir.deleteFile(io, "payload.tar.gz");
                try remote.dir.deleteFile(io, "payload.sha256");
            }
        }
        const count = try fixture.temporary.dir.readFileAlloc(io, "verify-count", allocator, .unlimited);
        defer allocator.free(count);
        try testing.expectEqualStrings("verified\nverified\n", count);
        // SKIP still delegates this archive's checksum to the custom hook.
        // A bad sidecar must abort before replacing the committed src tree.
        try fixture.temporary.dir.writeFile(io, .{
            .sub_path = if (separate_cache) "cache/payload.sha256" else "payload.sha256",
            .data = "0000000000000000000000000000000000000000000000000000000000000000" ++ "  downloaded.tar.gz\n",
        });
        try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
        try fixture.temporary.dir.access(io, "src/demo/source.txt", .{});
        const final_count = try fixture.temporary.dir.readFileAlloc(io, "verify-count", allocator, .unlimited);
        defer allocator.free(final_count);
        try testing.expectEqualStrings("verified\nverified\n", final_count);
    }
}

test "PackageBuilder verify carries cached download mutations into extraction" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=verify-mutation
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('renamed.txt::https://example.invalid/payload')
        \\sha256sums=('a9f2d25d1f71f8065e2119e538bde8846570fcdad320388236e99d9e225c290d')
        \\verify() {
        \\  test "$(cat renamed.txt)" = reviewed
        \\  printf 'modified\n' > renamed.txt
        \\}
        \\package() {
        \\  test "$(cat renamed.txt)" = modified
        \\  install -Dm644 renamed.txt "$pkgdir/usr/share/verify-mutation/payload"
        \\}
    , null, null);
    defer fixture.destroy();
    fixture.builder.options.sources_prepared = false;
    fixture.builder.options.skip_source_pgp_verification = false;
    fixture.builder.options.run_verify = true;
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "renamed.txt", .data = "reviewed\n" });
    const artifacts = try fixture.builder.run();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const cached = try fixture.temporary.dir.readFileAlloc(io, "renamed.txt", allocator, .unlimited);
    defer allocator.free(cached);
    try testing.expectEqualStrings("modified\n", cached);
}

test "PackageBuilder verify failure preserves downloaded caches and committed sources" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_]bool{ false, true }) |separate_cache| {
        var fixture = try Fixture.create(allocator,
            \\pkgname=verify-download-failure
            \\pkgver=1
            \\pkgrel=1
            \\arch=('any')
            \\source=('https://example.invalid/payload')
            \\sha256sums=('SKIP')
            \\verify() {
            \\  printf 'ran\n' > verify-ran
            \\  return 23
            \\}
            \\package() {
            \\  mkdir -p "$pkgdir"
            \\}
        , null, null);
        defer fixture.destroy();
        fixture.builder.options.sources_prepared = false;
        fixture.builder.options.skip_source_pgp_verification = false;
        fixture.builder.options.run_verify = true;
        const cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "cache" });
        defer allocator.free(cache);
        if (separate_cache) {
            fixture.builder.options.source_destination = cache;
            try fixture.temporary.dir.createDirPath(io, "cache");
        }
        const payload_path = if (separate_cache) "cache/payload" else "payload";
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = payload_path, .data = "payload\n" });
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "src/retained", .data = "old tree\n" });
        try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
        try fixture.temporary.dir.access(io, "verify-ran", .{});
        try fixture.temporary.dir.access(io, "src/retained", .{});
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".sources.shelly-staging", .{}));
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
        const cached = try fixture.temporary.dir.readFileAlloc(io, payload_path, allocator, .unlimited);
        defer allocator.free(cached);
        try testing.expectEqualStrings("payload\n", cached);
        if (separate_cache)
            try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "payload", .{}));
    }
}

test "PackageBuilder verify rejects unrelated paths and cleans earlier temporary links" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_]std.Io.File.Kind{ .file, .directory, .sym_link }) |kind| {
        var fixture = try Fixture.create(allocator,
            \\pkgname=verify-conflict
            \\pkgver=1
            \\pkgrel=1
            \\arch=('any')
            \\source=('https://example.invalid/first' 'https://example.invalid/payload')
            \\sha256sums=('SKIP' 'SKIP')
            \\verify() {
            \\  touch verify-ran
            \\}
            \\package() {
            \\  mkdir -p "$pkgdir"
            \\}
        , null, null);
        defer fixture.destroy();
        fixture.builder.options.sources_prepared = false;
        fixture.builder.options.skip_source_pgp_verification = false;
        fixture.builder.options.run_verify = true;
        const cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "cache" });
        defer allocator.free(cache);
        fixture.builder.options.source_destination = cache;
        try fixture.temporary.dir.createDirPath(io, "cache");
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "cache/first", .data = "first\n" });
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "cache/payload", .data = "download\n" });
        switch (kind) {
            .file => try fixture.temporary.dir.writeFile(io, .{ .sub_path = "payload", .data = "user data\n" }),
            .directory => try fixture.temporary.dir.createDirPath(io, "payload"),
            .sym_link => try fixture.temporary.dir.symLink(io, "missing-target", "payload", .{}),
            else => unreachable,
        }
        try testing.expectError(error.SourceVerificationViewConflict, fixture.builder.run());
        try testing.expectEqual(kind, (try fixture.temporary.dir.statFile(io, "payload", .{ .follow_symlinks = false })).kind);
        if (kind == .file) {
            const contents = try fixture.temporary.dir.readFileAlloc(io, "payload", allocator, .unlimited);
            defer allocator.free(contents);
            try testing.expectEqualStrings("user data\n", contents);
        }
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.statFile(io, "first", .{ .follow_symlinks = false }));
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "verify-ran", .{}));
        try fixture.temporary.dir.access(io, "cache/first", .{});
        try fixture.temporary.dir.access(io, "cache/payload", .{});
    }
}

test "PackageBuilder verify rejects non-file entries in the shared download cache" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_]std.Io.File.Kind{ .directory, .sym_link }) |kind| {
        var fixture = try Fixture.create(allocator,
            \\pkgname=verify-invalid-cache
            \\pkgver=1
            \\pkgrel=1
            \\arch=('any')
            \\source=('https://example.invalid/payload')
            \\sha256sums=('SKIP')
            \\verify() {
            \\  touch verify-ran
            \\}
            \\package() {
            \\  mkdir -p "$pkgdir"
            \\}
        , null, null);
        defer fixture.destroy();
        fixture.builder.options.sources_prepared = false;
        fixture.builder.options.skip_source_pgp_verification = false;
        fixture.builder.options.run_verify = true;
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "user-data", .data = "untouched\n" });
        if (kind == .directory)
            try fixture.temporary.dir.createDirPath(io, "payload")
        else
            try fixture.temporary.dir.symLink(io, "user-data", "payload", .{});
        try testing.expectError(error.InvalidSourceCacheEntry, fixture.builder.run());
        try testing.expectEqual(kind, (try fixture.temporary.dir.statFile(io, "payload", .{ .follow_symlinks = false })).kind);
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "verify-ran", .{}));
        const contents = try fixture.temporary.dir.readFileAlloc(io, "user-data", allocator, .unlimited);
        defer allocator.free(contents);
        try testing.expectEqualStrings("untouched\n", contents);
    }
}

test "PackageBuilder verify failure preserves the committed src tree" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=verify-failure
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload')
        \\sha256sums=('SKIP')
        \\verify() {
        \\  printf 'ran\n' > verify-ran
        \\  return 23
        \\}
        \\prepare() {
        \\  printf 'bad\n' > prepare-ran
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\}
    , null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "payload", .data = "payload\n" });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "src/retained", .data = "old tree\n" });
    fixture.builder.options.sources_prepared = false;
    fixture.builder.options.skip_source_pgp_verification = false;
    fixture.builder.options.run_verify = true;

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
    try fixture.temporary.dir.access(io, "src/retained", .{});
    try fixture.temporary.dir.access(io, "verify-ran", .{});
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src/verify-ran", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src/prepare-ran", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".sources.shelly-staging", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "pkg/verify-failure", .{}));
}

test "PackageBuilder supports noverify and PGP-skip verify policies" {
    const allocator = testing.allocator;
    const io = testing.io;
    const pkgbuild =
        \\pkgname=verify-policy
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=()
        \\verify() {
        \\  return 1
        \\}
        \\package() {
        \\  install -d "$pkgdir/usr/share/verify-policy"
        \\}
    ;

    var noverify = try Fixture.create(allocator, pkgbuild, null, null);
    defer noverify.destroy();
    noverify.builder.options.sources_prepared = false;
    noverify.builder.options.skip_source_pgp_verification = false;
    noverify.builder.options.run_verify = false;
    try noverify.temporary.dir.deleteTree(io, "src");
    const noverify_artifacts = try noverify.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, noverify_artifacts);

    var pgp_skip = try Fixture.create(allocator, pkgbuild, null, null);
    defer pgp_skip.destroy();
    pgp_skip.builder.options.sources_prepared = false;
    pgp_skip.builder.options.skip_source_pgp_verification = true;
    pgp_skip.builder.options.run_verify = true;
    try pgp_skip.temporary.dir.deleteTree(io, "src");
    const pgp_skip_artifacts = try pgp_skip.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, pgp_skip_artifacts);

    var already_prepared = try Fixture.create(allocator, pkgbuild, null, null);
    defer already_prepared.destroy();
    already_prepared.builder.options.sources_prepared = true;
    already_prepared.builder.options.skip_source_pgp_verification = false;
    already_prepared.builder.options.run_verify = true;
    const prepared_artifacts = try already_prepared.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, prepared_artifacts);
}

test "PackageBuilder runs verify once for all split package members" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.createMany(allocator,
        \\pkgbase=verify-split
        \\pkgname=('verify-one' 'verify-two')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=()
        \\verify() {
        \\  printf 'verified\n' >> verify-count
        \\}
        \\package_verify-one() {
        \\  install -Dm644 "$startdir/verify-count" "$pkgdir/usr/share/verify-one/count"
        \\}
        \\package_verify-two() {
        \\  install -Dm644 "$startdir/verify-count" "$pkgdir/usr/share/verify-two/count"
        \\}
    , &.{ "verify-one", "verify-two" }, null);
    defer fixture.destroy();
    fixture.builder.options.sources_prepared = false;
    fixture.builder.options.skip_source_pgp_verification = false;
    fixture.builder.options.run_verify = true;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 2), artifacts.len);
    const count = try fixture.temporary.dir.readFileAlloc(io, "verify-count", allocator, .unlimited);
    defer allocator.free(count);
    try testing.expectEqualStrings("verified\n", count);
}

test "PackageBuilder verifies pinned detached signatures from the user keyring" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('renamed.txt::payload' 'renamed.txt.sig::payload.sig')
        \\sha256sums=('SKIP' 'SKIP')
        \\validpgpkeys=('2E37DFCC9287C8A2F84B2519241A5B24548FAC70')
        \\package() {
        \\  install -Dm644 "$srcdir/renamed.txt" "$pkgdir/usr/share/demo/payload"
        \\}
    , null, null);
    defer fixture.destroy();
    const gnupg_home = try prepareSourcePgpHome(&fixture);
    defer allocator.free(gnupg_home);
    try fixture.temporary.dir.writeFile(io, .{
        .sub_path = "payload",
        .data = "authenticated payload\n",
    });
    try writeBase64Fixture(
        allocator,
        io,
        fixture.temporary.dir,
        "payload.sig",
        source_pgp_signature_base64,
    );
    fixture.builder.options.sources_prepared = false;
    fixture.builder.options.skip_source_pgp_verification = false;
    fixture.builder.options.source_pgp_gnupg_home = gnupg_home;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try fixture.temporary.dir.access(io, "src/renamed.txt", .{});
    try fixture.temporary.dir.access(io, "pkg/demo/usr/share/demo/payload", .{});
}

test "PackageBuilder rejects bad signatures atomically unless explicitly skipped" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload' 'payload.sig')
        \\sha256sums=('SKIP' 'SKIP')
        \\validpgpkeys=('2E37DFCC9287C8A2F84B2519241A5B24548FAC70')
        \\package() {
        \\  install -Dm644 "$srcdir/payload" "$pkgdir/usr/share/demo/payload"
        \\}
    , null, null);
    defer fixture.destroy();
    const gnupg_home = try prepareSourcePgpHome(&fixture);
    defer allocator.free(gnupg_home);
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "payload", .data = "tampered payload\n" });
    try writeBase64Fixture(
        allocator,
        io,
        fixture.temporary.dir,
        "payload.sig",
        source_pgp_signature_base64,
    );
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "src/retained", .data = "old tree\n" });
    fixture.builder.options.sources_prepared = false;
    fixture.builder.options.skip_source_pgp_verification = false;
    fixture.builder.options.source_pgp_gnupg_home = gnupg_home;

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
    try fixture.temporary.dir.access(io, "src/retained", .{});
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));

    fixture.builder.options.skip_source_pgp_verification = true;
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src/retained", .{}));
    try fixture.temporary.dir.access(io, "pkg/demo/usr/share/demo/payload", .{});
}

test "PackageBuilder verifies signatures over compressed payload contents" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload.gz' 'payload.sign')
        \\noextract=('payload.gz')
        \\sha256sums=('SKIP' 'SKIP')
        \\validpgpkeys=('2E37DFCC9287C8A2F84B2519241A5B24548FAC70')
        \\package() {
        \\  install -Dm644 "$srcdir/payload.gz" "$pkgdir/usr/share/demo/payload.gz"
        \\}
    , null, null);
    defer fixture.destroy();
    const gnupg_home = try prepareSourcePgpHome(&fixture);
    defer allocator.free(gnupg_home);
    try writeBase64Fixture(
        allocator,
        io,
        fixture.temporary.dir,
        "payload.gz",
        source_pgp_payload_gzip_base64,
    );
    try writeBase64Fixture(
        allocator,
        io,
        fixture.temporary.dir,
        "payload.sign",
        source_pgp_signature_base64,
    );
    fixture.builder.options.sources_prepared = false;
    fixture.builder.options.skip_source_pgp_verification = false;
    fixture.builder.options.source_pgp_gnupg_home = gnupg_home;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try fixture.temporary.dir.access(io, "src/payload.gz", .{});
}

test "PackageBuilder verifies signed Git sources requested with signed" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    try writeBase64Fixture(allocator, io, remote.dir, "signed.bundle", signed_git_bundle_base64);
    const bundle_path = try remote.dir.realPathFileAlloc(io, "signed.bundle", allocator);
    defer allocator.free(bundle_path);
    const remote_root = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_root);
    const repository_path = try std.fs.path.join(allocator, &.{ remote_root, "repository" });
    defer allocator.free(repository_path);
    try runTestCommand(
        allocator,
        io,
        &.{ "/usr/bin/git", "clone", "--branch", "main", "--", bundle_path, repository_path },
        null,
    );
    const pkgbuild = try std.fmt.allocPrint(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('repo::git+file://{s}#branch=main?signed')
        \\sha256sums=('SKIP')
        \\validpgpkeys=('2E37DFCC9287C8A2F84B2519241A5B24548FAC70')
        \\package() {{
        \\  install -Dm644 "$srcdir/repo/payload" "$pkgdir/usr/share/demo/payload"
        \\}}
    , .{repository_path});
    defer allocator.free(pkgbuild);
    var fixture = try Fixture.create(allocator, pkgbuild, null, null);
    defer fixture.destroy();
    const gnupg_home = try prepareSourcePgpHome(&fixture);
    defer allocator.free(gnupg_home);
    fixture.builder.options.sources_prepared = false;
    fixture.builder.options.skip_source_pgp_verification = false;
    fixture.builder.options.source_pgp_gnupg_home = gnupg_home;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try fixture.temporary.dir.access(io, "src/repo/.git", .{});
    try fixture.temporary.dir.access(io, "pkg/demo/usr/share/demo/payload", .{});
}

test "PackageBuilder rejects a source checksum mismatch without committing srcdir" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('helper.sh')
        \\sha256sums=('0000000000000000000000000000000000000000000000000000000000000000')
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\}
    , null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "helper.sh", .data = "reviewed\n" });
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
}

test "PackageBuilder extracts source archives into srcdir" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload.tar.gz')
        \\sha256sums=('SKIP')
        \\build() {
        \\  test "$(cat "$srcdir/demo/source.txt")" = extracted
        \\  test "$(cat "$srcdir/demo/bin/tool")" = linked
        \\  test "$(cat "$srcdir/demo/current")" = linked
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  cp "$srcdir/demo/source.txt" "$pkgdir/usr/share/demo/source.txt"
        \\}
    , null, null);
    defer fixture.destroy();
    const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.tar.gz" });
    defer allocator.free(archive_path);
    try archive.writeFixture(allocator, archive_path, .gzip, &.{
        .{ .path = "demo/source.txt", .contents = "extracted\n" },
        .{ .path = "demo/lib/tool", .contents = "linked\n", .permissions = 0o755 },
        .{ .path = "demo/bin/tool", .link_target = "../lib/tool" },
        .{ .path = "demo/current", .link_target = "bin/tool" },
    });
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try fixture.temporary.dir.access(io, "src/payload.tar.gz", .{});
    try fixture.temporary.dir.access(io, "src/demo/source.txt", .{});
    const nested_link = try fixture.temporary.dir.statFile(io, "src/demo/bin/tool", .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.sym_link, nested_link.kind);
    const chained_link = try fixture.temporary.dir.statFile(io, "src/demo/current", .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.sym_link, chained_link.kind);
    try fixture.temporary.dir.access(io, "pkg/demo/usr/share/demo/source.txt", .{});
}

test "PackageBuilder extracts fish source archive duplicate regular files using the last entry" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('fish-4.9.3.tar.xz')
        \\sha256sums=('SKIP')
        \\prepare() {
        \\  test "$(cat "$srcdir/fish-4.9.3/Cargo.toml")" = release || return 1
        \\  test "$(cat "$srcdir/fish-4.9.3/Cargo.lock")" = locked || return 1
        \\}
        \\package() { install -Dm644 "$srcdir/fish-4.9.3/Cargo.toml" "$pkgdir/usr/share/demo/Cargo.toml"; }
    , null, null);
    defer fixture.destroy();
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "fish-4.9.3.tar.xz" });
    defer allocator.free(path);
    const original_mtime: std.Io.Timestamp = .{ .nanoseconds = 1_234_567_890 * std.time.ns_per_s };
    const release_mtime: std.Io.Timestamp = .{ .nanoseconds = original_mtime.nanoseconds + 7 * std.time.ns_per_s };
    // Release tarballs can append revised manifests after the original tree.
    // Include a read-only original, shorter replacement, empty replacement,
    // normalized duplicate path, and links resolved after the final revision.
    try archive.writeFixture(allocator, path, .xz, &.{
        .{ .path = "manifest-link", .kind = .hard_link, .link_target = "fish-4.9.3/Cargo.toml" },
        .{ .path = "fish-4.9.3/Cargo.toml", .contents = "development manifest\n", .permissions = 0o444, .mtime = original_mtime },
        .{ .path = "fish-4.9.3/Cargo.lock", .contents = "development lockfile\n" },
        .{ .path = "fish-4.9.3/empty", .contents = "removed contents" },
        .{ .path = "lock-link", .kind = .hard_link, .link_target = "fish-4.9.3/Cargo.lock" },
        .{ .path = "fish-4.9.3/Cargo.toml", .contents = "release\n", .permissions = 0o640, .mtime = release_mtime },
        .{ .path = "./fish-4.9.3//Cargo.lock", .contents = "locked\n" },
        .{ .path = "fish-4.9.3/empty" },
    });
    fixture.builder.options.sources_prepared = false;
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const packaged = try fixture.temporary.dir.readFileAlloc(io, "pkg/demo/usr/share/demo/Cargo.toml", allocator, .unlimited);
    defer allocator.free(packaged);
    try testing.expectEqualStrings("release\n", packaged);
    const manifest = try fixture.temporary.dir.statFile(io, "src/fish-4.9.3/Cargo.toml", .{});
    try testing.expectEqual(@as(u32, 0o640), manifest.permissions.toMode() & 0o777);
    try testing.expectEqual(release_mtime.nanoseconds, manifest.mtime.nanoseconds);
    const empty = try fixture.temporary.dir.statFile(io, "src/fish-4.9.3/empty", .{});
    try testing.expectEqual(@as(u64, 0), empty.size);
    for ([_][2][]const u8{
        .{ "src/fish-4.9.3/Cargo.toml", "src/manifest-link" },
        .{ "src/fish-4.9.3/Cargo.lock", "src/lock-link" },
    }) |pair| {
        const original = try fixture.temporary.dir.statFile(io, pair[0], .{});
        const link = try fixture.temporary.dir.statFile(io, pair[1], .{ .follow_symlinks = false });
        try testing.expectEqual(std.Io.File.Kind.file, link.kind);
        try testing.expectEqual(original.inode, link.inode);
    }
}

test "PackageBuilder rejects duplicate source archive entries with conflicting types" {
    const allocator = testing.allocator;
    const io = testing.io;
    const cases = [_][]const archive.FixtureEntry{
        &.{ .{ .path = "entry", .kind = .directory }, .{ .path = "entry", .contents = "replacement" } },
        &.{ .{ .path = "entry", .contents = "original" }, .{ .path = "entry", .kind = .directory } },
        &.{ .{ .path = "entry", .link_target = "target" }, .{ .path = "entry", .contents = "replacement" } },
        &.{ .{ .path = "entry", .contents = "original" }, .{ .path = "entry", .link_target = "target" } },
        &.{ .{ .path = "entry", .kind = .hard_link, .link_target = "target" }, .{ .path = "entry", .contents = "replacement" } },
        &.{ .{ .path = "entry", .contents = "original" }, .{ .path = "entry", .kind = .hard_link, .link_target = "target" } },
        &.{ .{ .path = "entry/child", .contents = "implicit directory" }, .{ .path = "entry", .contents = "replacement" } },
        &.{ .{ .path = "entry", .contents = "original" }, .{ .path = "entry", .contents = "revision" }, .{ .path = "entry", .link_target = "target" } },
    };
    for (cases) |entries| {
        var fixture = try Fixture.create(allocator,
            \\pkgname=demo
            \\pkgver=1
            \\pkgrel=1
            \\arch=('any')
            \\source=('payload.tar.gz')
            \\sha256sums=('SKIP')
            \\prepare() { touch "$startdir/prepare-ran"; }
            \\package() { :; }
        , null, null);
        defer fixture.destroy();
        const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.tar.gz" });
        defer allocator.free(path);
        try archive.writeFixture(allocator, path, .gzip, entries);
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "src/keep", .data = "previous source tree" });
        fixture.builder.options.sources_prepared = false;
        try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
        const kept = try fixture.temporary.dir.readFileAlloc(io, "src/keep", allocator, .unlimited);
        defer allocator.free(kept);
        try testing.expectEqualStrings("previous source tree", kept);
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "prepare-ran", .{}));
    }
}

test "PackageBuilder overlays source archives in source order with final metadata" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ "'first.tar' 'second.tar'", "'second.tar' 'first.tar'", "'first.tar' 'second.tar' 'third.tar'" }) |sources| {
        const three = std.mem.indexOf(u8, sources, "third") != null;
        const pkgbuild = try std.fmt.allocPrint(allocator, "pkgname=demo\npkgver=1\npkgrel=1\narch=('any')\nsource=({s})\nsha256sums=({s})\npackage() {{ :; }}\n", .{ sources, if (three) "'SKIP' 'SKIP' 'SKIP'" else "'SKIP' 'SKIP'" });
        defer allocator.free(pkgbuild);
        var fixture = try Fixture.create(allocator, pkgbuild, null, null);
        defer fixture.destroy();
        const names = [_][]const u8{ "first.tar", "second.tar", "third.tar" };
        const contents = [_][]const u8{ "long original contents", "short", "" };
        const modes = [_]u32{ 0o444, 0o640, 0o600 };
        for (names, 0..) |name, index| {
            const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, name });
            defer allocator.free(path);
            try archive.writeFixture(allocator, path, .none, &.{
                .{ .path = "demo", .kind = .directory },
                .{ .path = "./demo//manifest.txt", .contents = contents[index], .permissions = modes[index], .mtime = .{ .nanoseconds = (1_234_567_890 + @as(i96, @intCast(index))) * std.time.ns_per_s } },
            });
        }
        fixture.builder.options.sources_prepared = false;
        const artifacts = try fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        const last: usize = if (three) 2 else if (std.mem.startsWith(u8, sources, "'first")) 1 else 0;
        const actual = try fixture.temporary.dir.readFileAlloc(io, "src/demo/manifest.txt", allocator, .unlimited);
        defer allocator.free(actual);
        try testing.expectEqualStrings(contents[last], actual);
        const stat = try fixture.temporary.dir.statFile(io, "src/demo/manifest.txt", .{});
        try testing.expectEqual(modes[last], stat.permissions.toMode() & 0o777);
        try testing.expectEqual((1_234_567_890 + @as(i96, @intCast(last))) * std.time.ns_per_s, stat.mtime.nanoseconds);
    }
}

test "PackageBuilder overlays source archives without changing earlier hard link inodes" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('first.tar' 'second.tar')
        \\sha256sums=('SKIP' 'SKIP')
        \\package() { :; }
    , null, null);
    defer fixture.destroy();
    const first = try std.fs.path.join(allocator, &.{ fixture.build_dir, "first.tar" });
    defer allocator.free(first);
    const second = try std.fs.path.join(allocator, &.{ fixture.build_dir, "second.tar" });
    defer allocator.free(second);
    try archive.writeFixture(allocator, first, .none, &.{
        .{ .path = "manifest", .contents = "original", .permissions = 0o444 },
        .{ .path = "old-link", .kind = .hard_link, .link_target = "manifest" },
    });
    try archive.writeFixture(allocator, second, .none, &.{
        .{ .path = "new-link", .kind = .hard_link, .link_target = "manifest" },
        .{ .path = "manifest", .contents = "intermediate" },
        .{ .path = "./manifest", .contents = "final" },
    });
    fixture.builder.options.sources_prepared = false;
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    for ([_][2][]const u8{ .{ "src/old-link", "original" }, .{ "src/new-link", "final" }, .{ "src/manifest", "final" } }) |pair| {
        const actual = try fixture.temporary.dir.readFileAlloc(io, pair[0], allocator, .unlimited);
        defer allocator.free(actual);
        try testing.expectEqualStrings(pair[1], actual);
    }
    const original = try fixture.temporary.dir.statFile(io, "src/old-link", .{});
    const current = try fixture.temporary.dir.statFile(io, "src/manifest", .{});
    const link = try fixture.temporary.dir.statFile(io, "src/new-link", .{});
    try testing.expect(original.inode != current.inode);
    try testing.expectEqual(current.inode, link.inode);
}

test "PackageBuilder overlays source archives including VMware ISO manifests" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('linux.iso' 'linuxPreGlibc25.iso')
        \\sha256sums=('SKIP' 'SKIP')
        \\prepare() { test "$(cat manifest.txt)" = legacy; }
        \\package() { :; }
    , null, null);
    defer fixture.destroy();
    for ([_][2][]const u8{ .{ "linux.iso", "current" }, .{ "linuxPreGlibc25.iso", "legacy" } }) |pair| {
        const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, pair[0] });
        defer allocator.free(path);
        try archive.writeIsoFixture(allocator, path, &.{
            .{ .path = "manifest.txt", .contents = pair[1], .permissions = 0o555 },
            .{ .path = "run_upgrader.sh", .contents = pair[1], .permissions = 0o555 },
        });
    }
    fixture.builder.options.sources_prepared = false;
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    for ([_][]const u8{ "linux.iso", "linuxPreGlibc25.iso" }) |name| {
        const staged = try std.fs.path.join(allocator, &.{ "src", name });
        defer allocator.free(staged);
        const original = try fixture.temporary.dir.readFileAlloc(io, name, allocator, .unlimited);
        defer allocator.free(original);
        const actual = try fixture.temporary.dir.readFileAlloc(io, staged, allocator, .unlimited);
        defer allocator.free(actual);
        try testing.expectEqualSlices(u8, original, actual);
    }
}

test "PackageBuilder overlays source archives reject conflicting types and roll back replacements" {
    const allocator = testing.allocator;
    const io = testing.io;
    const cases = [_][2]archive.FixtureEntry{
        .{ .{ .path = "entry", .link_target = "target" }, .{ .path = "entry", .contents = "replacement" } },
        .{ .{ .path = "entry", .kind = .hard_link, .link_target = "target" }, .{ .path = "entry", .contents = "replacement" } },
        .{ .{ .path = "entry", .kind = .directory }, .{ .path = "entry", .contents = "replacement" } },
        .{ .{ .path = "entry", .contents = "original" }, .{ .path = "entry", .link_target = "target" } },
        .{ .{ .path = "entry", .contents = "original" }, .{ .path = "entry", .kind = .hard_link, .link_target = "target" } },
        .{ .{ .path = "entry", .contents = "original" }, .{ .path = "entry", .kind = .directory } },
        .{ .{ .path = "entry", .link_target = "." }, .{ .path = "entry/child", .contents = "replacement" } },
        .{ .{ .path = "entry/child", .contents = "original" }, .{ .path = "entry", .contents = "replacement" } },
        .{ .{ .path = "entry", .contents = "original" }, .{ .path = "../outside", .contents = "replacement" } },
    };
    for (cases) |pair| {
        var fixture = try Fixture.create(allocator,
            \\pkgname=demo
            \\pkgver=1
            \\pkgrel=1
            \\arch=('any')
            \\source=('first.tar' 'second.tar')
            \\sha256sums=('SKIP' 'SKIP')
            \\prepare() { touch "$startdir/prepare-ran"; }
            \\package() { :; }
        , null, null);
        defer fixture.destroy();
        for ([_][]const u8{ "first.tar", "second.tar" }, 0..) |name, index| {
            const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, name });
            defer allocator.free(path);
            try archive.writeFixture(allocator, path, .none, &.{
                .{ .path = "manifest", .contents = name },
                .{ .path = "target", .contents = name },
                pair[index],
            });
        }
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "src/keep", .data = "previous source tree" });
        fixture.builder.options.sources_prepared = false;
        try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
        const kept = try fixture.temporary.dir.readFileAlloc(io, "src/keep", allocator, .unlimited);
        defer allocator.free(kept);
        try testing.expectEqualStrings("previous source tree", kept);
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "prepare-ran", .{}));
    }
}

test "PackageBuilder extracts libblockdev source hard links and forward chains" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload.tar.gz')
        \\sha256sums=('SKIP')
        \\prepare() {
        \\  test "$(cat "$srcdir/libblockdev-3.5.0/data/conf.d/00-default.cfg")" = default || return 1
        \\  test "$(cat "$srcdir/libblockdev-3.5.0/data/conf.d/10-lvm-dbus.cfg")" = dbus || return 1
        \\  test "$(cat "$srcdir/forward")" = default || return 1
        \\}
        \\package() {
        \\  install -Dm644 "$srcdir/forward" "$pkgdir/usr/share/demo/config"
        \\}
    , null, null);
    defer fixture.destroy();
    const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.tar.gz" });
    defer allocator.free(archive_path);
    const mtime: std.Io.Timestamp = .{ .nanoseconds = 1_234_567_890_000_000_000 };
    try archive.writeFixture(allocator, archive_path, .gzip, &.{
        .{ .path = "forward", .kind = .hard_link, .link_target = "chain", .permissions = 0o777 },
        .{ .path = "chain", .kind = .hard_link, .link_target = "./libblockdev-3.5.0/data/conf.d/00-default.cfg" },
        .{ .path = "libblockdev-3.5.0/data/conf.d", .kind = .directory, .mtime = mtime },
        .{ .path = "libblockdev-3.5.0/tests/test_configs/default_config/00-default.cfg", .contents = "default\n", .permissions = 0o640, .mtime = mtime },
        .{ .path = "libblockdev-3.5.0/tests/test_configs/lvm_dbus_config/00-default.cfg", .kind = .hard_link, .link_target = "libblockdev-3.5.0/tests/test_configs/default_config/00-default.cfg" },
        .{ .path = "libblockdev-3.5.0/tests/test_configs/lvm_dbus_config/10-lvm-dbus.cfg", .contents = "dbus\n" },
        .{ .path = "libblockdev-3.5.0/data/conf.d/00-default.cfg", .kind = .hard_link, .link_target = "libblockdev-3.5.0/tests/test_configs/default_config/00-default.cfg" },
        .{ .path = "libblockdev-3.5.0/data/conf.d/10-lvm-dbus.cfg", .kind = .hard_link, .link_target = "libblockdev-3.5.0/tests/test_configs/lvm_dbus_config/10-lvm-dbus.cfg" },
    });
    fixture.builder.options.sources_prepared = false;
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const original = try fixture.temporary.dir.statFile(io, "src/libblockdev-3.5.0/tests/test_configs/default_config/00-default.cfg", .{});
    for ([_][]const u8{
        "src/forward",
        "src/chain",
        "src/libblockdev-3.5.0/tests/test_configs/lvm_dbus_config/00-default.cfg",
        "src/libblockdev-3.5.0/data/conf.d/00-default.cfg",
    }) |path| {
        const stat = try fixture.temporary.dir.statFile(io, path, .{ .follow_symlinks = false });
        try testing.expectEqual(std.Io.File.Kind.file, stat.kind);
        try testing.expectEqual(original.inode, stat.inode);
        try testing.expectEqual(original.permissions.toMode(), stat.permissions.toMode());
        try testing.expectEqual(mtime.nanoseconds, stat.mtime.nanoseconds);
    }
    const dbus = try fixture.temporary.dir.statFile(io, "src/libblockdev-3.5.0/tests/test_configs/lvm_dbus_config/10-lvm-dbus.cfg", .{});
    const dbus_link = try fixture.temporary.dir.statFile(io, "src/libblockdev-3.5.0/data/conf.d/10-lvm-dbus.cfg", .{});
    try testing.expectEqual(dbus.inode, dbus_link.inode);
    const directory = try fixture.temporary.dir.statFile(io, "src/libblockdev-3.5.0/data/conf.d", .{});
    try testing.expectEqual(mtime.nanoseconds, directory.mtime.nanoseconds);
}

test "PackageBuilder resolves long forward source hard link chains" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload.tar.gz')
        \\sha256sums=('SKIP')
        \\package() { install -Dm644 "$srcdir/links/0" "$pkgdir/usr/share/demo/data"; }
    , null, null);
    defer fixture.destroy();
    const entries = try allocator.alloc(archive.FixtureEntry, 2049);
    defer allocator.free(entries);
    var count: usize = 0;
    defer for (entries[0..count]) |entry| allocator.free(entry.path);
    for (entries, 0..) |*entry, index| {
        entry.* = .{ .path = try std.fmt.allocPrintSentinel(allocator, "links/{d}", .{index}, 0) };
        count += 1;
    }
    for (entries[0 .. entries.len - 1], 0..) |*entry, index| {
        entry.kind = .hard_link;
        entry.link_target = entries[index + 1].path;
    }
    entries[entries.len - 1].contents = "long chain payload";
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.tar.gz" });
    defer allocator.free(path);
    try archive.writeFixture(allocator, path, .gzip, entries);
    fixture.builder.options.sources_prepared = false;
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const first = try fixture.temporary.dir.statFile(testing.io, "src/links/0", .{});
    const last = try fixture.temporary.dir.statFile(testing.io, "src/links/2048", .{});
    try testing.expectEqual(first.inode, last.inode);
    const contents = try fixture.temporary.dir.readFileAlloc(testing.io, "pkg/demo/usr/share/demo/data", allocator, .unlimited);
    defer allocator.free(contents);
    try testing.expectEqualStrings("long chain payload", contents);
}

test "PackageBuilder rejects source hard link targets from another archive" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('first.tar.gz' 'second.tar.gz')
        \\sha256sums=('SKIP' 'SKIP')
        \\package() { mkdir -p "$pkgdir"; }
    , null, null);
    defer fixture.destroy();
    const first = try std.fs.path.join(allocator, &.{ fixture.build_dir, "first.tar.gz" });
    defer allocator.free(first);
    const second = try std.fs.path.join(allocator, &.{ fixture.build_dir, "second.tar.gz" });
    defer allocator.free(second);
    try archive.writeFixture(allocator, first, .gzip, &.{.{ .path = "original", .contents = "previous archive" }});
    try archive.writeFixture(allocator, second, .gzip, &.{.{ .path = "link", .kind = .hard_link, .link_target = "original" }});
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(testing.io, "src");
    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, "src", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, ".src.shelly-staging", .{}));
}

test "PackageBuilder rejects unsafe source hard links and preserves srcdir" {
    const cases = [_][]const archive.FixtureEntry{
        &.{.{ .path = "link", .kind = .hard_link, .link_target = "../outside" }},
        &.{.{ .path = "../outside", .kind = .hard_link, .link_target = "original" }},
        &.{.{ .path = "link", .kind = .hard_link, .link_target = "/etc/passwd" }},
        &.{.{ .path = "link", .kind = .hard_link, .link_target = "missing" }},
        &.{.{ .path = "link", .kind = .hard_link, .link_target = "./link" }},
        &.{ .{ .path = "link", .kind = .hard_link, .link_target = "other" }, .{ .path = "other", .kind = .hard_link, .link_target = "link" } },
        &.{ .{ .path = "dir", .kind = .directory }, .{ .path = "link", .kind = .hard_link, .link_target = "dir" } },
        &.{ .{ .path = "original", .contents = "data" }, .{ .path = "symlink", .link_target = "original" }, .{ .path = "link", .kind = .hard_link, .link_target = "symlink" } },
        &.{ .{ .path = "original", .contents = "data" }, .{ .path = "symlink", .link_target = "." }, .{ .path = "link", .kind = .hard_link, .link_target = "symlink/original" } },
        &.{ .{ .path = "original", .contents = "data" }, .{ .path = "symlink", .link_target = "." }, .{ .path = "symlink/link", .kind = .hard_link, .link_target = "original" } },
        &.{ .{ .path = "original", .contents = "data" }, .{ .path = "link", .contents = "keep" }, .{ .path = "link", .kind = .hard_link, .link_target = "original" } },
        &.{ .{ .path = "link", .kind = .hard_link, .link_target = "original" }, .{ .path = "link", .contents = "collision" }, .{ .path = "original", .contents = "data" } },
        &.{ .{ .path = "link", .kind = .hard_link, .link_target = "original" }, .{ .path = "link", .link_target = "original" }, .{ .path = "original", .contents = "data" } },
        &.{ .{ .path = "link", .kind = .hard_link, .link_target = "original" }, .{ .path = "link", .kind = .directory }, .{ .path = "original", .contents = "data" } },
        &.{ .{ .path = "link", .kind = .hard_link, .link_target = "original" }, .{ .path = "link/child", .contents = "collision" }, .{ .path = "original", .contents = "data" } },
        &.{ .{ .path = "link", .kind = .hard_link, .link_target = "original" }, .{ .path = "./link", .kind = .hard_link, .link_target = "original" }, .{ .path = "original", .contents = "data" } },
    };
    const Capture = struct {
        detailed_error: bool = false,
        link_target_seen: bool = false,
        fn handle(data: ?*anyopaque, event: op_context.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            if (event == .failure) {
                const message = event.failure.message;
                if (std.mem.indexOf(u8, message, "payload.tar.gz") != null and
                    std.mem.indexOf(u8, message, "entry") != null)
                    self.detailed_error = true;
                if (std.mem.indexOf(u8, message, "link target") != null and
                    std.mem.indexOf(u8, message, "../outside") != null)
                    self.link_target_seen = true;
            }
        }
    };
    for (cases) |entries| {
        var capture: Capture = .{};
        var fixture = try Fixture.create(testing.allocator,
            \\pkgname=demo
            \\pkgver=1
            \\pkgrel=1
            \\arch=('any')
            \\source=('payload.tar.gz')
            \\sha256sums=('SKIP')
            \\prepare() { touch "$startdir/prepare-ran"; }
            \\package() { mkdir -p "$pkgdir"; }
        , .{ .function = Capture.handle, .data = &capture }, null);
        defer fixture.destroy();
        const path = try std.fs.path.join(testing.allocator, &.{ fixture.build_dir, "payload.tar.gz" });
        defer testing.allocator.free(path);
        try archive.writeFixture(testing.allocator, path, .gzip, entries);
        try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "src/keep", .data = "previous source tree" });
        try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "outside", .data = "untouched" });
        fixture.builder.options.sources_prepared = false;
        try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
        try testing.expect(capture.detailed_error);
        if (std.mem.eql(u8, entries[0].link_target orelse "", "../outside"))
            try testing.expect(capture.link_target_seen);
        const kept = try fixture.temporary.dir.readFileAlloc(testing.io, "src/keep", testing.allocator, .unlimited);
        defer testing.allocator.free(kept);
        try testing.expectEqualStrings("previous source tree", kept);
        const outside = try fixture.temporary.dir.readFileAlloc(testing.io, "outside", testing.allocator, .unlimited);
        defer testing.allocator.free(outside);
        try testing.expectEqualStrings("untouched", outside);
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, ".src.shelly-staging", .{}));
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(testing.io, "prepare-ran", .{}));
    }
}

test "PackageBuilder issue 1910 plain text sources are not extracted as mtree" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload.tar.xz' 'compatibilitytool.vdf.template' 'ntsync.conf')
        \\sha256sums=('SKIP' 'SKIP' 'SKIP')
        \\prepare() {
        \\  cmp "$startdir/compatibilitytool.vdf.template" "$srcdir/compatibilitytool.vdf.template" || return 1
        \\  cmp "$startdir/ntsync.conf" "$srcdir/ntsync.conf" || return 1
        \\  test "$(cat "$srcdir/demo/source.txt")" = extracted
        \\}
        \\package() {
        \\  install -Dm644 "$srcdir/compatibilitytool.vdf.template" "$pkgdir/usr/share/demo/compatibilitytool.vdf.template"
        \\  install -Dm644 "$srcdir/ntsync.conf" "$pkgdir/usr/share/demo/ntsync.conf"
        \\}
    , null, null);
    defer fixture.destroy();

    const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.tar.xz" });
    defer allocator.free(archive_path);
    try archive.writeFixture(allocator, archive_path, .xz, &.{
        .{ .path = "demo/source.txt", .contents = "extracted\n" },
    });
    // Libarchive's mtree bidder accepts both files and interprets the
    // template's repeated braces as colliding archive entry paths.
    const template =
        \\"compatibilitytools"
        \\{
        \\  "compat_tools"
        \\  {
        \\    "##INTERNAL_TOOL_NAME##"
        \\    {
        \\      "install_path" "##INSTALL_PATH##"
        \\    }
        \\  }
        \\}
        \\
    ;
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "compatibilitytool.vdf.template", .data = template });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "ntsync.conf", .data = "ntsync\n" });
    fixture.builder.options.sources_prepared = false;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    const packaged_template = try fixture.temporary.dir.readFileAlloc(io, "pkg/demo/usr/share/demo/compatibilitytool.vdf.template", allocator, .limited(1024));
    defer allocator.free(packaged_template);
    try testing.expectEqualStrings(template, packaged_template);
    const packaged_config = try fixture.temporary.dir.readFileAlloc(io, "pkg/demo/usr/share/demo/ntsync.conf", allocator, .limited(1024));
    defer allocator.free(packaged_config);
    try testing.expectEqualStrings("ntsync\n", packaged_config);
    for ([_][]const u8{ "src/{", "src/}", "src/ntsync" }) |path|
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, path, .{}));
}

test "PackageBuilder detects source archives by content including zip and tar zstd" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('renamed-payload.data' 'payload.tar.zst' 'ordinary.zip')
        \\sha256sums=('SKIP' 'SKIP' 'SKIP')
        \\build() {
        \\  test "$(cat "$srcdir/from-zip.txt")" = zip
        \\  test "$(cat "$srcdir/from-zstd.txt")" = zstd
        \\  test "$(cat "$srcdir/ordinary.zip")" = plain
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  cp "$srcdir/from-zip.txt" "$srcdir/from-zstd.txt" "$pkgdir/usr/share/demo/"
        \\}
    , null, null);
    defer fixture.destroy();

    const zip_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "renamed-payload.data" });
    defer allocator.free(zip_path);
    try archive.writeZipFixture(allocator, zip_path, &.{
        .{ .path = "from-zip.txt", .contents = "zip\n" },
    });

    const tar_zstd_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.tar.zst" });
    defer allocator.free(tar_zstd_path);
    try archive.writeFixture(allocator, tar_zstd_path, .zstd, &.{
        .{ .path = "from-zstd.txt", .contents = "zstd\n" },
    });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "ordinary.zip", .data = "plain\n" });

    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try fixture.temporary.dir.access(io, "src/renamed-payload.data", .{});
    try fixture.temporary.dir.access(io, "src/payload.tar.zst", .{});
    try fixture.temporary.dir.access(io, "src/ordinary.zip", .{});
    try fixture.temporary.dir.access(io, "src/from-zip.txt", .{});
    try fixture.temporary.dir.access(io, "src/from-zstd.txt", .{});
    try fixture.temporary.dir.access(io, "pkg/demo/usr/share/demo/from-zip.txt", .{});
    try fixture.temporary.dir.access(io, "pkg/demo/usr/share/demo/from-zstd.txt", .{});
}

test "PackageBuilder preserves literal backslashes in GStreamer source archive filenames" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('docs.tar.xz')
        \\sha256sums=('SKIP')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/doc/demo"
        \\  cp -a "$srcdir/html" "$pkgdir/usr/share/doc/demo/"
        \\}
    , null, null);
    defer fixture.destroy();
    const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "docs.tar.xz" });
    defer allocator.free(archive_path);
    const filename = "html/assets/js/search/hotdoc_fragments/ges-enums.html-GES_TEXT_HALIGN_TYPE\\.fragment";
    try archive.writeFixture(allocator, archive_path, .xz, &.{
        .{ .path = filename, .contents = "search fragment\n" },
        .{ .path = "html/literal\\directory/page.html", .contents = "page\n" },
    });
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const contents = try fixture.temporary.dir.readFileAlloc(io, "src/" ++ filename, allocator, .limited(1024));
    defer allocator.free(contents);
    try testing.expectEqualStrings("search fragment\n", contents);
    try fixture.temporary.dir.access(io, "pkg/demo/usr/share/doc/demo/" ++ filename, .{});
    try fixture.temporary.dir.access(io, "src/html/literal\\directory/page.html", .{});
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src/html/literal/directory/page.html", .{}));
}

test "PackageBuilder rejects source archive traversal even alongside literal backslashes" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_][:0]const u8{ "../escape-marker", "docs\\/../../escape-marker", "/escape-marker" }) |path| {
        var fixture = try Fixture.create(allocator,
            \\pkgname=demo
            \\pkgver=1
            \\pkgrel=1
            \\arch=('any')
            \\source=('payload.tar.gz')
            \\sha256sums=('SKIP')
            \\package() { :; }
        , null, null);
        defer fixture.destroy();
        const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.tar.gz" });
        defer allocator.free(archive_path);
        try archive.writeFixture(allocator, archive_path, .gzip, &.{
            .{ .path = path, .contents = "must not be extracted\n" },
        });
        fixture.builder.options.sources_prepared = false;
        try fixture.temporary.dir.deleteTree(io, "src");
        try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "escape-marker", .{}));
    }
}

test "PackageBuilder extracts an extensionless source over its matching archive root" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('Fork-Awesome-1.2.0')
        \\sha256sums=('SKIP')
        \\package() {
        \\  test -d "$srcdir/Fork-Awesome-1.2.0"
        \\  install -Dm644 "$srcdir/Fork-Awesome-1.2.0/fonts/font.woff2" "$pkgdir/usr/share/demo/font.woff2"
        \\}
    , null, null);
    defer fixture.destroy();
    const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "Fork-Awesome-1.2.0" });
    defer allocator.free(archive_path);
    try archive.writeFixture(allocator, archive_path, .gzip, &.{
        .{ .path = "Fork-Awesome-1.2.0", .kind = .directory, .permissions = 0o755 },
        .{ .path = "Fork-Awesome-1.2.0/fonts/font.woff2", .contents = "font\n" },
    });
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try fixture.temporary.dir.access(io, "src/Fork-Awesome-1.2.0/fonts/font.woff2", .{});
    try fixture.temporary.dir.access(io, "pkg/demo/usr/share/demo/font.woff2", .{});
}

test "PackageBuilder overlays source archives protect raw and noextract sources in either order" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ "'victim.txt' 'collision'", "'collision' 'victim.txt'" }) |sources| {
        for ([_][]const u8{ "", "noextract=('victim.txt')" }) |noextract| {
            for ([_]archive.FixtureEntry{
                .{ .path = "victim.txt", .contents = "archive overwrite" },
                .{ .path = "victim.txt", .kind = .directory },
                .{ .path = "victim.txt/child", .contents = "ancestor collision" },
                .{ .path = "victim.txt", .link_target = "target" },
                .{ .path = "victim.txt", .kind = .hard_link, .link_target = "target" },
            }) |entry| {
                const pkgbuild = try std.fmt.allocPrint(allocator, "pkgname=demo\npkgver=1\npkgrel=1\narch=('any')\nsource=({s})\nsha256sums=('SKIP' 'SKIP')\n{s}\npackage() {{ :; }}\n", .{ sources, noextract });
                defer allocator.free(pkgbuild);
                var fixture = try Fixture.create(allocator, pkgbuild, null, null);
                defer fixture.destroy();
                try fixture.temporary.dir.writeFile(io, .{ .sub_path = "victim.txt", .data = "victim" });
                const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "collision" });
                defer allocator.free(path);
                try archive.writeFixture(allocator, path, .gzip, &.{ .{ .path = "target", .contents = "payload" }, entry });
                fixture.builder.options.sources_prepared = false;
                try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
                const original = try fixture.temporary.dir.readFileAlloc(io, "victim.txt", allocator, .unlimited);
                defer allocator.free(original);
                try testing.expectEqualStrings("victim", original);
                try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
            }
        }
    }
}

test "PackageBuilder overlays source archives protect standalone outputs in either order" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{ "'payload.gz' 'overlay.tar'", "'overlay.tar' 'payload.gz'" }) |sources| {
        const pkgbuild = try std.fmt.allocPrint(allocator, "pkgname=demo\npkgver=1\npkgrel=1\narch=('any')\nsource=({s})\nsha256sums=('SKIP' 'SKIP')\npackage() {{ :; }}\n", .{sources});
        defer allocator.free(pkgbuild);
        var fixture = try Fixture.create(allocator, pkgbuild, null, null);
        defer fixture.destroy();
        const standalone = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.gz" });
        defer allocator.free(standalone);
        const overlay = try std.fs.path.join(allocator, &.{ fixture.build_dir, "overlay.tar" });
        defer allocator.free(overlay);
        try archive.writeCompressedFixture(allocator, standalone, .gzip, "standalone");
        try archive.writeFixture(allocator, overlay, .none, &.{.{ .path = "payload", .contents = "archive" }});
        fixture.builder.options.sources_prepared = false;
        try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
    }
}

test "PackageBuilder overlays source archives protect Git checkout subtrees in either order" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try runTestCommand(allocator, io, &.{ "git", "init", "-b", "main" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "config", "commit.gpgsign", "false" }, remote_path);
    try remote.dir.writeFile(io, .{ .sub_path = "manifest", .data = "original" });
    try runTestCommand(allocator, io, &.{ "git", "add", "manifest" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, remote_path);
    const git_source = try std.fmt.allocPrint(allocator, "'repo::git+file://{s}#branch=main'", .{remote_path});
    defer allocator.free(git_source);
    for ([_]bool{ false, true }) |git_first| {
        for ([_][:0]const u8{ "repo/manifest", "repo/new-file", "repo/.git/config" }) |entry_path| {
            const pkgbuild = try std.fmt.allocPrint(allocator, "pkgname=demo\npkgver=1\npkgrel=1\narch=('any')\nsource=({s} {s})\nsha256sums=('SKIP' 'SKIP')\npackage() {{ :; }}\n", .{ if (git_first) git_source else "'overlay.tar'", if (git_first) "'overlay.tar'" else git_source });
            defer allocator.free(pkgbuild);
            var fixture = try Fixture.create(allocator, pkgbuild, null, null);
            defer fixture.destroy();
            const overlay = try std.fs.path.join(allocator, &.{ fixture.build_dir, "overlay.tar" });
            defer allocator.free(overlay);
            try archive.writeFixture(allocator, overlay, .none, &.{.{ .path = entry_path, .contents = "archive" }});
            fixture.builder.options.sources_prepared = false;
            try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
            try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
        }
    }
}

test "PackageBuilder preserves source archive modification timestamps" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload.tar.gz')
        \\sha256sums=('SKIP')
        \\build() {
        \\  test ! "$srcdir/demo/generated.c" -ot "$srcdir/demo/source.tree"
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  cp "$srcdir/demo/generated.c" "$pkgdir/usr/share/demo/generated.c"
        \\}
    , null, null);
    defer fixture.destroy();
    const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.tar.gz" });
    defer allocator.free(archive_path);
    const shared_mtime: std.Io.Timestamp = .{ .nanoseconds = 1_234_567_890 * std.time.ns_per_s };
    const link_mtime: std.Io.Timestamp = .{ .nanoseconds = shared_mtime.nanoseconds + 7 * std.time.ns_per_s };
    try archive.writeFixture(allocator, archive_path, .gzip, &.{
        .{ .path = "demo", .kind = .directory, .permissions = 0o755, .mtime = shared_mtime },
        // Keep the generated target before its prerequisite to reproduce the
        // ordering that made flite1 regenerate us_pos_cart.c.
        .{ .path = "demo/generated.c", .contents = "generated\n", .mtime = shared_mtime },
        .{ .path = "demo/source.tree", .contents = "source\n", .mtime = shared_mtime },
        .{ .path = "demo/current", .link_target = "generated.c", .mtime = link_mtime },
    });
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const directory = try fixture.temporary.dir.statFile(io, "src/demo", .{ .follow_symlinks = false });
    const generated = try fixture.temporary.dir.statFile(io, "src/demo/generated.c", .{ .follow_symlinks = false });
    const prerequisite = try fixture.temporary.dir.statFile(io, "src/demo/source.tree", .{ .follow_symlinks = false });
    const link = try fixture.temporary.dir.statFile(io, "src/demo/current", .{ .follow_symlinks = false });
    try testing.expectEqual(shared_mtime.nanoseconds, directory.mtime.nanoseconds);
    // Updating the link itself must not follow it and change generated.c.
    try testing.expectEqual(shared_mtime.nanoseconds, generated.mtime.nanoseconds);
    try testing.expectEqual(shared_mtime.nanoseconds, prerequisite.mtime.nanoseconds);
    try testing.expectEqual(link_mtime.nanoseconds, link.mtime.nanoseconds);
}

test "PackageBuilder extracts VSIX sources into srcdir" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=codelldb-bin
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload.vsix')
        \\sha256sums=('SKIP')
        \\package() {
        \\  mkdir -p "$pkgdir/usr/lib/codelldb"
        \\  cp "$srcdir/extension/adapter/codelldb" "$pkgdir/usr/lib/codelldb/codelldb"
        \\}
    , null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.createDirPath(io, "vsix-fixture/extension/adapter");
    try fixture.temporary.dir.writeFile(io, .{
        .sub_path = "vsix-fixture/extension/adapter/codelldb",
        .data = "debug adapter\n",
    });
    const fixture_directory = try std.fs.path.join(allocator, &.{ fixture.build_dir, "vsix-fixture" });
    defer allocator.free(fixture_directory);
    const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.vsix" });
    defer allocator.free(archive_path);
    try runTestCommand(
        allocator,
        io,
        &.{ "/usr/bin/bsdtar", "--format", "zip", "-cf", archive_path, "extension" },
        fixture_directory,
    );
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try fixture.temporary.dir.access(io, "src/payload.vsix", .{});
    try fixture.temporary.dir.access(io, "src/extension/adapter/codelldb", .{});
    try fixture.temporary.dir.access(io, "pkg/codelldb-bin/usr/lib/codelldb/codelldb", .{});
}

test "PackageBuilder rebases Zoom absolute source archive link inside srcdir" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=zoom
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('zoom.pkg.tar.xz')
        \\sha256sums=('SKIP')
        \\build() {
        \\  test "$(cat "$srcdir/usr/bin/zoom")" = launcher
        \\}
        \\package() {
        \\  cp -dpr --no-preserve=ownership opt usr "$pkgdir"
        \\}
    , null, null);
    defer fixture.destroy();
    const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "zoom.pkg.tar.xz" });
    defer allocator.free(archive_path);
    try archive.writeFixture(allocator, archive_path, .xz, &.{
        .{ .path = "opt/zoom/ZoomLauncher", .contents = "launcher\n", .permissions = 0o755 },
        .{ .path = "usr/bin/zoom", .link_target = "/opt/zoom/ZoomLauncher" },
    });
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);

    var target_buffer: [256]u8 = undefined;
    const source_target_len = try fixture.temporary.dir.readLink(io, "src/usr/bin/zoom", &target_buffer);
    try testing.expectEqualStrings("../../opt/zoom/ZoomLauncher", target_buffer[0..source_target_len]);
    const package_target_len = try fixture.temporary.dir.readLink(io, "pkg/zoom/usr/bin/zoom", &target_buffer);
    try testing.expectEqualStrings("../../opt/zoom/ZoomLauncher", target_buffer[0..package_target_len]);
}

test "PackageBuilder rejects source archive links that escape the extraction root" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload.tar.gz')
        \\sha256sums=('SKIP')
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\}
    , null, null);
    defer fixture.destroy();
    const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.tar.gz" });
    defer allocator.free(archive_path);
    try archive.writeFixture(allocator, archive_path, .gzip, &.{
        .{ .path = "demo/bin/tool", .link_target = "../../../escape-marker" },
    });
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "escape-marker", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
}

test "PackageBuilder rejects source archive link destination collisions" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('payload.tar.gz')
        \\sha256sums=('SKIP')
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\}
    , null, null);
    defer fixture.destroy();
    const archive_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload.tar.gz" });
    defer allocator.free(archive_path);
    try archive.writeFixture(allocator, archive_path, .gzip, &.{
        .{ .path = "demo/target", .contents = "original\n" },
        .{ .path = "demo/target", .link_target = "other" },
    });
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
}

test "PackageBuilder extracts Debian sources before package steps" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=deb-source-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('code_1_amd64.deb')
        \\sha256sums=('SKIP')
        \\package() {
        \\  bsdtar -xf data.tar.xz -C "$pkgdir/"
        \\}
    , null, null);
    defer fixture.destroy();
    try writeDebFixture(&fixture, "code_1_amd64.deb");
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try fixture.temporary.dir.access(io, "src/code_1_amd64.deb", .{});
    try fixture.temporary.dir.access(io, "src/debian-binary", .{});
    try fixture.temporary.dir.access(io, "src/control.tar.xz", .{});
    try fixture.temporary.dir.access(io, "src/data.tar.xz", .{});
    const payload = try fixture.temporary.dir.readFileAlloc(
        io,
        "pkg/deb-source-demo/usr/share/deb-source-demo/payload",
        allocator,
        .unlimited,
    );
    defer allocator.free(payload);
    try testing.expectEqualStrings("from deb\n", payload);
}

test "PackageBuilder honors noextract for Debian sources" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=deb-noextract-demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('opaque.deb')
        \\noextract=('opaque.deb')
        \\sha256sums=('SKIP')
        \\package() {
        \\  test ! -e "$srcdir/data.tar.xz"
        \\  install -Dm644 "$srcdir/opaque.deb" "$pkgdir/usr/share/deb-noextract-demo/opaque.deb"
        \\}
    , null, null);
    defer fixture.destroy();
    try writeDebFixture(&fixture, "opaque.deb");
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try fixture.temporary.dir.access(io, "src/opaque.deb", .{});
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src/data.tar.xz", .{}));
    try fixture.temporary.dir.access(io, "pkg/deb-noextract-demo/usr/share/deb-noextract-demo/opaque.deb", .{});
}

test "PackageBuilder downloads renamed file sources before build steps" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    try remote.dir.writeFile(io, .{ .sub_path = "source.txt", .data = "reviewed\n" });
    const remote_path = try remote.dir.realPathFileAlloc(io, "source.txt", allocator);
    defer allocator.free(remote_path);
    const pkgbuild = try std.fmt.allocPrint(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('downloaded.txt::file://{s}')
        \\sha256sums=('a9f2d25d1f71f8065e2119e538bde8846570fcdad320388236e99d9e225c290d')
        \\package() {{
        \\  mkdir -p "$pkgdir/usr/share/demo"
        \\  cp "$srcdir/downloaded.txt" "$pkgdir/usr/share/demo/downloaded.txt"
        \\}}
    , .{remote_path});
    defer allocator.free(pkgbuild);
    var fixture = try Fixture.create(allocator, pkgbuild, null, null);
    defer fixture.destroy();
    const work_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "work" });
    defer allocator.free(work_path);
    const source_cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "source-cache" });
    defer allocator.free(source_cache);
    const package_destination = try std.fs.path.join(allocator, &.{ fixture.build_dir, "packages" });
    defer allocator.free(package_destination);
    const log_destination = try std.fs.path.join(allocator, &.{ fixture.build_dir, "logs" });
    defer allocator.free(log_destination);
    fixture.builder.options.work_directory = work_path;
    fixture.builder.options.source_destination = source_cache;
    fixture.builder.options.package_destination = package_destination;
    fixture.builder.options.log_destination = log_destination;
    fixture.builder.options.sources_prepared = false;

    {
        const artifacts = try fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        try testing.expectEqual(@as(usize, 1), artifacts.len);
        try testing.expectEqualStrings(package_destination, std.fs.path.dirname(artifacts[0].path).?);
        const build_info = try readPackageEntry(allocator, artifacts[0].path, ".BUILDINFO");
        defer allocator.free(build_info);
        const expected_builddir = try std.fmt.allocPrint(allocator, "builddir = {s}\n", .{work_path});
        defer allocator.free(expected_builddir);
        const expected_startdir = try std.fmt.allocPrint(allocator, "startdir = {s}\n", .{fixture.build_dir});
        defer allocator.free(expected_startdir);
        try testing.expect(std.mem.indexOf(u8, build_info, expected_builddir) != null);
        try testing.expect(std.mem.indexOf(u8, build_info, expected_startdir) != null);
    }
    const cached_source = try std.fs.path.join(allocator, &.{ source_cache, "downloaded.txt" });
    defer allocator.free(cached_source);
    const staged_source = try std.fs.path.join(allocator, &.{ work_path, "src/downloaded.txt" });
    defer allocator.free(staged_source);
    try std.Io.Dir.cwd().access(io, cached_source, .{});
    try std.Io.Dir.cwd().access(io, staged_source, .{});

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cached_source, .data = "corrupt\n" });
    {
        const artifacts = try fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
    }
    const repaired = try std.Io.Dir.cwd().readFileAlloc(io, cached_source, allocator, .unlimited);
    defer allocator.free(repaired);
    try testing.expectEqualStrings("reviewed\n", repaired);

    try remote.dir.deleteFile(io, "source.txt");
    {
        const artifacts = try fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
    }
}

test "PackageBuilder rejects unsupported source protocols" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('hg+https://example.invalid/demo')
        \\sha256sums=('SKIP')
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\}
    , null, null);
    defer fixture.destroy();
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
}

test "PackageBuilder cancels source preparation without committing srcdir" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('helper.sh')
        \\sha256sums=('SKIP')
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\}
    , null, null);
    defer fixture.destroy();
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");
    fixture.builder.operation_context.cancel();

    try testing.expectError(error.Cancelled, fixture.builder.BuildPackage());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
}

test "PackageBuilder runs relative VCS paths from srcdir before pkgver" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try remote.dir.writeFile(io, .{ .sub_path = "source-marker", .data = "checked out\n" });
    try runTestCommand(allocator, io, &.{ "git", "init", "-b", "development" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "add", "source-marker" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, remote_path);

    const pkgbuild = try std.fmt.allocPrint(allocator,
        \\pkgname=shelly-git
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('shelly-git::git+file://{s}#branch=development')
        \\sha256sums=('SKIP')
        \\pkgver() {{
        \\  cd "$pkgname"
        \\  test -f source-marker
        \\  printf '1.r1.gfixture\n'
        \\}}
        \\package() {{
        \\  cd "$pkgname"
        \\  mkdir -p "$pkgdir/usr/share/shelly"
        \\  cp source-marker "$pkgdir/usr/share/shelly/source-marker"
        \\}}
    , .{remote_path});
    defer allocator.free(pkgbuild);
    var fixture = try Fixture.create(allocator, pkgbuild, null, null);
    defer fixture.destroy();
    const work_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "work" });
    defer allocator.free(work_path);
    const source_cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "source-cache" });
    defer allocator.free(source_cache);
    const package_destination = try std.fs.path.join(allocator, &.{ fixture.build_dir, "packages" });
    defer allocator.free(package_destination);
    const log_destination = try std.fs.path.join(allocator, &.{ fixture.build_dir, "logs" });
    defer allocator.free(log_destination);
    fixture.builder.options.work_directory = work_path;
    fixture.builder.options.source_destination = source_cache;
    fixture.builder.options.package_destination = package_destination;
    fixture.builder.options.log_destination = log_destination;
    fixture.builder.options.sources_prepared = false;

    {
        const artifacts = try fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        try testing.expectEqual(@as(usize, 1), artifacts.len);
    }
    const cached_repository = try std.fs.path.join(allocator, &.{ source_cache, "shelly-git" });
    defer allocator.free(cached_repository);
    const staged_repository = try std.fs.path.join(allocator, &.{ work_path, "src/shelly-git/.git" });
    defer allocator.free(staged_repository);
    try std.Io.Dir.cwd().access(io, cached_repository, .{});
    try std.Io.Dir.cwd().access(io, staged_repository, .{});

    try remote.dir.writeFile(io, .{ .sub_path = "source-marker", .data = "refreshed\n" });
    try runTestCommand(allocator, io, &.{ "git", "add", "source-marker" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "commit", "-m", "refresh" }, remote_path);
    {
        const artifacts = try fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
    }
    const refreshed_path = try std.fs.path.join(allocator, &.{ work_path, "src/shelly-git/source-marker" });
    defer allocator.free(refreshed_path);
    const refreshed = try std.Io.Dir.cwd().readFileAlloc(io, refreshed_path, allocator, .unlimited);
    defer allocator.free(refreshed);
    try testing.expectEqualStrings("refreshed\n", refreshed);
}

test "PackageBuilder resolves relative Git submodules after staging cleanup" {
    const allocator = testing.allocator;
    const io = testing.io;
    var upstream = std.testing.tmpDir(.{});
    defer upstream.cleanup();
    try upstream.dir.createDirPath(io, "parent");
    try upstream.dir.createDirPath(io, "contrib");
    const parent_path = try upstream.dir.realPathFileAlloc(io, "parent", allocator);
    defer allocator.free(parent_path);
    const contrib_path = try upstream.dir.realPathFileAlloc(io, "contrib", allocator);
    defer allocator.free(contrib_path);
    for ([_][]const u8{ parent_path, contrib_path }) |path| {
        try runTestCommand(allocator, io, &.{ "git", "init", "-b", "main" }, path);
        try runTestCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, path);
        try runTestCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, path);
        try runTestCommand(allocator, io, &.{ "git", "config", "commit.gpgsign", "false" }, path);
    }
    try upstream.dir.writeFile(io, .{ .sub_path = "contrib/source-marker", .data = "submodule payload\n" });
    try runTestCommand(allocator, io, &.{ "git", "add", "source-marker" }, contrib_path);
    try runTestCommand(allocator, io, &.{ "git", "commit", "-m", "submodule fixture" }, contrib_path);
    // Allow file transport only for these local fixture commands.
    try runTestCommand(allocator, io, &.{ "git", "-c", "protocol.file.allow=always", "submodule", "add", "../contrib", "contrib" }, parent_path);
    try runTestCommand(allocator, io, &.{ "git", "commit", "-m", "relative submodule" }, parent_path);
    try runTestCommand(allocator, io, &.{ "git", "-c", "tag.gpgsign=false", "tag", "1" }, parent_path);
    var head = try process_runner.run(allocator, io, &.{ "git", "rev-parse", "HEAD" }, parent_path, null);
    defer head.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), head.exit_code);
    const commit_reference = try std.fmt.allocPrint(allocator, "#commit={s}", .{std.mem.trim(u8, head.stdout, "\r\n")});
    defer allocator.free(commit_reference);
    const upstream_url = try std.fmt.allocPrint(allocator, "file://{s}", .{parent_path});
    defer allocator.free(upstream_url);

    for ([_][]const u8{ "", "#branch=main", "#tag=1", commit_reference }) |reference| {
        const pkgbuild = try std.fmt.allocPrint(allocator,
            \\pkgname=shelly-submodule
            \\pkgver=1
            \\pkgrel=1
            \\arch=('any')
            \\source=('repo::git+{s}{s}')
            \\sha256sums=('SKIP')
            \\prepare() {{
            \\  test ! -e "$srcdir/../.sources.shelly-staging" || return 1
            \\  cd repo
            \\  git -c protocol.file.allow=always submodule update --init --recursive
            \\}}
            \\package() {{
            \\  mkdir -p "$pkgdir/usr/share/shelly"
            \\  cp repo/contrib/source-marker "$pkgdir/usr/share/shelly/source-marker"
            \\}}
        , .{ upstream_url, reference });
        defer allocator.free(pkgbuild);
        var fixture = try Fixture.create(allocator, pkgbuild, null, null);
        defer fixture.destroy();
        fixture.builder.options.sources_prepared = false;
        const repository_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "src/repo" });
        defer allocator.free(repository_path);

        // Exercise both a fresh acquisition and a rebuild using the cached mirror.
        for (0..2) |_| {
            const artifacts = try fixture.builder.BuildPackage();
            defer builder_mod.deinitArtifacts(allocator, artifacts);
            try testing.expectEqual(@as(usize, 1), artifacts.len);
            const payload = try fixture.temporary.dir.readFileAlloc(
                io,
                "pkg/shelly-submodule/usr/share/shelly/source-marker",
                allocator,
                .unlimited,
            );
            defer allocator.free(payload);
            try testing.expectEqualStrings("submodule payload\n", payload);
            var origin = try process_runner.run(allocator, io, &.{ "git", "remote", "get-url", "origin" }, repository_path, null);
            defer origin.deinit(allocator);
            try testing.expectEqual(@as(u8, 0), origin.exit_code);
            try testing.expectEqualStrings(upstream_url, std.mem.trim(u8, origin.stdout, "\r\n"));
        }
    }
}

test "PackageBuilder verifies real checksums for pinned VCS sources" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try remote.dir.writeFile(io, .{ .sub_path = "source-marker", .data = "checked out\n" });
    try remote.dir.writeFile(io, .{ .sub_path = ".gitattributes", .data = "source-marker export-ignore\n" });
    try runTestCommand(allocator, io, &.{ "git", "init", "-b", "main" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "add", "source-marker", ".gitattributes" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "tag", "1" }, remote_path);

    // Modern makepkg disables repository export attributes in its acquisition
    // mirror so checksum generation cannot omit or rewrite tracked content.
    try remote.dir.writeFile(io, .{
        .sub_path = ".git/info/attributes",
        .data = "* -export-subst -export-ignore\n",
    });
    var archive_result = try process_runner.run(
        allocator,
        io,
        &.{ "git", "archive", "--format=tar", "1" },
        remote_path,
        null,
    );
    try remote.dir.deleteFile(io, ".git/info/attributes");
    defer archive_result.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), archive_result.exit_code);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive_result.stdout, &digest, .{});
    const expected_checksum = std.fmt.bytesToHex(digest, .lower);

    // Legitimate AUR pattern (e.g. lib32-orc): a pinned VCS source with a
    // real checksum entry. makepkg hashes the deterministic archive for tags
    // and commits, rather than requiring every VCS checksum entry to be SKIP.
    const pkgbuild = try std.fmt.allocPrint(allocator,
        \\pkgname=shelly-git
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('shelly-git::git+file://{s}#tag=1')
        \\sha256sums=('{s}')
        \\package() {{
        \\  cd "$pkgname"
        \\  mkdir -p "$pkgdir/usr/share/shelly"
        \\  cp source-marker "$pkgdir/usr/share/shelly/source-marker"
        \\}}
    , .{ remote_path, expected_checksum });
    defer allocator.free(pkgbuild);
    var fixture = try Fixture.create(allocator, pkgbuild, null, null);
    defer fixture.destroy();
    const work_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "work" });
    defer allocator.free(work_path);
    const source_cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "source-cache" });
    defer allocator.free(source_cache);
    const package_destination = try std.fs.path.join(allocator, &.{ fixture.build_dir, "packages" });
    defer allocator.free(package_destination);
    const log_destination = try std.fs.path.join(allocator, &.{ fixture.build_dir, "logs" });
    defer allocator.free(log_destination);
    fixture.builder.options.work_directory = work_path;
    fixture.builder.options.source_destination = source_cache;
    fixture.builder.options.package_destination = package_destination;
    fixture.builder.options.log_destination = log_destination;
    fixture.builder.options.sources_prepared = false;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);

    const configured_checksum = @constCast(fixture.builder.package_builds[0].sha_256_sums.?[0]);
    const original_nibble = configured_checksum[0];
    defer configured_checksum[0] = original_nibble;
    configured_checksum[0] = if (original_nibble == '0') '1' else '0';
    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
}

test "PackageBuilder applies generic patch arrays and propagates dynamic pkgver" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=scx-scheds-git
        \\_gitname=scx
        \\pkgver=1.0.r1.gold
        \\pkgrel=2
        \\arch=('any')
        \\_backports=(first "second'; false; '")
        \\_backports+=(third)
        \\_reverts=()
        \\_check_dynamic_version() {
        \\  test "$pkgver" = 1.2.3.r45.gabcdef
        \\}
        \\prepare() {
        \\  cd "$_gitname"
        \\  : > applied
        \\  local commit
        \\  for commit in "${_backports[@]}"; do
        \\    printf '%s\n' "$commit" >> applied
        \\  done
        \\  for commit in "${_reverts[@]}"; do
        \\    printf 'revert:%s\n' "$commit" >> applied
        \\  done
        \\}
        \\pkgver() {
        \\  cd "$_gitname"
        \\  test -f applied
        \\  printf '1.2.3.r45.gabcdef\n'
        \\}
        \\build() {
        \\  cd "$_gitname"
        \\  _check_dynamic_version
        \\}
        \\package() {
        \\  cd "$_gitname"
        \\  pkgdesc="dynamic scx package"
        \\  depends=("runtime=$pkgver")
        \\  provides+=("scx-scheds=$pkgver")
        \\  install -Dm644 applied "$pkgdir/usr/share/scx/applied"
        \\  printf '%s\n' "$pkgver" > "$pkgdir/usr/share/scx/version"
        \\}
    , null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.createDirPath(io, "src/scx");

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try testing.expect(std.mem.endsWith(
        u8,
        artifacts[0].path,
        "scx-scheds-git-1.2.3.r45.gabcdef-1-any.pkg.tar.zst",
    ));

    const applied = try fixture.temporary.dir.readFileAlloc(
        io,
        "pkg/scx-scheds-git/usr/share/scx/applied",
        allocator,
        .unlimited,
    );
    defer allocator.free(applied);
    try testing.expectEqualStrings("first\nsecond'; false; '\nthird\n", applied);

    const version = try fixture.temporary.dir.readFileAlloc(
        io,
        "pkg/scx-scheds-git/usr/share/scx/version",
        allocator,
        .unlimited,
    );
    defer allocator.free(version);
    try testing.expectEqualStrings("1.2.3.r45.gabcdef\n", version);

    const pkginfo = try fixture.temporary.dir.readFileAlloc(
        io,
        "pkg/scx-scheds-git/.PKGINFO",
        allocator,
        .unlimited,
    );
    defer allocator.free(pkginfo);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "pkgver = 1.2.3.r45.gabcdef-1\n") != null);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "pkgdesc = dynamic scx package\n") != null);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "depend = runtime=1.2.3.r45.gabcdef\n") != null);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "provides = scx-scheds=1.2.3.r45.gabcdef\n") != null);
}

test "PackageBuilder SRCINFO calculates Git versions and refreshes split metadata" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try runTestCommand(allocator, io, &.{ "git", "init", "-b", "main" }, remote_path);
    try runTestCommand(allocator, io, &.{ "git", "-c", "user.name=Shelly Tests", "-c", "user.email=tests@example.invalid", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "fixture" }, remote_path);
    const content = try std.fmt.allocPrint(allocator,
        \\pkgbase=demo-git
        \\pkgname=('demo-git' 'demo-docs')
        \\pkgver=0
        \\pkgrel=7
        \\arch=('any')
        \\source=('repo::git+file://{s}#branch=main')
        \\sha256sums=('SKIP')
        \\provides=("demo-api=$pkgver")
        \\_stamp="$pkgver-$pkgrel"
        \\verify() {{ printf 'verify\n' >> "$startdir/phases"; }}
        \\prepare() {{ test -d repo/.git; touch repo/prepared; printf 'prepare\n' >> "$startdir/phases"; }}
        \\pkgver() {{
        \\  cd repo
        \\  test -f prepared
        \\  printf 'pkgver\n' >> "$startdir/phases"
        \\  printf 'r%s.g%s' "$(git rev-list --count HEAD)" "$(git rev-parse --short=7 HEAD)"
        \\}}
        \\build() {{ exit 42; }}
        \\check() {{ exit 42; }}
        \\package_demo-git() {{ exit 42; }}
        \\package_demo-docs() {{
        \\  depends=("demo-git=$_stamp")
        \\  exit 42
        \\}}
    , .{remote_path});
    defer allocator.free(content);
    var fixture = try Fixture.createMany(allocator, content, &.{ "demo-git", "demo-docs" }, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(path);
    var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.sources_prepared = false;
    fixture.builder.options.skip_source_pgp_verification = false;
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.success);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try fixture.builder.writeSrcinfoWithOperation(&operation, &output.writer);
    var hash = try process_runner.run(allocator, io, &.{ "git", "rev-parse", "--short=7", "HEAD" }, remote_path, null);
    defer hash.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), hash.exit_code);
    const version = try std.fmt.allocPrint(allocator, "r1.g{s}", .{std.mem.trimEnd(u8, hash.stdout, "\n")});
    defer allocator.free(version);
    for ([_][]const u8{ "pkgver = {s}\n", "provides = demo-api={s}\n", "depends = demo-git={s}-1\n" }) |format| {
        const expected = try std.mem.replaceOwned(u8, allocator, format, "{s}", version);
        defer allocator.free(expected);
        try testing.expect(std.mem.indexOf(u8, output.written(), expected) != null);
    }
    try testing.expect(std.mem.indexOf(u8, output.written(), "pkgrel = 1\n") != null);
    const updated = try fixture.temporary.dir.readFileAlloc(io, "PKGBUILD", allocator, .unlimited);
    defer allocator.free(updated);
    const expected_file = try builder_mod.pkgver_update.render(allocator, content, version);
    defer allocator.free(expected_file);
    try testing.expectEqualStrings(expected_file, updated);
    const phases = try fixture.temporary.dir.readFileAlloc(io, "phases", allocator, .unlimited);
    defer allocator.free(phases);
    try testing.expectEqualStrings("verify\nprepare\npkgver\n", phases);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "pkg", .{}));
}

test "PackageBuilder SRCINFO preserves unchanged versions and emits nothing on version preparation failures" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_]struct {
        version: []const u8 = "1",
        mode: u32 = 0o644,
        extra: []const u8 = "",
        expected_error: ?anyerror = null,
        noverify: bool = false,
        cancelled: bool = false,
    }{
        .{},
        .{ .version = "2", .mode = 0o444, .expected_error = error.PkgbuildNotWritable },
        .{ .version = "invalid-version", .expected_error = error.InvalidPackageVersion },
        .{ .version = "", .expected_error = error.InvalidPackageVersion },
        .{ .version = "1\n2", .expected_error = error.InvalidPackageVersion },
        .{ .extra = "source=('https://example.invalid/source.tar')\n", .expected_error = error.MissingSourceChecksums },
        .{ .extra = "prepare() { exit 42; }\n", .expected_error = error.StepFailed },
        .{ .extra = "verify() { exit 42; }\n", .expected_error = error.StepFailed },
        .{ .extra = "verify() { exit 42; }\n", .noverify = true },
        .{ .extra = "prepare() { printf '\\n# changed\\n' >> \"$startdir/PKGBUILD\"; }\n", .expected_error = error.ReviewedPkgbuildChanged },
        .{ .cancelled = true, .expected_error = error.Cancelled },
    }) |case| {
        const content = try std.fmt.allocPrint(
            allocator,
            "pkgname=demo\npkgver=1\npkgrel=7\narch=('any')\n{s}pkgver() {{ printf '%s' '{s}'; }}\npackage() {{ exit 42; }}\n",
            .{ case.extra, case.version },
        );
        defer allocator.free(content);
        var fixture = try Fixture.create(allocator, content, null, null);
        defer fixture.destroy();
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
        try fixture.temporary.dir.setFilePermissions(io, "PKGBUILD", .fromMode(case.mode), .{});
        const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
        defer allocator.free(path);
        var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
        defer review.deinit();
        fixture.builder.options.pkgbuild_path = path;
        fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
        fixture.builder.options.sources_prepared = false;
        fixture.builder.options.skip_source_pgp_verification = false;
        fixture.builder.options.run_verify = !case.noverify;
        if (case.cancelled) fixture.operation_context.cancel();
        var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
        defer operation.finish(.success);
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        if (case.expected_error) |err| {
            try testing.expectError(err, fixture.builder.writeSrcinfoWithOperation(&operation, &output.writer));
            try testing.expectEqual(@as(usize, 0), output.written().len);
        } else {
            try fixture.builder.writeSrcinfoWithOperation(&operation, &output.writer);
            try testing.expect(std.mem.indexOf(u8, output.written(), "pkgver = 1\n\tpkgrel = 7\n") != null);
            const after = try fixture.temporary.dir.readFileAlloc(io, "PKGBUILD", allocator, .unlimited);
            defer allocator.free(after);
            try testing.expectEqualStrings(content, after);
        }
    }
}

test "PackageBuilder SRCINFO without pkgver skips source acquisition and lifecycle" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content =
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=7
        \\arch=('any')
        \\source=('https://example.invalid/unreachable.tar')
        \\sha256sums=('SKIP')
        \\verify() { exit 42; }
        \\prepare() { exit 42; }
        \\build() { exit 42; }
        \\check() { exit 42; }
        \\package() { exit 42; }
    ;
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(path);
    var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.success);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try fixture.builder.writeSrcinfoWithOperation(&operation, &output.writer);
    try testing.expect(std.mem.indexOf(u8, output.written(), "pkgver = 1\n\tpkgrel = 7\n") != null);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src", .{}));
}

test "PackageBuilder dependency SRCINFO skips sources and lifecycle even with pkgver" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content =
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=7
        \\arch=('any')
        \\source=('https://example.invalid/unreachable.tar')
        \\sha256sums=('SKIP')
        \\makedepends=('fixture-tool')
        \\_enabled=1
        \\[[ $_enabled ]] && makedepends+=('conditional-tool')
        \\verify() { exit 42; }
        \\prepare() { exit 42; }
        \\pkgver() { exit 42; }
        \\build() { exit 42; }
        \\check() { exit 42; }
        \\package() { exit 42; }
    ;
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(path);
    var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.sources_prepared = false;
    try fixture.temporary.dir.deleteTree(io, "src");
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.success);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try fixture.builder.writeDependencySrcinfoWithOperation(&operation, &output.writer);
    try testing.expect(std.mem.indexOf(u8, output.written(), "pkgver = 1\n\tpkgrel = 7\n") != null);
    try testing.expect(std.mem.indexOf(u8, output.written(), "makedepends = fixture-tool\n") != null);
    try testing.expect(std.mem.indexOf(u8, output.written(), "makedepends = conditional-tool\n") != null);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src", .{}));
    const after = try fixture.temporary.dir.readFileAlloc(io, "PKGBUILD", allocator, .unlimited);
    defer allocator.free(after);
    try testing.expectEqualStrings(content, after);
    try testing.expectEqualSlices(u8, &review.digest, &fixture.builder.options.reviewed_pkgbuild_digest.?);
}

test "PackageBuilder writes dynamic pkgver and refreshes all split metadata" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content =
        \\# Retain this comment and the selected PKGBUILD filename.
        \\pkgbase=demo
        \\pkgname=('demo' 'demo-docs')
        \\pkgver=0 # previous version
        \\pkgrel=7
        \\arch=('any')
        \\provides=("demo-api=$pkgver")
        \\_stamp="$pkgver-$pkgrel"
        \\prepare() { printf 'prepare\n' >> phases; }
        \\pkgver() { printf 'pkgver\n' >> phases; printf 'r2.gabc\n'; }
        \\build() {
        \\  test "$_stamp" = r2.gabc-1
        \\  printf 'build\n' >> phases
        \\}
        \\check() { printf 'check\n' >> phases; }
        \\package_demo() { mkdir -p "$pkgdir/usr/share/demo"; }
        \\package_demo-docs() { mkdir -p "$pkgdir/usr/share/doc/demo"; }
    ;
    var fixture = try Fixture.createMany(allocator, content, &.{ "demo", "demo-docs" }, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "Custom.PKGBUILD", .data = content });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "Custom.PKGBUILD" });
    defer allocator.free(path);
    var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
    defer review.deinit();
    fixture.builder.options.pkgbuild_path = path;
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.review_digest_is_automation = true;
    const artifacts = try fixture.builder.run();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const updated = try fixture.temporary.dir.readFileAlloc(io, "Custom.PKGBUILD", allocator, .unlimited);
    defer allocator.free(updated);
    const expected = try builder_mod.pkgver_update.render(allocator, content, "r2.gabc");
    defer allocator.free(expected);
    try testing.expectEqualStrings(expected, updated);
    const phases = try fixture.temporary.dir.readFileAlloc(io, "src/phases", allocator, .unlimited);
    defer allocator.free(phases);
    try testing.expectEqualStrings("prepare\npkgver\nbuild\ncheck\n", phases);
    var digest: builder_mod.pkgbuild_review.Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(updated, &digest, .{});
    const expected_hash = try std.fmt.allocPrint(allocator, "pkgbuild_sha256sum = {s}\n", .{std.fmt.bytesToHex(digest, .lower)});
    defer allocator.free(expected_hash);
    try testing.expectEqual(@as(usize, 2), artifacts.len);
    for (artifacts) |artifact| {
        try testing.expect(std.mem.endsWith(u8, artifact.path, "-r2.gabc-1-any.pkg.tar.zst"));
        const info = try readPkgInfo(allocator, artifact.path);
        defer allocator.free(info);
        try testing.expect(std.mem.indexOf(u8, info, "provides = demo-api=r2.gabc\n") != null);
        const buildinfo_path = try std.fmt.allocPrint(allocator, "pkg/{s}/.BUILDINFO", .{artifact.package_name});
        defer allocator.free(buildinfo_path);
        const buildinfo = try fixture.temporary.dir.readFileAlloc(io, buildinfo_path, allocator, .unlimited);
        defer allocator.free(buildinfo);
        try testing.expect(std.mem.indexOf(u8, buildinfo, expected_hash) != null);
    }
}

test "PackageBuilder dynamic pkgver leaves unchanged invalid and unwritable inputs intact" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_]struct { output: []const u8, mode: u32 = 0o644, failure: bool = false }{
        .{ .output = "1" },
        .{ .output = "2", .mode = 0o444 },
        .{ .output = "invalid-version", .failure = true },
        .{ .output = "", .failure = true },
        .{ .output = "1\n2", .failure = true },
        .{ .output = "2\r", .failure = true },
    }) |case| {
        const content = try std.fmt.allocPrint(
            allocator,
            "pkgname=demo\npkgver=1\npkgrel=7\narch=('any')\nprovides=(\"demo-api=$pkgver\")\npkgver() {{ printf '%s' '{s}'; }}\npackage() {{ :; }}\n",
            .{case.output},
        );
        defer allocator.free(content);
        var fixture = try Fixture.create(allocator, content, null, null);
        defer fixture.destroy();
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
        try fixture.temporary.dir.setFilePermissions(io, "PKGBUILD", .fromMode(case.mode), .{});
        const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
        defer allocator.free(path);
        var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
        defer review.deinit();
        fixture.builder.options.pkgbuild_path = path;
        fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
        if (case.failure) {
            try testing.expectError(error.InvalidPackageVersion, fixture.builder.run());
        } else {
            const artifacts = try fixture.builder.run();
            defer builder_mod.deinitArtifacts(allocator, artifacts);
            try testing.expect(std.mem.endsWith(u8, artifacts[0].path, "demo-1-7-any.pkg.tar.zst"));
        }
        const after = try fixture.temporary.dir.readFileAlloc(io, "PKGBUILD", allocator, .unlimited);
        defer allocator.free(after);
        try testing.expectEqualStrings(content, after);
    }
}

test "PackageBuilder dynamic pkgver preserves review integrity and survives later build failure" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_]bool{ true, false }) |change_before_version| {
        const content = try std.fmt.allocPrint(
            allocator,
            "pkgname=demo\npkgver=1\npkgrel=7\narch=('any')\n{s}\npkgver() {{ printf 2; }}\npackage() {{ :; }}\n",
            .{if (change_before_version)
                "prepare() { printf '\\n# unreviewed edit\\n' >> \"$startdir/PKGBUILD\"; }"
            else
                "build() { exit 42; }"},
        );
        defer allocator.free(content);
        var fixture = try Fixture.create(allocator, content, null, null);
        defer fixture.destroy();
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
        const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
        defer allocator.free(path);
        var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
        defer review.deinit();
        fixture.builder.options.pkgbuild_path = path;
        fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
        try testing.expectError(if (change_before_version) error.ReviewedPkgbuildChanged else error.StepFailed, fixture.builder.run());
        const after = try fixture.temporary.dir.readFileAlloc(io, "PKGBUILD", allocator, .unlimited);
        defer allocator.free(after);
        if (change_before_version) {
            try testing.expect(std.mem.indexOf(u8, after, "pkgver=1\npkgrel=7\n") != null);
            try testing.expect(std.mem.endsWith(u8, after, "# unreviewed edit\n"));
        } else {
            const expected = try builder_mod.pkgver_update.render(allocator, content, "2");
            defer allocator.free(expected);
            try testing.expectEqualStrings(expected, after);
        }
    }
}

test "PackageBuilder rejects invalid dynamic pkgver output" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\pkgver() { printf 'invalid-version\n'; }
        \\package() { :; }
    , null, null);
    defer fixture.destroy();

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
}

test "PackageBuilder tees stdout and stderr to a successful durable log" {
    const allocator = testing.allocator;
    var streams: StreamCapture = .{};
    var fixture = try Fixture.create(allocator,
        \\pkgname=log-success
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  echo 'log stdout marker'
        \\  echo 'log stderr marker' >&2
        \\}
    , .{ .function = StreamCapture.handle, .data = &streams }, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const log = try readOnlyBuildLog(allocator, testing.io, fixture.build_dir);
    defer allocator.free(log);
    try testing.expect(std.mem.indexOf(u8, log, "[phase] package") != null);
    try testing.expect(std.mem.indexOf(u8, log, "[stdout] log stdout marker") != null);
    try testing.expect(std.mem.indexOf(u8, log, "[stderr] log stderr marker") != null);
    try testing.expect(std.mem.indexOf(u8, log, "[status] success") != null);
    try testing.expect(streams.stdout_seen.load(.acquire));
    try testing.expect(streams.stderr_seen.load(.acquire));
}

test "PackageBuilder retains failed and cancelled build logs" {
    const allocator = testing.allocator;
    var failed_fixture = try Fixture.create(allocator,
        \\pkgname=log-failure
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\build() { echo 'failure marker' >&2; exit 7; }
        \\package() { :; }
    , null, null);
    defer failed_fixture.destroy();
    try testing.expectError(error.BuildFailed, failed_fixture.builder.BuildPackage());
    const failed_log = try readOnlyBuildLog(allocator, testing.io, failed_fixture.build_dir);
    defer allocator.free(failed_log);
    try testing.expect(std.mem.indexOf(u8, failed_log, "[stderr] failure marker") != null);
    try testing.expect(std.mem.indexOf(u8, failed_log, "[status] failed") != null);

    var cancelled_fixture = try Fixture.create(allocator,
        \\pkgname=log-cancelled
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() { :; }
    , null, null);
    defer cancelled_fixture.destroy();
    cancelled_fixture.operation_context.cancel();
    try testing.expectError(error.Cancelled, cancelled_fixture.builder.BuildPackage());
    const cancelled_log = try readOnlyBuildLog(allocator, testing.io, cancelled_fixture.build_dir);
    defer allocator.free(cancelled_log);
    try testing.expect(std.mem.indexOf(u8, cancelled_log, "[status] cancelled") != null);
}

test "PackageBuilder fails before PKGBUILD execution when log destination is unusable" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=log-unusable
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() { touch "$startdir/executed"; }
    , null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "not-a-directory", .data = "file" });
    const unusable = try std.fs.path.join(allocator, &.{ fixture.build_dir, "not-a-directory" });
    defer allocator.free(unusable);
    fixture.builder.options.log_destination = unusable;
    try testing.expectError(error.BuildDirectoryNotWritable, fixture.builder.BuildPackage());
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "executed", .{}));
}

test "PackageBuilder reports failure when a step exits non-zero" {
    const allocator = testing.allocator;

    var capture: CompletionCapture = .{};
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\arch=('any')
        \\
        \\build() {
        \\  exit 3
        \\}
    , .{ .function = CompletionCapture.handle, .data = &capture }, null);
    defer fixture.destroy();

    var errors: ErrorCapture = .{};
    _ = try fixture.operation_context.subscribe(.{
        .function = ErrorCapture.handle,
        .data = &errors,
    });

    // A failing step must surface as an error result, not a silent success.
    if (fixture.builder.BuildPackage()) |artifacts| {
        builder_mod.deinitArtifacts(allocator, artifacts);
        return error.ExpectedStepFailure;
    } else |_| {}

    // The failure is reported to error listeners and to the operation.
    try testing.expectEqual(@as(usize, 1), errors.count);
    try testing.expectEqual(op_context.CompletionStatus.failed, capture.completion.?);
}

test "PackageBuilder builds a metapackage without execution steps" {
    const allocator = testing.allocator;

    // Path-less callers also support the parser's null execution plan.
    var capture: CompletionCapture = .{};
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1.0
        \\pkgrel=1
        \\arch=('any')
    , .{ .function = CompletionCapture.handle, .data = &capture }, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try testing.expectEqual(op_context.CompletionStatus.success, capture.completion.?);
}

test "PackageBuilder builds all requested split members after shared steps run once" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content =
        \\pkgbase=demo
        \\pkgname=('demo' 'demo-docs')
        \\pkgver=1.0
        \\pkgrel=1
        \\arch=('any')
        \\prepare() {
        \\  echo prepare >> shared-steps
        \\}
        \\pkgver() {
        \\  printf '2.0.r3.gsplit\n'
        \\}
        \\build() {
        \\  test "$pkgver" = 2.0.r3.gsplit
        \\  echo build >> shared-steps
        \\}
        \\check() {
        \\  echo check >> shared-steps
        \\}
        \\package_demo() {
        \\  test "${#pkgname[@]}" -eq 1
        \\  test "$pkgname" = demo
        \\  mkdir -p "$pkgdir/usr/bin"
        \\  echo executable > "$pkgdir/usr/bin/demo"
        \\  chmod 755 "$pkgdir/usr/bin/demo"
        \\}
        \\package_demo-docs() {
        \\  test "${#pkgname[@]}" -eq 1
        \\  test "$pkgname" = demo-docs
        \\  mkdir -p "$pkgdir/usr/share/doc/demo"
        \\  echo documentation > "$pkgdir/usr/share/doc/demo/readme"
        \\}
    ;
    const requested = [_][]const u8{ "demo", "demo-docs" };
    var fixture = try Fixture.createMany(allocator, content, &requested, null);
    defer fixture.destroy();

    try fixture.temporary.dir.createDirPath(io, "pkg/demo");
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "pkg/demo/stale", .data = "old" });

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 2), artifacts.len);
    try testing.expectEqualStrings("demo", artifacts[0].package_name);
    try testing.expectEqualStrings("demo-docs", artifacts[1].package_name);
    try testing.expect(std.mem.endsWith(u8, artifacts[0].path, "demo-2.0.r3.gsplit-1-any.pkg.tar.zst"));
    try testing.expect(std.mem.endsWith(u8, artifacts[1].path, "demo-docs-2.0.r3.gsplit-1-any.pkg.tar.zst"));

    const shared = try fixture.temporary.dir.readFileAlloc(io, "src/shared-steps", allocator, .unlimited);
    defer allocator.free(shared);
    try testing.expectEqualStrings("prepare\nbuild\ncheck\n", shared);

    var saw_main = false;
    var saw_stale = false;
    var main_reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer main_reader.deinit();
    while (try main_reader.next()) |entry| {
        if (std.mem.eql(u8, entry.path, "usr/bin/demo")) saw_main = true;
        if (std.mem.eql(u8, entry.path, "stale")) saw_stale = true;
    }
    try testing.expect(saw_main);
    try testing.expect(!saw_stale);

    var saw_docs = false;
    var docs_reader = try archive.Reader.init(allocator, artifacts[1].path);
    defer docs_reader.deinit();
    while (try docs_reader.next()) |entry| {
        if (std.mem.eql(u8, entry.path, "usr/share/doc/demo/readme")) saw_docs = true;
    }
    try testing.expect(saw_docs);
}

test "PackageBuilder keeps shared split builds under the global pkgname" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content =
        \\pkgbase=shelly-git
        \\pkgname=('shelly-git' 'shelly-flatpak-backend-git')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64')
        \\build() {
        \\  mkdir -p "$srcdir/$pkgname/out/bin"
        \\  printf ui > "$srcdir/$pkgname/out/bin/Shelly_Ui_Gtk"
        \\  mkdir -p "$srcdir/$pkgbase/out-flatpak-backend"
        \\  printf backend > "$srcdir/$pkgbase/out-flatpak-backend/backend"
        \\}
        \\package_shelly-git() {
        \\  install -Dm755 "$srcdir/$pkgbase/out/bin/Shelly_Ui_Gtk" "$pkgdir/usr/bin/shelly-ui"
        \\}
        \\package_shelly-flatpak-backend-git() {
        \\  install -Dm755 "$srcdir/$pkgbase/out-flatpak-backend/backend" "$pkgdir/usr/bin/backend"
        \\}
    ;
    const requested = [_][]const u8{ "shelly-flatpak-backend-git", "shelly-git" };
    var fixture = try Fixture.createMany(allocator, content, &requested, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try fixture.temporary.dir.access(io, "src/shelly-git/out/bin/Shelly_Ui_Gtk", .{});
    try fixture.temporary.dir.access(io, "pkg/shelly-git/usr/bin/shelly-ui", .{});
    try fixture.temporary.dir.access(io, "pkg/shelly-flatpak-backend-git/usr/bin/backend", .{});
}

test "PackageBuilder collapses whitespace in a wrapped pkgdesc like makepkg" {
    const allocator = testing.allocator;
    const pkgbuild_content =
        "pkgname=wrapped-desc\npkgver=1\npkgrel=1\narch=('any')\n" ++
        "pkgdesc=\"  A description that is\n \twrapped onto  a second line \"\n" ++
        "package() {\n  mkdir -p \"$pkgdir/usr/share/wrapped-desc\"\n}\n";
    var fixture = try Fixture.create(allocator, pkgbuild_content, null, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const pkginfo = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(pkginfo);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "pkgdesc = A description that is wrapped onto a second line\n") != null);
}

test "PackageBuilder preserves selected split metadata in PKGINFO" {
    if (!@import("../../alpm/backend.zig").libalpm_enabled) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;
    const content =
        \\pkgbase=shelly-git
        \\pkgname=('shelly-git' 'shelly-flatpak-backend-git')
        \\pkgver=1
        \\pkgrel=2
        \\pkgdesc='Shared description'
        \\arch=('x86_64')
        \\license=('GPL-3.0-only')
        \\groups=('shared-suite')
        \\backup=('etc/shared.conf')
        \\xdata=('channel=stable')
        \\depends_x86_64=('glibc')
        \\makedepends=('zig')
        \\makedepends_x86_64=('cmake')
        \\makedepends_aarch64=('meson')
        \\checkdepends=('pytest')
        \\checkdepends_x86_64=('bats')
        \\checkdepends_aarch64=('dejagnu')
        \\pkgver() {
        \\  printf '1.1.r4.gsplit\n'
        \\}
        \\package_shelly-git() {
        \\  pkgdesc='Shelly git package'
        \\  provides=('shelly')
        \\  conflicts=('shelly' 'shelly-bin')
        \\  replaces=('old-shelly')
        \\  depends=('pacman' 'gtk4')
        \\  depends_x86_64=('libarch')
        \\  optdepends=('libstarfish: dependency viewer')
        \\  groups=('shelly-tools')
        \\  backup=('etc/shelly.conf')
        \\  mkdir -p "$pkgdir/usr/bin" "$pkgdir/etc"
        \\  printf main > "$pkgdir/usr/bin/shelly"
        \\  printf main > "$pkgdir/etc/shelly.conf"
        \\}
        \\package_shelly-flatpak-backend-git() {
        \\  pkgdesc='Shelly Flatpak backend'
        \\  depends=("shelly-git=${pkgver}-${pkgrel}" 'flatpak')
        \\  mkdir -p "$pkgdir/usr/lib" "$pkgdir/etc"
        \\  printf backend > "$pkgdir/usr/lib/backend"
        \\  printf backend > "$pkgdir/etc/shared.conf"
        \\}
    ;
    const requested = [_][]const u8{ "shelly-git", "shelly-flatpak-backend-git" };
    var fixture = try Fixture.createMany(allocator, content, &requested, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const main_info = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(main_info);
    try testing.expect(std.mem.indexOf(u8, main_info, "pkgdesc = Shelly git package\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "provides = shelly\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "conflict = shelly\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "conflict = shelly-bin\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "replaces = old-shelly\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "depend = pacman\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "depend = gtk4\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "depend = libarch\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "makedepend = zig\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "makedepend = cmake\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "makedepend = meson\n") == null);
    try testing.expect(std.mem.indexOf(u8, main_info, "checkdepend = pytest\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "checkdepend = bats\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "checkdepend = dejagnu\n") == null);
    try testing.expect(std.mem.indexOf(u8, main_info, "optdepend = libstarfish: dependency viewer\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "group = shelly-tools\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "backup = etc/shelly.conf\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "xdata = pkgtype=split\n") != null);
    try testing.expect(std.mem.indexOf(u8, main_info, "xdata = channel=stable\n") != null);

    const backend_info = try readPkgInfo(allocator, artifacts[1].path);
    defer allocator.free(backend_info);
    try testing.expect(std.mem.indexOf(u8, backend_info, "pkgdesc = Shelly Flatpak backend\n") != null);
    try testing.expect(std.mem.indexOf(u8, backend_info, "depend = shelly-git=1.1.r4.gsplit-1\n") != null);
    try testing.expect(std.mem.indexOf(u8, backend_info, "depend = flatpak\n") != null);
    try testing.expect(std.mem.indexOf(u8, backend_info, "depend = glibc\n") != null);
    try testing.expect(std.mem.indexOf(u8, backend_info, "group = shared-suite\n") != null);
    try testing.expect(std.mem.indexOf(u8, backend_info, "backup = etc/shared.conf\n") != null);
    try testing.expect(std.mem.indexOf(u8, backend_info, "xdata = pkgtype=split\n") != null);
    try testing.expect(std.mem.indexOf(u8, backend_info, "provides = shelly\n") == null);

    try fixture.temporary.dir.createDir(io, "metadata-alpm-root", .default_dir);
    try fixture.temporary.dir.createDir(io, "metadata-alpm-db", .default_dir);
    const alpm_root = try std.fs.path.joinZ(allocator, &.{ fixture.build_dir, "metadata-alpm-root" });
    defer allocator.free(alpm_root);
    const alpm_db = try std.fs.path.joinZ(allocator, &.{ fixture.build_dir, "metadata-alpm-db" });
    defer allocator.free(alpm_db);
    var alpm_error: raw_alpm.alpm_errno_t = 0;
    const handle = raw_alpm.alpm_initialize(alpm_root.ptr, alpm_db.ptr, &alpm_error) orelse
        return error.AlpmInitializeFailed;
    defer _ = raw_alpm.alpm_release(handle);
    var loaded: ?*raw_alpm.alpm_pkg_t = null;
    try testing.expectEqual(@as(c_int, 0), raw_alpm.alpm_pkg_load(handle, artifacts[0].path.ptr, 1, 0, &loaded));
    defer _ = raw_alpm.alpm_pkg_free(loaded.?);
    const candidates = raw_alpm.alpm_list_add(null, @ptrCast(loaded.?)) orelse return error.OutOfMemory;
    defer raw_alpm.alpm_list_free(candidates);
    const virtual_dependency = try allocator.dupeSentinel(u8, "shelly", 0);
    defer allocator.free(virtual_dependency);
    try testing.expectEqual(loaded.?, raw_alpm.alpm_find_satisfier(candidates, virtual_dependency.ptr).?);
}

test "PackageBuilder isolates unset metadata between split members" {
    const allocator = testing.allocator;
    const content =
        \\pkgbase=metadata-unset
        \\pkgname=('metadata-one' 'metadata-two')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\groups=('inherited-group')
        \\provides=('inherited-provider')
        \\package_metadata-one() {
        \\  unset groups provides
        \\  mkdir -p "$pkgdir/usr/share/metadata-one"
        \\}
        \\package_metadata-two() {
        \\  mkdir -p "$pkgdir/usr/share/metadata-two"
        \\}
    ;
    const requested = [_][]const u8{ "metadata-one", "metadata-two" };
    var fixture = try Fixture.createMany(allocator, content, &requested, null);
    defer fixture.destroy();

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const one = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(one);
    const two = try readPkgInfo(allocator, artifacts[1].path);
    defer allocator.free(two);
    try testing.expect(std.mem.indexOf(u8, one, "group = inherited-group\n") == null);
    try testing.expect(std.mem.indexOf(u8, one, "provides = inherited-provider\n") == null);
    try testing.expect(std.mem.indexOf(u8, two, "group = inherited-group\n") != null);
    try testing.expect(std.mem.indexOf(u8, two, "provides = inherited-provider\n") != null);

    const reversed = [_][]const u8{ "metadata-two", "metadata-one" };
    var reversed_fixture = try Fixture.createMany(allocator, content, &reversed, null);
    defer reversed_fixture.destroy();
    const reversed_artifacts = try reversed_fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, reversed_artifacts);
    const reversed_two = try readPkgInfo(allocator, reversed_artifacts[0].path);
    defer allocator.free(reversed_two);
    const reversed_one = try readPkgInfo(allocator, reversed_artifacts[1].path);
    defer allocator.free(reversed_one);
    try testing.expect(std.mem.indexOf(u8, reversed_two, "group = inherited-group\n") != null);
    try testing.expect(std.mem.indexOf(u8, reversed_one, "group = inherited-group\n") == null);
}

test "PackageBuilder functionless metapackages evaluate metadata and produce empty payload archives" {
    const allocator = testing.allocator;
    const io = testing.io;
    for ([_][]const u8{
        "pkgdesc='dependency metapackage'\ndepends=('bash' 'coreutils')\n",
        "pkgdesc=$(printf 'dependency metapackage')\ndepends=('bash')\nif true; then depends+=('coreutils'); fi\n",
        "describe() { printf 'dependency metapackage'; }\npkgdesc=$(describe)\ndepends=('bash' 'coreutils')\n",
    }) |metadata_content| {
        const content = try std.mem.concat(allocator, u8, &.{
            "pkgname=test-meta\npkgver=1\npkgrel=1\narch=('any')\n",
            metadata_content,
        });
        defer allocator.free(content);
        for ([_]bool{ true, false }) |metadata_only| {
            var fixture = try Fixture.create(allocator, content, null, null);
            defer fixture.destroy();
            try testing.expect(fixture.package_builds[0].execution == null);
            try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
            const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
            defer allocator.free(path);
            var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
            defer review.deinit();
            fixture.builder.options.pkgbuild_path = path;
            fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
            fixture.builder.options.sources_prepared = false;
            fixture.builder.options.skip_source_pgp_verification = false;
            fixture.builder.options.run_verify = true;

            if (metadata_only) {
                var srcinfo: std.Io.Writer.Allocating = .init(allocator);
                defer srcinfo.deinit();
                {
                    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build, .subject = "test-meta" });
                    defer operation.finish(.success);
                    try fixture.builder.writeSrcinfoWithOperation(&operation, &srcinfo.writer);
                }
                try testing.expectEqualStrings(
                    "pkgbase = test-meta\n\tpkgdesc = dependency metapackage\n\tpkgver = 1\n\tpkgrel = 1\n" ++
                        "\tarch = any\n\tdepends = bash\n\tdepends = coreutils\n\npkgname = test-meta\n",
                    srcinfo.writer.buffered(),
                );
                continue;
            }

            const artifacts = try fixture.builder.BuildPackage();
            defer builder_mod.deinitArtifacts(allocator, artifacts);
            try testing.expectEqual(@as(usize, 1), artifacts.len);
            const info = try readPkgInfo(allocator, artifacts[0].path);
            defer allocator.free(info);
            for ([_][]const u8{ "pkgname = test-meta\n", "pkgdesc = dependency metapackage\n", "depend = bash\n", "depend = coreutils\n", "size = 0\n" }) |expected|
                try testing.expect(std.mem.indexOf(u8, info, expected) != null);

            var reader = try archive.Reader.init(allocator, artifacts[0].path);
            defer reader.deinit();
            var entries: usize = 0;
            while (try reader.next()) |entry| {
                try testing.expect(std.mem.eql(u8, entry.path, ".PKGINFO") or
                    std.mem.eql(u8, entry.path, ".BUILDINFO") or
                    std.mem.eql(u8, entry.path, ".MTREE"));
                entries += 1;
            }
            try testing.expectEqual(@as(usize, 3), entries);
        }
    }
}

test "PackageBuilder permits optional lifecycle steps without a package function" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=test-meta
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\prepare() { touch "$startdir/prepared"; }
    , null, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try fixture.temporary.dir.access(testing.io, "prepared", .{});
}

test "PackageBuilder SRCINFO failures publish package and underlying error" {
    const allocator = testing.allocator;
    const Capture = struct {
        reported: bool = false,
        fn handle(data: ?*anyopaque, event: op_context.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            switch (event) {
                .failure => |failure| {
                    self.reported = failure.err == error.ReviewedPkgbuildChanged and
                        std.mem.indexOf(u8, failure.message, "test-meta") != null and
                        std.mem.indexOf(u8, failure.message, "ReviewedPkgbuildChanged") != null;
                },
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    const content = "pkgname=test-meta\npkgver=1\npkgrel=1\narch=('any')\n";
    var fixture = try Fixture.create(allocator, content, .{ .function = Capture.handle, .data = &capture }, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "PKGBUILD", .data = content });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(path);
    fixture.builder.options.pkgbuild_path = path;
    // The fixture's zero digest deliberately does not match this PKGBUILD.
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build, .subject = "test-meta" });
    defer operation.finish(.failed);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try testing.expectError(error.ReviewedPkgbuildChanged, fixture.builder.writeSrcinfoWithOperation(&operation, &output.writer));
    try testing.expect(capture.reported);
    try testing.expectEqual(@as(usize, 0), output.writer.buffered().len);
}

test "PackageBuilder enforces makepkg package function contracts" {
    const allocator = testing.allocator;
    const requested = [_][]const u8{ "contract-one", "contract-two" };

    var build_only = try Fixture.create(allocator,
        \\pkgname=contract-one
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\build() { :; }
    , null, null);
    defer build_only.destroy();
    try testing.expectError(error.BuildFailed, build_only.builder.BuildPackage());

    var generic_split = try Fixture.createMany(allocator,
        \\pkgname=('contract-one' 'contract-two')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() { :; }
    , &requested, null);
    defer generic_split.destroy();
    try testing.expectError(error.BuildFailed, generic_split.builder.BuildPackage());

    var missing_member = try Fixture.createMany(allocator,
        \\pkgname=('contract-one' 'contract-two')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package_contract-one() { :; }
    , &requested, null);
    defer missing_member.destroy();
    try testing.expectError(error.BuildFailed, missing_member.builder.BuildPackage());

    var conflicting_single = try Fixture.create(allocator,
        \\pkgname=contract-one
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() { :; }
        \\package_contract-one() { :; }
    , null, null);
    defer conflicting_single.destroy();
    try testing.expectError(error.BuildFailed, conflicting_single.builder.BuildPackage());

    var forbidden_assignment = try Fixture.create(allocator,
        \\pkgname=contract-one
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() { pkgver=2; }
    , null, null);
    defer forbidden_assignment.destroy();
    try testing.expectError(error.BuildFailed, forbidden_assignment.builder.BuildPackage());

    var auxiliary_substitution = try Fixture.create(allocator,
        \\pkgname=contract-one
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  install=approved.install
        \\  install=substituted.install
        \\  mkdir -p "$pkgdir/usr/share/contract-one"
        \\}
    , null, null);
    defer auxiliary_substitution.destroy();
    try testing.expectError(
        error.ReviewedPkgbuildChanged,
        auxiliary_substitution.builder.BuildPackage(),
    );
}

test "PackageBuilder supports CachyOS generated split package functions" {
    const allocator = testing.allocator;
    const content =
        \\pkgbase=linux-cachyos
        \\pkgname=("$pkgbase" "$pkgbase-headers")
        \\pkgver=7.2.0
        \\pkgrel=1
        \\pkgdesc='CachyOS kernel'
        \\arch=('any')
        \\_package() {
        \\  pkgdesc="The $pkgdesc kernel and modules"
        \\  depends=('kmod')
        \\  mkdir -p "$pkgdir/usr/lib/modules/cachyos"
        \\}
        \\_package-headers() {
        \\  pkgdesc="Headers for the $pkgdesc kernel"
        \\  depends=("$pkgbase")
        \\  mkdir -p "$pkgdir/usr/lib/modules/cachyos/build"
        \\}
        \\for _p in "${pkgname[@]}"; do
        \\  eval "package_$_p() {
        \\    $(declare -f "_package${_p#$pkgbase}")
        \\    _package${_p#$pkgbase}
        \\  }"
        \\done
    ;
    const requested = [_][]const u8{ "linux-cachyos", "linux-cachyos-headers" };
    var fixture = try Fixture.createMany(allocator, content, &requested, null);
    defer fixture.destroy();

    for (fixture.package_builds) |package_build| {
        try testing.expect(package_build.has_selected_package_function);
        try testing.expect(package_build.has_complete_split_functions);
    }

    try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "PKGBUILD", .data = content });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(path);
    fixture.builder.options.pkgbuild_path = path;
    var review = try builder_mod.preparePkgbuildReview(allocator, testing.io, fixture.build_dir, content, fixture.package_builds);
    defer review.deinit();
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.success);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try fixture.builder.writeSrcinfoWithOperation(&operation, &output.writer);
    try testing.expect(std.mem.indexOf(u8, output.written(), "pkgdesc = Headers for the CachyOS kernel kernel\n") != null);
    try testing.expect(std.mem.indexOf(u8, output.written(), "depends = linux-cachyos\n") != null);

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 2), artifacts.len);

    const kernel_info = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(kernel_info);
    try testing.expect(std.mem.indexOf(u8, kernel_info, "pkgdesc = The CachyOS kernel kernel and modules\n") != null);
    try testing.expect(std.mem.indexOf(u8, kernel_info, "depend = kmod\n") != null);

    const headers_info = try readPkgInfo(allocator, artifacts[1].path);
    defer allocator.free(headers_info);
    try testing.expect(std.mem.indexOf(u8, headers_info, "pkgdesc = Headers for the CachyOS kernel kernel\n") != null);
    try testing.expect(std.mem.indexOf(u8, headers_info, "depend = linux-cachyos\n") != null);
}

test "PackageBuilder rejects wrong metadata types and skips unsupported split architectures" {
    const allocator = testing.allocator;
    var wrong_type = try Fixture.create(allocator,
        \\pkgname=wrong-type
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() { depends=glibc; }
    , null, null);
    defer wrong_type.destroy();
    try testing.expectError(error.BuildFailed, wrong_type.builder.BuildPackage());

    const content =
        \\pkgbase=arch-split
        \\pkgname=('arch-native' 'arch-foreign')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('x86_64' 'aarch64')
        \\package_arch-native() {
        \\  mkdir -p "$pkgdir/usr/share/native"
        \\}
        \\package_arch-foreign() {
        \\  arch=('aarch64')
        \\  mkdir -p "$pkgdir/usr/share/foreign"
        \\}
    ;
    const requested = [_][]const u8{ "arch-native", "arch-foreign" };
    var arch_fixture = try Fixture.createMany(allocator, content, &requested, null);
    defer arch_fixture.destroy();
    const artifacts = try arch_fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try testing.expectEqualStrings("arch-native", artifacts[0].package_name);
    const pkginfo = try readPkgInfo(allocator, artifacts[0].path);
    defer allocator.free(pkginfo);
    try testing.expect(std.mem.indexOf(u8, pkginfo, "xdata = pkgtype=split\n") != null);

    const selected = [_][]const u8{"arch-native"};
    var selected_fixture = try Fixture.createMany(allocator, content, &selected, null);
    defer selected_fixture.destroy();
    const selected_artifacts = try selected_fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, selected_artifacts);
    const selected_info = try readPkgInfo(allocator, selected_artifacts[0].path);
    defer allocator.free(selected_info);
    try testing.expect(std.mem.indexOf(u8, selected_info, "xdata = pkgtype=split\n") != null);

    var inherited_any = try Fixture.create(allocator,
        \\pkgname=arch-any
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  arch=()
        \\  mkdir -p "$pkgdir/usr/share/arch-any"
        \\}
    , null, null);
    defer inherited_any.destroy();
    const inherited_artifacts = try inherited_any.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, inherited_artifacts);
    try testing.expect(std.mem.endsWith(u8, inherited_artifacts[0].path, "arch-any-1-1-any.pkg.tar.zst"));
    const inherited_info = try readPkgInfo(allocator, inherited_artifacts[0].path);
    defer allocator.free(inherited_info);
    try testing.expect(std.mem.indexOf(u8, inherited_info, "arch = any\n") != null);
}

test "PackageBuilder honors check and overwrite policies" {
    const allocator = testing.allocator;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\check() {
        \\  exit 9
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\  echo payload > "$pkgdir/file"
        \\}
    , null, null);
    defer fixture.destroy();
    fixture.builder.options.run_check = false;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    const build_info = try readPackageEntry(allocator, artifacts[0].path, ".BUILDINFO");
    defer allocator.free(build_info);
    try testing.expect(std.mem.indexOf(u8, build_info, "buildenv = !check\n") != null);

    fixture.builder.options.overwrite = false;
    try testing.expectError(error.AlreadyBuilt, fixture.builder.BuildPackage());
    try std.Io.Dir.cwd().access(testing.io, artifacts[0].path, .{});
}

test "PackageBuilder cleans work directories only after successful configured builds" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\  echo payload > "$pkgdir/file"
        \\}
    , null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.createDirPath(io, "src");
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "src/source", .data = "source" });
    fixture.builder.options.clean_after_success = true;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    try std.Io.Dir.cwd().access(io, artifacts[0].path, .{});
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "src", .{}));
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "pkg", .{}));
}

test "PackageBuilder keeps work directories after successful retained builds" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\  echo payload > "$pkgdir/file"
        \\}
    , null, null);
    defer fixture.destroy();
    try fixture.temporary.dir.createDirPath(io, "src");
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "src/source", .data = "source" });
    fixture.builder.options.clean_after_success = false;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try fixture.temporary.dir.access(io, "src/source", .{});
    try fixture.temporary.dir.access(io, "pkg/demo/file", .{});
}

test "PackageBuilder rolls back completed split artifacts when a later member fails" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content =
        \\pkgbase=demo
        \\pkgname=('demo' 'demo-docs')
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\package_demo() {
        \\  mkdir -p "$pkgdir"
        \\  echo executable > "$pkgdir/demo"
        \\}
        \\package_demo-docs() {
        \\  mkdir -p "$pkgdir"
        \\  echo documentation > "$pkgdir/docs"
        \\  exit 7
        \\}
    ;
    const requested = [_][]const u8{ "demo", "demo-docs" };
    var fixture = try Fixture.createMany(allocator, content, &requested, null);
    defer fixture.destroy();
    fixture.builder.options.clean_after_success = true;

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
    try testing.expectError(
        error.FileNotFound,
        fixture.temporary.dir.access(io, "demo-1-1-any.pkg.tar.zst", .{}),
    );
    try fixture.temporary.dir.access(io, "pkg/demo/demo", .{});
    try fixture.temporary.dir.access(io, "pkg/demo-docs/docs", .{});
}
/// The repository PKGBUILD-bin, vendored verbatim: a real split package
/// whose package_shelly-bin() step installs prebuilt binaries plus
/// heredoc-generated desktop entries, a polkit policy, icons and shell
/// completions. Everything the step needs is placed in $srcdir by the
/// test, mirroring what makepkg extracts, so the build runs offline.
const shelly_bin_pkgbuild =
    \\# Maintainer: Zoey Bauer <zoey.erin.bauer@gmail.com>
    \\# Maintainer: Caroline Snyder <hirpeng@gmail.com>
    \\pkgbase=shelly-bin
    \\pkgname=('shelly-bin' 'shelly-flatpak-backend-bin')
    \\pkgver=3.0.3
    \\pkgrel=1
    \\arch=('x86_64')
    \\url="https://github.com/Seafoam-Labs/Shelly-ALPM"
    \\license=('GPL-3.0-only')
    \\source=(
    \\    "Shelly-ALPM-linux-x64-${pkgver}.tar.gz::https://github.com/Seafoam-Labs/Shelly-ALPM/releases/download/v${pkgver}/Shelly-ALPM-linux-x64.tar.gz"
    \\    "Shelly-Flatpak-Backend-linux-x64-${pkgver}.tar.gz::https://github.com/Seafoam-Labs/Shelly-ALPM/releases/download/v${pkgver}/Shelly-Flatpak-Backend-linux-x64.tar.gz"
    \\)
    \\
    \\sha256sums=('1c696140104d7f51eaa5fe6488b32f4a0d441944c1f127ad9507399b156f8ce6'
    \\            '46907ce81348430aefbb27cd865cc2470aba9087d352a5f1c3cfb9d576f34f16')
    \\
    \\package_shelly-bin() {
    \\  pkgdesc="Shelly: A Modern Arch Package Manager (prebuilt binary)"
    \\  provides=('shelly')
    \\  conflicts=('shelly' 'shelly-git')
    \\  depends=(
    \\      'pacman'
    \\      'gtk4'
    \\      'glib2'
    \\      'sudo'
    \\      'tar'
    \\      'bash'
    \\      'git'
    \\      'hicolor-icon-theme'
    \\      'dbus'
    \\      'glibc'
    \\      'libarchive'
    \\      'dconf'
    \\      'gnupg'
    \\      'zstd'
    \\      'json-glib'
    \\  )
    \\  optdepends=(
    \\      'fish: Fish shell completions'
    \\      'zsh: Zsh shell completions'
    \\      'libstarfish: dependency viewer for arch packages'
    \\      'shelly-flatpak-backend-bin: Flatpak package management support'
    \\      'fuse2: run AppImages that require FUSE 2'
    \\  )
    \\
    \\  # Install Shelly.Gtk binary
    \\  install -Dm755 "$srcdir/shelly-ui" "$pkgdir/usr/bin/shelly-ui"
    \\
    \\  # Install Shelly-Notifications binary
    \\  install -Dm755 "$srcdir/shelly-notifications" "$pkgdir/usr/bin/shelly-notifications"
    \\
    \\  # Install Shelly.Cli binary
    \\  install -Dm755 "$srcdir/shelly" "$pkgdir/usr/bin/shelly"
    \\
    \\  # Install Shelly.Key binary
    \\  install -Dm755 "$srcdir/shelly-key" "$pkgdir/usr/bin/shelly-key"
    \\
    \\  # Install desktop entry
    \\  cat <<'EOF' | install -Dm644 /dev/stdin "$pkgdir/usr/share/applications/com.shellyorg.shelly.desktop"
    \\[Desktop Entry]
    \\Name=Shelly
    \\Comment=A Modern Arch Package Manager
    \\Exec=/usr/bin/shelly-ui %u
    \\Icon=shelly
    \\Type=Application
    \\Categories=System;Utility;
    \\Keywords=program;software;store;repository;package;add;install;uninstall;remove;update;apps;applications;flatpak;pacman;aur;appimage;
    \\MimeType=x-scheme-handler/appstream;x-scheme-handler/flatpak+https;
    \\Terminal=false
    \\X-GNOME-UsesNotifications=true
    \\Actions=FlatpakInstall;FlatpakUpdate;FlatpakRemove;
    \\
    \\[Desktop Action FlatpakInstall]
    \\Name=Flatpak Install
    \\Icon=flatpak-symbolic
    \\Exec=/usr/bin/shelly-ui --page flatpak-install
    \\
    \\[Desktop Action FlatpakUpdate]
    \\Name=Flatpak Update
    \\Icon=flatpak-symbolic
    \\Exec=/usr/bin/shelly-ui --page flatpak-update
    \\
    \\[Desktop Action FlatpakRemove]
    \\Name=Flatpak Remove
    \\Icon=flatpak-symbolic
    \\Exec=/usr/bin/shelly-ui --page flatpak-remove
    \\EOF
    \\
    \\  # Install desktop entry for notification service
    \\  cat <<'EOF' | install -Dm644 /dev/stdin "$pkgdir/usr/share/applications/com.shellyorg.shelly-notifications.desktop"
    \\[Desktop Entry]
    \\Name=Shelly Notifications
    \\Comment=Notification service for Shelly package manager
    \\Exec=/usr/bin/shelly-notifications
    \\Icon=shelly-tray
    \\Type=Application
    \\Categories=System;Utility;
    \\Keywords=program;software;store;repository;package;add;install;uninstall;remove;update;apps;applications;flatpak;pacman;aur;appimage;
    \\Terminal=false
    \\NoDisplay=true
    \\EOF
    \\
    \\  # Ensure the polkit directory exists
    \\  install -m0755 -d "${pkgdir}"/usr/share/polkit-1/actions
    \\
    \\  # Install Polkit policy for privileged Shelly CLI execution via pkexec
    \\  cat <<'EOF' | install -Dm644 /dev/stdin "$pkgdir/usr/share/polkit-1/actions/com.shellyorg.shelly.policy"
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE policyconfig PUBLIC "-//freedesktop//DTD PolicyKit Policy Configuration 1.0//EN"
    \\ "http://www.freedesktop.org/standards/PolicyKit/1.0/policyconfig.dtd">
    \\<policyconfig>
    \\  <vendor>Shelly</vendor>
    \\  <vendor_url>https://github.com/Seafoam-Labs/Shelly-ALPM</vendor_url>
    \\  <action id="com.shellyorg.shelly.pkexec.cli">
    \\    <description>Run Shelly CLI as administrator</description>
    \\    <message>Run Shelly CLI with administrator privileges.</message>
    \\    <icon_name>shelly</icon_name>
    \\    <defaults>
    \\      <allow_any>auth_admin</allow_any>
    \\      <allow_inactive>auth_admin</allow_inactive>
    \\      <allow_active>auth_admin_keep</allow_active>
    \\    </defaults>
    \\    <annotate key="org.freedesktop.policykit.exec.path">/usr/bin/shelly</annotate>
    \\  </action>
    \\</policyconfig>
    \\EOF
    \\
    \\  # Install icon
    \\  install -Dm644 "$srcdir/shellylogo.png" "$pkgdir/usr/share/icons/hicolor/256x256/apps/shelly.png"
    \\
    \\  install -Dm644 "$srcdir/shellylogo-tray.png" "$pkgdir/usr/share/icons/hicolor/256x256/apps/shelly-tray.png"
    \\  install -Dm644 "$srcdir/shellylogo-update.png" "$pkgdir/usr/share/icons/hicolor/256x256/apps/shelly-update.png"
    \\
    \\  # Install fish shell completions
    \\  install -Dm644 "$srcdir/shelly.fish" "$pkgdir/usr/share/fish/vendor_completions.d/shelly.fish"
    \\
    \\  # Install zsh shell completions
    \\  install -Dm644 "$srcdir/_shelly" "$pkgdir/usr/share/zsh/site-functions/_shelly"
    \\
    \\  # Install translations
    \\if [ -d "$srcdir/locale" ] && [ -n "$(ls -A "$srcdir/locale" 2>/dev/null)" ]; then
    \\    install -d "$pkgdir/usr/share/locale"
    \\    cp -r "$srcdir/locale/."/* "$pkgdir/usr/share/locale/" 2>/dev/null || true
    \\fi
    \\
    \\  # Install Flatpak integration script
    \\  cat <<'SCRIPT' | install -Dm755 /dev/stdin "$pkgdir/usr/bin/shelly-flatpak-integrate"
    \\#!/bin/bash
    \\# Adds "Manage in Shelly" right-click action to all Flatpak .desktop files
    \\FLATPAK_DIRS=(
    \\    "/var/lib/flatpak/exports/share/applications"
    \\    "$HOME/.local/share/flatpak/exports/share/applications"
    \\)
    \\LOCAL_APPS_DIR="$HOME/.local/share/applications"
    \\mkdir -p "$LOCAL_APPS_DIR"
    \\
    \\for dir in "${FLATPAK_DIRS[@]}"; do
    \\    [ -d "$dir" ] || continue
    \\    for desktop_file in "$dir"/*.desktop; do
    \\        [ -f "$desktop_file" ] || continue
    \\        filename=$(basename "$desktop_file")
    \\        app_id="${filename%.desktop}"
    \\        dest="$LOCAL_APPS_DIR/$filename"
    \\
    \\        # Copy if override doesn't exist yet
    \\        [ -f "$dest" ] || cp "$desktop_file" "$dest"
    \\
    \\        # Skip if already patched
    \\        grep -q "ShellyManage" "$dest" && continue
    \\
    \\        # Add action to existing Actions= line or insert one
    \\        if grep -q "^Actions=" "$dest"; then
    \\            sed -i 's/^Actions=\(.*\)/Actions=\1ShellyManage;/' "$dest"
    \\        else
    \\            sed -i '/^\[Desktop Entry\]/a Actions=ShellyManage;' "$dest"
    \\        fi
    \\
    \\        cat >> "$dest" << EOF
    \\
    \\[Desktop Action ShellyManage]
    \\Name=Manage in Shelly
    \\Icon=shelly
    \\Exec=/usr/bin/shelly-ui --page flatpak-install
    \\EOF
    \\    done
    \\done
    \\
    \\update-desktop-database "$LOCAL_APPS_DIR" 2>/dev/null || true
    \\echo "Flatpak desktop entries patched with Shelly integration."
    \\SCRIPT
    \\}
    \\
    \\package_shelly-flatpak-backend-bin() {
    \\  pkgdesc="Optional native Flatpak backend for Shelly (prebuilt binary)"
    \\  depends=("shelly-bin=${pkgver}-${pkgrel}" 'flatpak')
    \\  provides=("shelly-flatpak-backend=${pkgver}")
    \\  conflicts=('shelly-flatpak-backend' 'shelly-flatpak-backend-git')
    \\
    \\  install -Dm755 \
    \\    "$srcdir/libshelly-flatpak-backend.so.1.0.0" \
    \\    "$pkgdir/usr/lib/shelly/libshelly-flatpak-backend.so.1.0.0"
    \\  ln -s libshelly-flatpak-backend.so.1.0.0 \
    \\    "$pkgdir/usr/lib/shelly/libshelly-flatpak-backend.so.1"
    \\}
;

test "PackageBuilder builds a real package from the repository PKGBUILD-bin" {
    if (!@import("../../alpm/backend.zig").libalpm_enabled) return error.SkipZigTest;
    const allocator = testing.allocator;
    const io = testing.io;

    var capture: CompletionCapture = .{};
    var fixture = try Fixture.create(allocator, shelly_bin_pkgbuild, .{
        .function = CompletionCapture.handle,
        .data = &capture,
    }, "shelly-bin");
    defer fixture.destroy();

    const work_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "representative-work" });
    defer allocator.free(work_path);
    const source_cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "representative-sources" });
    defer allocator.free(source_cache);
    const package_destination = try std.fs.path.join(allocator, &.{ fixture.build_dir, "representative-packages" });
    defer allocator.free(package_destination);
    const log_destination = try std.fs.path.join(allocator, &.{ fixture.build_dir, "representative-logs" });
    defer allocator.free(log_destination);
    fixture.builder.options.work_directory = work_path;
    fixture.builder.options.source_destination = source_cache;
    fixture.builder.options.package_destination = package_destination;
    fixture.builder.options.log_destination = log_destination;
    try fixture.temporary.dir.createDirPath(io, "representative-work/src");

    std.debug.print("[builder-test] building vendored PKGBUILD-bin ({d} bytes) as package 'shelly-bin'\n", .{shelly_bin_pkgbuild.len});
    std.debug.print("[builder-test] build directory: {s}\n", .{fixture.build_dir});

    // Populate $srcdir the way makepkg would after extracting the release
    // tarballs referenced by the PKGBUILD's source array.
    for ([_][]const u8{ "shelly-ui", "shelly-notifications", "shelly", "shelly-key" }) |binary| {
        const sub_path = try std.fmt.allocPrint(allocator, "representative-work/src/{s}", .{binary});
        defer allocator.free(sub_path);
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = sub_path, .data = "#!/bin/sh\nexit 0\n" });
    }
    for ([_][]const u8{ "representative-work/src/shellylogo.png", "representative-work/src/shellylogo-tray.png", "representative-work/src/shellylogo-update.png" }) |icon| {
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = icon, .data = "placeholder icon bytes" });
    }
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "representative-work/src/shelly.fish", .data = "# fish completions\n" });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "representative-work/src/_shelly", .data = "# zsh completions\n" });

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    const artifact = artifacts[0];

    try testing.expectEqualStrings("shelly-bin", artifact.package_name);
    try testing.expect(artifact.path.len > 0);
    try testing.expect(std.mem.endsWith(u8, artifact.path, "shelly-bin-3.0.3-1-x86_64.pkg.tar.zst"));
    try testing.expectEqualStrings(package_destination, std.fs.path.dirname(artifact.path).?);
    try std.Io.Dir.cwd().access(io, artifact.path, .{});
    var pacman_result = try process_runner.run(
        allocator,
        io,
        &.{ "pacman", "-Qip", "--", artifact.path },
        null,
        null,
    );
    defer pacman_result.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), pacman_result.exit_code);
    std.debug.print("[builder-test] BuildPackage succeeded: artifact '{s}' at {s}\n", .{ artifact.package_name, artifact.path });

    // package_shelly-bin installed the full tree into $pkgdir.
    const pkgdir = try std.fs.path.join(allocator, &.{ work_path, "pkg", "shelly-bin" });
    defer allocator.free(pkgdir);
    try printPackageTree(allocator, io, pkgdir);

    // Binaries and generated scripts are installed executable.
    for ([_][]const u8{
        "usr/bin/shelly-ui",
        "usr/bin/shelly-notifications",
        "usr/bin/shelly",
        "usr/bin/shelly-key",
        "usr/bin/shelly-flatpak-integrate",
    }) |file| {
        const path = try std.fs.path.join(allocator, &.{ pkgdir, file });
        defer allocator.free(path);
        const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
        try testing.expect(stat.permissions.toMode() & 0o111 != 0);
        std.debug.print("[builder-test]   executable installed: {s}\n", .{file});
    }

    // Remaining payload files are installed as data.
    for ([_][]const u8{
        "usr/share/applications/com.shellyorg.shelly.desktop",
        "usr/share/applications/com.shellyorg.shelly-notifications.desktop",
        "usr/share/polkit-1/actions/com.shellyorg.shelly.policy",
        "usr/share/icons/hicolor/256x256/apps/shelly.png",
        "usr/share/icons/hicolor/256x256/apps/shelly-tray.png",
        "usr/share/icons/hicolor/256x256/apps/shelly-update.png",
        "usr/share/fish/vendor_completions.d/shelly.fish",
        "usr/share/zsh/site-functions/_shelly",
    }) |file| {
        const path = try std.fs.path.join(allocator, &.{ pkgdir, file });
        defer allocator.free(path);
        try std.Io.Dir.cwd().access(io, path, .{});
        std.debug.print("[builder-test]   file installed:       {s}\n", .{file});
    }

    // Quoted-heredoc bodies must reach the installed files verbatim: $HOME
    // and ${filename%.desktop} inside the flatpak integration script are
    // runtime shell, not PKGBUILD-time expansion.
    const integrate_path = try std.fs.path.join(allocator, &.{ pkgdir, "usr/bin/shelly-flatpak-integrate" });
    defer allocator.free(integrate_path);
    const integrate = try std.Io.Dir.cwd().readFileAlloc(io, integrate_path, allocator, .unlimited);
    defer allocator.free(integrate);
    try testing.expect(std.mem.indexOf(u8, integrate, "$HOME/.local/share/applications") != null);
    try testing.expect(std.mem.indexOf(u8, integrate, "${filename%.desktop}") != null);
    std.debug.print("[builder-test] quoted heredoc preserved: $HOME and ${{filename%.desktop}} intact in installed script\n", .{});

    // The desktop entry content came through the heredoc unchanged.
    const desktop_path = try std.fs.path.join(allocator, &.{ pkgdir, "usr/share/applications/com.shellyorg.shelly.desktop" });
    defer allocator.free(desktop_path);
    const desktop = try std.Io.Dir.cwd().readFileAlloc(io, desktop_path, allocator, .unlimited);
    defer allocator.free(desktop);
    try testing.expect(std.mem.indexOf(u8, desktop, "Name=Shelly\n") != null);

    // Read the assembled package back through libarchive. Metadata must be
    // present, staged modes must survive, and ownership must be normalized to
    // root independently of the user running the test.
    var package_reader = try archive.Reader.init(allocator, artifact.path);
    defer package_reader.deinit();
    var saw_pkginfo = false;
    var saw_buildinfo = false;
    var saw_mtree = false;
    var saw_executable = false;
    var saw_data_file = false;
    while (try package_reader.next()) |entry| {
        try testing.expectEqual(@as(i64, 0), entry.uid);
        try testing.expectEqual(@as(i64, 0), entry.gid);
        if (std.mem.eql(u8, entry.path, ".PKGINFO")) {
            saw_pkginfo = true;
            var contents: [16 * 1024]u8 = undefined;
            const amount = try package_reader.readPrefix(&contents);
            try testing.expect(std.mem.indexOf(u8, contents[0..amount], "pkgname = shelly-bin\n") != null);
        } else if (std.mem.eql(u8, entry.path, ".BUILDINFO")) {
            saw_buildinfo = true;
        } else if (std.mem.eql(u8, entry.path, ".MTREE")) {
            saw_mtree = true;
        } else if (std.mem.eql(u8, entry.path, "usr/bin/shelly")) {
            saw_executable = true;
            try testing.expectEqual(@as(u32, 0o755), entry.permissions);
        } else if (std.mem.eql(u8, entry.path, "usr/share/applications/com.shellyorg.shelly.desktop")) {
            saw_data_file = true;
            try testing.expectEqual(@as(u32, 0o644), entry.permissions);
        }
    }
    try testing.expect(saw_pkginfo);
    try testing.expect(saw_buildinfo);
    try testing.expect(saw_mtree);
    try testing.expect(saw_executable);
    try testing.expect(saw_data_file);

    const build_info = try readPackageEntry(allocator, artifact.path, ".BUILDINFO");
    defer allocator.free(build_info);
    const expected_builddir = try std.fmt.allocPrint(allocator, "builddir = {s}\n", .{work_path});
    defer allocator.free(expected_builddir);
    const expected_startdir = try std.fmt.allocPrint(allocator, "startdir = {s}\n", .{fixture.build_dir});
    defer allocator.free(expected_startdir);
    try testing.expect(std.mem.indexOf(u8, build_info, expected_builddir) != null);
    try testing.expect(std.mem.indexOf(u8, build_info, expected_startdir) != null);
    const build_log = try readOnlyBuildLog(allocator, io, log_destination);
    defer allocator.free(build_log);
    try testing.expect(std.mem.indexOf(u8, build_log, "[status] success") != null);
    try std.Io.Dir.cwd().access(io, source_cache, .{});

    // libalpm is the final consumer of the artifact. Loading it here catches
    // package-format or metadata defects that a libarchive readback alone
    // would accept.
    try fixture.temporary.dir.createDir(io, "alpm-root", .default_dir);
    try fixture.temporary.dir.createDir(io, "alpm-db", .default_dir);
    const alpm_root = try std.fs.path.joinZ(allocator, &.{ fixture.build_dir, "alpm-root" });
    defer allocator.free(alpm_root);
    const alpm_db = try std.fs.path.joinZ(allocator, &.{ fixture.build_dir, "alpm-db" });
    defer allocator.free(alpm_db);

    var alpm_error: raw_alpm.alpm_errno_t = 0;
    const alpm_handle = raw_alpm.alpm_initialize(alpm_root.ptr, alpm_db.ptr, &alpm_error) orelse
        return error.AlpmInitializeFailed;
    defer _ = raw_alpm.alpm_release(alpm_handle);

    var loaded_package: ?*raw_alpm.alpm_pkg_t = null;
    try testing.expectEqual(
        @as(c_int, 0),
        raw_alpm.alpm_pkg_load(alpm_handle, artifact.path.ptr, 1, 0, &loaded_package),
    );
    try testing.expect(loaded_package != null);
    defer _ = raw_alpm.alpm_pkg_free(loaded_package.?);
    try testing.expectEqualStrings("shelly-bin", std.mem.span(raw_alpm.alpm_pkg_get_name(loaded_package.?)));

    // The operation completed successfully.
    try testing.expectEqual(op_context.CompletionStatus.success, capture.completion.?);
    std.debug.print("[builder-test] operation completed: {s}\n", .{@tagName(capture.completion.?)});
}

test "sandbox policy denies paths outside the allow-list" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    if (builder_mod.sandbox.abiVersion() < 1) return error.SkipZigTest;

    const allocator = testing.allocator;
    const io = testing.io;

    // Put both fixtures under /tmp so a blanket /tmp allowance would make
    // the negative assertion fail regardless of the checkout/cache location.
    var random: [16]u8 = undefined;
    try std.Io.randomSecure(io, &random);
    const suffix = std.fmt.bytesToHex(random, .lower);
    const fixture_root = try std.fmt.allocPrint(allocator, "/tmp/shelly-sandbox-{s}", .{suffix});
    defer allocator.free(fixture_root);
    try std.Io.Dir.createDirAbsolute(io, fixture_root, .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(io, fixture_root) catch {};
    var fixture = try std.Io.Dir.openDirAbsolute(io, fixture_root, .{});
    defer fixture.close(io);
    try fixture.createDir(io, "allowed", .default_dir);
    try fixture.createDir(io, "denied", .default_dir);
    try fixture.writeFile(io, .{ .sub_path = "allowed/file", .data = "inside\n" });
    try fixture.writeFile(io, .{ .sub_path = "denied/file", .data = "outside\n" });
    const allowed_root = try fixture.realPathFileAlloc(io, "allowed", allocator);
    defer allocator.free(allowed_root);
    const allowed_path = try fixture.realPathFileAlloc(io, "allowed/file", allocator);
    defer allocator.free(allowed_path);
    const denied_path = try fixture.realPathFileAlloc(io, "denied/file", allocator);
    defer allocator.free(denied_path);

    // Landlock is irreversible, so the probe runs in a forked child to keep
    // the shared test process unrestricted. Exit code 0 means the policy was
    // applied, the allowed path stayed readable, and the denied path was
    // rejected.
    const fork_rc = std.os.linux.fork();
    try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(fork_rc));
    if (fork_rc == 0) {
        std.process.exit(probeSandboxPolicy(allocator, allowed_root, allowed_path, denied_path));
    }
    var status: i32 = 0;
    _ = std.os.linux.waitpid(@intCast(fork_rc), &status, 0);
    try testing.expectEqual(@as(i32, 0), status & 0x7f);
    const exit_code = (status >> 8) & 0xff;
    try testing.expectEqual(@as(i32, 0), exit_code);
}

fn probeSandboxPolicy(
    allocator: std.mem.Allocator,
    allowed_root: []const u8,
    allowed_path: []const u8,
    denied_path: []const u8,
) u8 {
    builder_mod.setNoNewPrivs() catch return 10;
    builder_mod.sandbox.applyPolicy(allocator, .{
        .read_write_paths = &.{allowed_root},
        .read_only_paths = &.{},
        .optional_read_only_paths = &.{"/nonexistent/shelly-sandbox-optional"},
    }) catch return 11;
    if (!probePathReadable(allocator, allowed_path)) return 12;
    if (probePathReadable(allocator, denied_path)) return 13;
    return 0;
}

fn probePathReadable(allocator: std.mem.Allocator, path: []const u8) bool {
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return false;
    const rc = std.os.linux.open(path_z.ptr, .{}, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) return false;
    _ = std.os.linux.close(@intCast(rc));
    return true;
}

test "PackageBuilder wraps lifecycle steps through the sandbox wrapper when enabled" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    if (builder_mod.sandbox.abiVersion() < 1) return error.SkipZigTest;

    const allocator = testing.allocator;
    const io = testing.io;

    var fixture = try Fixture.create(allocator,
        \\pkgname=sandbox-demo
        \\pkgver=1.0
        \\arch=('any')
        \\
        \\build() {
        \\  test "$BUILD_ENV_SANDBOX" = 'configured inside sandbox'
        \\  test "$GIT_CONFIG_GLOBAL" = /dev/null
        \\  test "$CCACHE_DISABLE" = 'kept from build.env'
        \\  echo built > build-marker
        \\  echo cached > "$SRCDEST/cache-marker"
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\  echo packaged > "$pkgdir/package-marker"
        \\  chmod 4755 "$pkgdir/package-marker"
        \\  chown 42:84 "$pkgdir/package-marker"
        \\}
    , null, null);
    defer fixture.destroy();

    var cache = std.testing.tmpDir(.{});
    defer cache.cleanup();
    const cache_root = try cache.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cache_root);
    const cache_path = try std.fs.path.join(allocator, &.{ cache_root, "source cache 'quoted'" });
    defer allocator.free(cache_path);
    fixture.builder.options.source_destination = cache_path;

    // Passthrough stub standing in for the real `__sandbox-exec` entry
    // point: verify the separate cache is created and granted write access
    // before executing the child argv after `--`.
    try fixture.temporary.dir.writeFile(io, .{
        .sub_path = "wrapper-stub.sh",
        .data =
        \\#!/bin/sh
        \\dir=$(dirname "$0")
        \\echo ran > "$dir/wrapper-marker"
        \\found_cache=false
        \\while [ "$1" != "--" ]; do
        \\  if [ "$1" = --rw ] && [ "$2" = "$SRCDEST" ]; then found_cache=true; fi
        \\  shift 2
        \\done
        \\[ "$found_cache" = true ] && [ -d "$SRCDEST" ] || exit 91
        \\shift
        \\exec "$@"
        ,
    });
    try fixture.temporary.dir.setFilePermissions(io, "wrapper-stub.sh", .fromMode(0o755), .{});
    const stub_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "wrapper-stub.sh" });
    defer allocator.free(stub_path);
    var wrapper_prefix = [_][]const u8{stub_path};

    fixture.builder.shellybuild_config.sandbox.enabled = true;
    // build.env overrides the sandbox defaults.
    fixture.builder.shellybuild_config.build.env = &.{
        .{ .name = "BUILD_ENV_SANDBOX", .value = "configured inside sandbox" },
        .{ .name = "CCACHE_DISABLE", .value = "kept from build.env" },
    };
    fixture.builder.options.sandbox_wrapper_prefix = &wrapper_prefix;

    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);

    // The wrapper handled every lifecycle step before bash ran.
    try fixture.temporary.dir.access(io, "wrapper-marker", .{});
    try cache.dir.access(io, "source cache 'quoted'/cache-marker", .{});
    try fixture.temporary.dir.access(io, "src/build-marker", .{});
    try fixture.temporary.dir.access(io, "pkg/sandbox-demo/package-marker", .{});

    const staged_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "pkg/sandbox-demo/package-marker" });
    defer allocator.free(staged_path);
    var stat_result = try process_runner.run(allocator, io, &.{ "stat", "-c", "%u:%g", staged_path }, null, null);
    defer stat_result.deinit(allocator);
    try testing.expectEqual(@as(u8, 0), stat_result.exit_code);
    var expected_owner_buffer: [64]u8 = undefined;
    const expected_owner = try std.fmt.bufPrint(
        &expected_owner_buffer,
        "{d}:{d}",
        .{ std.os.linux.geteuid(), std.os.linux.getegid() },
    );
    try testing.expectEqualStrings(expected_owner, std.mem.trim(u8, stat_result.stdout, " \t\r\n"));

    var reader = try archive.Reader.init(allocator, artifacts[0].path);
    defer reader.deinit();
    var saw_marker = false;
    while (try reader.next()) |entry| {
        if (!std.mem.eql(u8, entry.path, "package-marker")) continue;
        saw_marker = true;
        try testing.expectEqual(@as(i64, 42), entry.uid);
        try testing.expectEqual(@as(i64, 84), entry.gid);
        try testing.expectEqual(@as(u32, 0o4755), entry.permissions);
    }
    try testing.expect(saw_marker);
}

test "PackageBuilder records a sandbox hint when a confined step fails" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    if (builder_mod.sandbox.abiVersion() < 1) return error.SkipZigTest;

    const allocator = testing.allocator;
    const io = testing.io;

    var fixture = try Fixture.create(allocator,
        \\pkgname=sandbox-failure-demo
        \\pkgver=1.0
        \\arch=('any')
        \\
        \\build() {
        \\  exit 1
        \\}
        \\package() {
        \\  mkdir -p "$pkgdir"
        \\}
    , null, null);
    defer fixture.destroy();

    try fixture.temporary.dir.writeFile(io, .{
        .sub_path = "wrapper-stub.sh",
        .data =
        \\#!/bin/sh
        \\while [ "$1" != "--" ]; do shift; done
        \\shift
        \\exec "$@"
        ,
    });
    try fixture.temporary.dir.setFilePermissions(io, "wrapper-stub.sh", .fromMode(0o755), .{});
    const stub_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "wrapper-stub.sh" });
    defer allocator.free(stub_path);
    var wrapper_prefix = [_][]const u8{stub_path};

    fixture.builder.shellybuild_config.sandbox.enabled = true;
    fixture.builder.options.sandbox_wrapper_prefix = &wrapper_prefix;

    try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());

    const build_log = try readOnlyBuildLog(allocator, io, fixture.build_dir);
    defer allocator.free(build_log);
    try testing.expect(std.mem.indexOf(u8, build_log, "The build step failed inside the Landlock sandbox") != null);
}

test "PackageBuilder standalone files use aliases and are available before prepare" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('renamed.gz::download.gz' 'unix.Z' 'lower.z' 'bzip.bz2' 'short.bz' 'xz.xz' 'zstd.zst' 'empty.gz' 'empty-xz.xz' 'empty-zstd.zst' 'ordinary.gz' 'keep.gz' 'mismatch.xz' 'extensionless')
        \\sha256sums=('SKIP' 'SKIP' 'SKIP' 'SKIP' 'SKIP' 'SKIP' 'SKIP' 'SKIP' 'SKIP' 'SKIP' 'SKIP' 'SKIP' 'SKIP' 'SKIP')
        \\noextract=('keep.gz')
        \\prepare() {
        \\  for name in renamed unix lower bzip short xz zstd; do
        \\    test "$(cat "$srcdir/$name")" = payload || return 1
        \\  done
        \\  test -f "$srcdir/empty" && test ! -s "$srcdir/empty"
        \\  test -f "$srcdir/renamed.gz" && test -f "$srcdir/keep.gz"
        \\  test "$(cat "$srcdir/ordinary.gz")" = plain
        \\  for name in download embedded-name keep mismatch ordinary; do
        \\    test ! -e "$srcdir/$name" || return 1
        \\  done
        \\}
        \\package() {
        \\  install -Dm644 "$srcdir/renamed" "$pkgdir/usr/share/demo/payload"
        \\}
    , null, null);
    defer fixture.destroy();
    const fixtures = .{
        .{ "download.gz", archive.FixtureCompression.gzip },
        .{ "unix.Z", archive.FixtureCompression.compress },
        .{ "lower.z", archive.FixtureCompression.gzip },
        .{ "bzip.bz2", archive.FixtureCompression.bzip2 },
        .{ "short.bz", archive.FixtureCompression.bzip2 },
        .{ "xz.xz", archive.FixtureCompression.xz },
        .{ "zstd.zst", archive.FixtureCompression.zstd },
        .{ "keep.gz", archive.FixtureCompression.gzip },
        .{ "mismatch.xz", archive.FixtureCompression.gzip },
        .{ "extensionless", archive.FixtureCompression.gzip },
    };
    inline for (fixtures) |item| {
        const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, item[0] });
        defer allocator.free(path);
        try archive.writeCompressedFixture(allocator, path, item[1], "payload\n");
    }
    const gzip_bytes = try fixture.temporary.dir.readFileAlloc(io, "download.gz", allocator, .limited(1024));
    defer allocator.free(gzip_bytes);
    gzip_bytes[3] |= 8; // FNAME: the embedded name must not determine the output path.
    const named_gzip = try std.mem.concat(allocator, u8, &.{ gzip_bytes[0..10], "embedded-name\x00", gzip_bytes[10..] });
    defer allocator.free(named_gzip);
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "download.gz", .data = named_gzip });
    // noextract must bypass the decoder even when the compressed input is damaged.
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "keep.gz", .data = "\x1f\x8btruncated" });
    inline for (.{ .{ "empty.gz", archive.FixtureCompression.gzip }, .{ "empty-xz.xz", archive.FixtureCompression.xz }, .{ "empty-zstd.zst", archive.FixtureCompression.zstd } }) |item| {
        const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, item[0] });
        defer allocator.free(path);
        try archive.writeCompressedFixture(allocator, path, item[1], "");
    }
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "ordinary.gz", .data = "plain\n" });
    fixture.builder.options.sources_prepared = false;
    const artifacts = fixture.builder.BuildPackage() catch |err| {
        const log = try readOnlyBuildLog(allocator, io, fixture.build_dir);
        defer allocator.free(log);
        std.debug.print("{s}\n", .{log});
        return err;
    };
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    inline for (.{ "empty", "empty-xz", "empty-zstd" }) |name| {
        const stat = try fixture.temporary.dir.statFile(io, "src/" ++ name, .{});
        try testing.expectEqual(@as(u64, 0), stat.size);
    }
}

test "PackageBuilder standalone damaged streams preserve the previous srcdir" {
    const allocator = testing.allocator;
    const io = testing.io;
    inline for (.{ archive.FixtureCompression.gzip, .bzip2, .xz, .zstd }) |compression| {
        const suffix = switch (compression) {
            .gzip => "gz",
            .bzip2 => "bz2",
            .xz => "xz",
            .zstd => "zst",
            else => unreachable,
        };
        for ([_]bool{ false, true }) |truncate| {
            var fixture = try Fixture.create(allocator, "pkgname=demo\npkgver=1\npkgrel=1\narch=('any')\nsource=('payload." ++ suffix ++ "')\nsha256sums=('SKIP')\npackage() { touch \"$startdir/package-ran\"; }\n", null, null);
            defer fixture.destroy();
            const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "payload." ++ suffix });
            defer allocator.free(path);
            try archive.writeCompressedFixture(allocator, path, compression, "payload\n");
            const compressed = try fixture.temporary.dir.readFileAlloc(io, "payload." ++ suffix, allocator, .limited(1024));
            defer allocator.free(compressed);
            if (!truncate) compressed[compressed.len / 2] ^= 0xff;
            try fixture.temporary.dir.writeFile(io, .{ .sub_path = "payload." ++ suffix, .data = compressed[0 .. compressed.len - @as(usize, if (truncate) 4 else 0)] });
            try fixture.temporary.dir.writeFile(io, .{ .sub_path = "src/marker", .data = "previous\n" });
            fixture.builder.options.sources_prepared = false;
            if (fixture.builder.BuildPackage()) |artifacts| {
                defer builder_mod.deinitArtifacts(allocator, artifacts);
                std.debug.print("unexpected success: {s}, truncated={}\n", .{ @tagName(compression), truncate });
                return error.TestExpectedError;
            } else |err| try testing.expectEqual(error.BuildFailed, err);
            try fixture.temporary.dir.access(io, "src/marker", .{});
            try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
            try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "package-ran", .{}));
        }
    }
}

test "PackageBuilder standalone rejects collisions in either source order including noextract" {
    const allocator = testing.allocator;
    const io = testing.io;
    inline for (.{ "'payload.gz' 'payload'", "'payload' 'payload.gz'", "'payload.gz' 'payload.xz'" }) |sources| {
        var fixture = try Fixture.create(allocator, "pkgname=demo\npkgver=1\npkgrel=1\narch=('any')\nsource=(" ++ sources ++ ")\nsha256sums=('SKIP' 'SKIP')\nnoextract=('payload')\npackage() { :; }\n", null, null);
        defer fixture.destroy();
        inline for (.{ .{ "payload.gz", archive.FixtureCompression.gzip }, .{ "payload.xz", archive.FixtureCompression.xz } }) |item| {
            const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, item[0] });
            defer allocator.free(path);
            try archive.writeCompressedFixture(allocator, path, item[1], "payload\n");
        }
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "payload", .data = "original\n" });
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "src/marker", .data = "previous\n" });
        fixture.builder.options.sources_prepared = false;
        try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
        try fixture.temporary.dir.access(io, "src/marker", .{});
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
    }
}

test "PackageBuilder standalone rejects output symlinks and unsafe stripped names" {
    const allocator = testing.allocator;
    const io = testing.io;
    inline for (.{ "payload.gz", "..gz", "...gz", ".gz" }) |name| {
        var fixture = try Fixture.create(allocator, "pkgname=demo\npkgver=1\npkgrel=1\narch=('any')\nsource=('link.tar' '" ++ name ++ "')\nsha256sums=('SKIP' 'SKIP')\npackage() { :; }\n", null, null);
        defer fixture.destroy();
        const tar_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "link.tar" });
        defer allocator.free(tar_path);
        try archive.writeFixture(allocator, tar_path, .none, &.{ .{ .path = "target", .contents = "original" }, .{ .path = "payload", .link_target = "target" } });
        const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, name });
        defer allocator.free(path);
        try archive.writeCompressedFixture(allocator, path, .gzip, "replacement\n");
        fixture.builder.options.sources_prepared = false;
        try testing.expectError(error.BuildFailed, fixture.builder.BuildPackage());
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, ".src.shelly-staging", .{}));
    }
}

// The dispatch shape in opentelemetry-python-contrib (issue #1981), reduced
// to an offline package. Both metadata and packaging depend on eval results.
const generated_split_fixture =
    \\pkgbase=generated
    \\pkgname=(generated-one generated-two)
    \\pkgver=1
    \\pkgrel=1
    \\arch=(any)
    \\package() { exit 91; }
    \\unset -f package
    \\package_generated-one() { exit 92; }
    \\package_generated-two() { exit 93; }
    \\main() {
    \\  eval 'emit() { printf "%s\n" "$pkgname" > "$pkgdir/member"; }'
    \\  for name in "${pkgname[@]}"; do
    \\    eval "package_${name}() {
    \\      pkgdesc='Description of ${name}'
    \\      depends=('dependency-${name}')
    \\      touch \"\$startdir/packaged\"
    \\      mkdir -p \"\$pkgdir\"
    \\      emit
    \\    }"
    \\  done
    \\}
    \\main
;

test "PackageBuilder issue 1981 generated functions supply SRCINFO and split artifacts" {
    const allocator = testing.allocator;
    const io = testing.io;
    const all = [_][]const u8{ "generated-one", "generated-two" };
    for ([_][]const []const u8{ &all, all[1..] }) |requested| {
        var fixture = try Fixture.createMany(allocator, generated_split_fixture, requested, null);
        defer fixture.destroy();
        try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = generated_split_fixture });
        const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
        defer allocator.free(path);
        fixture.builder.options.pkgbuild_path = path;
        var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, generated_split_fixture, fixture.package_builds);
        defer review.deinit();
        fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
        var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
        defer operation.finish(.success);
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        try fixture.builder.writeSrcinfoWithOperation(&operation, &output.writer);
        for (all) |name| {
            const expected = try std.fmt.allocPrint(
                allocator,
                "pkgname = {s}\n\tpkgdesc = Description of {s}\n\tdepends = dependency-{s}\n",
                .{ name, name, name },
            );
            defer allocator.free(expected);
            try testing.expect(std.mem.indexOf(u8, output.written(), expected) != null);
        }
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "packaged", .{}));
        const artifacts = try fixture.builder.runWithOperation(&operation);
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        try testing.expectEqual(requested.len, artifacts.len);
        for (requested, artifacts) |name, artifact| {
            const relative = try std.fmt.allocPrint(allocator, "pkg/{s}/member", .{name});
            defer allocator.free(relative);
            const member = try fixture.temporary.dir.readFileAlloc(io, relative, allocator, .unlimited);
            defer allocator.free(member);
            try testing.expectEqualStrings(name, std.mem.trimEnd(u8, member, "\n"));
            const info = try readPkgInfo(allocator, artifact.path);
            defer allocator.free(info);
            const dependency = try std.fmt.allocPrint(allocator, "depend = dependency-{s}\n", .{name});
            defer allocator.free(dependency);
            try testing.expect(std.mem.indexOf(u8, info, dependency) != null);
        }
    }
}

test "PackageBuilder issue 1981 removed split functions remain missing" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content = generated_split_fixture ++ "\nunset -f package_generated-two\n";
    var fixture = try Fixture.createMany(allocator, content, &.{ "generated-one", "generated-two" }, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(path);
    fixture.builder.options.pkgbuild_path = path;
    var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
    defer review.deinit();
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.failed);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try testing.expectError(error.MissingSplitPackageFunction, fixture.builder.writeSrcinfoWithOperation(&operation, &output.writer));
    try testing.expectEqual(@as(usize, 0), output.written().len);
}

test "PackageBuilder issue 1981 refreshes generated definitions after pkgver" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content = try std.mem.replaceOwned(
        u8,
        allocator,
        generated_split_fixture ++ "\npkgver() { printf '2\\n'; }\n",
        "dependency-${name}",
        "dependency-${name}=$pkgver",
    );
    defer allocator.free(content);
    var fixture = try Fixture.createMany(allocator, content, &.{ "generated-one", "generated-two" }, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(path);
    fixture.builder.options.pkgbuild_path = path;
    var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
    defer review.deinit();
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.success);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try fixture.builder.writeSrcinfoWithOperation(&operation, &output.writer);
    try testing.expect(std.mem.indexOf(u8, output.written(), "pkgver = 2\n") != null);
    try testing.expect(std.mem.indexOf(u8, output.written(), "depends = dependency-generated-one=2\n") != null);
    try testing.expect(std.mem.indexOf(u8, output.written(), "depends = dependency-generated-two=2\n") != null);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "packaged", .{}));
}

test "PackageBuilder issue 1981 generated auxiliary files require review" {
    const allocator = testing.allocator;
    const io = testing.io;
    const content = try std.mem.replaceOwned(
        u8,
        allocator,
        generated_split_fixture,
        "depends=('dependency-${name}')",
        "depends=('dependency-${name}'); install=generated.install",
    );
    defer allocator.free(content);
    var fixture = try Fixture.createMany(allocator, content, &.{ "generated-one", "generated-two" }, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "generated.install", .data = "post_install() { :; }\n" });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(path);
    fixture.builder.options.pkgbuild_path = path;
    var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
    defer review.deinit();
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.failed);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try testing.expectError(error.ReviewedPkgbuildChanged, fixture.builder.writeSrcinfoWithOperation(&operation, &output.writer));
    try testing.expectEqual(@as(usize, 0), output.written().len);
    try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, "packaged", .{}));
}

test "PackageBuilder issue 1981 executes large generated function snapshots" {
    const allocator = testing.allocator;
    const io = testing.io;
    // A single shell argument is limited to about 128 KiB on Linux. Valid
    // split bases can exceed this once all generated functions are captured.
    const content = generated_split_fixture ++
        \\
        \\printf -v padding '%140000s' ''
        \\eval "large_helper() { : '$padding'; }"
        \\unset padding
    ;
    var fixture = try Fixture.createMany(allocator, content, &.{"generated-one"}, null);
    defer fixture.destroy();
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
    const path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "PKGBUILD" });
    defer allocator.free(path);
    fixture.builder.options.pkgbuild_path = path;
    var review = try builder_mod.preparePkgbuildReview(allocator, io, fixture.build_dir, content, fixture.package_builds);
    defer review.deinit();
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
}

test "migration split declarations round trip through build and RLPM installation" {
    const rlpm = @import("Shelly_Rlpm");
    const content =
        \\pkgbase=migration-suite
        \\pkgname=(migration-main migration-extra)
        \\pkgver=1
        \\pkgrel=1
        \\arch=(any)
        \\xdata=('channel=stable')
        \\shelly_migrate=(' {"path":"etc/inherited","from":"unowned","optional":true}')
        \\package_migration-main() {
        \\  shelly_migrate=('{"path":"etc/local  config","from":"unowned","backup":true}')
        \\  mkdir -p "$pkgdir/usr/share"
        \\  printf payload > "$pkgdir/usr/share/migration-main"
        \\}
        \\package_migration-extra() {
        \\  unset shelly_migrate
        \\  mkdir -p "$pkgdir/usr/share"
        \\  printf extra > "$pkgdir/usr/share/migration-extra"
        \\}
    ;
    var fixture = try Fixture.createMany(testing.allocator, content, &.{ "migration-main", "migration-extra" }, null);
    defer fixture.destroy();
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(testing.allocator, artifacts);
    for (artifacts) |artifact| {
        var package = try rlpm.Package.loadArchive(testing.allocator, artifact.path, .{});
        defer package.deinit();
        var found: usize = 0;
        for (package.xdata) |value| {
            if (!std.mem.eql(u8, value.name, rlpm.Migration.metadata_key)) continue;
            found += 1;
            const parsed = try rlpm.Migration.parse(testing.allocator, value.value);
            defer parsed.deinit();
            try testing.expectEqualStrings("etc/local  config", parsed.value.path);
        }
        try testing.expectEqual(@as(usize, if (std.mem.eql(u8, package.name, "migration-main")) 1 else 0), found);
    }
    try fixture.temporary.dir.createDirPath(testing.io, "migration-root/etc");
    try fixture.temporary.dir.createDirPath(testing.io, "migration-db");
    try fixture.temporary.dir.writeFile(testing.io, .{ .sub_path = "migration-root/etc/local  config", .data = "local settings" });
    const root = try std.fs.path.join(testing.allocator, &.{ fixture.build_dir, "migration-root" });
    defer testing.allocator.free(root);
    const db = try std.fs.path.join(testing.allocator, &.{ fixture.build_dir, "migration-db" });
    defer testing.allocator.free(db);
    var owner = try rlpm.Owner.init(testing.io, testing.allocator, .{ .root = root, .database_path = db }, &.{});
    defer owner.deinit() catch unreachable;
    const tx = try owner.initializeTransaction(testing.io, .{ .no_hooks = true, .no_scriptlets = true });
    defer owner.releaseTransaction() catch unreachable;
    var package: ?rlpm.Package = try owner.loadPackage(testing.io, artifacts[0].path, .local_file, .{ .mode = .full });
    defer if (package) |*value| value.deinit();
    try tx.takeArchive(&package);
    try tx.prepare();
    try tx.commit();
    const local = try fixture.temporary.dir.readFileAlloc(testing.io, "migration-root/etc/local  config", testing.allocator, .limited(100));
    defer testing.allocator.free(local);
    try testing.expectEqualStrings("local settings", local);
    const record = try fixture.temporary.dir.readFileAlloc(testing.io, "migration-db/local/migration-main-1-1/files", testing.allocator, .limited(4096));
    defer testing.allocator.free(record);
    try testing.expect(std.mem.indexOf(u8, record, "%RLPM_ADOPTED%\netc/local  config\n") != null);
}

test "PackageBuilder names the rejected metadata field when a value spans lines" {
    const allocator = testing.allocator;
    const io = testing.io;
    var fixture = try Fixture.create(allocator,
        \\pkgname=bad-url
        \\pkgver=1
        \\pkgrel=1
        \\arch=(any)
        \\url="https://example.com/
        \\wrapped"
        \\package() {
        \\  mkdir -p "$pkgdir/usr/share/bad-url"
        \\}
    , null, null);
    defer fixture.destroy();

    try testing.expectError(error.InvalidPackageMetadata, fixture.builder.run());
    const log = try readOnlyBuildLog(allocator, io, fixture.build_dir);
    defer allocator.free(log);
    try testing.expect(std.mem.indexOf(u8, log, "bad-url: package-assembly: InvalidPackageMetadata (rejected metadata field: url)") != null);
}

// Git source acquisition: all-SKIP skip decisions, ref probes, and shallow
// pinned-ref caches. See docs/shellybuild.conf.md ([build] shallow_git).

fn createGitUpstream(allocator: std.mem.Allocator, io: std.Io, directory: std.Io.Dir, path: []const u8) !void {
    try directory.writeFile(io, .{ .sub_path = "source-marker", .data = "checked out\n" });
    try runTestCommand(allocator, io, &.{ "git", "init", "-b", "main" }, path);
    try runTestCommand(allocator, io, &.{ "git", "config", "user.email", "shelly-tests@example.invalid" }, path);
    try runTestCommand(allocator, io, &.{ "git", "config", "user.name", "Shelly Tests" }, path);
    try runTestCommand(allocator, io, &.{ "git", "config", "commit.gpgsign", "false" }, path);
    try runTestCommand(allocator, io, &.{ "git", "config", "tag.gpgsign", "false" }, path);
    try runTestCommand(allocator, io, &.{ "git", "add", "source-marker" }, path);
    try runTestCommand(allocator, io, &.{ "git", "commit", "-m", "fixture" }, path);
    try runTestCommand(allocator, io, &.{ "git", "tag", "v1" }, path);
}

fn gitQuery(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, working_directory: []const u8) ![]u8 {
    var result = try process_runner.run(allocator, io, argv, working_directory, null);
    defer result.deinit(allocator);
    if (result.exit_code != 0) return error.FixtureCommandFailed;
    return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \t\r\n"));
}

/// Deterministic archive digest computed the way acquisition neutralizes
/// export attributes, for comparing shallow and full checksums.
fn expectedGitArchiveHash(
    allocator: std.mem.Allocator,
    io: std.Io,
    upstream: std.Io.Dir,
    upstream_path: []const u8,
    reference: []const u8,
    comptime Hash: type,
) ![Hash.digest_length * 2]u8 {
    try upstream.writeFile(io, .{ .sub_path = ".git/info/attributes", .data = "* -export-subst -export-ignore\n" });
    var archive_result = try process_runner.run(allocator, io, &.{ "git", "archive", "--format=tar", reference }, upstream_path, null);
    defer archive_result.deinit(allocator);
    upstream.deleteFile(io, ".git/info/attributes") catch {};
    if (archive_result.exit_code != 0) return error.FixtureCommandFailed;
    var digest: [Hash.digest_length]u8 = undefined;
    Hash.hash(archive_result.stdout, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Stages the PKGBUILD and review state for updateChecksumsWithOperation.
/// The caller owns and frees the returned path.
fn setupChecksumUpdate(fixture: *Fixture, content: []const u8) ![]u8 {
    const io = testing.io;
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "PKGBUILD", .data = content });
    const path = try std.fs.path.join(fixture.allocator, &.{ fixture.build_dir, "PKGBUILD" });
    errdefer fixture.allocator.free(path);
    fixture.builder.options.pkgbuild_path = path;
    var review = try builder_mod.preparePkgbuildReview(fixture.allocator, io, fixture.build_dir, content, fixture.package_builds);
    defer review.deinit();
    fixture.builder.options.reviewed_pkgbuild_digest = review.digest;
    fixture.builder.options.sources_prepared = false;
    return path;
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var offset: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, offset, needle)) |position| {
        count += 1;
        offset = position + needle.len;
    }
    return count;
}

test "PackageBuilder updpkgsums probes skipped git refs without object transfer" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try createGitUpstream(allocator, io, remote.dir, remote_path);
    const head = try gitQuery(allocator, io, &.{ "git", "rev-parse", "HEAD" }, remote_path);
    defer allocator.free(head);

    const content = try std.fmt.allocPrint(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('moving::git+file://{s}#branch=main' 'pinned-tag::git+file://{s}#tag=v1' 'pinned-commit::git+file://{s}#commit={s}')
        \\sha256sums=('SKIP'
        \\            'SKIP'
        \\            'SKIP')
        \\package() {{ :; }}
    , .{ remote_path, remote_path, remote_path, head });
    defer allocator.free(content);
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    const path = try setupChecksumUpdate(&fixture, content);
    defer allocator.free(path);
    const source_cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "source-cache" });
    defer allocator.free(source_cache);
    fixture.builder.options.source_destination = source_cache;

    // A logging git shim proves which commands run: probes only, no clone or
    // fetch, and no probe at all for the commit pin (the documented gap).
    try fixture.temporary.dir.createDirPath(io, "tools");
    const log_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "git-log" });
    defer allocator.free(log_path);
    const shim = try std.fmt.allocPrint(allocator, "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{s}'\nexec /usr/bin/git \"$@\"\n", .{log_path});
    defer allocator.free(shim);
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "tools/git", .data = shim, .flags = .{ .permissions = .fromMode(0o755) } });
    const tools_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "tools" });
    defer allocator.free(tools_path);
    fixture.builder.shellybuild_config.build.extra_path = &.{tools_path};

    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.success);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try fixture.builder.updateChecksumsWithOperation(&operation, &output.writer);

    const updated = try fixture.temporary.dir.readFileAlloc(io, "PKGBUILD", allocator, .unlimited);
    defer allocator.free(updated);
    try testing.expectEqualStrings(content, updated);
    const log = try fixture.temporary.dir.readFileAlloc(io, "git-log", allocator, .unlimited);
    defer allocator.free(log);
    try testing.expectEqual(@as(usize, 2), countOccurrences(log, "ls-remote --exit-code"));
    try testing.expectEqual(@as(usize, 1), countOccurrences(log, "ls-remote --exit-code --heads"));
    try testing.expectEqual(@as(usize, 1), countOccurrences(log, "ls-remote --exit-code --tags"));
    try testing.expectEqual(@as(usize, 2), countOccurrences(log, "check-ref-format"));
    try testing.expectEqual(@as(usize, 0), countOccurrences(log, "clone"));
    try testing.expectEqual(@as(usize, 0), countOccurrences(log, "fetch"));
    try testing.expectEqual(@as(usize, 0), countOccurrences(log, "remote update"));
    for ([_][]const u8{ "moving", "pinned-tag", "pinned-commit" }) |name| {
        const entry = try std.fs.path.join(allocator, &.{ source_cache, name });
        defer allocator.free(entry);
        try testing.expectError(error.FileNotFound, fixture.temporary.dir.access(io, entry, .{}));
    }
}

test "PackageBuilder updpkgsums fails skipped git sources with missing refs" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try createGitUpstream(allocator, io, remote.dir, remote_path);
    for ([_][]const u8{ "#branch=absent", "#tag=absent" }) |reference| {
        const content = try std.fmt.allocPrint(allocator,
            \\pkgname=demo
            \\pkgver=1
            \\pkgrel=1
            \\arch=('any')
            \\source=('repo::git+file://{s}{s}')
            \\sha256sums=('SKIP')
            \\package() {{ :; }}
        , .{ remote_path, reference });
        defer allocator.free(content);
        var fixture = try Fixture.create(allocator, content, null, null);
        defer fixture.destroy();
        const path = try setupChecksumUpdate(&fixture, content);
        defer allocator.free(path);
        var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
        defer operation.finish(.success);
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        try testing.expectError(error.SourceVcsFailed, fixture.builder.updateChecksumsWithOperation(&operation, &output.writer));
        const unchanged = try fixture.temporary.dir.readFileAlloc(io, "PKGBUILD", allocator, .unlimited);
        defer allocator.free(unchanged);
        try testing.expectEqualStrings(content, unchanged);
    }
}

test "PackageBuilder updpkgsums mixed algorithms acquire and hash skipped-family git sources once" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try createGitUpstream(allocator, io, remote.dir, remote_path);
    const expected_b2 = try expectedGitArchiveHash(allocator, io, remote.dir, remote_path, "v1", std.crypto.hash.blake2.Blake2b512);
    const placeholder: [128]u8 = @splat('a');
    const content = try std.fmt.allocPrint(allocator,
        \\pkgname=demo
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('repo::git+file://{s}#tag=v1')
        \\sha256sums=('SKIP')
        \\b2sums=('{s}')
        \\package() {{ :; }}
    , .{ remote_path, &placeholder });
    defer allocator.free(content);
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    const path = try setupChecksumUpdate(&fixture, content);
    defer allocator.free(path);
    const source_cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "source-cache" });
    defer allocator.free(source_cache);
    fixture.builder.options.source_destination = source_cache;
    try fixture.temporary.dir.createDirPath(io, "tools");
    const log_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "git-log" });
    defer allocator.free(log_path);
    const shim = try std.fmt.allocPrint(allocator, "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{s}'\nexec /usr/bin/git \"$@\"\n", .{log_path});
    defer allocator.free(shim);
    try fixture.temporary.dir.writeFile(io, .{ .sub_path = "tools/git", .data = shim, .flags = .{ .permissions = .fromMode(0o755) } });
    const tools_path = try std.fs.path.join(allocator, &.{ fixture.build_dir, "tools" });
    defer allocator.free(tools_path);
    fixture.builder.shellybuild_config.build.extra_path = &.{tools_path};

    var operation = fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.success);
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try fixture.builder.updateChecksumsWithOperation(&operation, &output.writer);

    const updated = try fixture.temporary.dir.readFileAlloc(io, "PKGBUILD", allocator, .unlimited);
    defer allocator.free(updated);
    try testing.expect(std.mem.indexOf(u8, updated, "sha256sums=('SKIP')") != null);
    const expected_line = try std.fmt.allocPrint(allocator, "b2sums=('{s}')", .{expected_b2});
    defer allocator.free(expected_line);
    try testing.expect(std.mem.indexOf(u8, updated, expected_line) != null);
    const log = try fixture.temporary.dir.readFileAlloc(io, "git-log", allocator, .unlimited);
    defer allocator.free(log);
    try testing.expectEqual(@as(usize, 1), countOccurrences(log, "fetch --depth 1"));
    try testing.expectEqual(@as(usize, 0), countOccurrences(log, "clone --mirror"));
    try testing.expectEqual(@as(usize, 0), countOccurrences(log, "ls-remote"));
    const entry = try std.fs.path.join(allocator, &.{ source_cache, "repo" });
    defer allocator.free(entry);
    try fixture.temporary.dir.access(io, entry, .{});
}

test "PackageBuilder shallow pinned tag cache matches full-mirror checksums" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try createGitUpstream(allocator, io, remote.dir, remote_path);
    const expected_checksum = try expectedGitArchiveHash(allocator, io, remote.dir, remote_path, "v1", std.crypto.hash.sha2.Sha256);
    const content = try std.fmt.allocPrint(allocator,
        \\pkgname=shelly-git
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\url='https://github.com/shelly/shelly/wiki'
        \\makedepends=('git' 'zig')
        \\source=('shelly-git::git+file://{s}#tag=v1')
        \\sha256sums=('{s}')
        \\package() {{
        \\  cd "$pkgname"
        \\  mkdir -p "$pkgdir/usr/share/shelly"
        \\  cp source-marker "$pkgdir/usr/share/shelly/source-marker"
        \\}}
    , .{ remote_path, expected_checksum });
    defer allocator.free(content);
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    const source_cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "source-cache" });
    defer allocator.free(source_cache);
    fixture.builder.options.source_destination = source_cache;
    fixture.builder.options.sources_prepared = false;
    const cache_path = try std.fs.path.join(allocator, &.{ source_cache, "shelly-git" });
    defer allocator.free(cache_path);

    for (0..2) |_| {
        const artifacts = try fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        try testing.expectEqual(@as(usize, 1), artifacts.len);
        const shallow = try gitQuery(allocator, io, &.{ "git", "-C", cache_path, "rev-parse", "--is-shallow-repository" }, fixture.build_dir);
        defer allocator.free(shallow);
        try testing.expectEqualStrings("true", shallow);
        const mode = try gitQuery(allocator, io, &.{ "git", "-C", cache_path, "config", "--get", "shelly.acquisitionMode" }, fixture.build_dir);
        defer allocator.free(mode);
        try testing.expectEqualStrings("shallow", mode);
    }
    const marker = try fixture.temporary.dir.readFileAlloc(io, "src/shelly-git/source-marker", allocator, .unlimited);
    defer allocator.free(marker);
    try testing.expectEqualStrings("checked out\n", marker);
}

test "PackageBuilder shallow pinned commit cache reuses the synthetic pin" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try createGitUpstream(allocator, io, remote.dir, remote_path);
    // Local fixture server accepts reachable-sha wants, like GitHub does.
    try runTestCommand(allocator, io, &.{ "git", "config", "uploadpack.allowReachableSHA1InWant", "true" }, remote_path);
    const head = try gitQuery(allocator, io, &.{ "git", "rev-parse", "HEAD" }, remote_path);
    defer allocator.free(head);
    const expected_checksum = try expectedGitArchiveHash(allocator, io, remote.dir, remote_path, head, std.crypto.hash.sha2.Sha256);
    const content = try std.fmt.allocPrint(allocator,
        \\pkgname=shelly-git
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('shelly-git::git+file://{s}#commit={s}')
        \\sha256sums=('{s}')
        \\package() {{
        \\  cd "$pkgname"
        \\  mkdir -p "$pkgdir/usr/share/shelly"
        \\  cp source-marker "$pkgdir/usr/share/shelly/source-marker"
        \\}}
    , .{ remote_path, head, expected_checksum });
    defer allocator.free(content);
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    const source_cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "source-cache" });
    defer allocator.free(source_cache);
    fixture.builder.options.source_destination = source_cache;
    fixture.builder.options.sources_prepared = false;
    const cache_path = try std.fs.path.join(allocator, &.{ source_cache, "shelly-git" });
    defer allocator.free(cache_path);

    for (0..2) |_| {
        const artifacts = try fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        try testing.expectEqual(@as(usize, 1), artifacts.len);
        const shallow = try gitQuery(allocator, io, &.{ "git", "-C", cache_path, "rev-parse", "--is-shallow-repository" }, fixture.build_dir);
        defer allocator.free(shallow);
        try testing.expectEqualStrings("true", shallow);
        const pin = try gitQuery(allocator, io, &.{ "git", "-C", cache_path, "rev-parse", "--verify", "refs/heads/shelly-pin" }, fixture.build_dir);
        defer allocator.free(pin);
        try testing.expectEqualStrings(head, pin);
    }
    const marker = try fixture.temporary.dir.readFileAlloc(io, "src/shelly-git/source-marker", allocator, .unlimited);
    defer allocator.free(marker);
    try testing.expectEqualStrings("checked out\n", marker);
}

test "PackageBuilder history gate keeps full mirrors for git-reading lifecycles" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try createGitUpstream(allocator, io, remote.dir, remote_path);

    // pkgver() reads history: the gate must force a full mirror even though
    // the source is a pinned tag with SKIP sums.
    const pkgver_content = try std.fmt.allocPrint(allocator,
        \\pkgname=demo
        \\pkgver=0
        \\pkgrel=1
        \\arch=('any')
        \\source=('repo::git+file://{s}#tag=v1')
        \\sha256sums=('SKIP')
        \\pkgver() {{
        \\  cd repo
        \\  printf 'r%s.g%s' "$(git rev-list --count HEAD)" "$(git rev-parse --short=7 HEAD)"
        \\}}
        \\package() {{ :; }}
    , .{remote_path});
    defer allocator.free(pkgver_content);
    var pkgver_fixture = try Fixture.create(allocator, pkgver_content, null, null);
    defer pkgver_fixture.destroy();
    const pkgver_path = try setupChecksumUpdate(&pkgver_fixture, pkgver_content);
    defer allocator.free(pkgver_path);
    const pkgver_cache = try std.fs.path.join(allocator, &.{ pkgver_fixture.build_dir, "source-cache" });
    defer allocator.free(pkgver_cache);
    pkgver_fixture.builder.options.source_destination = pkgver_cache;
    var operation = pkgver_fixture.operation_context.begin(.{ .backend = .aur, .kind = .build });
    defer operation.finish(.success);
    var srcinfo: std.Io.Writer.Allocating = .init(allocator);
    defer srcinfo.deinit();
    try pkgver_fixture.builder.writeSrcinfoWithOperation(&operation, &srcinfo.writer);
    const short_head = try gitQuery(allocator, io, &.{ "git", "rev-parse", "--short=7", "HEAD" }, remote_path);
    defer allocator.free(short_head);
    const expected_version = try std.fmt.allocPrint(allocator, "pkgver = r1.g{s}\n", .{short_head});
    defer allocator.free(expected_version);
    try testing.expect(std.mem.indexOf(u8, srcinfo.written(), expected_version) != null);
    const pkgver_cache_path = try std.fs.path.join(allocator, &.{ pkgver_cache, "repo" });
    defer allocator.free(pkgver_cache_path);
    const pkgver_shallow = try gitQuery(allocator, io, &.{ "git", "-C", pkgver_cache_path, "rev-parse", "--is-shallow-repository" }, pkgver_fixture.build_dir);
    defer allocator.free(pkgver_shallow);
    try testing.expectEqualStrings("false", pkgver_shallow);

    // prepare() invokes git apply: the coarse v1 gate also forces full history.
    const apply_content = try std.fmt.allocPrint(allocator,
        \\pkgname=shelly-git
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('repo::git+file://{s}#tag=v1' 'fix.patch')
        \\sha256sums=('SKIP' 'SKIP')
        \\prepare() {{
        \\  cd repo
        \\  git apply "$srcdir/fix.patch"
        \\}}
        \\package() {{
        \\  mkdir -p "$pkgdir/usr/share/shelly"
        \\  cp repo/source-marker "$pkgdir/usr/share/shelly/source-marker"
        \\}}
    , .{remote_path});
    defer allocator.free(apply_content);
    var apply_fixture = try Fixture.create(allocator, apply_content, null, null);
    defer apply_fixture.destroy();
    try apply_fixture.temporary.dir.writeFile(io, .{
        .sub_path = "fix.patch",
        .data = "--- a/source-marker\n+++ b/source-marker\n@@ -1 +1 @@\n-checked out\n+patched\n",
    });
    const apply_cache = try std.fs.path.join(allocator, &.{ apply_fixture.build_dir, "source-cache" });
    defer allocator.free(apply_cache);
    apply_fixture.builder.options.source_destination = apply_cache;
    apply_fixture.builder.options.sources_prepared = false;
    const artifacts = try apply_fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    const apply_cache_path = try std.fs.path.join(allocator, &.{ apply_cache, "repo" });
    defer allocator.free(apply_cache_path);
    const apply_shallow = try gitQuery(allocator, io, &.{ "git", "-C", apply_cache_path, "rev-parse", "--is-shallow-repository" }, apply_fixture.build_dir);
    defer allocator.free(apply_shallow);
    try testing.expectEqualStrings("false", apply_shallow);
    const patched = try apply_fixture.temporary.dir.readFileAlloc(io, "pkg/shelly-git/usr/share/shelly/source-marker", allocator, .unlimited);
    defer allocator.free(patched);
    try testing.expectEqualStrings("patched\n", patched);
}

test "PackageBuilder never downgrades full mirrors and unshallows shallow caches for branch recipes" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try createGitUpstream(allocator, io, remote.dir, remote_path);
    const expected_checksum = try expectedGitArchiveHash(allocator, io, remote.dir, remote_path, "v1", std.crypto.hash.sha2.Sha256);
    const pinned_content = try std.fmt.allocPrint(allocator,
        \\pkgname=shelly-git
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('shelly-git::git+file://{s}#tag=v1')
        \\sha256sums=('{s}')
        \\package() {{
        \\  cd "$pkgname"
        \\  mkdir -p "$pkgdir/usr/share/shelly"
        \\  cp source-marker "$pkgdir/usr/share/shelly/source-marker"
        \\}}
    , .{ remote_path, expected_checksum });
    defer allocator.free(pinned_content);

    // A full mirror created with shallow_git=false stays full when a later
    // build allows shallow acquisition.
    var full_fixture = try Fixture.create(allocator, pinned_content, null, null);
    defer full_fixture.destroy();
    const full_cache = try std.fs.path.join(allocator, &.{ full_fixture.build_dir, "source-cache" });
    defer allocator.free(full_cache);
    full_fixture.builder.options.source_destination = full_cache;
    full_fixture.builder.options.sources_prepared = false;
    full_fixture.builder.shellybuild_config.build.shallow_git = false;
    const full_cache_path = try std.fs.path.join(allocator, &.{ full_cache, "shelly-git" });
    defer allocator.free(full_cache_path);
    for ([_]bool{ false, true }) |shallow_git| {
        full_fixture.builder.shellybuild_config.build.shallow_git = shallow_git;
        const artifacts = try full_fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
        const shallow = try gitQuery(allocator, io, &.{ "git", "-C", full_cache_path, "rev-parse", "--is-shallow-repository" }, full_fixture.build_dir);
        defer allocator.free(shallow);
        try testing.expectEqualStrings("false", shallow);
    }

    // A shallow cache shared with a branch recipe is unshallowed to full
    // history before the moving checkout.
    var shared = std.testing.tmpDir(.{});
    defer shared.cleanup();
    const shared_cache = try shared.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(shared_cache);
    var shallow_fixture = try Fixture.create(allocator, pinned_content, null, null);
    defer shallow_fixture.destroy();
    shallow_fixture.builder.options.source_destination = shared_cache;
    shallow_fixture.builder.options.sources_prepared = false;
    {
        const artifacts = try shallow_fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
    }
    const shared_cache_path = try std.fs.path.join(allocator, &.{ shared_cache, "shelly-git" });
    defer allocator.free(shared_cache_path);
    const before = try gitQuery(allocator, io, &.{ "git", "-C", shared_cache_path, "rev-parse", "--is-shallow-repository" }, shared_cache);
    defer allocator.free(before);
    try testing.expectEqualStrings("true", before);

    const branch_content = try std.fmt.allocPrint(allocator,
        \\pkgname=shelly-git
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('shelly-git::git+file://{s}#branch=main')
        \\sha256sums=('SKIP')
        \\package() {{
        \\  cd "$pkgname"
        \\  mkdir -p "$pkgdir/usr/share/shelly"
        \\  cp source-marker "$pkgdir/usr/share/shelly/source-marker"
        \\}}
    , .{remote_path});
    defer allocator.free(branch_content);
    var branch_fixture = try Fixture.create(allocator, branch_content, null, null);
    defer branch_fixture.destroy();
    branch_fixture.builder.options.source_destination = shared_cache;
    branch_fixture.builder.options.sources_prepared = false;
    {
        const artifacts = try branch_fixture.builder.BuildPackage();
        defer builder_mod.deinitArtifacts(allocator, artifacts);
    }
    const after = try gitQuery(allocator, io, &.{ "git", "-C", shared_cache_path, "rev-parse", "--is-shallow-repository" }, shared_cache);
    defer allocator.free(after);
    try testing.expectEqualStrings("false", after);
    const marker = try branch_fixture.temporary.dir.readFileAlloc(io, "src/shelly-git/source-marker", allocator, .unlimited);
    defer allocator.free(marker);
    try testing.expectEqualStrings("checked out\n", marker);
}

test "PackageBuilder shallow_git=false forces full mirrors for pinned sources" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try createGitUpstream(allocator, io, remote.dir, remote_path);
    const expected_checksum = try expectedGitArchiveHash(allocator, io, remote.dir, remote_path, "v1", std.crypto.hash.sha2.Sha256);
    const content = try std.fmt.allocPrint(allocator,
        \\pkgname=shelly-git
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('shelly-git::git+file://{s}#tag=v1')
        \\sha256sums=('{s}')
        \\package() {{
        \\  cd "$pkgname"
        \\  mkdir -p "$pkgdir/usr/share/shelly"
        \\  cp source-marker "$pkgdir/usr/share/shelly/source-marker"
        \\}}
    , .{ remote_path, expected_checksum });
    defer allocator.free(content);
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    const source_cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "source-cache" });
    defer allocator.free(source_cache);
    fixture.builder.options.source_destination = source_cache;
    fixture.builder.options.sources_prepared = false;
    fixture.builder.shellybuild_config.build.shallow_git = false;
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    const cache_path = try std.fs.path.join(allocator, &.{ source_cache, "shelly-git" });
    defer allocator.free(cache_path);
    const shallow = try gitQuery(allocator, io, &.{ "git", "-C", cache_path, "rev-parse", "--is-shallow-repository" }, fixture.build_dir);
    defer allocator.free(shallow);
    try testing.expectEqualStrings("false", shallow);
    const mode = try gitQuery(allocator, io, &.{ "git", "-C", cache_path, "config", "--get", "shelly.acquisitionMode" }, fixture.build_dir);
    defer allocator.free(mode);
    try testing.expectEqualStrings("full", mode);
}

test "PackageBuilder abbreviated commit pins fall back to full mirrors" {
    const allocator = testing.allocator;
    const io = testing.io;
    var remote = std.testing.tmpDir(.{});
    defer remote.cleanup();
    const remote_path = try remote.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(remote_path);
    try createGitUpstream(allocator, io, remote.dir, remote_path);
    const head = try gitQuery(allocator, io, &.{ "git", "rev-parse", "HEAD" }, remote_path);
    defer allocator.free(head);
    const expected_checksum = try expectedGitArchiveHash(allocator, io, remote.dir, remote_path, head, std.crypto.hash.sha2.Sha256);
    const content = try std.fmt.allocPrint(allocator,
        \\pkgname=shelly-git
        \\pkgver=1
        \\pkgrel=1
        \\arch=('any')
        \\source=('shelly-git::git+file://{s}#commit={s}')
        \\sha256sums=('{s}')
        \\package() {{
        \\  cd "$pkgname"
        \\  mkdir -p "$pkgdir/usr/share/shelly"
        \\  cp source-marker "$pkgdir/usr/share/shelly/source-marker"
        \\}}
    , .{ remote_path, head[0..7], expected_checksum });
    defer allocator.free(content);
    var fixture = try Fixture.create(allocator, content, null, null);
    defer fixture.destroy();
    const source_cache = try std.fs.path.join(allocator, &.{ fixture.build_dir, "source-cache" });
    defer allocator.free(source_cache);
    fixture.builder.options.source_destination = source_cache;
    fixture.builder.options.sources_prepared = false;
    const artifacts = try fixture.builder.BuildPackage();
    defer builder_mod.deinitArtifacts(allocator, artifacts);
    try testing.expectEqual(@as(usize, 1), artifacts.len);
    const cache_path = try std.fs.path.join(allocator, &.{ source_cache, "shelly-git" });
    defer allocator.free(cache_path);
    const shallow = try gitQuery(allocator, io, &.{ "git", "-C", cache_path, "rev-parse", "--is-shallow-repository" }, fixture.build_dir);
    defer allocator.free(shallow);
    try testing.expectEqualStrings("false", shallow);
    const marker = try fixture.temporary.dir.readFileAlloc(io, "src/shelly-git/source-marker", allocator, .unlimited);
    defer allocator.free(marker);
    try testing.expectEqualStrings("checked out\n", marker);
}
