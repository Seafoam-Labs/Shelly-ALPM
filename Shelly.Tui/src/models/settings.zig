const std = @import("std");
const keybindings = @import("../services/keybindings.zig");
const translations = @import("../services/translations.zig");

pub const header_styles = [_]HeaderIcons{ .none, .nerd_font, .ascii };
pub const appimage_index: usize = 2;
pub const atoll_index: usize = 3;
pub const header_index: usize = 4;
pub const language_index: usize = 5;
pub const screenshots_index: usize = 6;
pub const footer_shortcuts_index: usize = 7;
pub const expanded_mouse_index: usize = 8;
pub const keybindings_index: usize = 9;
pub const save_index: usize = 10;
pub const discard_index: usize = 11;

pub const max_language_code_len = 31;

pub const Language = struct {
    bytes: [max_language_code_len]u8 = @splat(0),
    len: u8 = 0,

    pub fn fromCode(code: []const u8) ?Language {
        if (code.len > max_language_code_len) return null;
        if (code.len > 0 and !std.ascii.isAlphanumeric(code[0])) return null;
        for (code) |byte| {
            if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '@')) return null;
        }
        var result: Language = .{};
        @memcpy(result.bytes[0..code.len], code);
        result.len = @intCast(code.len);
        return result;
    }

    /// Borrows the stored bytes; do not retain the slice beyond this value's lifetime.
    pub fn slice(self: *const Language) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn eql(a: Language, b: Language) bool {
        return std.mem.eql(u8, a.slice(), b.slice());
    }
};

pub fn aurUrl(atoll: bool) []const u8 {
    return if (atoll) "https://atoll.seafoam-labs.org" else "https://aur.archlinux.org";
}

pub const HeaderIcons = enum {
    none,
    nerd_font,
    ascii,

    pub fn title(self: HeaderIcons) []const u8 {
        return switch (self) {
            .none => translations._("Text only"),
            .nerd_font => "Nerd Font",
            .ascii => "ASCII",
        };
    }
};

pub fn isAtollUrl(url: []const u8) bool {
    const base = @import("std").mem.trimEnd(u8, @import("std").mem.trim(u8, url, " \t\r\n"), "/");
    return @import("std").ascii.eqlIgnoreCase(base, aurUrl(true));
}

/// Frontend preferences and the current shared CLI AUR source.
pub const Settings = struct {
    keybindings: keybindings.Config = .{},
    aur_enabled: bool = false,
    atoll_aur_enabled: bool = false,
    flatpak_enabled: bool = false,
    appimage_enabled: bool = false,
    header_icons: HeaderIcons = .none,
    language: Language = .{},
    show_flatpak_screenshots: bool = true,
    show_footer_shortcuts: bool = true,
    expanded_mouse_support: bool = false,

    pub fn eql(self: Settings, other: Settings) bool {
        return self.appimage_enabled == other.appimage_enabled and self.keybindings.eql(other.keybindings) and self.atoll_aur_enabled == other.atoll_aur_enabled and self.aur_enabled == other.aur_enabled and self.flatpak_enabled == other.flatpak_enabled and self.header_icons == other.header_icons and Language.eql(self.language, other.language) and self.show_flatpak_screenshots == other.show_flatpak_screenshots and self.show_footer_shortcuts == other.show_footer_shortcuts and self.expanded_mouse_support == other.expanded_mouse_support;
    }
};

test "Atoll detection checks the configured source rather than a hostname substring" {
    try std.testing.expect(isAtollUrl("https://atoll.seafoam-labs.org///"));
    try std.testing.expect(!isAtollUrl("https://aur.archlinux.org"));
    try std.testing.expect(!isAtollUrl("https://atoll.seafoam-labs.org.example.invalid"));
    try std.testing.expect(!isAtollUrl("https://example.invalid/atoll.seafoam-labs.org"));
}

test "language codes are bounded, validated, and compared by value" {
    const empty = Language.fromCode("").?;
    const english = Language.fromCode("en").?;
    const portuguese = Language.fromCode("pt_BR").?;

    try std.testing.expectEqual(@as(usize, 0), empty.slice().len);
    try std.testing.expectEqualStrings("en", english.slice());
    try std.testing.expectEqualStrings("pt_BR", portuguese.slice());
    try std.testing.expect(Language.eql(english, Language.fromCode("en").?));
    try std.testing.expect(!Language.eql(english, portuguese));

    try std.testing.expect(Language.fromCode("bad/code") == null);
    try std.testing.expect(Language.fromCode("bad code") == null);
    try std.testing.expect(Language.fromCode("..") == null);
    try std.testing.expect(Language.fromCode("-") == null);
    try std.testing.expect(Language.fromCode("@") == null);
    const too_long: [max_language_code_len + 1]u8 = @splat('x');
    try std.testing.expect(Language.fromCode(&too_long) == null);
}
