const std = @import("std");
const Allocator = std.mem.Allocator;

pub const FileSizeDisplay = enum { bytes, megabytes, gigabytes, auto };

pub const size_display_options = [_]FileSizeDisplay{ .bytes, .megabytes, .gigabytes, .auto };

pub fn sizeDisplayName(display: FileSizeDisplay) []const u8 {
    return switch (display) {
        .bytes => "Bytes",
        .megabytes => "Megabytes",
        .gigabytes => "Gigabytes",
        .auto => "Auto",
    };
}

pub fn sizeDisplayIndex(display: FileSizeDisplay) usize {
    for (size_display_options, 0..) |option, index| {
        if (option == display) return index;
    }
    return 0;
}

pub fn parseSizeDisplay(value: []const u8) FileSizeDisplay {
    if (std.ascii.eqlIgnoreCase(value, "Auto")) return .auto;
    if (std.ascii.eqlIgnoreCase(value, "Bytes")) return .bytes;
    if (std.ascii.eqlIgnoreCase(value, "Gigabytes")) return .gigabytes;
    return .megabytes;
}

/// Mirrors parseSizeDisplay/formatSizeInto in Shelly.Cli.Zig/src/output/format.zig.
/// Keep the unit selection and rounding rules in sync with that implementation.
pub fn formatSizeDisplay(arena: Allocator, display: FileSizeDisplay, bytes: i128) Allocator.Error![]const u8 {
    return switch (display) {
        .bytes => try std.fmt.allocPrint(arena, "{d} B", .{bytes}),
        .megabytes => try std.fmt.allocPrint(arena, "{d:.2} MiB", .{@as(f64, @floatFromInt(bytes)) / 1048576.0}),
        .gigabytes => try std.fmt.allocPrint(arena, "{d:.2} GiB", .{@as(f64, @floatFromInt(bytes)) / 1073741824.0}),
        .auto => blk: {
            const magnitude: u128 = @abs(bytes);
            if (magnitude < 1024) break :blk try std.fmt.allocPrint(arena, "{d} B", .{bytes});
            const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };
            var divisor: u128 = 1024;
            var unit: usize = 1;
            while (unit < units.len - 1 and magnitude / divisor >= 1024) {
                divisor *= 1024;
                unit += 1;
            }
            var whole = magnitude / divisor;
            var hundredths = ((magnitude % divisor) * 100 + divisor / 2) / divisor;
            if (hundredths == 100) {
                whole += 1;
                hundredths = 0;
            }
            if (whole == 1024 and unit < units.len - 1) {
                whole = 1;
                unit += 1;
            }
            break :blk try std.fmt.allocPrint(arena, "{s}{d}.{d:0>2} {s}", .{
                if (bytes < 0) "-" else "", whole, hundredths, units[unit],
            });
        },
    };
}

/// Like formatSizeDisplay, but keeps the detail-view placeholder for
/// non-positive sizes.
pub fn formatSizeFor(arena: Allocator, display: FileSizeDisplay, bytes: i64) Allocator.Error![]const u8 {
    if (bytes <= 0) return "—";
    return formatSizeDisplay(arena, display, @as(i128, bytes));
}

pub fn formatSize(arena: Allocator, bytes: i64) Allocator.Error![]const u8 {
    if (bytes <= 0) return "—";
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };
    var value: f64 = @floatFromInt(bytes);
    var unit: usize = 0;
    while (value >= 1024.0 and unit < units.len - 1) {
        value /= 1024.0;
        unit += 1;
    }
    if (unit == 0) return try std.fmt.allocPrint(arena, "{d} B", .{bytes});
    return try std.fmt.allocPrint(arena, "{d:.1} {s}", .{ value, units[unit] });
}

pub fn appendDetailList(arena: Allocator, lines: *std.ArrayList([]const u8), label: []const u8, items: []const []const u8) Allocator.Error!void {
    if (items.len == 0) return;
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{
        label, try std.mem.join(arena, ", ", items),
    }));
}

pub fn formatEpoch(arena: Allocator, seconds: i64) Allocator.Error![]const u8 {
    if (seconds <= 0) return "—";
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(seconds) };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return try std.fmt.allocPrint(arena, "{d}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
    });
}

test "parseSizeDisplay matches canonical names case-insensitively and falls back to megabytes" {
    try std.testing.expectEqual(FileSizeDisplay.bytes, parseSizeDisplay("Bytes"));
    try std.testing.expectEqual(FileSizeDisplay.bytes, parseSizeDisplay("bytes"));
    try std.testing.expectEqual(FileSizeDisplay.gigabytes, parseSizeDisplay("Gigabytes"));
    try std.testing.expectEqual(FileSizeDisplay.auto, parseSizeDisplay("Auto"));
    try std.testing.expectEqual(FileSizeDisplay.megabytes, parseSizeDisplay("Megabytes"));
    try std.testing.expectEqual(FileSizeDisplay.megabytes, parseSizeDisplay(""));
    try std.testing.expectEqual(FileSizeDisplay.megabytes, parseSizeDisplay("kilobytes"));
}

test "formatSizeDisplay renders bytes, megabytes, and gigabytes" {
    const allocator = std.testing.allocator;
    {
        const got = try formatSizeDisplay(allocator, .bytes, 1024);
        defer allocator.free(got);
        try std.testing.expectEqualStrings("1024 B", got);
    }
    {
        const got = try formatSizeDisplay(allocator, .bytes, @as(i128, -512));
        defer allocator.free(got);
        try std.testing.expectEqualStrings("-512 B", got);
    }
    {
        const got = try formatSizeDisplay(allocator, .megabytes, @as(i128, 1048576));
        defer allocator.free(got);
        try std.testing.expectEqualStrings("1.00 MiB", got);
    }
    {
        const got = try formatSizeDisplay(allocator, .megabytes, @as(i128, -1048576));
        defer allocator.free(got);
        try std.testing.expectEqualStrings("-1.00 MiB", got);
    }
    {
        const got = try formatSizeDisplay(allocator, .gigabytes, @as(i128, 1073741824));
        defer allocator.free(got);
        try std.testing.expectEqualStrings("1.00 GiB", got);
    }
    {
        const got = try formatSizeDisplay(allocator, .gigabytes, @as(i128, 0));
        defer allocator.free(got);
        try std.testing.expectEqualStrings("0.00 GiB", got);
    }
}

test "formatSizeDisplay auto selects binary units and preserves signs" {
    const cases = [_]struct { bytes: i128, expected: []const u8 }{
        .{ .bytes = 0, .expected = "0 B" },
        .{ .bytes = 1023, .expected = "1023 B" },
        .{ .bytes = 1024, .expected = "1.00 KiB" },
        .{ .bytes = 1048576, .expected = "1.00 MiB" },
        .{ .bytes = 192243668, .expected = "183.34 MiB" },
        .{ .bytes = 1073741824, .expected = "1.00 GiB" },
        .{ .bytes = -1024, .expected = "-1.00 KiB" },
        .{ .bytes = -1048576, .expected = "-1.00 MiB" },
        .{ .bytes = -23430335, .expected = "-22.34 MiB" },
        .{ .bytes = 1048570, .expected = "1023.99 KiB" },
        .{ .bytes = 1048571, .expected = "1.00 MiB" },
        .{ .bytes = -1048571, .expected = "-1.00 MiB" },
        .{ .bytes = 1073741823, .expected = "1.00 GiB" },
        .{ .bytes = 1099511627776, .expected = "1.00 TiB" },
        .{ .bytes = @as(i128, std.math.maxInt(u64)), .expected = "16777216.00 TiB" },
        .{ .bytes = std.math.minInt(i64), .expected = "-8388608.00 TiB" },
        .{ .bytes = std.math.minInt(i128), .expected = "-154742504910672534362390528.00 TiB" },
    };
    for (cases) |case| {
        const got = try formatSizeDisplay(std.testing.allocator, .auto, case.bytes);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(case.expected, got);
    }
}

test "formatSizeFor honors the display mode and keeps the placeholder" {
    const allocator = std.testing.allocator;
    const placeholder = try formatSizeFor(allocator, .megabytes, 0);
    try std.testing.expectEqualStrings("—", placeholder);
    const bytes = try formatSizeFor(allocator, .bytes, 1024);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("1024 B", bytes);
    const mib = try formatSizeFor(allocator, .megabytes, 1048576);
    defer allocator.free(mib);
    try std.testing.expectEqualStrings("1.00 MiB", mib);
}

test "formatSize keeps non-positive sizes as a placeholder" {
    const got = try formatSize(std.testing.allocator, 0);
    try std.testing.expectEqualStrings("—", got);
    const sized = try formatSize(std.testing.allocator, 1048576);
    defer std.testing.allocator.free(sized);
    try std.testing.expectEqualStrings("1.0 MiB", sized);
}
