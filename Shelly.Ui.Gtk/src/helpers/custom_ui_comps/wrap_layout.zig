const std = @import("std");
const bindings = @import("Shelly_Ui_Gtk");
const gtk = bindings.gtk;
const gobject = bindings.gobject;

/// Lays children out left to right at their natural width and starts a new
/// line when the next one does not fit, like a wrapping row of chips. Plain
/// GTK has no wrapping box (libadwaita's WrapBox is not used here). Set it on
/// a container with `gtk.Widget.setLayoutManager`.
pub const WrapLayout = extern struct {
    parent_instance: Parent,
    spacing: c_int,
    line_spacing: c_int,

    const Self = @This();
    pub const Parent = gtk.LayoutManager;

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "ShellyWrapLayout",
        .classInit = &Class.init,
        .parent_class = &Class.parent,
    });

    pub fn new(spacing: c_int, line_spacing: c_int) *Self {
        const self = gobject.ext.newInstance(Self, .{});
        self.spacing = spacing;
        self.line_spacing = line_spacing;
        return self;
    }

    pub fn as(self: *Self, comptime T: type) *T {
        return gobject.ext.as(T, self);
    }

    /// The line width after adding an item of width `w` to a line already
    /// `used` wide (null for an empty line), or null when the item has to
    /// start a new line. The first item of a line always fits.
    fn extend_line(used: ?c_int, w: c_int, avail: c_int, spacing: c_int) ?c_int {
        const u = used orelse return w;
        if (u + spacing + w > avail) return null;
        return u + spacing + w;
    }

    fn next_shown(from: ?*gtk.Widget) ?*gtk.Widget {
        var cur = from;
        while (cur) |c| : (cur = gtk.Widget.getNextSibling(c)) {
            if (gtk.Widget.shouldLayout(c) != 0) return c;
        }
        return null;
    }

    fn child_width(child: *gtk.Widget, avail: c_int) c_int {
        var min: c_int = 0;
        var nat: c_int = 0;
        gtk.Widget.measure(child, .horizontal, -1, &min, &nat, null, null);
        return @max(min, @min(nat, avail));
    }

    fn child_height(child: *gtk.Widget, width: c_int) c_int {
        var min: c_int = 0;
        var nat: c_int = 0;
        gtk.Widget.measure(child, .vertical, width, &min, &nat, null, null);
        return nat;
    }

    /// Breaks the shown children into lines for `width` (-1 for one line)
    /// and returns the total height. With `place` it also allocates them.
    fn walk(self: *Self, widget: *gtk.Widget, width: c_int, place: bool) c_int {
        const avail = if (width < 0) std.math.maxInt(c_int) / 2 else width;
        const rtl = gtk.Widget.getDirection(widget) == .rtl;
        var y: c_int = 0;
        var first_line = true;
        var start = next_shown(gtk.Widget.getFirstChild(widget));
        while (start) |line_start| {
            var used: ?c_int = null;
            var height: c_int = 0;
            var end: ?*gtk.Widget = line_start;
            while (end) |c| {
                const w = child_width(c, avail);
                used = extend_line(used, w, avail, self.spacing) orelse break;
                height = @max(height, child_height(c, w));
                end = next_shown(gtk.Widget.getNextSibling(c));
            }
            if (!first_line) y += self.line_spacing;
            first_line = false;
            if (place) {
                var x: c_int = 0;
                var cur: ?*gtk.Widget = line_start;
                while (cur != end) : (cur = next_shown(gtk.Widget.getNextSibling(cur.?))) {
                    const w = child_width(cur.?, avail);
                    const alloc: gtk.Allocation = .{
                        .f_x = if (rtl) avail - x - w else x,
                        .f_y = y,
                        .f_width = w,
                        .f_height = height,
                    };
                    gtk.Widget.sizeAllocate(cur.?, &alloc, -1);
                    x += w + self.spacing;
                }
            }
            y += height;
            start = end;
        }
        return y;
    }

    fn measure(
        self: *Self,
        widget: *gtk.Widget,
        orientation: gtk.Orientation,
        for_size: c_int,
        minimum: ?*c_int,
        natural: ?*c_int,
        minimum_baseline: ?*c_int,
        natural_baseline: ?*c_int,
    ) callconv(.c) void {
        var min: c_int = 0;
        var nat: c_int = 0;
        if (orientation == .horizontal) {
            var count: c_int = 0;
            var cur = next_shown(gtk.Widget.getFirstChild(widget));
            while (cur) |c| : (cur = next_shown(gtk.Widget.getNextSibling(c))) {
                var cmin: c_int = 0;
                var cnat: c_int = 0;
                gtk.Widget.measure(c, .horizontal, -1, &cmin, &cnat, null, null);
                min = @max(min, cmin);
                nat += cnat;
                count += 1;
            }
            if (count > 1) nat += self.spacing * (count - 1);
        } else {
            min = self.walk(widget, for_size, false);
            nat = min;
        }
        if (minimum) |m| m.* = min;
        if (natural) |n| n.* = nat;
        if (minimum_baseline) |b| b.* = -1;
        if (natural_baseline) |b| b.* = -1;
    }

    fn allocate(self: *Self, widget: *gtk.Widget, width: c_int, _: c_int, _: c_int) callconv(.c) void {
        _ = self.walk(widget, width, true);
    }

    fn get_request_mode(_: *Self, _: *gtk.Widget) callconv(.c) gtk.SizeRequestMode {
        return .height_for_width;
    }

    pub const Class = extern struct {
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            gtk.LayoutManager.virtual_methods.measure.implement(class, &measure);
            gtk.LayoutManager.virtual_methods.allocate.implement(class, &allocate);
            gtk.LayoutManager.virtual_methods.get_request_mode.implement(class, &get_request_mode);
        }
    };
};

/// Test helper: the line index of each width under `extend_line`.
fn test_break_lines(widths: []const c_int, avail: c_int, spacing: c_int, line_of: []u16) u16 {
    var line: u16 = 0;
    var used: ?c_int = null;
    for (widths, line_of) |w, *out| {
        if (WrapLayout.extend_line(used, w, avail, spacing)) |u| {
            used = u;
        } else {
            line += 1;
            used = w;
        }
        out.* = line;
    }
    return if (widths.len == 0) 0 else line + 1;
}

test "break_lines wraps items that do not fit the width" {
    var line_of: [3]u16 = undefined;
    try std.testing.expectEqual(1, test_break_lines(&.{ 50, 50, 50 }, 200, 8, &line_of));
    try std.testing.expectEqualSlices(u16, &.{ 0, 0, 0 }, &line_of);
    try std.testing.expectEqual(2, test_break_lines(&.{ 80, 80, 80 }, 200, 8, &line_of));
    try std.testing.expectEqualSlices(u16, &.{ 0, 0, 1 }, &line_of);
    try std.testing.expectEqual(1, test_break_lines(&.{ 96, 96 }, 200, 8, line_of[0..2]));
    try std.testing.expectEqual(3, test_break_lines(&.{ 300, 50, 250 }, 200, 8, &line_of));
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 2 }, &line_of);
    try std.testing.expectEqual(0, test_break_lines(&.{}, 200, 8, line_of[0..0]));
}
