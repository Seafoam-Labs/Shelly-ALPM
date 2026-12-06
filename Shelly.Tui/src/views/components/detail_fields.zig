const styles = @import("styles.zig");
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const diagnostics = @import("diagnostics");
const link_regions = @import("link_regions.zig");
const url_opener = @import("../../services/url_opener.zig");
const Allocator = std.mem.Allocator;

pub const Field = struct {
    label: []const u8,
    value: []const u8,
    gap: bool = false,
    preserve_url: bool = false,
};

pub fn listField(arena: Allocator, fields: *std.ArrayList(Field), label: []const u8, items: []const []const u8) Allocator.Error!void {
    if (items.len == 0) return;
    try fields.append(arena, .{ .label = label, .value = try std.mem.join(arena, "\n", items), .gap = true });
}

fn displayValue(arena: Allocator, field: Field) Allocator.Error![]const u8 {
    if (!field.preserve_url) return std.fmt.allocPrint(arena, "{f}", .{diagnostics.safe(field.value)});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(arena);
    const hex = "0123456789abcdef";
    for (field.value) |byte| {
        if ((byte < 0x20 and byte != '\n' and byte != '\t') or byte == 0x7f)
            try out.appendSlice(arena, &.{ '\\', 'x', hex[byte >> 4], hex[byte & 15] })
        else
            try out.append(arena, byte);
    }
    return out.toOwnedSlice(arena);
}

fn hyperlink(field: Field) vaxis.Cell.Hyperlink {
    if (!field.preserve_url) return .{};
    if (!url_opener.validate(field.value)) return .{};
    return .{ .uri = field.value };
}

pub fn labelColumn(ctx: vxfw.DrawContext, fields: []const Field) u16 {
    const width = ctx.max.width orelse ctx.min.width;
    var longest: u16 = 0;
    for (fields) |field| {
        const label_width: u16 = @intCast(ctx.stringWidth(field.label));
        longest = @max(longest, label_width);
    }
    return @min(@max(12, longest), width -| 12);
}

pub fn valueColumn(ctx: vxfw.DrawContext, fields: []const Field) u16 {
    if ((ctx.max.width orelse ctx.min.width) < 36) return 0;
    return labelColumn(ctx, fields) + 2;
}

pub fn draw(widget: vxfw.Widget, ctx: vxfw.DrawContext, fields: []const Field) Allocator.Error!vxfw.Surface {
    return drawWithLinks(widget, ctx, fields, null);
}

pub fn drawWithLinks(widget: vxfw.Widget, ctx: vxfw.DrawContext, fields: []const Field, regions: ?*link_regions.LinkRegions) Allocator.Error!vxfw.Surface {
    return drawWithAction(widget, ctx, fields, regions, null, null, null);
}

pub fn drawWithAction(
    widget: vxfw.Widget,
    ctx: vxfw.DrawContext,
    fields: []const Field,
    regions: ?*link_regions.LinkRegions,
    action_after: ?usize,
    action: ?vxfw.Widget,
    action_row_out: ?*u16,
) Allocator.Error!vxfw.Surface {
    const arena = ctx.arena;
    const width = ctx.max.width orelse ctx.min.width;
    if (width == 0) {
        const empty: vxfw.Surface = .{ .size = .{ .width = 0, .height = 0 }, .widget = widget, .buffer = &.{}, .children = &.{} };
        if (regions) |r| try r.collect(empty);
        return empty;
    }
    // vaxis multiplies the surface dimensions as u16 before allocating cells.
    const max_rows = std.math.maxInt(u16) / width;
    const columns = width >= 36;
    const label_width: u16 = if (columns) labelColumn(ctx, fields) else width;
    const value_col: u16 = if (columns) label_width + 2 else 0;
    const value_width = width - value_col;
    var children: std.ArrayList(vxfw.SubSurface) = .empty;
    var action_children: std.ArrayList(vxfw.SubSurface) = .empty;
    var row: u16 = 0;
    for (fields, 0..) |field, field_index| {
        if (row == max_rows) break;
        if (field.gap or (!columns and row > 0)) {
            if (max_rows - row == 1) break;
            row += 1;
        }
        var label: vxfw.Text = .{ .text = field.label, .style = styles.emphasis, .softwrap = false, .overflow = .ellipsis };
        const label_surface = try label.draw(ctx.withConstraints(.{}, .{ .width = label_width, .height = max_rows - row }));
        try children.append(arena, .{ .origin = .{ .row = row, .col = 0 }, .surface = label_surface });
        const value_row = row + if (columns) @as(u16, 0) else label_surface.size.height;
        if (value_row == max_rows) {
            row = value_row;
            break;
        }
        const link = hyperlink(field);
        const spans = [_]vxfw.RichText.TextSpan{.{
            .text = try displayValue(arena, field),
            .link = link,
            .style = if (link.uri.len > 0) .{ .ul_style = .single } else .{},
        }};
        var value: vxfw.RichText = .{ .text = &spans, .softwrap = true };
        const value_surface = try value.draw(ctx.withConstraints(
            .{ .width = value_width },
            .{ .width = value_width, .height = max_rows - value_row },
        ));
        try children.append(arena, .{ .origin = .{ .row = value_row, .col = value_col }, .surface = value_surface });
        row = @max(row + label_surface.size.height, value_row + value_surface.size.height);
        if (action_after != null and action_after.? == field_index) {
            if (action) |action_widget| {
                if (row == max_rows) break;
                const action_surface = try action_widget.draw(ctx.withConstraints(.{}, .{ .width = width, .height = max_rows - row }));
                if (action_row_out) |out| out.* = row;
                try action_children.append(arena, .{ .origin = .{ .row = row, .col = 0 }, .surface = action_surface });
                row += action_surface.size.height;
            }
        }
    }
    // Flatten the document into one scrollable surface; no frame-arena Text
    // widgets need to survive the draw call.
    var surface = try vxfw.Surface.init(arena, widget, .{ .width = width, .height = row });
    @memset(surface.buffer, .{});
    surface.children = action_children.items;
    for (children.items) |child| {
        const origin_row: usize = @intCast(child.origin.row);
        const origin_col: usize = @intCast(child.origin.col);
        for (0..child.surface.size.height) |line| {
            const source = line * child.surface.size.width;
            const target = (origin_row + line) * width + origin_col;
            @memcpy(surface.buffer[target .. target + child.surface.size.width], child.surface.buffer[source .. source + child.surface.size.width]);
        }
    }
    if (regions) |r| try r.collect(surface);
    return surface;
}

test "detail label columns use terminal cells for translated and wide labels" {
    vxfw.DrawContext.init(.unicode);
    const ctx: vxfw.DrawContext = .{ .arena = undefined, .min = .{}, .max = .{ .width = 80 }, .cell_size = .{ .width = 10, .height = 20 } };
    try std.testing.expectEqual(@as(u16, 12), labelColumn(ctx, &.{.{ .label = "Name", .value = "" }}));
    try std.testing.expectEqual(@as(u16, 14), labelColumn(ctx, &.{.{ .label = "更新更新更新更", .value = "" }}));
    try std.testing.expectEqual(@as(u16, 16), valueColumn(ctx, &.{.{ .label = "更新更新更新更", .value = "" }}));
}

test "action widget inserts directly after the requested field" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fields = [_]Field{
        .{ .label = "A", .value = "1" },
        .{ .label = "B", .value = "2" },
    };
    const action: vxfw.Text = .{ .text = "[PKGBUILD]" };
    const surface = try drawWithAction(.{ .userdata = undefined, .drawFn = undefined }, .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80 },
        .cell_size = .{ .width = 10, .height = 20 },
    }, &fields, null, 0, action.widget(), null);
    try std.testing.expectEqual(@as(u16, 3), surface.size.height);
    try std.testing.expectEqual(@as(usize, 1), surface.children.len);
    try std.testing.expectEqual(@as(i17, 1), surface.children[0].origin.row);
}

test "oversized details stay within the vaxis surface cell limit" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const text = try allocator.alloc(u8, 70_000);
    @memset(text, 'a');
    var pkg: @import("../../models/packages.zig").Package = .{};
    const width: u16 = 256;
    const surface = try draw(.{ .userdata = &pkg, .drawFn = @import("../packages_view.zig").drawDetails }, .{
        .arena = allocator,
        .min = .{},
        .max = .{ .width = width },
        .cell_size = .{ .width = 10, .height = 20 },
    }, &.{
        .{ .label = "Description", .value = text },
        .{ .label = "Repository", .value = "core", .gap = true },
    });
    try std.testing.expectEqual(std.math.maxInt(u16) / width, surface.size.height);
    try std.testing.expectEqualStrings("a", surface.buffer[14].char.grapheme);
}

test "package homepage URLs retain paths and queries while escaping terminal controls" {
    const url = "https://example.org/project/releases?version=1#details";
    const literal = try displayValue(std.testing.allocator, .{ .label = "URL", .value = url, .preserve_url = true });
    defer std.testing.allocator.free(literal);
    try std.testing.expectEqualStrings(url, literal);
    const escaped = try displayValue(std.testing.allocator, .{ .label = "URL", .value = "https://example.org/path\x1b[31m", .preserve_url = true });
    defer std.testing.allocator.free(escaped);
    try std.testing.expectEqualStrings("https://example.org/path\\x1b[31m", escaped);
}

test "homepage hyperlinks survive wrapping and flattening without linking labels" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pkg: @import("../../models/packages.zig").Package = .{};
    const url = "https://example.org/project/releases?version=1#details";
    const surface = try draw(.{ .userdata = &pkg, .drawFn = @import("../packages_view.zig").drawDetails }, .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 24, .height = null },
        .cell_size = .{ .width = 10, .height = 20 },
    }, &.{.{ .label = "URL", .value = url, .preserve_url = true }});
    var linked: std.ArrayList(u8) = .empty;
    defer linked.deinit(std.testing.allocator);
    var linked_rows: usize = 0;
    for (0..surface.size.height) |row_index| {
        var found = false;
        for (surface.buffer[row_index * 24 .. (row_index + 1) * 24]) |cell| {
            if (cell.link.uri.len == 0) continue;
            found = true;
            try std.testing.expectEqualStrings(url, cell.link.uri);
            try std.testing.expectEqual(vaxis.Style.Underline.single, cell.style.ul_style);
            try linked.appendSlice(std.testing.allocator, cell.char.grapheme);
        }
        if (found) linked_rows += 1;
    }
    try std.testing.expect(linked_rows > 1);
    try std.testing.expectEqualStrings(url, linked.items);
    try std.testing.expectEqualStrings("", surface.buffer[0].link.uri);
    for ([_][]const u8{ "file:///tmp/package", "javascript:alert(1)", "https://example.org/\x1b[31m", "https://example.org/\npath", "https:///" }) |invalid|
        try std.testing.expectEqualStrings("", hyperlink(.{ .label = "URL", .value = invalid, .preserve_url = true }).uri);
}

test "drawWithLinks collects clickable regions from the flattened surface" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var regions = link_regions.LinkRegions.init(std.testing.allocator);
    defer regions.deinit();
    const url = "https://example.org/project/releases?version=1#details";
    var pkg: @import("../../models/packages.zig").Package = .{};
    const surface = try drawWithLinks(.{ .userdata = &pkg, .drawFn = @import("../packages_view.zig").drawDetails }, .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 24, .height = null },
        .cell_size = .{ .width = 10, .height = 20 },
    }, &.{.{ .label = "URL", .value = url, .preserve_url = true }}, &regions);
    try std.testing.expect(regions.regions.items.len > 0);
    var found = false;
    for (0..surface.size.height) |row| {
        for (0..surface.size.width) |col| {
            const cell = surface.buffer[row * surface.size.width + col];
            if (cell.link.uri.len == 0) continue;
            found = true;
            try std.testing.expectEqualStrings(url, regions.hit(@intCast(row), @intCast(col)).?);
        }
    }
    try std.testing.expect(found);
    try std.testing.expect(regions.hit(0, 0) == null);
}
