const std = @import("std");
const diagnostics = @import("diagnostics");
const PackageManager = @import("PackageManager");
const user_account = PackageManager.user_account;
const test_support = @import("test_support.zig");
const completions = @import("../cli/completions.zig");
const documentation = @import("../cli/documentation.zig");
const output = @import("../output/config.zig");
const pacfiles = @import("pacfiles.zig");
const parser = @import("../cli/parser.zig");
const runtime = @import("../runtime/context.zig");
const elevation = @import("../runtime/elevation.zig");
const repository = @import("repository.zig");
const spec = @import("../cli/spec.zig");
const xdg = @import("../runtime/xdg.zig");

const command_path = "shelly utility utility";

const Operation = union(enum) {
    fix_permissions,
    repair_db,
    docs,
    completions: completions.Shell,
    pacfiles,
};

const Selection = union(enum) {
    operation: Operation,
    missing,
    conflicting,
};

pub fn dispatch(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) !?u8 {
    if (try repository.dispatch(context, invocation)) |exit_code| return exit_code;
    if (!std.mem.eql(u8, invocation.command.path, command_path)) return null;

    const selection = selectOperation(invocation);
    if (selection != .operation) return try writeSelectionError(context, selection);
    const operation = selection.operation;

    const needs_elevation = operation == .fix_permissions or
        (operation == .repair_db and !elevation.isRoot() and repairDbRequiresElevation(context)) or
        (operation == .pacfiles and pacfiles.requiresElevation(invocation));
    if (needs_elevation and !elevation.isRoot()) {
        const elevated_exit = elevation.relaunchIfNeeded(context, invocation.arguments) catch |err| {
            try context.stderr.print("Could not obtain administrator privileges for utility operation. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
            return 1;
        };
        if (elevated_exit) |exit_code| return exit_code;
    }

    return try execute(context, invocation, operation);
}

/// docs and completions need no config, so packaging can run them in a
/// sandboxed build step.
pub fn dispatchManifestOutput(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) !?u8 {
    if (!std.mem.eql(u8, invocation.command.path, command_path)) return null;
    const selection = selectOperation(invocation);
    if (selection != .operation) return null;
    return switch (selection.operation) {
        .docs => try generateDocs(context),
        .completions => |shell| try generateCompletions(context, shell),
        else => null,
    };
}

fn execute(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    operation: Operation,
) anyerror!u8 {
    return switch (operation) {
        .fix_permissions => fixPermissions(context, invocation),
        .repair_db => repairConfiguredDb(context, invocation),
        .docs => generateDocs(context),
        .completions => |shell| generateCompletions(context, shell),
        .pacfiles => pacfiles.run(context, invocation),
    };
}

fn generateDocs(context: *runtime.RuntimeContext) !u8 {
    const manifest = try spec.Manifest.load(context.allocator);
    try documentation.render(context.allocator, &manifest, context.stdout);
    return 0;
}

fn generateCompletions(context: *runtime.RuntimeContext, shell: completions.Shell) !u8 {
    const manifest = try spec.Manifest.load(context.allocator);
    try completions.render(&manifest, shell, context.stdout);
    return 0;
}

fn selectOperation(invocation: *const parser.Invocation) Selection {
    var selected: ?Operation = null;
    for (invocation.options) |option| {
        const operation: ?Operation = if (std.mem.eql(u8, option.name, "--fix-permissions"))
            .fix_permissions
        else if (std.mem.eql(u8, option.name, "--repair-db"))
            .repair_db
        else if (std.mem.eql(u8, option.name, "--docs"))
            .docs
        else if (std.mem.eql(u8, option.name, "--completions"))
            if (option.value) |value|
                if (completions.Shell.parse(value)) |shell| .{ .completions = shell } else null
            else
                null
        else if (std.mem.eql(u8, option.name, "--pacfiles"))
            .pacfiles
        else if (isPacfileOption(option.name))
            .pacfiles
        else
            null;
        if (operation) |value| {
            if (selected) |current| {
                if (current == .pacfiles and value == .pacfiles) continue;
                return .conflicting;
            }
            selected = value;
        }
    }
    return if (selected) |operation| .{ .operation = operation } else .missing;
}

fn isPacfileOption(name: []const u8) bool {
    return std.mem.eql(u8, name, "--find") or
        std.mem.eql(u8, name, "--locate") or
        std.mem.eql(u8, name, "--pacmandb") or
        std.mem.eql(u8, name, "--backup") or
        std.mem.eql(u8, name, "--cachedir") or
        std.mem.eql(u8, name, "--output") or
        std.mem.eql(u8, name, "--sudo") or
        std.mem.eql(u8, name, "--threeway") or
        std.mem.eql(u8, name, "--nocolor") or
        std.mem.eql(u8, name, "--search-path") or
        std.mem.eql(u8, name, "--diff-program") or
        std.mem.eql(u8, name, "--merge-program");
}

fn writeSelectionError(context: *runtime.RuntimeContext, selection: Selection) !u8 {
    const message = switch (selection) {
        .missing => "No utility operation selected. Use --fix-permissions, --repair-db, --docs, --completions <shell>, or --pacfiles.",
        .conflicting => "Utility operations are mutually exclusive; select exactly one.",
        .operation => unreachable,
    };
    try context.stderr.print("{s}\n", .{message});
    return 1;
}

const RepairTarget = struct {
    components: []const []const u8,
};

/// The repair targets are fixed paths below the invoking account's home.
/// Environment-provided XDG paths are deliberately not used here: this runs
/// as root and must not let the caller redirect an ownership change.
const repair_targets = [_]RepairTarget{
    .{ .components = &.{ ".config", "shelly" } },
    .{ .components = &.{ ".cache", "Shelly" } },
    .{ .components = &.{ ".local", "share", "Shelly" } },
};

const RepairUser = struct {
    home: []const u8,
    uid: std.Io.File.Uid,
    gid: std.Io.File.Gid,
};

fn fixPermissions(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) anyerror!u8 {
    const account = (try invokingUserAccount(context)) orelse {
        const message = "Could not identify the regular user whose Shelly directories need repair. Run this command from your regular user session and approve authorization when requested.";
        try writeResponseMessage(context, invocation, false, message);
        return 1;
    };
    defer account.deinit(context.allocator);
    return fixPermissionsForAccount(context, invocation, .{
        .home = account.home,
        .uid = @intCast(account.uid),
        .gid = @intCast(account.gid),
    });
}

fn fixPermissionsForAccount(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    user: RepairUser,
) !u8 {
    const home = std.Io.Dir.cwd().openDir(context.io, user.home, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| {
        const message = try std.fmt.allocPrint(
            context.allocator,
            "Could not open the Shelly home directory {0f} for permission repair. {1s}\n\nTechnical details: {2s}",
            .{ diagnostics.safe(user.home), diagnostics.cause(err), @errorName(err) },
        );
        try writeResponseMessage(context, invocation, false, message);
        return 1;
    };
    defer home.close(context.io);

    var found = false;
    var failed = false;
    for (repair_targets) |target| {
        const leaf = openRepairTarget(context, home, target.components) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => {
                failed = true;
                try reportRepairFailure(context, invocation, user.home, target.components, err);
                continue;
            },
        };
        defer leaf.close(context.io);
        found = true;

        restoreOwnership(context, leaf, user.uid, user.gid) catch |err| {
            failed = true;
            try reportRepairFailure(context, invocation, user.home, target.components, err);
            continue;
        };

        const path = try targetPath(context.allocator, user.home, target.components);
        defer context.allocator.free(path);
        const message = try std.fmt.allocPrint(context.allocator, "Fixed ownership: {s}", .{path});
        defer context.allocator.free(message);
        try writeResponseMessage(context, invocation, true, message);
    }

    if (!found and !failed) {
        try writeResponseMessage(context, invocation, true, "No Shelly directories need permission repair.");
    }
    return if (failed) 1 else 0;
}

fn targetPath(
    allocator: std.mem.Allocator,
    home: []const u8,
    components: []const []const u8,
) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    try parts.append(allocator, home);
    try parts.appendSlice(allocator, components);
    return std.fs.path.join(allocator, parts.items);
}

/// Opens a repair target below an already-open home directory. Every path
/// component is checked with a no-follow stat and opened with O_NOFOLLOW, so
/// a symlinked parent cannot redirect the ownership change elsewhere.
fn openRepairTarget(
    context: *runtime.RuntimeContext,
    home: std.Io.Dir,
    components: []const []const u8,
) !std.Io.Dir {
    if (components.len == 0) return error.RepairPathNotDirectory;
    var current = home;
    var owns_current = false;
    errdefer if (owns_current) current.close(context.io);

    for (components) |component| {
        const stat = current.statFile(context.io, component, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.FileNotFound,
            error.NotDir => return error.RepairPathNotDirectory,
            else => return err,
        };
        switch (stat.kind) {
            .sym_link => return error.SymbolicLinkRefused,
            .directory => {},
            else => return error.RepairPathNotDirectory,
        }
        const next = current.openDir(context.io, component, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.FileNotFound,
            error.NotDir, error.SymLinkLoop => return error.RepairPathNotDirectory,
            else => return err,
        };
        if (owns_current) current.close(context.io);
        current = next;
        owns_current = true;
    }
    return current;
}

/// Changes ownership through open directory/file descriptors. Paths are never
/// followed; special entries and symlinks are changed through fchownat with
/// AT_SYMLINK_NOFOLLOW so their targets are untouched.
fn restoreOwnership(
    context: *runtime.RuntimeContext,
    directory: std.Io.Dir,
    uid: std.Io.File.Uid,
    gid: std.Io.File.Gid,
) !void {
    var iterator = directory.iterate();
    while (try iterator.next(context.io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        const stat = directory.statFile(context.io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        switch (stat.kind) {
            .directory => {
                const child = directory.openDir(context.io, entry.name, .{
                    .iterate = true,
                    .follow_symlinks = false,
                }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    error.NotDir, error.SymLinkLoop => return error.RepairTargetChanged,
                    else => return err,
                };
                defer child.close(context.io);
                try restoreOwnership(context, child, uid, gid);
            },
            .file => {
                const file = directory.openFile(context.io, entry.name, .{
                    .follow_symlinks = false,
                    .allow_directory = false,
                }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    error.SymLinkLoop, error.IsDir => return error.RepairTargetChanged,
                    else => return err,
                };
                defer file.close(context.io);
                if ((try file.stat(context.io)).kind != .file) return error.RepairTargetChanged;
                try file.setOwner(context.io, uid, gid);
            },
            .unknown => return error.UnsupportedRepairEntry,
            else => setEntryOwnerNoFollow(directory, entry.name, uid, gid) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            },
        }
    }
    try directory.setOwner(context.io, uid, gid);
}

fn setEntryOwnerNoFollow(
    directory: std.Io.Dir,
    name: []const u8,
    uid: std.Io.File.Uid,
    gid: std.Io.File.Gid,
) !void {
    var name_buffer: [std.Io.Dir.max_name_bytes + 1]u8 = undefined;
    const name_z = try std.mem.printSentinel(&name_buffer, "{s}", .{name}, 0);
    while (true) {
        switch (std.c.errno(std.c.fchownat(directory.handle, name_z.ptr, uid, gid, std.c.AT.SYMLINK_NOFOLLOW))) {
            .SUCCESS => return,
            .INTR => continue,
            .ACCES => return error.AccessDenied,
            .PERM => return error.PermissionDenied,
            .ROFS => return error.ReadOnlyFileSystem,
            .NOENT => return error.FileNotFound,
            .NOMEM => return error.SystemResources,
            .LOOP => return error.SymLinkLoop,
            else => return error.OwnerChangeFailed,
        }
    }
}

fn reportRepairFailure(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    home: []const u8,
    components: []const []const u8,
    err: anyerror,
) !void {
    const path = try targetPath(context.allocator, home, components);
    defer context.allocator.free(path);
    const detail = switch (err) {
        error.SymbolicLinkRefused => "Refusing to traverse a symbolic link in the Shelly directory path.",
        error.RepairPathNotDirectory => "A Shelly directory path component is not a directory.",
        error.RepairTargetChanged => "A Shelly directory entry changed while its ownership was being repaired.",
        error.UnsupportedRepairEntry => "A Shelly directory contains an entry type that cannot be repaired safely.",
        else => diagnostics.cause(err),
    };
    const message = try std.fmt.allocPrint(
        context.allocator,
        "Could not restore ownership of {0f} to the invoking user. {1s}\n\nTechnical details: {2s}",
        .{ diagnostics.safe(path), detail, @errorName(err) },
    );
    defer context.allocator.free(message);
    try writeResponseMessage(context, invocation, false, message);
}

fn repairConfiguredDb(context: *runtime.RuntimeContext, invocation: *const parser.Invocation) !u8 {
    const database_path = try configuredDatabasePath(context);
    defer context.allocator.free(database_path);

    var status: u8 = 0;
    if (try repairDb(context, invocation, database_path) != 0) status = 1;

    // The update check refreshes a private preview database in the invoking
    // user's cache. A stale lock there blocks every later check even when the
    // system database is clean, and it is user-owned, so repair it too.
    const preview_path = xdg.invokingUserPreviewDatabase(context) catch |err| {
        const message = try std.fmt.allocPrint(context.allocator, "Could not locate the invoking user's update-check database cache. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
        try writeResponseMessage(context, invocation, false, message);
        return 1;
    };
    defer context.allocator.free(preview_path);
    if (try repairDb(context, invocation, preview_path) != 0) status = 1;
    return status;
}

fn configuredDatabasePath(context: *runtime.RuntimeContext) ![]const u8 {
    const Configuration = PackageManager.Manager.configuration.Configuration;
    var config = try (if (context.config_path != null) &Configuration.parseStrict else &Configuration.parse)(
        context.allocator,
        context.io,
        context.config_path orelse PackageManager.paths.config_file,
    );
    defer config.deinitialize();
    return try context.allocator.dupe(u8, config.database_path);
}

/// Only a present system database lock requires root. A stale update-check
/// cache lock alone must not trigger an elevation prompt. An unreadable
/// configuration is left to execute(), which reports it before touching any
/// lock, so it does not need elevation either.
fn repairDbRequiresElevation(context: *runtime.RuntimeContext) bool {
    const database_path = configuredDatabasePath(context) catch return false;
    defer context.allocator.free(database_path);
    const db_lock = std.fs.path.join(context.allocator, &.{ database_path, "db.lck" }) catch return false;
    defer context.allocator.free(db_lock);
    std.Io.Dir.accessAbsolute(context.io, db_lock, .{}) catch return false;
    return true;
}

fn repairDb(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    database_directory: []const u8,
) !u8 {
    const db_lock = try std.fs.path.join(context.allocator, &.{ database_directory, "db.lck" });
    std.Io.Dir.accessAbsolute(context.io, db_lock, .{}) catch {
        const message = try std.fmt.allocPrint(context.allocator, "Database lock is not present at {0f}; nothing to repair.", .{diagnostics.safe(db_lock)});
        try writeResponseMessage(context, invocation, true, message);
        return 0;
    };
    std.Io.Dir.deleteFileAbsolute(context.io, db_lock) catch |err| {
        const message = try std.fmt.allocPrint(context.allocator, "Could not remove the package database lock at {0f}. {1s} Only remove a leftover lock after confirming that no package manager is running.\n\nTechnical details: {2s}", .{ diagnostics.safe(db_lock), diagnostics.cause(err), @errorName(err) });
        try writeResponseMessage(context, invocation, false, message);
        return 1;
    };
    const message = try std.fmt.allocPrint(context.allocator, "Removed stale database lock at {0f}.", .{diagnostics.safe(db_lock)});
    try writeResponseMessage(context, invocation, true, message);
    return 0;
}

fn writeResponseMessage(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    succeeded: bool,
    message: []const u8,
) !void {
    if (invocation.globals.ui_mode) {
        if (succeeded)
            try output.writeInfoFrame(context, message)
        else
            try output.writeErrorFrame(context, message);
    } else if (succeeded) {
        try context.stdout.print("{s}\n", .{message});
    } else {
        try context.stderr.print("{s}\n", .{message});
    }
}

fn validInvokingUser(user: []const u8) bool {
    return user.len > 0 and !std.mem.eql(u8, user, "root");
}

fn invokingUserAccount(context: *const runtime.RuntimeContext) !?user_account.Account {
    const account = user_account.callerFor(
        context.allocator,
        std.c.geteuid(),
        xdg.getEnv(context, "SUDO_USER"),
        xdg.getEnv(context, "DOAS_USER"),
        xdg.getEnv(context, "PKEXEC_UID"),
    ) catch |err| switch (err) {
        error.InvokingUserUnavailable => return null,
        else => return err,
    };
    if (account.uid == 0 or !validInvokingUser(account.username)) {
        account.deinit(context.allocator);
        return null;
    }
    return account;
}

test "utility permission repair resolves the invoking account and rejects root" {
    var context: test_support.TestContext = .{};
    context.init();
    defer context.deinit();
    const allocator = context.context.allocator;
    if (elevation.isRoot()) {
        try std.testing.expect(try invokingUserAccount(&context.context) == null);
    } else {
        const expected = (try user_account.byUid(allocator, std.c.geteuid())) orelse return error.SkipZigTest;
        defer expected.deinit(allocator);
        const account = (try invokingUserAccount(&context.context)) orelse return error.ExpectedInvokingAccount;
        defer account.deinit(allocator);
        try std.testing.expectEqual(expected.uid, account.uid);
        try std.testing.expectEqual(expected.gid, account.gid);
        try std.testing.expectEqualStrings(expected.username, account.username);
        try std.testing.expectEqualStrings(expected.home, account.home);
    }
}

fn parseInvocation(
    allocator: std.mem.Allocator,
    arguments: []const []const u8,
) !parser.Invocation {
    const manifest = try spec.Manifest.load(allocator);
    const outcome = try parser.parse(allocator, &manifest, arguments);
    try std.testing.expect(outcome == .dispatch);
    return outcome.dispatch;
}

test "utility long forms and -T modifiers select each operation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try spec.Manifest.load(arena.allocator());
    const shortcodes = @import("../cli/shortcodes.zig");

    for ([_]struct {
        shortcode: []const []const u8,
        expected: []const []const u8,
        option_name: []const u8,
        value: ?[]const u8 = null,
    }{
        .{ .shortcode = &.{"-Tf"}, .expected = &.{ "utility", "-f" }, .option_name = "--fix-permissions" },
        .{ .shortcode = &.{"-Td"}, .expected = &.{ "utility", "-d" }, .option_name = "--docs" },
        .{ .shortcode = &.{ "-Tc", "fish" }, .expected = &.{ "utility", "-c", "fish" }, .option_name = "--completions", .value = "fish" },
        .{ .shortcode = &.{"-Tp"}, .expected = &.{ "utility", "-p" }, .option_name = "--pacfiles" },
    }) |expected| {
        const translation = try shortcodes.translate(arena.allocator(), &manifest, expected.shortcode);
        try std.testing.expect(translation == .translated);
        try expectArguments(expected.expected, translation.translated);
        const parsed = try parser.parse(arena.allocator(), &manifest, translation.translated);
        try std.testing.expect(parsed == .dispatch);
        try std.testing.expectEqualStrings(command_path, parsed.dispatch.command.path);
        try std.testing.expectEqualStrings(expected.option_name, parsed.dispatch.options[0].name);
        if (expected.value) |value| try std.testing.expectEqualStrings(value, parsed.dispatch.options[0].value.?);
    }

    const long_form = try parser.parse(arena.allocator(), &manifest, &.{ "utility", "--docs" });
    try std.testing.expect(long_form == .dispatch);
    try std.testing.expect(selectOperation(&long_form.dispatch) == .operation);

    const help = try shortcodes.translate(arena.allocator(), &manifest, &.{"-Th"});
    try expectArguments(&.{ "utility", "--help" }, help.translated);

    const pacdiff_output = try shortcodes.translate(arena.allocator(), &manifest, &.{"-To"});
    try expectArguments(&.{ "utility", "-o" }, pacdiff_output.translated);
    const parsed_pacdiff = try parser.parse(arena.allocator(), &manifest, pacdiff_output.translated);
    try std.testing.expect(parsed_pacdiff == .dispatch);
    try std.testing.expect(selectOperation(&parsed_pacdiff.dispatch) == .operation);
    try std.testing.expect(parsed_pacdiff.dispatch.options[0].name.len > 0);
}

test "upgrade retains -U and update migrates to -E" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try spec.Manifest.load(arena.allocator());
    const shortcodes = @import("../cli/shortcodes.zig");

    const upgrade = try shortcodes.translate(arena.allocator(), &manifest, &.{"-U"});
    try expectArguments(&.{ "upgrade", "all" }, upgrade.translated);
    const update = try shortcodes.translate(arena.allocator(), &manifest, &.{ "-Ef", "org.example.App" });
    try expectArguments(&.{ "update", "flatpak", "org.example.App" }, update.translated);
}

test "utility rejects missing and conflicting operations" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();

    const missing = try parseInvocation(tc.arena.allocator(), &.{"utility"});
    try std.testing.expectEqual(@as(u8, 1), try writeSelectionError(&tc.context, selectOperation(&missing)));
    try std.testing.expect(std.mem.indexOf(u8, tc.stderr.writer.buffered(), "No utility operation selected") != null);

    const conflicting = try parseInvocation(tc.arena.allocator(), &.{ "utility", "--docs", "--fix-permissions" });
    try std.testing.expect(selectOperation(&conflicting) == .conflicting);

    const pacfile_conflict = try parseInvocation(tc.arena.allocator(), &.{ "utility", "--docs", "--find" });
    try std.testing.expect(selectOperation(&pacfile_conflict) == .conflicting);
}

test "docs and completion operations write generated output" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();

    try std.testing.expectEqual(@as(u8, 0), try generateDocs(&tc.context));
    try std.testing.expect(std.mem.startsWith(u8, tc.stdout.writer.buffered(), "# Shelly CLI Documentation"));
    tc.stdout.writer.end = 0;
    try std.testing.expectEqual(@as(u8, 0), try generateCompletions(&tc.context, .bash));
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "complete -F _shelly shelly") != null);
}

fn testRepairUser(home: []const u8) RepairUser {
    return .{
        .home = home,
        .uid = @intCast(std.c.geteuid()),
        .gid = @intCast(std.c.getegid()),
    };
}

test "permission repair targets only existing Shelly user directories" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();
    const io = tc.context.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });

    try temporary.dir.createDirPath(io, "home/.config/shelly/nested");
    try temporary.dir.createDirPath(io, "home/.cache/Shelly");
    try temporary.dir.writeFile(io, .{ .sub_path = "home/.config/shelly/nested/config.json", .data = "{}" });

    const invocation = try parseInvocation(allocator, &.{ "utility", "--fix-permissions" });
    try std.testing.expectEqual(@as(u8, 0), try fixPermissionsForAccount(&tc.context, &invocation, testRepairUser(home)));

    const reported = tc.stdout.writer.buffered();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, reported, "Fixed ownership:"));
    const config_path = try std.fs.path.join(allocator, &.{ home, ".config", "shelly" });
    const cache_path = try std.fs.path.join(allocator, &.{ home, ".cache", "Shelly" });
    try std.testing.expect(std.mem.indexOf(u8, reported, config_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, reported, cache_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, reported, ".local") == null);
    try temporary.dir.access(io, "home/.config/shelly/nested/config.json", .{});
}

test "permission repair ignores XDG directory overrides" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();
    const io = tc.context.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    const xdg_config = try std.fs.path.join(allocator, &.{ root, "xdg-config" });
    const xdg_cache = try std.fs.path.join(allocator, &.{ root, "xdg-cache" });
    const xdg_data = try std.fs.path.join(allocator, &.{ root, "xdg-data" });

    try temporary.dir.createDirPath(io, "home/.config/shelly");
    try temporary.dir.createDirPath(io, "xdg-config/shelly");
    try temporary.dir.createDirPath(io, "xdg-cache/Shelly");
    try temporary.dir.createDirPath(io, "xdg-data/Shelly");

    var environment = std.process.Environ.Map.init(allocator);
    try environment.put("XDG_CONFIG_HOME", xdg_config);
    try environment.put("XDG_CACHE_HOME", xdg_cache);
    try environment.put("XDG_DATA_HOME", xdg_data);
    tc.context.environment = &environment;

    const invocation = try parseInvocation(allocator, &.{ "utility", "--fix-permissions" });
    try std.testing.expectEqual(@as(u8, 0), try fixPermissionsForAccount(&tc.context, &invocation, testRepairUser(home)));

    const reported = tc.stdout.writer.buffered();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, reported, "Fixed ownership:"));
    const config_path = try std.fs.path.join(allocator, &.{ home, ".config", "shelly" });
    try std.testing.expect(std.mem.indexOf(u8, reported, config_path) != null);
    try std.testing.expect(std.mem.indexOf(u8, reported, "xdg-config") == null);
    try std.testing.expect(std.mem.indexOf(u8, reported, "xdg-cache") == null);
    try std.testing.expect(std.mem.indexOf(u8, reported, "xdg-data") == null);
}

test "permission repair refuses a symlinked Shelly path component" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();
    const io = tc.context.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    const system_path = try std.fs.path.join(allocator, &.{ root, "system" });

    try temporary.dir.createDirPath(io, "home");
    try temporary.dir.createDirPath(io, "system/shelly/nested");
    try temporary.dir.writeFile(io, .{ .sub_path = "system/shelly/nested/file", .data = "system" });
    try temporary.dir.createDirPath(io, "home/.cache/Shelly");
    try temporary.dir.symLink(io, system_path, "home/.config", .{ .is_directory = true });

    const invocation = try parseInvocation(allocator, &.{ "utility", "--fix-permissions" });
    try std.testing.expectEqual(@as(u8, 1), try fixPermissionsForAccount(&tc.context, &invocation, testRepairUser(home)));

    const reported = tc.stdout.writer.buffered();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, reported, "Fixed ownership:"));
    const cache_path = try std.fs.path.join(allocator, &.{ home, ".cache", "Shelly" });
    try std.testing.expect(std.mem.indexOf(u8, reported, cache_path) != null);

    const errors = tc.stderr.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, errors, "symbolic link") != null);
    const refused_path = try std.fs.path.join(allocator, &.{ home, ".config", "shelly" });
    try std.testing.expect(std.mem.indexOf(u8, errors, refused_path) != null);
    try temporary.dir.access(io, "system/shelly/nested/file", .{});
}

test "permission repair refuses a symlinked Shelly leaf directory" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();
    const io = tc.context.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    const system_cache = try std.fs.path.join(allocator, &.{ root, "system", "Shelly" });

    try temporary.dir.createDirPath(io, "home/.config/shelly");
    try temporary.dir.createDirPath(io, "home/.cache");
    try temporary.dir.createDirPath(io, "system/Shelly/nested");
    try temporary.dir.writeFile(io, .{ .sub_path = "system/Shelly/nested/file", .data = "system" });
    try temporary.dir.symLink(io, system_cache, "home/.cache/Shelly", .{ .is_directory = true });

    const invocation = try parseInvocation(allocator, &.{ "utility", "--fix-permissions" });
    try std.testing.expectEqual(@as(u8, 1), try fixPermissionsForAccount(&tc.context, &invocation, testRepairUser(home)));

    const reported = tc.stdout.writer.buffered();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, reported, "Fixed ownership:"));
    const config_path = try std.fs.path.join(allocator, &.{ home, ".config", "shelly" });
    try std.testing.expect(std.mem.indexOf(u8, reported, config_path) != null);
    const errors = tc.stderr.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, errors, "symbolic link") != null);
    const refused_path = try std.fs.path.join(allocator, &.{ home, ".cache", "Shelly" });
    try std.testing.expect(std.mem.indexOf(u8, errors, refused_path) != null);
    try temporary.dir.access(io, "system/Shelly/nested/file", .{});
}

test "permission repair does not follow symlinks inside a Shelly directory" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();
    const io = tc.context.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });
    const outside = try std.fs.path.join(allocator, &.{ root, "outside" });

    try temporary.dir.createDirPath(io, "outside/nested");
    try temporary.dir.writeFile(io, .{ .sub_path = "outside/nested/keep", .data = "keep" });
    try temporary.dir.createDirPath(io, "home/.config/shelly/real/nested");
    try temporary.dir.writeFile(io, .{ .sub_path = "home/.config/shelly/real/nested/file", .data = "data" });
    try temporary.dir.symLink(io, outside, "home/.config/shelly/linked", .{ .is_directory = true });
    try temporary.dir.symLink(io, "missing-target", "home/.config/shelly/dangling", .{});

    const invocation = try parseInvocation(allocator, &.{ "utility", "--fix-permissions" });
    try std.testing.expectEqual(@as(u8, 0), try fixPermissionsForAccount(&tc.context, &invocation, testRepairUser(home)));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, tc.stdout.writer.buffered(), "Fixed ownership:"));

    const link_buffer = try allocator.alloc(u8, 1024);
    const linked_length = try temporary.dir.readLink(io, "home/.config/shelly/linked", link_buffer);
    try std.testing.expectEqualStrings(outside, link_buffer[0..linked_length]);
    const dangling_length = try temporary.dir.readLink(io, "home/.config/shelly/dangling", link_buffer);
    try std.testing.expectEqualStrings("missing-target", link_buffer[0..dangling_length]);
    try temporary.dir.access(io, "outside/nested/keep", .{});
}

test "permission repair rejects non-directory path components" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();
    const io = tc.context.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    const home = try std.fs.path.join(allocator, &.{ root, "home" });

    try temporary.dir.createDirPath(io, "home/.config");
    try temporary.dir.writeFile(io, .{ .sub_path = "home/.config/shelly", .data = "not a directory" });

    const invocation = try parseInvocation(allocator, &.{ "utility", "--fix-permissions" });
    try std.testing.expectEqual(@as(u8, 1), try fixPermissionsForAccount(&tc.context, &invocation, testRepairUser(home)));
    try std.testing.expect(std.mem.indexOf(u8, tc.stderr.writer.buffered(), "not a directory") != null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, tc.stdout.writer.buffered(), "Fixed ownership:"));
}

test "selectOperation selects repair-db from flag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const invocation = try parseInvocation(arena.allocator(), &.{ "utility", "--repair-db" });
    const selection = selectOperation(&invocation);
    try std.testing.expect(selection == .operation);
    try std.testing.expect(selection.operation == .repair_db);
}

test "repairDb removes stale pacman database lock" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var absolute_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const absolute_length = try temporary.dir.realPath(std.testing.io, &absolute_buffer);
    const database_directory = absolute_buffer[0..absolute_length];
    const db_lock = try std.fs.path.join(allocator, &.{ database_directory, "db.lck" });
    var file = try std.Io.Dir.createFileAbsolute(std.testing.io, db_lock, .{});
    file.close(std.testing.io);

    const invocation = try parseInvocation(allocator, &.{ "utility", "--repair-db" });

    try std.testing.expectEqual(@as(u8, 0), try repairDb(&tc.context, &invocation, database_directory));
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Removed stale database lock") != null);

    const access_err = std.Io.Dir.accessAbsolute(std.testing.io, db_lock, .{}) catch |err| err;
    try std.testing.expect(access_err == error.FileNotFound);
}

test "repairDb succeeds gracefully when no lock file is present" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();

    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var absolute_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const absolute_length = try temporary.dir.realPath(std.testing.io, &absolute_buffer);
    const database_directory = absolute_buffer[0..absolute_length];

    const invocation = try parseInvocation(allocator, &.{ "utility", "--repair-db" });

    try std.testing.expectEqual(@as(u8, 0), try repairDb(&tc.context, &invocation, database_directory));
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "not present") != null);
}

fn expectArguments(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |wanted, value| try std.testing.expectEqualStrings(wanted, value);
}

test "repairDb uses the selected configuration database" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    try temporary.dir.createDirPath(io, "selected-db");
    try temporary.dir.writeFile(io, .{ .sub_path = "selected-db/db.lck", .data = "" });
    try temporary.dir.writeFile(io, .{ .sub_path = "db.lck", .data = "untouched" });
    try temporary.dir.createDirPath(io, "cache/Shelly/db");
    try temporary.dir.writeFile(io, .{ .sub_path = "cache/Shelly/db/db.lck", .data = "" });
    var environment = std.process.Environ.Map.init(allocator);
    try environment.put("XDG_CACHE_HOME", try std.fs.path.join(allocator, &.{ root, "cache" }));
    tc.context.environment = &environment;
    const config = try std.fmt.allocPrint(allocator, "[options]\nDBPath = {s}/selected-db\n", .{root});
    try temporary.dir.writeFile(io, .{ .sub_path = "shelly.conf", .data = config });
    tc.context.config_path = try std.fs.path.join(allocator, &.{ root, "shelly.conf" });
    const invocation = try parseInvocation(allocator, &.{ "utility", "--repair-db" });
    try std.testing.expectEqual(@as(u8, 0), try execute(&tc.context, &invocation, .repair_db));
    try std.testing.expectError(error.FileNotFound, temporary.dir.access(io, "selected-db/db.lck", .{}));
    try std.testing.expectError(error.FileNotFound, temporary.dir.access(io, "cache/Shelly/db/db.lck", .{}));
    try temporary.dir.access(io, "db.lck", .{});
}

test "repairDb rejects invalid explicit configuration before touching a lock" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    try temporary.dir.writeFile(io, .{ .sub_path = "db.lck", .data = "untouched" });
    tc.context.config_path = try std.fs.path.join(allocator, &.{ root, "shelly.conf" });
    const invocation = try parseInvocation(allocator, &.{ "utility", "--repair-db" });
    try std.testing.expectError(error.ConfigReadFailed, execute(&tc.context, &invocation, .repair_db));
    const invalid = try std.fmt.allocPrint(allocator, "[options]\nDBPath = {s}\nHookDirMode = invalid\n", .{root});
    try temporary.dir.writeFile(io, .{ .sub_path = "shelly.conf", .data = invalid });
    try std.testing.expectError(error.InvalidHookDirMode, execute(&tc.context, &invocation, .repair_db));
    try temporary.dir.access(io, "db.lck", .{});
}

test "repairDb requires elevation only for a present system lock" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    try temporary.dir.createDirPath(io, "system-db");
    const config = try std.fmt.allocPrint(allocator, "[options]\nDBPath = {s}/system-db\n", .{root});
    try temporary.dir.writeFile(io, .{ .sub_path = "shelly.conf", .data = config });
    tc.context.config_path = try std.fs.path.join(allocator, &.{ root, "shelly.conf" });

    try std.testing.expect(!repairDbRequiresElevation(&tc.context));
    try temporary.dir.writeFile(io, .{ .sub_path = "system-db/db.lck", .data = "" });
    try std.testing.expect(repairDbRequiresElevation(&tc.context));

    // An unreadable configuration is reported by execute without elevation.
    try temporary.dir.writeFile(io, .{ .sub_path = "shelly.conf", .data = "[options]\nHookDirMode = invalid\n" });
    try std.testing.expect(!repairDbRequiresElevation(&tc.context));
}

test "repairDb clears a stale update-check cache lock without a system lock" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const allocator = tc.arena.allocator();
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    try temporary.dir.createDirPath(io, "system-db");
    try temporary.dir.createDirPath(io, "cache/Shelly/db");
    try temporary.dir.writeFile(io, .{ .sub_path = "cache/Shelly/db/db.lck", .data = "" });
    var environment = std.process.Environ.Map.init(allocator);
    try environment.put("XDG_CACHE_HOME", try std.fs.path.join(allocator, &.{ root, "cache" }));
    tc.context.environment = &environment;
    const config = try std.fmt.allocPrint(allocator, "[options]\nDBPath = {s}/system-db\n", .{root});
    try temporary.dir.writeFile(io, .{ .sub_path = "shelly.conf", .data = config });
    tc.context.config_path = try std.fs.path.join(allocator, &.{ root, "shelly.conf" });

    try std.testing.expect(!repairDbRequiresElevation(&tc.context));
    const invocation = try parseInvocation(allocator, &.{ "utility", "--repair-db" });
    try std.testing.expectEqual(@as(u8, 0), try execute(&tc.context, &invocation, .repair_db));
    try std.testing.expectError(error.FileNotFound, temporary.dir.access(io, "cache/Shelly/db/db.lck", .{}));
    const reported = tc.stdout.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, reported, "Database lock is not present at") != null);
    try std.testing.expect(std.mem.indexOf(u8, reported, "system-db/db.lck") != null);
    try std.testing.expect(std.mem.indexOf(u8, reported, "Removed stale database lock at") != null);
    try std.testing.expect(std.mem.indexOf(u8, reported, "cache/Shelly/db/db.lck") != null);
}
