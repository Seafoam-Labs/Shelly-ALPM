const std = @import("std");
const translations = @import("../services/translations.zig");

pub const Arg = union(enum) {
    int: u64,
    signed: i64,
    str: []const u8,
};

/// Format a translated template containing `{d}` and `{s}` placeholders.
/// Multi-argument templates use explicit indices (`{s0}`, `{d1}`) so
/// translations can reorder placeholders without changing argument meaning.
/// A lone unindexed placeholder is treated as index 0.
pub fn format(
    arena: std.mem.Allocator,
    template: []const u8,
    args: []const Arg,
) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    var arg_index: usize = 0;
    while (index < template.len) {
        const byte = template[index];
        if (byte == '{' and index + 1 < template.len and template[index + 1] == '{') {
            try out.append(arena, '{');
            index += 2;
            continue;
        }
        if (byte == '}' and index + 1 < template.len and template[index + 1] == '}') {
            try out.append(arena, '}');
            index += 2;
            continue;
        }
        if (byte != '{') {
            try out.append(arena, byte);
            index += 1;
            continue;
        }

        const end = std.mem.indexOfScalarPos(u8, template, index + 1, '}') orelse {
            try out.appendSlice(arena, template[index..]);
            break;
        };
        const token = template[index + 1 .. end];
        if (token.len == 0 or (token[0] != 'd' and token[0] != 's')) {
            try out.appendSlice(arena, template[index .. end + 1]);
            index = end + 1;
            continue;
        }
        const placeholder_index = if (token.len > 1)
            std.fmt.parseInt(usize, token[1..], 10) catch {
                try out.appendSlice(arena, template[index .. end + 1]);
                index = end + 1;
                continue;
            }
        else
            arg_index;
        if (placeholder_index >= args.len) {
            try out.appendSlice(arena, template[index .. end + 1]);
            index = end + 1;
            continue;
        }

        const arg = args[placeholder_index];
        const matches = switch (arg) {
            .int, .signed => token[0] == 'd',
            .str => token[0] == 's',
        };
        if (!matches) {
            try out.appendSlice(arena, template[index .. end + 1]);
            index = end + 1;
            continue;
        }
        if (token.len == 1) arg_index += 1;

        switch (arg) {
            .int => |value| {
                var buffer: [32]u8 = undefined;
                const text = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable;
                try out.appendSlice(arena, text);
            },
            .signed => |value| {
                var buffer: [32]u8 = undefined;
                const text = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable;
                try out.appendSlice(arena, text);
            },
            .str => |value| try out.appendSlice(arena, value),
        }
        index = end + 1;
    }
    return out.toOwnedSlice(arena);
}

/// Select a translated plural template and format it with the count and extra args.
pub fn countPlural(
    arena: std.mem.Allocator,
    singular: [:0]const u8,
    plural: [:0]const u8,
    n: usize,
    extra: []const Arg,
) std.mem.Allocator.Error![]const u8 {
    const template = translations.ngettextCount(singular, plural, n);
    var buffer: [16]Arg = undefined;
    const count = 1 + extra.len;
    std.debug.assert(count <= buffer.len);
    buffer[0] = .{ .int = @intCast(n) };
    @memcpy(buffer[1..count], extra);
    return format(arena, template, buffer[0..count]);
}

test "format renders signed placeholders" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = try format(arena_state.allocator(), "{d} bytes", &.{.{ .signed = -3072 }});
    try std.testing.expectEqualStrings("-3072 bytes", text);
}

test "countPlural formats plural templates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("1 package", try countPlural(arena, "{d} package", "{d} packages", 1, &.{}));
    try std.testing.expectEqualStrings("2 packages", try countPlural(arena, "{d} package", "{d} packages", 2, &.{}));
}

test "format supports reordered placeholders and escaped braces" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("2 selected of 5", try format(arena, "{d0} selected of {d1}", &.{ .{ .int = 2 }, .{ .int = 5 } }));
    try std.testing.expectEqualStrings("app: 3", try format(arena, "{s0}: {d1}", &.{ .{ .str = "app" }, .{ .int = 3 } }));
    try std.testing.expectEqualStrings("5 of 2", try format(arena, "{d1} of {d0}", &.{ .{ .int = 2 }, .{ .int = 5 } }));
    try std.testing.expectEqualStrings("beta alpha", try format(arena, "{s1} {s0}", &.{ .{ .str = "alpha" }, .{ .str = "beta" } }));
    try std.testing.expectEqualStrings("{literal} 4", try format(arena, "{{literal}} {d}", &.{.{ .int = 4 }}));
}
