const std = @import("std");
const bindings = @import("Shelly_Ui_Gtk");
const glib = bindings.glib;

/// packagers set the url, so it is escaped, and only a web address is a link.
pub fn linkMarkup(allocator: std.mem.Allocator, url: []const u8) ![:0]u8 {
    const escaped = glib.markupEscapeText(@ptrCast(url.ptr), @intCast(url.len));
    defer glib.free(escaped);
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://"))
        return std.fmt.allocPrintSentinel(allocator, "{s}", .{escaped}, 0);
    return std.fmt.allocPrintSentinel(allocator, "<a href=\"{s}\">{s}</a>", .{ escaped, escaped }, 0);
}

test "package links are escaped and only web addresses open" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "https://a.org/?x=1&y=2", "<a href=\"https://a.org/?x=1&amp;y=2\">https://a.org/?x=1&amp;y=2</a>" },
        .{ "https://a.org\"></a><a href=\"https://b.org", "<a href=\"https://a.org&quot;&gt;&lt;/a&gt;&lt;a href=&quot;https://b.org\">https://a.org&quot;&gt;&lt;/a&gt;&lt;a href=&quot;https://b.org</a>" },
        .{ "file:///etc/passwd", "file:///etc/passwd" },
    };
    for (cases) |case| {
        const markup = try linkMarkup(allocator, case[0]);
        defer allocator.free(markup);
        try std.testing.expectEqualStrings(case[1], markup);
    }
}
