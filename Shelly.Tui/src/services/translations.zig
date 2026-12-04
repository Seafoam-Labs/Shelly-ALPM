const std = @import("std");

pub const domain = "shelly-tui";
pub const default_locale_dir: [:0]const u8 = "/usr/share/locale";

const LC_ALL: c_int = 6;

extern fn setlocale(category: c_int, locale: [*:0]const u8) ?[*:0]const u8;
extern fn bindtextdomain(domainname: [*:0]const u8, dirname: [*:0]const u8) ?[*:0]const u8;
extern fn bind_textdomain_codeset(domainname: [*:0]const u8, codeset: [*:0]const u8) ?[*:0]const u8;
extern fn textdomain(domainname: [*:0]const u8) ?[*:0]const u8;
extern fn dgettext(domainname: [*:0]const u8, msgid: [*:0]const u8) [*:0]const u8;
extern fn dngettext(domainname: [*:0]const u8, msgid1: [*:0]const u8, msgid2: [*:0]const u8, n: c_ulong) [*:0]const u8;
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub fn init() bool {
    return initWith(null, null);
}

pub fn initWithLocale(override_locale: ?[]const u8) bool {
    return initWith(override_locale, null);
}

pub fn initWith(override_locale: ?[]const u8, locale_dir: ?[:0]const u8) bool {
    _ = setlocale(LC_ALL, "");

    if (override_locale) |locale| {
        var locale_buffer: [64]u8 = undefined;
        const value = std.mem.printSentinel(&locale_buffer, "{s}", .{locale}, 0) catch return false;
        _ = setenv("LANGUAGE", value.ptr, 1);
    }

    const directory = locale_dir orelse default_locale_dir;
    const directory_ok = bindtextdomain(domain, directory.ptr) != null;
    const codeset_ok = bind_textdomain_codeset(domain, "UTF-8") != null;
    const domain_ok = textdomain(domain) != null;
    return directory_ok and codeset_ok and domain_ok;
}

pub fn _(msgid: [:0]const u8) [:0]const u8 {
    return std.mem.span(dgettext(domain, msgid.ptr));
}

pub fn N_(msgid: [:0]const u8) [:0]const u8 {
    return msgid;
}

pub fn ngettext(singular: [:0]const u8, plural: [:0]const u8, n: c_ulong) [:0]const u8 {
    return std.mem.span(dngettext(domain, singular.ptr, plural.ptr, n));
}

pub fn ngettextCount(singular: [:0]const u8, plural: [:0]const u8, n: usize) [:0]const u8 {
    const limit: usize = std.math.maxInt(c_ulong);
    return ngettext(singular, plural, @intCast(@min(n, limit)));
}

// Contextual MO entries use "msgctxt\x04msgid" as their lookup key.
fn contextualKey(buffer: []u8, context: [:0]const u8, msgid: [:0]const u8) ?[:0]u8 {
    return std.mem.printSentinel(buffer, "{s}\x04{s}", .{ context, msgid }, 0) catch null;
}

pub fn pgettext(context: [:0]const u8, msgid: [:0]const u8) [:0]const u8 {
    const key = contextualKey(&context_buffer, context, msgid) orelse return msgid;
    const translated = dgettext(domain, key.ptr);
    if (@intFromPtr(translated) == @intFromPtr(key.ptr)) return msgid;
    return std.mem.span(translated);
}

pub fn npgettext(context: [:0]const u8, singular: [:0]const u8, plural: [:0]const u8, n: c_ulong) [:0]const u8 {
    const singular_key = contextualKey(&context_buffer, context, singular) orelse return ngettext(singular, plural, n);
    const plural_key = contextualKey(&plural_context_buffer, context, plural) orelse return ngettext(singular, plural, n);
    const translated = dngettext(domain, singular_key.ptr, plural_key.ptr, n);
    if (@intFromPtr(translated) == @intFromPtr(singular_key.ptr) or @intFromPtr(translated) == @intFromPtr(plural_key.ptr))
        return ngettext(singular, plural, n);
    return std.mem.span(translated);
}

threadlocal var context_buffer: [512]u8 = undefined;
threadlocal var plural_context_buffer: [512]u8 = undefined;

test "N_ returns the source message without a lookup" {
    const marker = N_;
    try std.testing.expectEqualStrings("Install", marker("Install"));
}

test "uninitialized lookups fall back to the source text" {
    const simple = @This()._;
    const plural = ngettext;
    const count = ngettextCount;
    const context = pgettext;
    const contextual = npgettext;
    try std.testing.expectEqualStrings("Install", simple("Install"));
    try std.testing.expectEqualStrings("{d} packages", plural("{d} package", "{d} packages", 2));
    try std.testing.expectEqualStrings("{d} packages", count("{d} package", "{d} packages", 2));
    try std.testing.expectEqualStrings("Open", context("verb", "Open"));
    try std.testing.expectEqualStrings("{d} file", contextual("file", "{d} file", "{d} files", 1));
    try std.testing.expectEqualStrings("{d} files", contextual("file", "{d} file", "{d} files", 2));
}

test "initWith binds the requested locale directory" {
    const simple = @This()._;
    try std.testing.expect(initWith("C", "/nonexistent/shelly-tui-locale"));
    try std.testing.expectEqualStrings("Install", simple("Install"));
}

test "qualified underscore calls are usable from consumers" {
    const translations = @This();
    const msgid: [:0]const u8 = "Install";
    try std.testing.expectEqualStrings("Install", translations._(msgid));
}
