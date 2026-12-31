const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const runtime = @import("../../runtime.zig");
const url_opener = @import("../../services/url_opener.zig");
const detail_format = @import("detail_format.zig");
const Allocator = std.mem.Allocator;

pub const Region = struct {
    uri: []const u8,
    row: u16,
    col_start: u16,
    col_end: u16,
};

pub const LinkRegions = struct {
    allocator: Allocator = undefined,
    open: *const fn (url_opener.Service, []const u8) url_opener.Service.Error!void = url_opener.Service.open,
    regions: std.ArrayListUnmanaged(Region) = .empty,
    failure: ?url_opener.Service.Error = null,
    hovering: bool = false,

    pub fn init(allocator: Allocator) LinkRegions {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LinkRegions) void {
        self.clear();
        self.regions.deinit(self.allocator);
    }

    fn clear(self: *LinkRegions) void {
        for (self.regions.items) |region| self.allocator.free(region.uri);
        self.regions.clearRetainingCapacity();
    }

    pub fn collect(self: *LinkRegions, surface: vxfw.Surface) Allocator.Error!void {
        self.clear();
        errdefer self.clear();
        const width = surface.size.width;
        if (width == 0) return;
        for (0..surface.size.height) |row_index| {
            const row: u16 = @intCast(row_index);
            const cells = surface.buffer[row_index * width ..][0..width];
            var col: u16 = 0;
            while (col < width) {
                const uri = cells[col].link.uri;
                if (uri.len == 0) {
                    col += 1;
                    continue;
                }
                var end = col + 1;
                while (end < width and std.mem.eql(u8, cells[end].link.uri, uri)) : (end += 1) {}
                const owned = try self.allocator.dupe(u8, uri);
                errdefer self.allocator.free(owned);
                try self.regions.append(self.allocator, .{
                    .uri = owned,
                    .row = row,
                    .col_start = col,
                    .col_end = end,
                });
                col = end;
            }
        }
    }

    pub fn hit(self: *const LinkRegions, row: u16, col: u16) ?[]const u8 {
        for (self.regions.items) |region| {
            if (region.row == row and col >= region.col_start and col < region.col_end) return region.uri;
        }
        return null;
    }

    pub fn takeFailure(self: *LinkRegions) ?url_opener.Service.Error {
        const failure = self.failure;
        self.failure = null;
        return failure;
    }

    pub fn handleEvent(self: *LinkRegions, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        switch (event) {
            .mouse => |mouse| {
                if (mouse.row < 0 or mouse.col < 0) return;
                const uri = self.hit(@intCast(mouse.row), @intCast(mouse.col));
                const hovering = uri != null;
                if (hovering != self.hovering) {
                    self.hovering = hovering;
                    try ctx.setMouseShape(if (hovering) .pointer else .default);
                }
                if (mouse.type == .press and mouse.button == .left) {
                    if (uri) |target| {
                        const service: url_opener.Service = .{ .io = runtime.io };
                        self.open(service, target) catch |err| {
                            self.failure = err;
                        };
                        ctx.consumeAndRedraw();
                    }
                    return;
                }
            },
            .mouse_leave => {
                if (self.hovering) {
                    self.hovering = false;
                    try ctx.setMouseShape(.default);
                }
            },
            else => {},
        }
    }
};

pub const DetailsContext = struct {
    data: *anyopaque,
    regions: *LinkRegions,
    action: ?vxfw.Widget = null,
    action_row: u16 = 0,
    viewport_height: u16 = 0,
    display: detail_format.FileSizeDisplay = .auto,
};

pub fn contextEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const details: *const DetailsContext = @ptrCast(@alignCast(ptr));
    try details.regions.handleEvent(ctx, event);
}

var test_calls: usize = 0;
var test_uri: []const u8 = "";

fn testOpen(_: url_opener.Service, uri: []const u8) url_opener.Service.Error!void {
    test_calls += 1;
    test_uri = uri;
}

fn testFail(_: url_opener.Service, _: []const u8) url_opener.Service.Error!void {
    return error.NoLauncher;
}

fn linkedSurface(alloc: Allocator, width: u16, height: u16, uri: []const u8) !vxfw.Surface {
    const surface = try vxfw.Surface.init(alloc, .{ .userdata = undefined, .drawFn = undefined }, .{ .width = width, .height = height });
    @memset(surface.buffer, .{});
    for (0..height) |row| {
        for (2..@min(width, 6)) |col| {
            surface.buffer[row * width + col].link = .{ .uri = uri };
        }
    }
    return surface;
}

test "collect coalesces linked cells and ignores labels" {
    const alloc = std.testing.allocator;
    var regions = LinkRegions.init(alloc);
    defer regions.deinit();
    const uri = "https://example.org/project";
    const surface = try linkedSurface(alloc, 10, 2, uri);
    defer alloc.free(surface.buffer);
    try regions.collect(surface);
    try std.testing.expectEqual(@as(usize, 2), regions.regions.items.len);
    try std.testing.expectEqualStrings(uri, regions.hit(0, 2).?);
    try std.testing.expectEqualStrings(uri, regions.hit(0, 5).?);
    try std.testing.expectEqualStrings(uri, regions.hit(1, 3).?);
    try std.testing.expect(regions.hit(0, 0) == null);
    try std.testing.expect(regions.hit(0, 6) == null);
    try std.testing.expect(regions.hit(2, 2) == null);
}

test "collect replaces previous regions without leaking" {
    const alloc = std.testing.allocator;
    var regions = LinkRegions.init(alloc);
    defer regions.deinit();
    const first = try linkedSurface(alloc, 10, 1, "https://example.org/first");
    defer alloc.free(first.buffer);
    try regions.collect(first);
    const second = try linkedSurface(alloc, 10, 1, "https://example.org/second");
    defer alloc.free(second.buffer);
    try regions.collect(second);
    try std.testing.expectEqual(@as(usize, 1), regions.regions.items.len);
    try std.testing.expectEqualStrings("https://example.org/second", regions.hit(0, 2).?);
}

test "primary press opens the hit URI and consumes the event" {
    const alloc = std.testing.allocator;
    var regions = LinkRegions.init(alloc);
    defer regions.deinit();
    regions.open = testOpen;
    const surface = try linkedSurface(alloc, 10, 1, "https://example.org/click");
    defer alloc.free(surface.buffer);
    try regions.collect(surface);
    test_calls = 0;
    test_uri = "";
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
    defer events.cmds.deinit(alloc);
    try regions.handleEvent(&events, .{ .mouse = .{ .row = 0, .col = 3, .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 1), test_calls);
    try std.testing.expectEqualStrings("https://example.org/click", test_uri);
    try std.testing.expect(events.consume_event);
}

test "press outside a link does not open or consume" {
    const alloc = std.testing.allocator;
    var regions = LinkRegions.init(alloc);
    defer regions.deinit();
    regions.open = testOpen;
    const surface = try linkedSurface(alloc, 10, 1, "https://example.org/click");
    defer alloc.free(surface.buffer);
    try regions.collect(surface);
    test_calls = 0;
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
    defer events.cmds.deinit(alloc);
    try regions.handleEvent(&events, .{ .mouse = .{ .row = 0, .col = 0, .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 0), test_calls);
    try std.testing.expect(!events.consume_event);
}

test "open failures are recorded for the footer" {
    const alloc = std.testing.allocator;
    var regions = LinkRegions.init(alloc);
    defer regions.deinit();
    regions.open = testFail;
    const surface = try linkedSurface(alloc, 10, 1, "https://example.org/click");
    defer alloc.free(surface.buffer);
    try regions.collect(surface);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
    defer events.cmds.deinit(alloc);
    try regions.handleEvent(&events, .{ .mouse = .{ .row = 0, .col = 3, .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expect(events.consume_event);
    try std.testing.expectEqual(error.NoLauncher, regions.takeFailure().?);
    try std.testing.expect(regions.takeFailure() == null);
}

test "contextEvent forwards to the page regions" {
    const alloc = std.testing.allocator;
    var regions = LinkRegions.init(alloc);
    defer regions.deinit();
    regions.open = testOpen;
    const surface = try linkedSurface(alloc, 10, 1, "https://example.org/context");
    defer alloc.free(surface.buffer);
    try regions.collect(surface);
    var data: u8 = 0;
    const details: DetailsContext = .{ .data = &data, .regions = &regions };
    test_calls = 0;
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
    defer events.cmds.deinit(alloc);
    try contextEvent(@constCast(&details), &events, .{ .mouse = .{ .row = 0, .col = 2, .button = .left, .type = .press, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 1), test_calls);
    try std.testing.expectEqualStrings("https://example.org/context", test_uri);
}

test "hover shape only changes when the pointer enters or leaves a link" {
    const alloc = std.testing.allocator;
    var regions = LinkRegions.init(alloc);
    defer regions.deinit();
    const surface = try linkedSurface(alloc, 10, 1, "https://example.org/hover");
    defer alloc.free(surface.buffer);
    try regions.collect(surface);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
    defer events.cmds.deinit(alloc);

    try regions.handleEvent(&events, .{ .mouse = .{ .row = 0, .col = 3, .button = .none, .type = .motion, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 1), events.cmds.items.len);
    try std.testing.expect(regions.hovering);

    events.cmds.clearRetainingCapacity();
    events.redraw = false;
    try regions.handleEvent(&events, .{ .mouse = .{ .row = 0, .col = 4, .button = .none, .type = .motion, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 0), events.cmds.items.len);
    try std.testing.expect(!events.redraw);

    try regions.handleEvent(&events, .{ .mouse = .{ .row = 0, .col = 0, .button = .none, .type = .motion, .mods = .{} } });
    try std.testing.expectEqual(@as(usize, 1), events.cmds.items.len);
    try std.testing.expect(!regions.hovering);

    events.cmds.clearRetainingCapacity();
    events.redraw = false;
    try regions.handleEvent(&events, .mouse_leave);
    try std.testing.expectEqual(@as(usize, 0), events.cmds.items.len);
    try std.testing.expect(!events.redraw);
}
