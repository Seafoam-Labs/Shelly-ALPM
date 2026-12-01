const std = @import("std");
const translations = @import("../services/translations.zig");

/// Format a count with a translated singular/plural noun.
pub fn countPlural(
    arena: std.mem.Allocator,
    singular: [:0]const u8,
    plural: [:0]const u8,
    n: usize,
) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{d} {s}", .{ n, translations.ngettextCount(singular, plural, n) });
}

test "count uses the translated plural form" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("1 package", try countPlural(arena, "package", "packages", 1));
    try std.testing.expectEqualStrings("2 packages", try countPlural(arena, "package", "packages", 2));
}
