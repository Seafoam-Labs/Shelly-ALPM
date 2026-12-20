const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

pub fn labelWidth(ctx: vxfw.DrawContext, label: []const u8) u16 {
    return @intCast(ctx.stringWidth(label));
}

pub fn width(ctx: vxfw.DrawContext, labels: anytype, gap: u16) u16 {
    var total: u16 = 0;
    inline for (labels, 0..) |label, index| {
        if (index > 0) total +|= gap;
        total +|= labelWidth(ctx, label);
    }
    return total;
}

pub fn column(ctx: vxfw.DrawContext, labels: anytype, index: usize, gap: u16) u16 {
    var col: u16 = 0;
    inline for (labels, 0..) |label, position| {
        if (position < index) {
            col +|= labelWidth(ctx, label);
            col +|= gap;
        }
    }
    return col;
}

test "action rows use terminal cells for translated and wide labels" {
    vxfw.DrawContext.init(.unicode);
    const ctx: vxfw.DrawContext = .{ .arena = undefined, .min = .{}, .max = .{}, .cell_size = .{ .width = 10, .height = 20 } };
    try @import("std").testing.expectEqual(@as(u16, 16), labelWidth(ctx, "[Pré-visualizar]"));
    try @import("std").testing.expectEqual(@as(u16, 6), labelWidth(ctx, "[更新]"));
    try @import("std").testing.expectEqual(@as(u16, 23), width(ctx, .{ "[Pré-visualizar]", "[Diff]" }, 1));
    try @import("std").testing.expectEqual(@as(u16, 17), column(ctx, .{ "[Pré-visualizar]", "[Diff]" }, 1, 1));
}
