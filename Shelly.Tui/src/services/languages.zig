const std = @import("std");
const settings = @import("../models/settings.zig");
const translations = @import("translations.zig");

const Language = settings.Language;
pub const catalog_name = translations.domain ++ ".mo";
pub const max_label_len = 63;

pub const Option = struct {
    language: Language,
    label: [max_label_len + 1]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn init(language: Language, label: []const u8) Option {
        var result: Option = .{ .language = language };
        result.setLabel(label);
        return result;
    }

    pub fn text(self: *const Option) []const u8 {
        return self.label[0..self.label_len];
    }

    fn setLabel(self: *Option, label: []const u8) void {
        const value = std.mem.trim(u8, label, " \t\r\n");
        if (value.len == 0 or value.len > max_label_len or !std.unicode.utf8ValidateSlice(value)) return;
        for (value) |byte| {
            if (byte < 0x20 or byte == 0x7f) return;
        }
        @memcpy(self.label[0..value.len], value);
        self.label_len = @intCast(value.len);
    }
};

pub fn discover(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    extra: ?Language,
) std.mem.Allocator.Error![]Option {
    var list: std.ArrayList(Option) = .empty;
    errdefer list.deinit(allocator);

    try appendUnique(allocator, &list, .{ .language = .{} });
    try appendUnique(allocator, &list, Option.init(Language.fromCode("en").?, "English"));

    const root = try localeRoot(allocator, env);
    defer allocator.free(root);
    try scanRoot(allocator, &list, io, root);

    if (extra) |language| try appendUnique(allocator, &list, Option.init(language, language.slice()));
    if (list.items.len > 2) std.mem.sort(Option, list.items[2..], {}, lessThanCode);
    return list.toOwnedSlice(allocator);
}

pub fn localeRoot(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) std.mem.Allocator.Error![:0]const u8 {
    if (env.get("SHELLY_LOCALE_DIR")) |directory| {
        if (directory.len > 0 and std.fs.path.isAbsolute(directory)) return allocator.dupeSentinel(u8, directory, 0);
    }
    return allocator.dupeSentinel(u8, "/usr/share/locale", 0);
}

fn scanRoot(allocator: std.mem.Allocator, list: *std.ArrayList(Option), io: std.Io, root: []const u8) std.mem.Allocator.Error!void {
    var root_dir = std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch return;
    defer root_dir.close(io);
    var iterator = root_dir.iterate();
    while (true) {
        const entry = (iterator.next(io) catch return) orelse return;
        if (entry.kind != .directory and entry.kind != .unknown and entry.kind != .sym_link) continue;
        const language = Language.fromCode(entry.name) orelse continue;
        const option = loadOption(allocator, root_dir, io, entry.name, language) orelse continue;
        try appendUnique(allocator, list, option);
    }
}

fn loadOption(allocator: std.mem.Allocator, root: std.Io.Dir, io: std.Io, code: []const u8, language: Language) ?Option {
    var language_dir = root.openDir(io, code, .{}) catch return null;
    defer language_dir.close(io);
    var messages = language_dir.openDir(io, "LC_MESSAGES", .{}) catch return null;
    defer messages.close(io);
    const bytes = messages.readFileAlloc(io, catalog_name, allocator, .limited(4 * 1024 * 1024)) catch return null;
    defer allocator.free(bytes);

    var option = Option.init(language, code);
    if (moHeaderField(bytes, "X-Language-Name:")) |label| option.setLabel(label);
    return option;
}

fn moHeaderField(bytes: []const u8, key: []const u8) ?[]const u8 {
    if (bytes.len < 28) return null;
    const magic_little = std.mem.readInt(u32, bytes[0..4], .little);
    const endian: std.builtin.Endian = if (magic_little == 0x950412de)
        .little
    else if (std.mem.readInt(u32, bytes[0..4], .big) == 0x950412de)
        .big
    else
        return null;

    const count: usize = @intCast(std.mem.readInt(u32, bytes[8..12], endian));
    const originals: usize = @intCast(std.mem.readInt(u32, bytes[12..16], endian));
    const translations_offset: usize = @intCast(std.mem.readInt(u32, bytes[16..20], endian));
    if (originals > bytes.len or translations_offset > bytes.len) return null;

    const original_capacity = (bytes.len - originals) / 8;
    const translation_capacity = (bytes.len - translations_offset) / 8;
    if (count > @min(original_capacity, translation_capacity)) return null;

    for (0..count) |index| {
        const original = originals + index * 8;
        const original_len = std.mem.readInt(u32, bytes[original..][0..4], endian);
        if (original_len != 0) continue;

        const translation = translations_offset + index * 8;
        const length: usize = @intCast(std.mem.readInt(u32, bytes[translation..][0..4], endian));
        const position: usize = @intCast(std.mem.readInt(u32, bytes[translation + 4 ..][0..4], endian));
        if (position > bytes.len or length > bytes.len - position) return null;
        return headerField(bytes[position..][0..length], key);
    }
    return null;
}

fn headerField(header: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, key)) {
            return std.mem.trim(u8, trimmed[key.len..], " \t\r");
        }
    }
    return null;
}

fn appendUnique(allocator: std.mem.Allocator, list: *std.ArrayList(Option), option: Option) std.mem.Allocator.Error!void {
    for (list.items) |existing| {
        if (Language.eql(existing.language, option.language)) return;
    }
    try list.append(allocator, option);
}

fn lessThanCode(_: void, a: Option, b: Option) bool {
    return std.mem.lessThan(u8, a.language.slice(), b.language.slice());
}

fn writeMo(allocator: std.mem.Allocator, header: []const u8) ![]u8 {
    return writeMoEndian(allocator, header, .little);
}

fn writeMoEndian(allocator: std.mem.Allocator, header: []const u8, endian: std.builtin.Endian) ![]u8 {
    const original_table = 28;
    const translation_table = original_table + 8;
    const data = translation_table + 8;
    const bytes = try allocator.alloc(u8, data + header.len);
    @memset(bytes, 0);
    std.mem.writeInt(u32, bytes[0..4], 0x950412de, endian);
    std.mem.writeInt(u32, bytes[8..12], 1, endian);
    std.mem.writeInt(u32, bytes[12..16], original_table, endian);
    std.mem.writeInt(u32, bytes[16..20], translation_table, endian);
    std.mem.writeInt(u32, bytes[translation_table..][0..4], @intCast(header.len), endian);
    std.mem.writeInt(u32, bytes[translation_table + 4 ..][0..4], data, endian);
    @memcpy(bytes[data..], header);
    return bytes;
}

test "only system and English are built in" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("SHELLY_LOCALE_DIR", root);

    const options = try discover(std.testing.allocator, std.testing.io, &env, null);
    defer std.testing.allocator.free(options);

    try std.testing.expectEqual(@as(usize, 2), options.len);
    try std.testing.expectEqual(@as(usize, 0), options[0].text().len);
    try std.testing.expectEqualStrings("English", options[1].text());
}

test "discovery reads the language name from the catalog header" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "pt_BR/LC_MESSAGES");
    try temporary.dir.createDirPath(std.testing.io, "pt_PT/LC_MESSAGES");
    const brazil = try writeMo(std.testing.allocator, "Content-Type: text/plain; charset=UTF-8\nX-Language-Name: Português (Brasil)\n");
    defer std.testing.allocator.free(brazil);
    const portugal = try writeMo(std.testing.allocator, "Content-Type: text/plain; charset=UTF-8\nX-Language-Name: Português (Portugal)\n");
    defer std.testing.allocator.free(portugal);
    var file = try temporary.dir.createFile(std.testing.io, "pt_BR/LC_MESSAGES/" ++ catalog_name, .{});
    try file.writeStreamingAll(std.testing.io, brazil);
    file.close(std.testing.io);
    file = try temporary.dir.createFile(std.testing.io, "pt_PT/LC_MESSAGES/" ++ catalog_name, .{});
    try file.writeStreamingAll(std.testing.io, portugal);
    file.close(std.testing.io);
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("SHELLY_LOCALE_DIR", root);

    const options = try discover(std.testing.allocator, std.testing.io, &env, null);
    defer std.testing.allocator.free(options);
    var found_brazil = false;
    var found_portugal = false;
    for (options) |option| {
        if (std.mem.eql(u8, option.language.slice(), "pt_BR")) {
            try std.testing.expectEqualStrings("Português (Brasil)", option.text());
            found_brazil = true;
        } else if (std.mem.eql(u8, option.language.slice(), "pt_PT")) {
            try std.testing.expectEqualStrings("Português (Portugal)", option.text());
            found_portugal = true;
        }
    }
    try std.testing.expect(found_brazil);
    try std.testing.expect(found_portugal);
}

test "discovered catalogs without metadata use the code as their label" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "de_DE/LC_MESSAGES");
    const bytes = try writeMo(std.testing.allocator, "Content-Type: text/plain; charset=UTF-8\n");
    defer std.testing.allocator.free(bytes);
    var file = try temporary.dir.createFile(std.testing.io, "de_DE/LC_MESSAGES/" ++ catalog_name, .{});
    try file.writeStreamingAll(std.testing.io, bytes);
    file.close(std.testing.io);
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("SHELLY_LOCALE_DIR", root);

    const options = try discover(std.testing.allocator, std.testing.io, &env, null);
    defer std.testing.allocator.free(options);
    for (options) |option| {
        if (std.mem.eql(u8, option.language.slice(), "de_DE")) {
            try std.testing.expectEqualStrings("de_DE", option.text());
            return;
        }
    }
    return error.GermanCatalogMissing;
}

test "MO header parsing handles big-endian catalogs" {
    const bytes = try writeMoEndian(std.testing.allocator, "X-Language-Name: Deutsch\n", .big);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("Deutsch", moHeaderField(bytes, "X-Language-Name:").?);
}

test "MO header parsing rejects malformed tables" {
    try std.testing.expect(moHeaderField("garbage", "X-Language-Name:") == null);
    const bytes = try writeMo(std.testing.allocator, "X-Language-Name: Deutsch\n");
    defer std.testing.allocator.free(bytes);
    std.mem.writeInt(u32, bytes[8..12], std.math.maxInt(u32), .little);
    try std.testing.expect(moHeaderField(bytes, "X-Language-Name:") == null);
}

test "discovery follows symlinked language directories" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(std.testing.io, "real_de/LC_MESSAGES");
    const bytes = try writeMo(std.testing.allocator, "X-Language-Name: Deutsch\n");
    defer std.testing.allocator.free(bytes);
    var file = try temporary.dir.createFile(std.testing.io, "real_de/LC_MESSAGES/" ++ catalog_name, .{});
    try file.writeStreamingAll(std.testing.io, bytes);
    file.close(std.testing.io);
    try temporary.dir.symLink(std.testing.io, "real_de", "de_DE", .{});
    const root = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("SHELLY_LOCALE_DIR", root);

    const options = try discover(std.testing.allocator, std.testing.io, &env, null);
    defer std.testing.allocator.free(options);
    for (options) |option| {
        if (std.mem.eql(u8, option.language.slice(), "de_DE")) {
            try std.testing.expectEqualStrings("Deutsch", option.text());
            return;
        }
    }
    return error.GermanCatalogMissing;
}

test "locale root uses the standard path unless overridden" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("SHELLY_LOCALE_DIR", directory);

    const overridden = try localeRoot(std.testing.allocator, &env);
    defer std.testing.allocator.free(overridden);
    try std.testing.expectEqualStrings(directory, overridden);

    _ = env.swapRemove("SHELLY_LOCALE_DIR");
    const standard = try localeRoot(std.testing.allocator, &env);
    defer std.testing.allocator.free(standard);
    try std.testing.expectEqualStrings("/usr/share/locale", standard);

    try env.put("SHELLY_LOCALE_DIR", "relative/locale");
    const relative = try localeRoot(std.testing.allocator, &env);
    defer std.testing.allocator.free(relative);
    try std.testing.expectEqualStrings("/usr/share/locale", relative);
}
