const std = @import("std");
const worker_fixture = @import("worker_fixture");
const pm = @import("PackageManager");
const t = std.testing;

const Fixture = struct {
    temp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    options: pm.Manager.InitOptions,
    archive: []const u8,
    fn init(backend: pm.Manager.Backend) !Fixture {
        var temp = t.tmpDir(.{});
        errdefer temp.cleanup();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const io = t.io;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try a.dupe(u8, buffer[0..try temp.dir.realPath(io, &buffer)]);
        for ([_][]const u8{ "root", "db", "cache", "gpg", "hooks" }) |dir| try temp.dir.createDirPath(io, dir);
        try temp.dir.writeFile(io, .{ .sub_path = "pacman.conf", .data = "[options]\nArchitecture = auto\nSigLevel = Never\nLocalFileSigLevel = Never\n" });
        var file = try temp.dir.createFile(io, "fixture.pkg.tar", .{});
        defer file.close(io);
        var out: [4096]u8 = undefined;
        var writer = file.writer(io, &out);
        var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
        try tar.writeFileBytes(".PKGINFO", "pkgname = backend-fixture\npkgver = 1-1\npkgdesc = Native backend fixture\narch = any\nsize = 8\nprovides = fixture-provider=1\n", .{ .mode = 0o644 });
        try tar.writeFileBytes("usr/share/backend-fixture", "fixture\n", .{ .mode = 0o644 });
        try tar.finishPedantically();
        try writer.interface.flush();
        const archive_path = try std.fs.path.join(a, &.{ path, "fixture.pkg.tar" });
        const options: pm.Manager.InitOptions = .{
            .backend = backend,
            .worker_executable = try std.Io.Dir.cwd().realPathFileAlloc(t.io, worker_fixture.path, a),
            .config_path = try std.fs.path.join(a, &.{ path, "pacman.conf" }),
            .root_directory = try std.fs.path.join(a, &.{ path, "root" }),
            .database_path = try std.fs.path.join(a, &.{ path, "db" }),
            .cache_directory = try std.fs.path.join(a, &.{ path, "cache" }),
            .gpg_directory = try std.fs.path.join(a, &.{ path, "gpg" }),
            .log_file = try std.fs.path.join(a, &.{ path, "log" }),
            .root_hooks_only = true,
        };
        return .{ .temp = temp, .arena = arena, .archive = archive_path, .options = options };
    }
    fn deinit(self: *Fixture) void {
        self.temp.cleanup();
        self.arena.deinit();
    }
    fn manager(self: *Fixture) !*pm.Manager {
        return pm.Manager.init(t.allocator, t.environ, self.options);
    }
};

test "native backend explicit unavailable selection fails before opening configuration" {
    if (pm.Manager.libalpm_enabled) return;
    try t.expectError(error.BackendUnavailable, pm.Manager.init(t.allocator, t.environ, .{ .backend = .libalpm, .config_path = "/nonexistent/config" }));
}

test "native backend RLPM provisions pacman libalpm and transitive ABI providers in private roots" {
    const Requirement = struct {
        dependency: [:0]const u8,
        supplier: []const u8,
        provides: []const u8 = "",
    };
    for ([_]Requirement{
        .{ .dependency = "pacman", .supplier = "pacman" },
        .{ .dependency = "libalpm", .supplier = "libalpm" },
        .{ .dependency = "libalpm.so=16-64", .supplier = "alpm-runtime", .provides = "libalpm.so=16-64" },
        .{ .dependency = "lib:libalpm.so=16-64", .supplier = "alpm-runtime", .provides = "lib:libalpm.so=16-64" },
    }) |requirement| {
        var fixture = try Fixture.init(.rlpm);
        defer fixture.deinit();
        const a = fixture.arena.allocator();
        try addRepository(&fixture);
        {
            const file = try fixture.temp.dir.createFile(t.io, "db/sync/testing.db", .{});
            defer file.close(t.io);
            var buffer: [4096]u8 = undefined;
            var writer = file.writer(t.io, &buffer);
            var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
            const Package = struct {
                name: []const u8,
                dependency: []const u8 = "",
                provides: []const u8 = "",
            };
            for ([_]Package{
                .{ .name = "recipe", .dependency = "tool" },
                .{ .name = "tool", .dependency = requirement.dependency },
                .{ .name = requirement.supplier, .provides = requirement.provides },
            }) |package| {
                const filename = try std.fmt.allocPrint(a, "{s}-1-1-any.pkg.tar", .{package.name});
                const cache_path = try std.fs.path.join(a, &.{ "cache", filename });
                const payload_path = try std.fmt.allocPrint(a, "usr/share/{s}", .{package.name});
                {
                    const archive = try fixture.temp.dir.createFile(t.io, cache_path, .{});
                    defer archive.close(t.io);
                    var archive_buffer: [4096]u8 = undefined;
                    var archive_writer = archive.writer(t.io, &archive_buffer);
                    var archive_tar: std.tar.Writer = .{ .underlying_writer = &archive_writer.interface };
                    const dependency = if (package.dependency.len == 0) "" else try std.fmt.allocPrint(a, "depend = {s}\n", .{package.dependency});
                    const provides = if (package.provides.len == 0) "" else try std.fmt.allocPrint(a, "provides = {s}\n", .{package.provides});
                    const metadata = try std.fmt.allocPrint(a, "pkgname = {s}\npkgver = 1-1\narch = any\n{s}{s}", .{ package.name, dependency, provides });
                    try archive_tar.writeFileBytes(".PKGINFO", metadata, .{ .mode = 0o644 });
                    try archive_tar.writeFileBytes(payload_path, package.name, .{ .mode = 0o644 });
                    try archive_tar.finishPedantically();
                    try archive_writer.interface.flush();
                }
                const bytes = try fixture.temp.dir.readFileAlloc(t.io, cache_path, a, .limited(64 * 1024));
                var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
                const checksum = std.fmt.bytesToHex(digest, .lower);
                const desc_path = try std.fmt.allocPrint(a, "{s}-1-1/desc", .{package.name});
                const desc = try std.fmt.allocPrint(
                    a,
                    "%NAME%\n{s}\n\n%VERSION%\n1-1\n\n%ARCH%\nany\n\n%FILENAME%\n{s}\n\n" ++
                        "%CSIZE%\n{d}\n\n%SHA256SUM%\n{s}\n\n%DEPENDS%\n{s}\n\n%PROVIDES%\n{s}\n\n",
                    .{ package.name, filename, bytes.len, checksum, package.dependency, package.provides },
                );
                try tar.writeFileBytes(desc_path, desc, .{ .mode = 0o644 });
            }
            try tar.finishPedantically();
            try writer.interface.flush();
        }
        const manager = try fixture.manager();
        defer manager.deinit();
        var targets = [_][:0]const u8{"recipe"};
        try manager.install_packages(&targets, .{ .nohooks = true, .noscriptlet = true });
        try t.expectEqual(pm.Manager.Backend.rlpm, manager.backend());
        try t.expect(try manager.is_dependency_satisfied_by_installed_packages(requirement.dependency));
        const installed = try manager.get_installed_packages();
        defer pm.Manager.OwnedPackage.deinitSlice(t.allocator, installed);
        try t.expectEqual(@as(usize, 3), installed.len);
        for ([_][]const u8{ "recipe", "tool", requirement.supplier }) |name| {
            const path = try std.fmt.allocPrint(a, "root/usr/share/{s}", .{name});
            const payload = try fixture.temp.dir.readFileAlloc(t.io, path, a, .limited(64));
            try t.expectEqualStrings(name, payload);
        }
        try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "db/db.lck", .{}));
    }
}

test "native backend archive install query reason and removal in private roots" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        const manager = try fixture.manager();
        defer manager.deinit();
        try t.expectEqual(backend, manager.backend());
        var archive = try manager.load_archive(fixture.archive);
        defer archive.deinit(t.allocator);
        try t.expectEqualStrings("backend-fixture", archive.name_value);
        try manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true });
        var installed = (try manager.get_single_installed_package("backend-fixture")).?;
        defer installed.deinit(t.allocator);
        try t.expectEqualStrings("1-1", installed.version_value);
        try t.expect(try manager.is_dependency_satisfied_by_installed_packages("fixture-provider>=1"));
        try manager.update_package_reason("backend-fixture", .Dependency);
        try manager.refresh();
        var changed = (try manager.get_single_installed_package("backend-fixture")).?;
        defer changed.deinit(t.allocator);
        try t.expectEqual(pm.Manager.types.PackageReason.Dependency, changed.reason_value);
        const payload = try fixture.temp.dir.readFileAlloc(t.io, "root/usr/share/backend-fixture", t.allocator, .limited(64));
        defer t.allocator.free(payload);
        try t.expectEqualStrings("fixture\n", payload);
        var targets = [_][:0]const u8{"backend-fixture"};
        try manager.remove_packages_with_confirmation(&targets, .{ .nohooks = true, .noscriptlet = true }, true, .already_approved);
        try t.expect((try manager.get_single_installed_package("backend-fixture")) == null);
        try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "root/usr/share/backend-fixture", .{}));
    }
}

test "native backend missing backup members match libalpm and preserve unrelated files" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        {
            var file = try fixture.temp.dir.createFile(t.io, "fixture.pkg.tar", .{});
            defer file.close(t.io);
            var out: [4096]u8 = undefined;
            var writer = file.writer(t.io, &out);
            var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
            try tar.writeFileBytes(".PKGINFO", "pkgname = backend-fixture\npkgver = 1-1\narch = any\nbackup = etc/missing\nbackup = etc/present\n", .{ .mode = 0o644 });
            try tar.writeFileBytes("etc/present", "configuration", .{ .mode = 0o644 });
            try tar.finishPedantically();
            try writer.interface.flush();
        }
        try fixture.temp.dir.createDirPath(t.io, "root/etc");
        try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "root/etc/missing", .data = "unowned configuration" });
        const manager = try fixture.manager();
        defer manager.deinit();
        // Reinstallation must also leave the unrelated file alone.
        for (0..2) |_| {
            try manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true });
            const record = try fixture.temp.dir.readFileAlloc(t.io, "db/local/backend-fixture-1-1/files", t.allocator, .limited(4096));
            defer t.allocator.free(record);
            try t.expect(std.mem.indexOf(u8, record, "etc/missing\t(null)\n") != null);
            try t.expect(std.mem.indexOf(u8, record, "%FILES%\netc/present\n") != null);
        }
        var targets = [_][:0]const u8{"backend-fixture"};
        try manager.remove_packages_with_confirmation(&targets, .{ .nohooks = true, .noscriptlet = true }, true, .already_approved);
        const untouched = try fixture.temp.dir.readFileAlloc(t.io, "root/etc/missing", t.allocator, .limited(100));
        defer t.allocator.free(untouched);
        try t.expectEqualStrings("unowned configuration", untouched);
    }
}

test "native backend local install reports the configured database lock before completion" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (backend == .libalpm and !pm.Manager.libalpm_enabled) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        // Exercise both spaces and shell quotes in a non-default DBPath.
        const database_directory = "package's database";
        try fixture.temp.dir.createDirPath(t.io, database_directory);
        fixture.options.database_path = try std.fs.path.join(fixture.arena.allocator(), &.{
            std.fs.path.dirname(fixture.options.database_path.?).?, database_directory,
        });
        var context = pm.OperationContext.init(t.allocator, t.io);
        defer context.deinit();
        fixture.options.operation_context = &context;
        const expected = try pm.user_errors.databaseLocked(t.allocator, fixture.options.database_path.?);
        defer t.allocator.free(expected);
        const Capture = struct {
            expected: []const u8,
            failures: usize = 0,
            completions: usize = 0,
            detailed: bool = false,
            failure_before_completion: bool = false,
            failed: bool = false,

            fn event(data: ?*anyopaque, value: pm.OperationEvent) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                switch (value) {
                    .failure => |failure| {
                        self.failures += 1;
                        self.detailed = std.mem.indexOf(u8, failure.message, self.expected) != null;
                        self.failure_before_completion = self.completions == 0;
                    },
                    .completed => |completion| {
                        self.completions += 1;
                        self.failed = completion.status == .failed;
                    },
                    else => {},
                }
            }
        };
        var capture: Capture = .{ .expected = expected };
        const manager = try fixture.manager();
        defer manager.deinit();
        const subscription = try context.subscribe(.{ .function = Capture.event, .data = &capture });
        defer _ = context.unsubscribe(subscription);
        const lock_path = try std.fs.path.join(fixture.arena.allocator(), &.{ database_directory, "db.lck" });
        try fixture.temp.dir.writeFile(t.io, .{ .sub_path = lock_path, .data = "foreign lock" });

        try t.expectError(error.TransInitFailed, manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true }));

        try t.expectEqual(@as(usize, 1), capture.failures);
        try t.expect(capture.detailed);
        try t.expect(capture.failure_before_completion);
        try t.expectEqual(@as(usize, 1), capture.completions);
        try t.expect(capture.failed);
        const lock_contents = try fixture.temp.dir.readFileAlloc(t.io, lock_path, t.allocator, .limited(100));
        defer t.allocator.free(lock_contents);
        try t.expectEqualStrings("foreign lock", lock_contents);
    }
}

test "native backend switching reopens compatible state and respects the shared lock" {
    if (!pm.Manager.libalpm_enabled) return;
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |first| {
        var fixture = try Fixture.init(first);
        defer fixture.deinit();
        {
            const manager = try fixture.manager();
            defer manager.deinit();
            try manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true });
        }
        fixture.options.backend = if (first == .libalpm) .rlpm else .libalpm;
        const next = try fixture.manager();
        defer next.deinit();
        try t.expect(next.is_package_installed("backend-fixture"));
        try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "db/db.lck", .data = "" });
        try t.expectError(error.TransInitFailed, next.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true }));
        try fixture.temp.dir.deleteFile(t.io, "db/db.lck");
        var targets = [_][:0]const u8{"backend-fixture"};
        try next.remove_packages_with_confirmation(&targets, .{ .nohooks = true, .noscriptlet = true }, true, .already_approved);
    }
}

fn addRepository(fixture: *Fixture) !void {
    const io = t.io;
    try fixture.temp.dir.createDirPath(io, "db/sync");
    try fixture.temp.dir.writeFile(io, .{ .sub_path = "pacman.conf", .data = "[options]\nArchitecture = auto\nSigLevel = Never\nLocalFileSigLevel = Never\n[testing]\nSigLevel = Never\nUsage = All\nServer = https://invalid.example/$repo/os/$arch\nCacheServer = https://cache.example/$repo/$arch\n" });
    var file = try fixture.temp.dir.createFile(io, "db/sync/testing.db", .{});
    defer file.close(io);
    var out: [4096]u8 = undefined;
    var writer = file.writer(io, &out);
    var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
    for ([_][2][]const u8{
        .{ "backend-fixture-2-1/desc", "%NAME%\nbackend-fixture\n\n%VERSION%\n2-1\n\n%DESC%\nUpgrade fixture\n\n%ARCH%\nany\n\n%GROUPS%\ntools\n\n%ISIZE%\n8\n\n" },
        .{ "provider-3-1/desc", "%NAME%\nprovider\n\n%VERSION%\n3-1\n\n%DESC%\nProvider\n\n%ARCH%\nany\n\n%PROVIDES%\nneeded=3\n\n%GROUPS%\ntools\n\n" },
        .{ "needed-2-1/desc", "%NAME%\nneeded\n\n%VERSION%\n2-1\n\n%DESC%\nLiteral\n\n%ARCH%\nany\n\n%GROUPS%\ntools\n\n" },
    }) |entry| try tar.writeFileBytes(entry[0], entry[1], .{ .mode = 0o644 });
    try tar.finishPedantically();
    try writer.interface.flush();
}

test "native backend repository queries preserve priority groups versions and owned records" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        try addRepository(&fixture);
        const manager = try fixture.manager();
        defer manager.deinit();
        try manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true });
        const available = try manager.get_available_packages();
        defer pm.Manager.OwnedPackage.deinitSlice(t.allocator, available);
        try t.expectEqual(@as(usize, 3), available.len);
        const group = try manager.get_available_packages_from_group("tools");
        defer pm.Manager.OwnedPackage.deinitSlice(t.allocator, group);
        try t.expectEqual(@as(usize, 3), group.len);
        const literal = try manager.find_remote_satisfier_for_dependency_details("needed>=1");
        try t.expectEqualStrings("needed", literal.real_name);
        try t.expect(!literal.via_provides);
        const provider = try manager.find_remote_satisfier_for_dependency_details("needed>=3");
        try t.expectEqualStrings("provider", provider.real_name);
        try t.expect(provider.via_provides);
        const updates = try manager.get_updates_available();
        defer pm.Manager.OwnedPackageWithUpdate.deinitSlice(t.allocator, updates);
        try t.expectEqual(@as(usize, 1), updates.len);
        try t.expectEqualStrings("2-1", updates[0].new_package.version_value);
        try manager.refresh();
        try t.expectEqualStrings("1-1", updates[0].old_package.version_value);
        try t.expectEqualStrings("testing", updates[0].new_package.repository_value.?);
        try t.expectEqual(@as(usize, 1), manager.config.repositories.items[0].cache_servers.items.len);
    }
}

fn writeOriginRepositories(fixture: *Fixture) !void {
    const io = t.io;
    try fixture.temp.dir.createDirPath(io, "db/sync");
    try fixture.temp.dir.writeFile(io, .{ .sub_path = "pacman.conf", .data = "[options]\nArchitecture = auto\nSigLevel = Never\nLocalFileSigLevel = Never\n[first]\nSigLevel = Never\nUsage = All\nServer = https://invalid.example/$repo/os/$arch\n[second]\nSigLevel = Never\nUsage = All\nServer = https://invalid.example/$repo/os/$arch\n" });
    for ([_][2][]const u8{ .{ "first", "1-1" }, .{ "second", "2-1" } }) |repository| {
        const db_path = try std.fmt.allocPrint(fixture.arena.allocator(), "db/sync/{s}.db", .{repository[0]});
        var file = try fixture.temp.dir.createFile(io, db_path, .{});
        defer file.close(io);
        var out: [4096]u8 = undefined;
        var writer = file.writer(io, &out);
        var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
        const entry = try std.fmt.allocPrint(fixture.arena.allocator(), "backend-fixture-{s}/desc", .{repository[1]});
        const desc = try std.fmt.allocPrint(fixture.arena.allocator(), "%NAME%\nbackend-fixture\n\n%VERSION%\n{s}\n\n%DESC%\nOrigin fixture\n\n%ARCH%\nany\n\n", .{repository[1]});
        try tar.writeFileBytes(entry, desc, .{ .mode = 0o644 });
        try tar.finishPedantically();
        try writer.interface.flush();
    }
}

fn expectInstalledFrom(fixture: *Fixture, expected: ?[]const u8) !void {
    const manager = try fixture.manager();
    defer manager.deinit();
    const installed = try manager.get_installed_packages();
    defer pm.Manager.OwnedPackage.deinitSlice(t.allocator, installed);
    try t.expectEqual(@as(usize, 1), installed.len);
    try t.expect(installed[0].installed());
    try t.expectEqualStrings("local", installed[0].repository().?);
    if (expected) |value| try t.expectEqualStrings(value, installed[0].installed_from().?) else try t.expect(installed[0].installed_from() == null);
    var single = (try manager.get_single_installed_package("backend-fixture")).?;
    defer single.deinit(t.allocator);
    if (expected) |value| try t.expectEqualStrings(value, single.installed_from().?) else try t.expect(single.installed_from() == null);
    const available = try manager.get_available_packages();
    defer pm.Manager.OwnedPackage.deinitSlice(t.allocator, available);
    for (available) |package| {
        try t.expect(!package.installed());
        try t.expect(package.installed_from() == null);
    }
}

test "native backend reports the repository an installed package came from" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        {
            const manager = try fixture.manager();
            defer manager.deinit();
            try manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true });
        }
        // a file install records no origin, even with a matching version.
        try writeOriginRepositories(&fixture);
        try expectInstalledFrom(&fixture, null);
        if (backend == .libalpm and !pm.Manager.libalpm_records_installed_repository) continue;
        const desc_path = "db/local/backend-fixture-1-1/desc";
        const desc = try fixture.temp.dir.readFileAlloc(t.io, desc_path, fixture.arena.allocator(), .limited(1 << 16));
        const recorded = try std.fmt.allocPrint(fixture.arena.allocator(), "{s}%INSTALLED_DB%\nsecond\n\n", .{desc});
        try fixture.temp.dir.writeFile(t.io, .{ .sub_path = desc_path, .data = recorded });
        try expectInstalledFrom(&fixture, "second");
    }
}

test "native backend needed no-op and declined plan preserve state and release the lock" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        const manager = try fixture.manager();
        defer manager.deinit();
        try manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true });
        var context = pm.OperationContext.init(t.allocator, t.io);
        defer context.deinit();
        const Handler = struct {
            fn decline(_: ?*anyopaque, _: pm.operation.Question) pm.operation.QuestionResponse {
                return .declined;
            }
        };
        const Completion = struct {
            status: ?pm.operation.CompletionStatus = null,
            fn event(data: ?*anyopaque, value: pm.operation.Event) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (value == .completed) self.status = value.completed.status;
            }
        };
        var completion: Completion = .{};
        _ = try context.subscribe(.{ .function = Completion.event, .data = &completion });
        context.setQuestionHandler(.{ .function = Handler.decline });
        manager.setOperationContext(&context);
        defer manager.setOperationContext(null);
        try manager.install_local_packages(&.{fixture.archive}, .{ .needed = true, .nohooks = true, .noscriptlet = true });
        try t.expectEqual(pm.operation.CompletionStatus.success, completion.status.?);
        try t.expectError(error.NoPackageFound, manager.install_local_packages(&.{}, .{ .nohooks = true, .noscriptlet = true }));
        // Repository installs and removals ask for a prepared plan. A declined
        // removal keeps package state and frees the database lock.
        var targets = [_][:0]const u8{"backend-fixture"};
        try t.expectError(error.Cancelled, manager.remove_packages(&targets, .{ .nohooks = true, .noscriptlet = true }, true));
        try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "db/db.lck", .{}));
        manager.setOperationContext(null);
        try t.expect(manager.is_package_installed("backend-fixture"));
    }
}

test "native backend default changes apply only to subsequently initialized managers" {
    const previous = pm.Manager.defaultBackend();
    defer pm.Manager.setDefaultBackend(previous) catch unreachable;
    var fixture = try Fixture.init(.rlpm);
    defer fixture.deinit();
    const existing = try fixture.manager();
    defer existing.deinit();
    try pm.Manager.setDefaultBackend(pm.Manager.default_backend);
    try t.expectEqual(pm.Manager.Backend.rlpm, existing.backend());
    fixture.options.backend = null;
    const next = try fixture.manager();
    defer next.deinit();
    try t.expectEqual(pm.Manager.default_backend, next.backend());
}

test "native backend RLPM retains the owned worker executable across refresh" {
    var fixture = try Fixture.init(.rlpm);
    defer fixture.deinit();
    const manager = try fixture.manager();
    defer manager.deinit();
    try t.expectEqualStrings(fixture.options.worker_executable.?, manager.engine.?.rlpm.owner.options().worker_executable.?);
    try manager.refresh();
    try t.expectEqualStrings(fixture.options.worker_executable.?, manager.engine.?.rlpm.owner.options().worker_executable.?);
}

test "native backend RLPM preview copies metadata and rejects database aliases and writes" {
    var context = pm.OperationContext.init(t.allocator, t.io);
    defer context.deinit();
    var fixture = try Fixture.init(.rlpm);
    defer fixture.deinit();
    {
        const manager = try fixture.manager();
        defer manager.deinit();
        try manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true });
    }
    const preview = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.options.database_path.?, "../preview" });
    // The libalpm frontend leaves this link in its reusable update-check cache.
    // Switching to RLPM must replace the link without traversing/deleting it.
    try fixture.temp.dir.createDirPath(t.io, "preview");
    try fixture.temp.dir.symLink(t.io, "../db/local", "preview/local", .{ .is_directory = true });
    fixture.options.temp_root_path = preview;
    // Route the expected diagnostics below through the operation context; without one they go to stderr.
    fixture.options.operation_context = &context;
    {
        const manager = try fixture.manager();
        defer manager.deinit();
        try t.expect(manager.is_package_installed("backend-fixture"));
        try t.expectEqual(std.Io.File.Kind.directory, (try fixture.temp.dir.statFile(t.io, "preview/local", .{ .follow_symlinks = false })).kind);
        try t.expectError(error.CommitFailed, manager.install_local_packages(&.{fixture.archive}, .{}));
    }
    // Reopening also replaces an old snapshot safely.
    {
        const manager = try fixture.manager();
        defer manager.deinit();
        try t.expect(manager.is_package_installed("backend-fixture"));
    }
    try fixture.temp.dir.symLink(t.io, "db", "db-alias", .{ .is_directory = true });
    fixture.options.temp_root_path = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.options.database_path.?, "../db-alias" });
    try t.expectError(error.InvalidPreviewRoot, fixture.manager());
    // A link to a different directory is not the legacy libalpm cache entry.
    // Keep it and its target intact, and preserve the specific error.
    try fixture.temp.dir.createDirPath(t.io, "unrelated");
    try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "unrelated/keep", .data = "keep" });
    try fixture.temp.dir.createDirPath(t.io, "other-preview");
    try fixture.temp.dir.symLink(t.io, "../unrelated", "other-preview/local", .{ .is_directory = true });
    fixture.options.temp_root_path = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.options.database_path.?, "../other-preview" });
    try t.expectError(error.InvalidPreviewRoot, fixture.manager());
    try t.expectEqual(std.Io.File.Kind.sym_link, (try fixture.temp.dir.statFile(t.io, "other-preview/local", .{ .follow_symlinks = false })).kind);
    try fixture.temp.dir.access(t.io, "unrelated/keep", .{});
    fixture.options.temp_root_path = null;
    const manager = try fixture.manager();
    defer manager.deinit();
    try t.expect(manager.is_package_installed("backend-fixture"));
}

test "native backend RLPM preview refresh ignores a stale cache lock while the system lock still blocks" {
    var context = pm.OperationContext.init(t.allocator, t.io);
    defer context.deinit();
    var fixture = try Fixture.init(.rlpm);
    defer fixture.deinit();
    {
        const manager = try fixture.manager();
        defer manager.deinit();
        try manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true });
    }
    const preview = try std.fs.path.join(fixture.arena.allocator(), &.{ fixture.options.database_path.?, "../preview" });
    try fixture.temp.dir.createDirPath(t.io, "preview");
    try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "preview/db.lck", .data = "stale" });
    fixture.options.temp_root_path = preview;
    {
        const manager = try fixture.manager();
        defer manager.deinit();
        try manager.sync_for_update_check(true);
        // Reopening the owner must keep the preview no-lock behavior.
        try manager.refresh();
        try manager.sync_for_update_check(true);
        const lock = try fixture.temp.dir.readFileAlloc(t.io, "preview/db.lck", t.allocator, .limited(16));
        defer t.allocator.free(lock);
        try t.expectEqualStrings("stale", lock);
    }
    // A clean preview never gains a lock file.
    try fixture.temp.dir.deleteFile(t.io, "preview/db.lck");
    {
        const manager = try fixture.manager();
        defer manager.deinit();
        try manager.sync_for_update_check(true);
        try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "preview/db.lck", .{}));
    }
    // The system database keeps its pacman-style lock semantics.
    fixture.options.temp_root_path = null;
    try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "db/db.lck", .data = "" });
    // Route the expected diagnostics below through the operation context; without one they go to stderr.
    fixture.options.operation_context = &context;
    {
        const manager = try fixture.manager();
        defer manager.deinit();
        try t.expectError(error.SyncDbFailed, manager.sync_for_update_check(true));
        try fixture.temp.dir.access(t.io, "db/db.lck", .{});
    }
}

test "native backend RLPM sync reports repository causes through both event interfaces" {
    var fixture = try Fixture.init(.rlpm);
    defer fixture.deinit();
    try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "pacman.conf", .data = "[options]\nArchitecture = auto\nSigLevel = Never\n[unavailable]\nSigLevel = Never\n" });
    const manager = try fixture.manager();
    defer manager.deinit();
    var context = pm.OperationContext.init(t.allocator, t.io);
    defer context.deinit();
    const Capture = struct {
        cause: ?anyerror = null,
        repository_reported: bool = false,
        legacy_reported: bool = false,
        completion: ?pm.operation.CompletionStatus = null,
        fn event(data: ?*anyopaque, value: pm.operation.Event) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            switch (value) {
                .failure => |failure| {
                    self.cause = failure.err;
                    self.repository_reported = std.mem.indexOf(u8, failure.message, "unavailable") != null and
                        std.mem.indexOf(u8, failure.message, "NoServers") != null;
                },
                .completed => |completion| self.completion = completion.status,
                else => {},
            }
        }
        fn legacy(data: ?*anyopaque, value: pm.Manager.events.ErrorArgs) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.legacy_reported = std.mem.indexOf(u8, value.message, "unavailable") != null and
                std.mem.indexOf(u8, value.message, "NoServers") != null;
        }
    };
    var capture: Capture = .{};
    _ = try context.subscribe(.{ .function = Capture.event, .data = &capture });
    _ = try manager.dispatcher.addErrorHandler(.{ .function = Capture.legacy, .data = &capture });
    manager.setOperationContext(&context);
    defer manager.setOperationContext(null);
    try t.expectError(error.SyncDbFailed, manager.sync_for_update_check(true));
    try t.expectEqual(error.NoServers, capture.cause.?);
    try t.expect(capture.repository_reported and capture.legacy_reported);
    try t.expectEqual(pm.operation.CompletionStatus.failed, capture.completion.?);
    try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "db/db.lck", .{}));
}

test "native backend configuration maps extended options and rejects invalid parallelism" {
    const text = "[options]\nArchitecture = auto x86_64_v3\nCacheDir = /cache/first /cache/second\nCacheDir = /cache/third\nAssumeInstalled = virtual=2\nParallelDownloads = 7\nDownloadUser = nobody\nRestartPolicy = automatic\nDisableDownloadTimeout\nDisableSandboxFilesystem\nDisableSandboxSyscalls\nDisableSandboxNetwork\nNoUpgrade = etc/demo\nNoExtract = usr/share/skip/*\n[testing]\nUsage = Search Install\nCacheServer = https://cache.example/$repo/$arch\nServer = https://mirror.example/$repo/$arch\n";
    var config = try pm.Manager.configuration.Configuration.parse_string(t.allocator, t.io, text);
    defer config.deinitialize();
    try t.expectEqual(@as(usize, 3), config.cache_directories.items.len);
    try t.expectEqual(@as(usize, 2), config.architectures.items.len);
    try t.expectEqual(@as(?u8, 7), config.parallel_downloads);
    try t.expectEqualStrings("virtual=2", config.assume_installed.items[0]);
    try t.expectEqualStrings("nobody", config.sandbox_user.?);
    try t.expectEqual(pm.Manager.RestartPolicy.automatic, config.restart_policy);
    try t.expect(config.disable_download_timeout and config.disable_sandbox_filesystem and config.disable_sandbox_syscalls and config.disable_sandbox_network);
    try t.expectEqualStrings("etc/demo", config.no_upgrade.items[0]);
    try t.expectEqualStrings("usr/share/skip/*", config.no_extract.items[0]);
    try t.expectEqual(@as(u32, 6), config.repositories.items[0].usage);
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var context = pm.OperationContext.init(t.allocator, t.io);
        defer context.deinit();
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        // Route expected diagnostics through the operation context; without one they go to stderr.
        fixture.options.operation_context = &context;
        for ([_][]const u8{ "0", "256", "bad" }) |invalid| {
            const contents = try std.fmt.allocPrint(t.allocator, "[options]\nParallelDownloads = {s}\n", .{invalid});
            defer t.allocator.free(contents);
            try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "pacman.conf", .data = contents });
            try t.expectError(error.ConfigParseFailed, fixture.manager());
        }
    }
}

test "native backend cancelled operations fail without switching or writing a lock" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        const manager = try fixture.manager();
        defer manager.deinit();
        var context = pm.OperationContext.init(t.allocator, t.io);
        defer context.deinit();
        manager.setOperationContext(&context);
        defer manager.setOperationContext(null);
        context.cancel();
        try t.expectError(error.Cancelled, manager.install_local_packages(&.{fixture.archive}, .{}));
        try t.expectEqual(backend, manager.backend());
        try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "db/db.lck", .{}));
    }
}

test "native backend auto architecture and default hook paths survive refresh" {
    var expected: ?[][:0]const u8 = null;
    defer if (expected) |names| {
        for (names) |name| t.allocator.free(name);
        t.allocator.free(names);
    };
    for ([_]pm.Manager.Backend{ .rlpm, .libalpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        fixture.options.root_hooks_only = false;
        const manager = try fixture.manager();
        defer manager.deinit();
        try manager.refresh();
        const names = try manager.get_allowed_architecture();
        if (expected) |prior| {
            defer {
                for (names) |name| t.allocator.free(name);
                t.allocator.free(names);
            }
            try t.expectEqual(prior.len, names.len);
            for (prior, names) |left, right| try t.expectEqualStrings(left, right);
        } else expected = names;
        if (backend == .rlpm) {
            const hooks = manager.engine.?.rlpm.owner.configuration.hook_directories.?;
            const system = pm.paths.system_hooks;
            try t.expectEqualStrings(system, std.mem.trimEnd(u8, hooks[0], "/"));
            try t.expect(hooks.len >= 2);
        }
    }
}

test "native backend forwards original transaction failures to bootstrap handlers without duplicating operation errors" {
    for ([_]bool{ false, true }) |with_context| {
        var fixture = try Fixture.init(.rlpm);
        defer fixture.deinit();
        {
            var file = try fixture.temp.dir.createFile(t.io, "fixture.pkg.tar", .{});
            defer file.close(t.io);
            var buffer: [4096]u8 = undefined;
            var writer = file.writer(t.io, &buffer);
            var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
            try tar.writeFileBytes(".PKGINFO", "pkgname = bootstrap-fixture\npkgver = 1-1\narch = any\n", .{ .mode = 0o644 });
            try tar.writeFileBytes(".MTREE", "#mtree\n./missing type=file\n", .{ .mode = 0o644 });
            try tar.writeFileBytes("present", "payload", .{ .mode = 0o644 });
            try tar.finishPedantically();
            try writer.interface.flush();
        }
        var context = pm.OperationContext.init(t.allocator, t.io);
        defer context.deinit();
        if (with_context) fixture.options.operation_context = &context;
        const manager = try fixture.manager();
        defer manager.deinit();
        const Capture = struct {
            messages: usize = 0,
            original: bool = false,
            package: bool = false,
            path: bool = false,
            failures: usize = 0,
            fn errorMessage(data: ?*anyopaque, value: pm.Manager.events.ErrorArgs) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                self.messages += 1;
                self.original = std.mem.indexOf(u8, value.message, "ArchiveInventoryMismatch") != null;
                self.package = std.mem.indexOf(u8, value.message, "bootstrap-fixture") != null;
                self.path = std.mem.indexOf(u8, value.message, "Path: missing") != null;
            }
            fn event(data: ?*anyopaque, value: pm.OperationEvent) void {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (value == .failure) self.failures += 1;
            }
        };
        var capture: Capture = .{};
        _ = try manager.dispatcher.addErrorHandler(.{ .function = Capture.errorMessage, .data = &capture });
        _ = try context.subscribe(.{ .function = Capture.event, .data = &capture });
        try t.expectError(error.CommitFailed, manager.install_local_packages(&.{fixture.archive}, .{}));
        try t.expectEqual(@as(usize, 1), capture.messages);
        try t.expect(capture.original and capture.package and capture.path);
        try t.expectEqual(@as(usize, if (with_context) 1 else 0), capture.failures);
    }
}

test "native backend output observers receive preparation and transaction progress without changing standalone behavior" {
    var fixture = try Fixture.init(.rlpm);
    defer fixture.deinit();
    const manager = try fixture.manager();
    defer manager.deinit();
    const Capture = struct {
        checking_databases: bool = false,
        checking_archives: bool = false,
        internal_status_seen: bool = false,
        package_started: bool = false,
        progress: bool = false,
        completions: usize = 0,
        events: usize = 0,
        fn event(data: ?*anyopaque, value: pm.OperationEvent) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.events += 1;
            switch (value) {
                .status => |status| {
                    if (std.mem.startsWith(u8, status.message, "Checking package databases")) self.checking_databases = true;
                    if (std.mem.eql(u8, status.code orelse "", "rlpm.lifecycle")) self.internal_status_seen = true;
                    if (std.mem.startsWith(u8, status.message, "Checking package archive (1/1): backend-fixture")) self.checking_archives = true;
                    if (status.package_name) |name| {
                        if (std.mem.eql(u8, name, "backend-fixture")) self.package_started = self.checking_archives;
                    }
                },
                .progress => |progress| {
                    if (progress.update.stage) |stage| if (std.mem.eql(u8, stage, "transaction")) {
                        self.progress = true;
                    };
                },
                .completed => self.completions += 1,
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    const handler = try manager.dispatcher.addOperationHandler(.{ .function = Capture.event, .data = &capture });
    try manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true });
    try t.expect(!capture.checking_databases and !capture.internal_status_seen);
    try t.expect(capture.checking_archives and capture.package_started and capture.progress);
    try t.expectEqual(@as(usize, 1), capture.completions);
    try manager.sync(false);
    try t.expectEqual(@as(usize, 2), capture.completions);
    manager.dispatcher.removeOperationHandler(handler);
    const previous_events = capture.events;
    try manager.install_local_packages(&.{fixture.archive}, .{ .needed = true, .nohooks = true, .noscriptlet = true });
    try t.expectEqual(previous_events, capture.events);
}

test "native backend hook replacements and API overrides remain authoritative after refresh" {
    for ([_]pm.Manager.Backend{ .rlpm, .libalpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        fixture.options.root_hooks_only = false;
        try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "pacman.conf", .data = "[options]\nArchitecture = auto\nSigLevel = Never\nHookDirMode = Replace\nHookDir = /custom/system /custom/admin\n" });
        const configured = [_][]const u8{ "/custom/system", "/custom/admin" };
        const overridden = [_][]const u8{"/api/hooks"};
        for ([_]?[]const []const u8{ null, &overridden, &.{} }) |override| {
            fixture.options.hook_directories = override;
            const manager = try fixture.manager();
            defer manager.deinit();
            const expected = override orelse &configured;
            for (0..2) |iteration| {
                if (iteration == 1) try manager.refresh();
                try t.expectEqual(expected.len, manager.config.hook_directory.items.len);
                for (expected, manager.config.hook_directory.items) |left, right| try t.expectEqualStrings(left, right);
                if (backend == .rlpm) {
                    const actual = manager.engine.?.rlpm.owner.configuration.hook_directories.?;
                    try t.expectEqual(expected.len, actual.len);
                    for (expected, actual) |left, right| try t.expectEqualStrings(left, std.mem.trimEnd(u8, right, "/"));
                }
            }
        }
    }
}

fn addBuildPlanRepository(fixture: *Fixture, scenario: struct { missing: bool = false, hashless: bool = false, conflict: bool = false }) !void {
    const a = fixture.arena.allocator();
    const io = t.io;
    try fixture.temp.dir.createDirPath(io, "db/sync");
    try fixture.temp.dir.createDirPath(io, "mirror");
    const directory = try fixture.temp.dir.realPathFileAlloc(io, ".", a);
    try fixture.temp.dir.writeFile(io, .{ .sub_path = "pacman.conf", .data = try std.fmt.allocPrint(a, "[options]\nArchitecture = auto\nSigLevel = Never\nLocalFileSigLevel = Never\n[testing]\nServer = file://{s}/mirror\n", .{directory}) });
    var file = try fixture.temp.dir.createFile(io, "db/sync/testing.db", .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
    for ([_]struct { name: []const u8, depends: []const u8 = "", provides: []const u8 = "" }{
        .{ .name = "recipe-tool", .depends = if (scenario.missing) "absent-library>=2" else "libxtables.so=12-64" },
        .{ .name = "iptables", .depends = "runtime-library>=1", .provides = "libxtables.so=12-64" },
        .{ .name = "iptables-legacy", .depends = "runtime-library>=1", .provides = "libxtables.so=12-64" },
        .{ .name = "runtime-library" },
    }) |package| {
        const filename = try std.fmt.allocPrint(a, "{s}-1-1-any.pkg.tar", .{package.name});
        const cache_path = try std.fs.path.join(a, &.{ "cache", filename });
        {
            const archive = try fixture.temp.dir.createFile(io, cache_path, .{});
            defer archive.close(io);
            var archive_buffer: [4096]u8 = undefined;
            var archive_writer = archive.writer(io, &archive_buffer);
            var archive_tar: std.tar.Writer = .{ .underlying_writer = &archive_writer.interface };
            const dependency = if (package.depends.len == 0) "" else try std.fmt.allocPrint(a, "depend = {s}\n", .{package.depends});
            const provides = if (package.provides.len == 0) "" else try std.fmt.allocPrint(a, "provides = {s}\n", .{package.provides});
            const metadata = try std.fmt.allocPrint(a, "pkgname = {s}\npkgver = 1-1\narch = any\n{s}{s}", .{ package.name, dependency, provides });
            try archive_tar.writeFileBytes(".PKGINFO", metadata, .{ .mode = 0o644 });
            try archive_tar.writeFileBytes(try std.fmt.allocPrint(a, "usr/share/{s}", .{package.name}), package.name, .{ .mode = 0o644 });
            try archive_tar.finishPedantically();
            try archive_writer.interface.flush();
        }
        const bytes = try fixture.temp.dir.readFileAlloc(io, cache_path, a, .limited(64 * 1024));
        try fixture.temp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ "mirror", filename }), .data = bytes });
        const checksum = if (scenario.hashless) "" else try pm.Manager.build_plan.hashBytes(a, bytes);
        const conflicts = if (scenario.conflict and std.mem.eql(u8, package.name, "iptables")) "iptables-legacy" else "";
        const desc = try std.fmt.allocPrint(a, "%NAME%\n{s}\n\n%VERSION%\n1-1\n\n%ARCH%\nany\n\n%FILENAME%\n{s}\n\n%CSIZE%\n{d}\n\n%SHA256SUM%\n{s}\n\n%DEPENDS%\n{s}\n\n%PROVIDES%\n{s}\n\n%CONFLICTS%\n{s}\n\n", .{ package.name, filename, bytes.len, checksum, package.depends, package.provides, conflicts });
        try tar.writeFileBytes(try std.fmt.allocPrint(a, "{s}-1-1/desc", .{package.name}), desc, .{ .mode = 0o644 });
    }
    try tar.finishPedantically();
    try writer.interface.flush();
}

fn resolveBuildPlan(fixture: *Fixture, manager: *pm.Manager, requirements: []const pm.Manager.build_plan.Requirement) !pm.Manager.build_plan.Plan {
    const a = fixture.arena.allocator();
    return pm.Manager.build_plan.resolve(a, t.io, manager, .{
        .reviewDigest = "abababababababababababababababababababababababababababababababab",
        .configurationDigest = try pm.Manager.build_plan.configurationDigest(a, manager.config),
        .buildPolicyDigest = "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd",
        .backend = @tagName(manager.backend()),
        .bootstrapProfile = "test",
        .architectures = &.{"x86_64"},
        .check = true,
        .repositories = &.{},
        .requirements = requirements,
    });
}

test "dependency plan uses native closure and pins provisioning on both backends" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        try addBuildPlanRepository(&fixture, .{});
        const manager = try fixture.manager();
        defer manager.deinit();
        const a = fixture.arena.allocator();
        const plan = try resolveBuildPlan(&fixture, manager, &.{.{ .requirement = "recipe-tool", .role = .build }});
        try plan.validate(a);
        try t.expectEqual(@as(usize, 3), plan.packages.len);
        const installed_before = try manager.get_installed_packages();
        defer pm.Manager.OwnedPackage.deinitSlice(t.allocator, installed_before);
        try t.expectEqual(@as(usize, 0), installed_before.len);
        try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "db/db.lck", .{}));
        try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "root/usr/share/recipe-tool", .{}));
        var saw_provider = false;
        for (plan.relationships) |edge| if (std.mem.eql(u8, edge.requirement, "libxtables.so=12-64")) {
            try t.expect(edge.viaProvides);
            try t.expect(edge.provider != null);
            saw_provider = true;
        };
        try t.expect(saw_provider);
        const encoded = try std.json.Stringify.valueAlloc(a, plan, .{});
        var decoded = try std.json.parseFromSlice(pm.Manager.build_plan.Plan, a, encoded, .{});
        defer decoded.deinit();
        try decoded.value.validate(a);
        const again = try resolveBuildPlan(&fixture, manager, plan.requirements);
        try t.expectEqualStrings(plan.planDigest, again.planDigest);
        const targets = try a.alloc([:0]const u8, plan.packages.len);
        for (plan.packages, targets) |package, *target| target.* = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ package.repository, package.name }, 0);
        const altered = try a.dupe(pm.Manager.build_transaction.Package, plan.packages);
        altered[0].sha256 = "0000000000000000000000000000000000000000000000000000000000000000";
        try t.expectError(error.DependencyPlanMismatch, manager.install_build_packages(targets, altered));
        try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "root/usr/share/recipe-tool", .{}));
        try manager.install_build_packages(targets, plan.packages);
        const installed = try manager.get_installed_packages();
        defer pm.Manager.OwnedPackage.deinitSlice(t.allocator, installed);
        try t.expectEqual(plan.packages.len, installed.len);
        for (plan.packages) |package| {
            var actual = (try manager.get_single_installed_package(try a.dupeSentinel(u8, package.name, 0))).?;
            defer actual.deinit(t.allocator);
            try t.expectEqualStrings(package.version, actual.version_value);
        }
    }
}

test "dependency plan reports missing transitive requirements and cannot be consumed" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        try addBuildPlanRepository(&fixture, .{ .missing = true });
        const manager = try fixture.manager();
        defer manager.deinit();
        const plan = try resolveBuildPlan(&fixture, manager, &.{.{ .requirement = "recipe-tool", .role = .build }});
        try t.expect(!plan.complete);
        try t.expect(plan.unresolved.len != 0);
        try t.expectEqualStrings("absent-library>=2", plan.unresolved[0].requirement);
        try t.expectEqualStrings("recipe-tool", plan.unresolved[0].requiredBy);
        try t.expectError(error.IncompleteDependencyPlan, plan.validate(fixture.arena.allocator()));
        const direct = try resolveBuildPlan(&fixture, manager, &.{.{ .requirement = "not-a-known-aur-package>=3", .role = .check }});
        try t.expectEqualStrings("not_in_repositories", direct.unresolved[0].code);
    }
}

test "dependency plan rejects altered digests missing hashes and changed archives" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        try addBuildPlanRepository(&fixture, .{});
        const manager = try fixture.manager();
        defer manager.deinit();
        const a = fixture.arena.allocator();
        const plan = try resolveBuildPlan(&fixture, manager, &.{.{ .requirement = "recipe-tool", .role = .build }});
        var tampered = plan;
        tampered.check = false;
        try t.expectError(error.DependencyPlanMismatch, tampered.validate(a));
        tampered = plan;
        const packages = try a.dupe(pm.Manager.build_transaction.Package, plan.packages);
        packages[0].sha256 = null;
        tampered.packages = packages;
        tampered.planDigest = try tampered.digest(a);
        try t.expectError(error.MissingArtifactHash, tampered.validate(a));
        tampered = plan;
        tampered.schemaVersion = 99;
        try t.expectError(error.UnsupportedDependencyPlan, tampered.validate(a));
        const targets = try a.alloc([:0]const u8, plan.packages.len);
        for (plan.packages, targets) |package, *target| target.* = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ package.repository, package.name }, 0);
        // Both a cached archive and a fresh mirror response must match metadata.
        // Corrupt both so neither backend can recover by trying the other source.
        for ([_][]const u8{ "cache", "mirror" }) |directory| {
            try fixture.temp.dir.writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ directory, plan.packages[0].filename }), .data = "corrupt archive" });
        }
        if (manager.install_build_packages(targets, plan.packages)) |_| {
            return error.CorruptArchiveWasInstalled;
        } else |_| {}
        const installed = try manager.get_installed_packages();
        defer pm.Manager.OwnedPackage.deinitSlice(t.allocator, installed);
        try t.expectEqual(@as(usize, 0), installed.len);
    }
}

test "dependency plan rejects conflicting providers and hashless repository metadata" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        for ([_]bool{ false, true }) |hashless| {
            var fixture = try Fixture.init(backend);
            defer fixture.deinit();
            try addBuildPlanRepository(&fixture, .{ .hashless = hashless, .conflict = !hashless });
            const manager = try fixture.manager();
            defer manager.deinit();
            const requirements: []const pm.Manager.build_plan.Requirement = if (hashless)
                &.{.{ .requirement = "recipe-tool", .role = .build }}
            else
                &.{ .{ .requirement = "iptables", .role = .bootstrap }, .{ .requirement = "iptables-legacy", .role = .build } };
            const plan = try resolveBuildPlan(&fixture, manager, requirements);
            try t.expect(!plan.complete);
            try t.expect(plan.unresolved.len != 0);
            if (hashless) try t.expectEqualStrings("missing_artifact_sha256", plan.unresolved[0].code);
        }
    }
}

test "dependency plan captures source configuration before private path overrides" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        const a = fixture.arena.allocator();
        var config = try pm.Manager.configuration.Configuration.parseStrict(a, t.io, fixture.options.config_path.?);
        defer config.deinitialize();
        const original = try pm.Manager.build_plan.configurationDigest(a, &config);
        var captured: [64]u8 = undefined;
        fixture.options.configuration_digest = &captured;
        const manager = try fixture.manager();
        defer manager.deinit();
        try t.expectEqualStrings(original, &captured);
        try t.expect(!std.mem.eql(u8, original, try pm.Manager.build_plan.configurationDigest(a, manager.config)));
    }
}

test "migration archive declarations are previewed before confirmation and libalpm rejects them" {
    for ([_]pm.Manager.Backend{ .rlpm, .libalpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        {
            const file = try fixture.temp.dir.createFile(t.io, "fixture.pkg.tar", .{});
            defer file.close(t.io);
            var buffer: [4096]u8 = undefined;
            var writer = file.writer(t.io, &buffer);
            var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
            try tar.writeFileBytes(".PKGINFO", "pkgname = backend-fixture\npkgver = 1-1\narch = any\nxdata = shelly.migration.v1={\"path\":\"etc/installer.conf\",\"from\":\"unowned\",\"backup\":true}\n", .{ .mode = 0o644 });
            try tar.finishPedantically();
            try writer.interface.flush();
        }
        try fixture.temp.dir.createDirPath(t.io, "root/etc");
        try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "root/etc/installer.conf", .data = "local settings" });
        const manager = try fixture.manager();
        defer manager.deinit();
        if (backend == .libalpm) {
            try t.expectError(error.MigrationRequiresRlpm, manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true }));
            continue;
        }
        const Capture = struct {
            seen: bool = false,
            allow: bool = false,
            fn answer(data: ?*anyopaque, question: pm.operation.Question) pm.operation.QuestionResponse {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (question.transaction_plan) |plan| {
                    self.seen = plan.migrations.len == 1 and
                        std.mem.eql(u8, plan.migrations[0].path, "etc/installer.conf") and
                        std.mem.eql(u8, plan.migrations[0].origin, "declared") and
                        std.mem.eql(u8, plan.migrations[0].destination, "backend-fixture") and
                        plan.migrations[0].source == null;
                    return if (self.allow) .accepted else .declined;
                }
                return .accepted;
            }
        };
        var capture: Capture = .{};
        var context = pm.OperationContext.init(t.allocator, t.io);
        defer context.deinit();
        context.setQuestionHandler(.{ .function = Capture.answer, .data = &capture });
        manager.setOperationContext(&context);
        defer manager.setOperationContext(null);
        try t.expectError(error.Cancelled, manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true }));
        try t.expect(capture.seen);
        const local = try fixture.temp.dir.readFileAlloc(t.io, "root/etc/installer.conf", t.allocator, .limited(100));
        defer t.allocator.free(local);
        try t.expectEqualStrings("local settings", local);
    }
}

test "migration repository dependency uses archive declarations absent from repository metadata" {
    var fixture = try Fixture.init(.rlpm);
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    try fixture.temp.dir.createDirPath(t.io, "db/sync");
    try fixture.temp.dir.createDirPath(t.io, "root/etc");
    try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "root/etc/installer.conf", .data = "local settings" });
    try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "pacman.conf", .data = "[options]\nArchitecture = auto\nSigLevel = Never\nAutoMigrateUnowned = false\n[testing]\nServer = https://invalid.example\n" });
    const file = try fixture.temp.dir.createFile(t.io, "db/sync/testing.db", .{});
    defer file.close(t.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(t.io, &buffer);
    var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
    for ([_][]const u8{ "migration-app", "migration-dependency" }) |name| {
        const filename = try std.fmt.allocPrint(a, "{s}-1-1-any.pkg.tar", .{name});
        const archive_path = try std.fs.path.join(a, &.{ "cache", filename });
        const dependency = std.mem.eql(u8, name, "migration-dependency");
        {
            const archive = try fixture.temp.dir.createFile(t.io, archive_path, .{});
            defer archive.close(t.io);
            var archive_buffer: [4096]u8 = undefined;
            var archive_writer = archive.writer(t.io, &archive_buffer);
            var archive_tar: std.tar.Writer = .{ .underlying_writer = &archive_writer.interface };
            const extra = if (dependency) "xdata = shelly.migration.v1={\"path\":\"etc/installer.conf\",\"from\":\"unowned\"}\n" else "depend = migration-dependency\n";
            try archive_tar.writeFileBytes(".PKGINFO", try std.fmt.allocPrint(a, "pkgname = {s}\npkgver = 1-1\narch = any\n{s}", .{ name, extra }), .{ .mode = 0o644 });
            try archive_tar.finishPedantically();
            try archive_writer.interface.flush();
        }
        const bytes = try fixture.temp.dir.readFileAlloc(t.io, archive_path, a, .limited(65536));
        const checksum = try pm.Manager.build_plan.hashBytes(a, bytes);
        const desc = try std.fmt.allocPrint(a, "%NAME%\n{s}\n\n%VERSION%\n1-1\n\n%ARCH%\nany\n\n%FILENAME%\n{s}\n\n%CSIZE%\n{d}\n\n%SHA256SUM%\n{s}\n\n%DEPENDS%\n{s}\n\n", .{ name, filename, bytes.len, checksum, if (dependency) "" else "migration-dependency" });
        try tar.writeFileBytes(try std.fmt.allocPrint(a, "{s}-1-1/desc", .{name}), desc, .{ .mode = 0o644 });
    }
    try tar.finishPedantically();
    try writer.interface.flush();
    const manager = try fixture.manager();
    defer manager.deinit();
    var targets = [_][:0]const u8{"migration-app"};
    try manager.install_packages(&targets, .{ .nohooks = true, .noscriptlet = true });
    const record = try fixture.temp.dir.readFileAlloc(t.io, "db/local/migration-dependency-1-1/files", a, .limited(4096));
    try t.expect(std.mem.indexOf(u8, record, "%RLPM_ADOPTED%\netc/installer.conf\n") != null);
}

const UpgradePackage = struct {
    name: []const u8,
    version: []const u8,
    depends: []const u8 = "",
    provides: []const u8 = "",
};

fn upgradeArchive(fixture: *Fixture, package: UpgradePackage) ![]const u8 {
    const a = fixture.arena.allocator();
    const filename = try std.fmt.allocPrint(a, "{s}-{s}-any.pkg.tar", .{ package.name, package.version });
    const path = try std.fs.path.join(a, &.{ "cache", filename });
    const file = try fixture.temp.dir.createFile(t.io, path, .{});
    defer file.close(t.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(t.io, &buffer);
    var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
    const depends = if (package.depends.len == 0) "" else try std.fmt.allocPrint(a, "depend = {s}\n", .{package.depends});
    const provides = if (package.provides.len == 0) "" else try std.fmt.allocPrint(a, "provides = {s}\n", .{package.provides});
    try tar.writeFileBytes(".PKGINFO", try std.fmt.allocPrint(a, "pkgname = {s}\npkgver = {s}\npkgdesc = Upgrade regression fixture\narch = any\nsize = 4\n{s}{s}", .{ package.name, package.version, depends, provides }), .{ .mode = 0o644 });
    try tar.writeFileBytes(try std.fmt.allocPrint(a, "usr/share/{s}", .{package.name}), package.version, .{ .mode = 0o644 });
    try tar.finishPedantically();
    try writer.interface.flush();
    return path;
}

fn upgradeRepository(fixture: *Fixture, repository: []const u8, packages: []const UpgradePackage) !void {
    const a = fixture.arena.allocator();
    const file = try fixture.temp.dir.createFile(t.io, try std.fmt.allocPrint(a, "mirror/{s}.db", .{repository}), .{});
    defer file.close(t.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(t.io, &buffer);
    var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
    for (packages) |package| {
        const path = try upgradeArchive(fixture, package);
        const filename = std.fs.path.basename(path);
        const bytes = try fixture.temp.dir.readFileAlloc(t.io, path, a, .limited(64 * 1024));
        try fixture.temp.dir.writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ "mirror", filename }), .data = bytes });
        const checksum = try pm.Manager.build_plan.hashBytes(a, bytes);
        const desc = try std.fmt.allocPrint(a, "%NAME%\n{s}\n\n%VERSION%\n{s}\n\n%ARCH%\nany\n\n%FILENAME%\n{s}\n\n%CSIZE%\n{d}\n\n%ISIZE%\n4\n\n%SHA256SUM%\n{s}\n\n%DEPENDS%\n{s}\n\n%PROVIDES%\n{s}\n\n", .{ package.name, package.version, filename, bytes.len, checksum, package.depends, package.provides });
        try tar.writeFileBytes(try std.fmt.allocPrint(a, "{s}-{s}/desc", .{ package.name, package.version }), desc, .{ .mode = 0o644 });
    }
    try tar.finishPedantically();
    try writer.interface.flush();
}

const old_upgrade_packages = [_]UpgradePackage{
    .{ .name = "filezilla", .version = "1-1", .depends = "libfilezilla.so=59-64" },
    .{ .name = "libfilezilla", .version = "1-1", .provides = "libfilezilla.so=59-64" },
    .{ .name = "unrelated", .version = "1-1" },
};
const upgrade_flags: pm.Manager.TransFlag = .{ .nohooks = true, .noscriptlet = true };

fn setupUpgrade(fixture: *Fixture, updates: bool) !*pm.Manager {
    const a = fixture.arena.allocator();
    try fixture.temp.dir.createDirPath(t.io, "mirror");
    const directory = try fixture.temp.dir.realPathFileAlloc(t.io, ".", a);
    try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "pacman.conf", .data = try std.fmt.allocPrint(
        a,
        "[options]\nArchitecture = auto\nSigLevel = Never\nLocalFileSigLevel = Never\n" ++
            "[preferred]\nServer = file://{s}/mirror\n[extra-testing]\nServer = file://{s}/mirror\n",
        .{ directory, directory },
    ) });
    // The higher-priority repository masks the rebuilt application, but not
    // the library upgrade. An explicit repository target must override it.
    try upgradeRepository(fixture, "preferred", old_upgrade_packages[0..1]);
    try upgradeRepository(fixture, "extra-testing", &.{
        .{ .name = "filezilla", .version = if (updates) "2-1" else "1-1", .depends = if (updates) "libfilezilla.so=64-64" else "libfilezilla.so=59-64" },
        .{ .name = "libfilezilla", .version = if (updates) "2-1" else "1-1", .provides = if (updates) "libfilezilla.so=64-64" else "libfilezilla.so=59-64" },
        .{ .name = "unrelated", .version = if (updates) "2-1" else "1-1" },
        .{ .name = "fresh", .version = "1-1" },
        .{ .name = "broken", .version = "1-1", .depends = "missing-dependency" },
    });
    var archives: [old_upgrade_packages.len][]const u8 = undefined;
    for (old_upgrade_packages, &archives) |package, *path| {
        path.* = try fixture.temp.dir.realPathFileAlloc(t.io, try upgradeArchive(fixture, package), a);
    }
    const manager = try fixture.manager();
    errdefer manager.deinit();
    try manager.install_local_packages(&archives, upgrade_flags);
    try manager.sync(false);
    return manager;
}

fn expectUpgradeVersion(fixture: *Fixture, manager: *pm.Manager, version: []const u8) !void {
    for (old_upgrade_packages) |package| {
        var installed = (try manager.get_single_installed_package(try fixture.arena.allocator().dupeSentinel(u8, package.name, 0))).?;
        defer installed.deinit(t.allocator);
        try t.expectEqualStrings(version, installed.version_value);
        const contents = try fixture.temp.dir.readFileAlloc(t.io, try std.fmt.allocPrint(fixture.arena.allocator(), "root/usr/share/{s}", .{package.name}), t.allocator, .limited(64));
        defer t.allocator.free(contents);
        try t.expectEqualStrings(version, contents);
    }
    try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "db/db.lck", .{}));
}

test "native backend combined upgrade resolves explicit repository ABI transition (issue 2093)" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        const manager = try setupUpgrade(&fixture, true);
        defer manager.deinit();
        // This is the old CLI's first transaction, before it reached the targets.
        // The RLPM facade currently maps this dependency failure to CommitFailed.
        try t.expectError(if (backend == .libalpm) error.PrepareFailed else error.CommitFailed, manager.sync_system_update(upgrade_flags));
        try expectUpgradeVersion(&fixture, manager, "1-1");
        var context = pm.OperationContext.init(t.allocator, t.io);
        defer context.deinit();
        const Preview = struct {
            count: usize = 0,
            valid: bool = false,
            fn answer(data: ?*anyopaque, question: pm.operation.Question) pm.operation.QuestionResponse {
                const self: *@This() = @ptrCast(@alignCast(data.?));
                if (question.kind == .confirm_transaction) {
                    self.count += 1;
                    const plan = question.transaction_plan.?;
                    self.valid = plan.action == .update and plan.packages.len == 3;
                    for (plan.packages) |package| self.valid = self.valid and std.mem.eql(u8, package.version.?, "2-1");
                }
                return .accepted;
            }
        };
        var preview: Preview = .{};
        context.setQuestionHandler(.{ .function = Preview.answer, .data = &preview });
        manager.setOperationContext(&context);
        defer manager.setOperationContext(null);
        var targets = [_][:0]const u8{ "extra-testing/filezilla", "extra-testing/libfilezilla" };
        var report = try manager.sync_system_update_with_packages(&targets, upgrade_flags);
        defer report.deinit();
        try t.expectEqual(@as(usize, 1), preview.count);
        try t.expect(preview.valid);
        try expectUpgradeVersion(&fixture, manager, "2-1");
        // --needed must not reinstall the requested packages on a second run.
        try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "root/usr/share/filezilla", .data = "locally changed" });
        var needed_flags = upgrade_flags;
        needed_flags.needed = true;
        var again = try manager.sync_system_update_with_packages(&targets, needed_flags);
        defer again.deinit();
        const contents = try fixture.temp.dir.readFileAlloc(t.io, "root/usr/share/filezilla", t.allocator, .limited(64));
        defer t.allocator.free(contents);
        try t.expectEqualStrings("locally changed", contents);
        try t.expectEqual(@as(usize, 1), preview.count);
    }
}

test "temporary package ignore isolates dependency conflict and completes upgrade" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        const base_manager = try setupUpgrade(&fixture, true);
        base_manager.deinit();

        // 1. Without ignore, full system upgrade fails due to ABI conflict:
        // preferred masks filezilla at 1-1 (requiring libfilezilla.so=59-64),
        // but extra-testing offers libfilezilla 2-1 (providing libfilezilla.so=64-64).
        {
            const failing_mgr = try fixture.manager();
            defer failing_mgr.deinit();
            try t.expectError(
                if (backend == .libalpm) error.PrepareFailed else error.CommitFailed,
                failing_mgr.sync_system_update(upgrade_flags),
            );
        }

        // 2. With temporary ignore of libfilezilla via InitOptions, upgrade succeeds:
        {
            var ignored_options = fixture.options;
            ignored_options.ignore_packages = &.{"libfilezilla"};
            const isolated_mgr = try pm.Manager.init(t.allocator, t.environ, ignored_options);
            defer isolated_mgr.deinit();

            var report = try isolated_mgr.sync_system_update(upgrade_flags);
            defer report.deinit();

            var libfz = (try isolated_mgr.get_single_installed_package("libfilezilla")).?;
            defer libfz.deinit(t.allocator);
            try t.expectEqualStrings("1-1", libfz.version_value);

            var unrelated = (try isolated_mgr.get_single_installed_package("unrelated")).?;
            defer unrelated.deinit(t.allocator);
            try t.expectEqualStrings("2-1", unrelated.version_value);
        }

        // Verify pacman.conf on disk was never modified
        const conf_data = try fixture.temp.dir.readFileAlloc(
            t.io,
            "pacman.conf",
            t.allocator,
            .limited(4096),
        );
        defer t.allocator.free(conf_data);
        try t.expect(std.mem.indexOf(u8, conf_data, "IgnorePkg") == null);
    }
}

test "native backend combined upgrade rejects missing or broken targets before changes" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        const manager = try setupUpgrade(&fixture, true);
        defer manager.deinit();
        for ([_][:0]const u8{ "missing", "extra-testing/missing", "extra-testing/broken" }) |invalid| {
            var targets = [_][:0]const u8{ "extra-testing/filezilla", "extra-testing/libfilezilla", invalid };
            if (manager.sync_system_update_with_packages(&targets, upgrade_flags)) |value| {
                var report = value;
                report.deinit();
                return error.InvalidUpgradeSucceeded;
            } else |_| {}
            try expectUpgradeVersion(&fixture, manager, "1-1");
            try t.expect(!manager.is_package_installed("broken"));
        }
    }
}

test "native backend combined upgrade installs targets when automatic upgrades are empty" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        const manager = try setupUpgrade(&fixture, false);
        defer manager.deinit();
        const updates = try manager.get_updates_available();
        defer pm.Manager.OwnedPackageWithUpdate.deinitSlice(t.allocator, updates);
        try t.expectEqual(@as(usize, 0), updates.len);
        var targets = [_][:0]const u8{"extra-testing/fresh"};
        var report = try manager.sync_system_update_with_packages(&targets, upgrade_flags);
        defer report.deinit();
        try t.expect(manager.is_package_installed("fresh"));
        try expectUpgradeVersion(&fixture, manager, "1-1");
    }
}

test "native backend declined combined upgrade preserves packages and releases the lock" {
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        var fixture = try Fixture.init(backend);
        defer fixture.deinit();
        const manager = try setupUpgrade(&fixture, true);
        defer manager.deinit();
        var context = pm.OperationContext.init(t.allocator, t.io);
        defer context.deinit();
        const Decline = struct {
            fn answer(_: ?*anyopaque, _: pm.operation.Question) pm.operation.QuestionResponse {
                return .declined;
            }
        };
        context.setQuestionHandler(.{ .function = Decline.answer });
        manager.setOperationContext(&context);
        defer manager.setOperationContext(null);
        var targets = [_][:0]const u8{ "extra-testing/filezilla", "extra-testing/libfilezilla" };
        try t.expectError(error.Cancelled, manager.sync_system_update_with_packages(&targets, upgrade_flags));
        manager.setOperationContext(null);
        try expectUpgradeVersion(&fixture, manager, "1-1");
    }
}

fn writeProviderRepositories(fixture: *Fixture, second_provider: bool) !void {
    const a = fixture.arena.allocator();
    try fixture.temp.dir.createDirPath(t.io, "db/sync");
    try fixture.temp.dir.createDirPath(t.io, "mirror");
    try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "pacman.conf", .data = "[options]\nArchitecture = auto\nSigLevel = Never\nLocalFileSigLevel = Never\n[first]\nServer = https://invalid.example\n[second]\nServer = https://invalid.example\n" });
    for ([_][2][]const u8{ .{ "first", "1-1" }, .{ "second", "2-1" } }) |repository| {
        const packages = [_]UpgradePackage{
            .{ .name = "app", .version = repository[1], .depends = "virtual" },
            .{ .name = "provider-a", .version = repository[1], .provides = "virtual" },
            .{ .name = "provider-b", .version = repository[1], .provides = "virtual" },
        };
        try upgradeRepository(fixture, repository[0], if (second_provider) &packages else packages[0..2]);
        const database = try fixture.temp.dir.readFileAlloc(t.io, try std.fmt.allocPrint(a, "mirror/{s}.db", .{repository[0]}), a, .limited(64 * 1024));
        try fixture.temp.dir.writeFile(t.io, .{ .sub_path = try std.fmt.allocPrint(a, "db/sync/{s}.db", .{repository[0]}), .data = database });
    }
}

test "native backend offers each provider once and only asks between different packages" {
    const Capture = struct {
        prompts: usize = 0,
        names_match: bool = false,
        provider: enum { none, a, b } = .none,
        from_first: bool = false,

        fn answer(data: ?*anyopaque, question: pm.operation.Question) pm.operation.QuestionResponse {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            if (question.kind == .select_provider) {
                self.prompts += 1;
                self.names_match = question.options.len == 2 and
                    std.mem.eql(u8, question.options[0].label, "provider-a") and
                    std.mem.eql(u8, question.options[1].label, "provider-b");
                return .{ .choice = 1 };
            }
            if (question.transaction_plan) |plan| for (plan.packages) |package| {
                if (!std.mem.startsWith(u8, package.name, "provider-")) continue;
                self.provider = if (std.mem.eql(u8, package.name, "provider-a")) .a else .b;
                self.from_first = std.mem.eql(u8, package.version orelse "", "1-1");
            };
            return .declined;
        }
    };
    for ([_]pm.Manager.Backend{ .libalpm, .rlpm }) |backend| {
        if (!backend.available()) continue;
        for ([_]bool{ false, true }) |second_provider| {
            var fixture = try Fixture.init(backend);
            defer fixture.deinit();
            try writeProviderRepositories(&fixture, second_provider);
            const manager = try fixture.manager();
            defer manager.deinit();
            var context = pm.OperationContext.init(t.allocator, t.io);
            defer context.deinit();
            var capture: Capture = .{};
            context.setQuestionHandler(.{ .function = Capture.answer, .data = &capture });
            manager.setOperationContext(&context);
            defer manager.setOperationContext(null);
            var targets = [_][:0]const u8{"app"};
            try t.expectError(error.Cancelled, manager.install_packages(&targets, .{ .nohooks = true, .noscriptlet = true }));
            try t.expectEqual(@as(usize, @intFromBool(second_provider)), capture.prompts);
            try t.expectEqual(second_provider, capture.names_match);
            try t.expect(if (second_provider) capture.provider == .b else capture.provider == .a);
            try t.expect(capture.from_first);
        }
    }
}

const RlpmDiagnosticCapture = struct {
    failures: usize = 0,
    legacy_failures: usize = 0,
    cause: ?anyerror = null,
    rlpm_domain: bool = false,
    buffer: [8192]u8 = undefined,
    length: usize = 0,
    legacy_buffer: [8192]u8 = undefined,
    legacy_length: usize = 0,
    cancelled_held_package: bool = false,
    failure_before_completion: bool = false,
    completion: ?pm.operation.CompletionStatus = null,

    fn event(data: ?*anyopaque, value: pm.OperationEvent) void {
        const self: *@This() = @ptrCast(@alignCast(data.?));
        switch (value) {
            .failure => |failure| {
                self.failures += 1;
                self.failure_before_completion = self.completion == null;
                self.cause = failure.err;
                self.rlpm_domain = std.mem.eql(u8, failure.domain orelse "", "rlpm");
                self.length = @min(self.buffer.len, failure.message.len);
                @memcpy(self.buffer[0..self.length], failure.message[0..self.length]);
            },
            .status => |status| {
                if (std.mem.eql(u8, status.code orelse "", "rlpm.cancelled"))
                    self.cancelled_held_package = std.mem.indexOf(u8, status.message, "backend-fixture") != null;
            },
            .completed => |completion| self.completion = completion.status,
            else => {},
        }
    }
    fn legacy(data: ?*anyopaque, value: pm.Manager.events.ErrorArgs) void {
        const self: *@This() = @ptrCast(@alignCast(data.?));
        self.legacy_failures += 1;
        self.legacy_length = @min(self.legacy_buffer.len, value.message.len);
        @memcpy(self.legacy_buffer[0..self.legacy_length], value.message[0..self.legacy_length]);
    }
    fn expect(self: *const @This(), err: anyerror, fragments: []const []const u8) !void {
        try t.expectEqual(@as(usize, 1), self.failures);
        try t.expectEqual(err, self.cause.?);
        try t.expect(self.rlpm_domain);
        const message = self.buffer[0..self.length];
        for (fragments) |part| try t.expect(std.mem.indexOf(u8, message, part) != null);
        try t.expect(std.mem.indexOf(u8, message, @errorName(err)) != null);
        try t.expect(std.mem.indexOf(u8, message, "more specific reason") == null);
    }
    fn expectLegacy(self: *const @This()) !void {
        try t.expectEqual(@as(usize, 1), self.legacy_failures);
        try t.expectEqualStrings(self.buffer[0..self.length], self.legacy_buffer[0..self.legacy_length]);
    }
};

test "RLPM initialization reports original configuration and allocation causes before compatibility conversion" {
    var fixture = try Fixture.init(.rlpm);
    defer fixture.deinit();
    var context = pm.OperationContext.init(t.allocator, t.io);
    defer context.deinit();
    var capture: RlpmDiagnosticCapture = .{};
    _ = try context.subscribe(.{ .function = RlpmDiagnosticCapture.event, .data = &capture });
    fixture.options.operation_context = &context;
    const cases = .{
        .{ "[options]\nParallelDownloads = 0\n", error.InvalidParallelDownloads, "ParallelDownloads" },
        .{ "[options]\nParallelDownloads = bad\n", error.InvalidParallelDownloads, "1 to 255" },
        .{ "[options]\nHookDirMode = typo\n", error.InvalidHookDirMode, "Append or Replace" },
    };
    inline for (cases) |case| {
        capture = .{};
        try fixture.temp.dir.writeFile(t.io, .{ .sub_path = "pacman.conf", .data = case[0] });
        try t.expectError(error.ConfigParseFailed, fixture.manager());
        try capture.expect(case[1], &.{ case[2], fixture.options.config_path.?, "parse configuration" });
    }
    capture = .{};
    try fixture.temp.dir.deleteFile(t.io, "pacman.conf");
    try t.expectError(error.ConfigParseFailed, fixture.manager());
    try capture.expect(error.ConfigReadFailed, &.{ "could not be read", fixture.options.config_path.? });
    capture = .{};
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    try t.expectError(error.InitFailed, pm.Manager.init(failing.allocator(), t.environ, fixture.options));
    try capture.expect(error.OutOfMemory, &.{"formatting was unavailable"});
}

test "RLPM query and mutation conversions retain original errors and report once" {
    var fixture = try Fixture.init(.rlpm);
    defer fixture.deinit();
    const manager = try fixture.manager();
    defer manager.deinit();
    try manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true });
    var context = pm.OperationContext.init(t.allocator, t.io);
    defer context.deinit();
    var capture: RlpmDiagnosticCapture = .{};
    _ = try context.subscribe(.{ .function = RlpmDiagnosticCapture.event, .data = &capture });
    _ = try manager.dispatcher.addErrorHandler(.{ .function = RlpmDiagnosticCapture.legacy, .data = &capture });
    manager.setOperationContext(&context);
    defer manager.setOperationContext(null);

    try t.expectError(error.PkgNotFound, manager.find_remote_satisfier_for_dependency("absent-provider"));
    try t.expectEqual(@as(usize, 0), capture.failures);
    try t.expectEqual(@as(usize, 0), capture.legacy_failures);
    try t.expectError(error.DbNotFound, manager.find_remote_satisfier_for_dependency("bad\x00relation"));
    try capture.expect(error.InvalidPackageRelation, &.{ "dependency expression", "bad\\x00relation" });
    try capture.expectLegacy();

    capture = .{};
    try t.expectError(error.DatabaseReadFailed, manager.get_required_packages("backend-fixture", "missing-repo"));
    try capture.expect(error.DatabaseNotFound, &.{ "not configured", "missing-repo" });
    try capture.expectLegacy();

    capture = .{};
    try t.expectError(error.CommitFailed, manager.update_package_reason("backend-fixture", .Unknown));
    try capture.expect(error.InvalidOption, &.{ "install reason", "backend-fixture" });
    try capture.expectLegacy();

    capture = .{};
    try t.expectError(error.CommitFailed, manager.install_local_packages(&.{fixture.archive}, @bitCast(@as(u32, 2))));
    try capture.expect(error.InvalidTransactionFlags, &.{ "options", "initialize transaction" });
    try t.expect(capture.failure_before_completion);
    try capture.expectLegacy();
    try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "db/db.lck", .{}));
}

test "RLPM preview root and held package refusal have specific diagnostics" {
    var fixture = try Fixture.init(.rlpm);
    defer fixture.deinit();
    const manager = try fixture.manager();
    defer manager.deinit();
    try manager.install_local_packages(&.{fixture.archive}, .{ .nohooks = true, .noscriptlet = true });
    try manager.hold_package("backend-fixture");
    var context = pm.OperationContext.init(t.allocator, t.io);
    defer context.deinit();
    var capture: RlpmDiagnosticCapture = .{};
    _ = try context.subscribe(.{ .function = RlpmDiagnosticCapture.event, .data = &capture });
    _ = try manager.dispatcher.addErrorHandler(.{ .function = RlpmDiagnosticCapture.legacy, .data = &capture });
    manager.setOperationContext(&context);
    defer manager.setOperationContext(null);
    const Decline = struct {
        fn respond(_: ?*anyopaque, _: pm.operation.Question) pm.operation.QuestionResponse {
            return .declined;
        }
    };
    context.setQuestionHandler(.{ .function = Decline.respond });
    var targets = [_][:0]const u8{"backend-fixture"};
    try t.expectError(error.Cancelled, manager.remove_packages(&targets, .{ .nohooks = true, .noscriptlet = true }, true));
    try t.expect(capture.cancelled_held_package);
    try t.expectEqual(@as(usize, 0), capture.failures);
    try t.expectEqual(@as(usize, 0), capture.legacy_failures);
    try t.expectEqual(pm.operation.CompletionStatus.cancelled, capture.completion.?);
    try t.expect(manager.is_package_installed("backend-fixture"));
    try t.expectError(error.FileNotFound, fixture.temp.dir.statFile(t.io, "db/db.lck", .{}));

    capture = .{};
    manager.engine.?.rlpm.temporary = true;
    defer manager.engine.?.rlpm.temporary = false;
    try t.expectError(error.CommitFailed, manager.install_local_packages(&.{fixture.archive}, .{}));
    try capture.expect(error.PreviewRootReadOnly, &.{ "temporary update-check root", fixture.options.root_directory.? });
    try capture.expectLegacy();
}

test "purify removes pacman temporary download directories" {
    if (!pm.Manager.libalpm_enabled) return;
    var fixture = try Fixture.init(.libalpm);
    defer fixture.deinit();
    const io = t.io;
    try fixture.temp.dir.createDirPath(io, "cache/download-Ab12Cd");
    try fixture.temp.dir.createDirPath(io, "cache/download-ef34GH");
    try fixture.temp.dir.writeFile(io, .{ .sub_path = "cache/download-ef34GH/demo-1.0-1-any.pkg.tar.zst.part", .data = "partial" });
    try fixture.temp.dir.createDirPath(io, "cache/download-12345");
    try fixture.temp.dir.createDirPath(io, "cache/notdownload-Ab12Cd");

    const manager = try fixture.manager();
    defer manager.deinit();

    const planned = try manager.purify(true, false, true);
    defer {
        for (planned) |target| t.allocator.free(target);
        t.allocator.free(planned);
    }
    try t.expectEqual(@as(usize, 2), planned.len);
    try fixture.temp.dir.access(io, "cache/download-Ab12Cd", .{});
    try fixture.temp.dir.access(io, "cache/download-ef34GH", .{});

    const removed = try manager.purify(false, false, true);
    defer {
        for (removed) |target| t.allocator.free(target);
        t.allocator.free(removed);
    }
    try t.expectEqual(@as(usize, 2), removed.len);
    try t.expectError(error.FileNotFound, fixture.temp.dir.access(io, "cache/download-Ab12Cd", .{}));
    try t.expectError(error.FileNotFound, fixture.temp.dir.access(io, "cache/download-ef34GH", .{}));
    try fixture.temp.dir.access(io, "cache/download-12345", .{});
    try fixture.temp.dir.access(io, "cache/notdownload-Ab12Cd", .{});
}
