const std = @import("std");
const diagnostics = @import("diagnostics");
const copy = @import("copy.zig");
const translations = @import("../services/translations.zig");

pub const ErrorCopy = struct {
    component: []const u8,
    problem: []const u8,
    cause: ?[]const u8 = null,
    technical: ?[]const u8 = null,
};

pub fn causeFor(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.CommandFailed => translations._("Shelly's command line returned an error."),
        error.FileNotFound => translations._("A required file or program was not found."),
        error.AccessDenied, error.PermissionDenied => translations._("Shelly does not have permission to access it."),
        error.InvalidSettings => translations._("The settings file contains invalid or unsupported values."),
        error.SettingsNotInitialized => translations._("The settings file could not be initialized."),
        error.FixedCommand => translations._("A keybinding is reserved and cannot be changed."),
        error.OutOfMemory => translations._("The TUI ran out of memory."),
        error.NoLauncher => translations._("The system link opener is not available."),
        error.SpawnFailed => translations._("A required program could not be started."),
        else => null,
    };
}

pub fn describe(component: []const u8, problem: []const u8, err: anyerror) ErrorCopy {
    return .{
        .component = component,
        .problem = problem,
        .cause = causeFor(err),
        .technical = @errorName(err),
    };
}

pub fn render(arena: std.mem.Allocator, item: ErrorCopy, multiline: bool) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const header = try copy.format(arena, translations._("Error: [{s0}] {s1}"), &.{
        .{ .str = item.component },
        .{ .str = item.problem },
    });
    defer arena.free(header);
    try out.appendSlice(arena, header);
    if (item.cause) |cause| {
        try out.appendSlice(arena, if (multiline) "\n" else " ");
        const line = try copy.format(arena, translations._("Cause: {s}"), &.{.{ .str = cause }});
        defer arena.free(line);
        try out.appendSlice(arena, line);
    }
    if (item.technical) |technical| {
        if (multiline or item.cause == null) {
            try out.appendSlice(arena, if (multiline) "\n" else " ");
            const safe = try diagnostics.sanitizeAlloc(arena, technical);
            defer arena.free(safe);
            const line = try copy.format(arena, translations._("Shelly reported: {s}"), &.{.{ .str = safe }});
            defer arena.free(line);
            try out.appendSlice(arena, line);
        }
    }
    return out.toOwnedSlice(arena);
}

test "error copy renders a consistent structured message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const item: ErrorCopy = .{
        .component = "Flatpak",
        .problem = "The catalog could not be refreshed.",
        .cause = "The backend returned an error.",
        .technical = "CommandFailed",
    };
    const text = try render(arena.allocator(), item, true);
    try std.testing.expect(std.mem.startsWith(u8, text, "Error: [Flatpak] The catalog could not be refreshed."));
    try std.testing.expect(std.mem.indexOf(u8, text, "Cause: The backend returned an error.") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Shelly reported: CommandFailed") != null);
}

test "inline error copy omits raw detail when a cause is known" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = try render(arena.allocator(), .{
        .component = "AUR",
        .problem = "The search could not be completed.",
        .cause = "Shelly's command line returned an error.",
        .technical = "CommandFailed",
    }, false);
    try std.testing.expect(std.mem.indexOf(u8, text, "CommandFailed") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Cause:") != null);
}
