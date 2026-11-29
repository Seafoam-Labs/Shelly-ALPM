const std = @import("std");

pub const Service = struct {
    io: std.Io,

    pub const ValidationError = error{
        UnsupportedScheme,
        InvalidUrl,
    };

    pub const Error = ValidationError || error{
        NoLauncher,
        SpawnFailed,
    };

    pub fn open(self: Service, uri: []const u8) Error!void {
        try check(uri);
        if (try spawnCandidate(self.io, &.{ "xdg-open", uri })) |child| return launch(self.io, child);
        if (try spawnCandidate(self.io, &.{ "gio", "open", uri })) |child| return launch(self.io, child);
        return error.NoLauncher;
    }
};

pub fn check(uri: []const u8) Service.ValidationError!void {
    for (uri) |byte| if (byte <= 0x20 or byte == 0x7f) return error.InvalidUrl;
    const parsed = std.Uri.parse(uri) catch return error.InvalidUrl;
    if (!std.ascii.eqlIgnoreCase(parsed.scheme, "http") and
        !std.ascii.eqlIgnoreCase(parsed.scheme, "https")) return error.UnsupportedScheme;
    const host = parsed.host orelse return error.InvalidUrl;
    if (host.isEmpty()) return error.InvalidUrl;
}

/// Shared eligibility predicate for rendered hyperlinks and click handling.
/// Keep this as the single source of truth for supported URL schemes.
pub fn validate(uri: []const u8) bool {
    check(uri) catch return false;
    return true;
}

fn spawnCandidate(io: std.Io, argv: []const []const u8) Service.Error!?std.process.Child {
    return std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return error.SpawnFailed,
    };
}

fn launch(io: std.Io, child: std.process.Child) Service.Error!void {
    const thread = std.Thread.spawn(.{}, reap, .{ io, child }) catch {
        var pending = child;
        pending.kill(io);
        return error.SpawnFailed;
    };
    thread.detach();
}

fn reap(io: std.Io, child: std.process.Child) void {
    var pending = child;
    _ = pending.wait(io) catch {};
}

test "validation accepts HTTP and HTTPS" {
    try std.testing.expect(validate("https://example.org"));
    try std.testing.expect(validate("http://example.org/path?q=1#frag"));
    try std.testing.expectEqual(Service.Error.UnsupportedScheme, check("file:///tmp/x"));
    try std.testing.expectEqual(Service.Error.InvalidUrl, check("https://"));
    try std.testing.expectEqual(Service.Error.InvalidUrl, check("https://example.org/\x1b[31m"));
    try std.testing.expectEqual(Service.Error.InvalidUrl, check("not a url"));
}

test "missing launcher yields null" {
    const io = std.testing.io;
    const result = try spawnCandidate(io, &.{ "/nonexistent/shelly-launcher", "https://example.org" });
    try std.testing.expect(result == null);
}

test "fixture launcher records the URI" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "record",
        .flags = .{ .permissions = .executable_file },
        .data = "#!/bin/sh\nprintf '%s' \"$1\" > \"$2\"\n",
    });
    const script = try std.fs.path.join(alloc, &.{ dir, "record" });
    defer alloc.free(script);
    const out = try std.fs.path.join(alloc, &.{ dir, "out" });
    defer alloc.free(out);
    var child = (try spawnCandidate(io, &.{ script, "https://example.org/a?b=1", out })).?;
    defer if (child.id != null) child.kill(io);
    const term = try child.wait(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);
    const data = try std.Io.Dir.cwd().readFileAlloc(io, out, alloc, .limited(4096));
    defer alloc.free(data);
    try std.testing.expectEqualStrings("https://example.org/a?b=1", data);
}

test "open rejects invalid input before spawning" {
    const service: Service = .{ .io = std.testing.io };
    try std.testing.expectError(error.UnsupportedScheme, service.open("file:///tmp/x"));
    try std.testing.expectError(error.InvalidUrl, service.open("https://example.org/\x1b[31m"));
}
