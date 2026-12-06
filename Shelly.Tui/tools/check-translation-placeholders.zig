const std = @import("std");

const Placeholder = struct {
    kind: u8,
    index: usize,
    indexed: bool,

    fn lessThan(_: void, a: Placeholder, b: Placeholder) bool {
        if (a.kind != b.kind) return a.kind < b.kind;
        return a.index < b.index;
    }
};

fn placeholdersEqual(a: []const Placeholder, b: []const Placeholder) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.kind != y.kind or x.index != y.index) return false;
    }
    return true;
}

const Field = union(enum) {
    none,
    msgctxt,
    msgid,
    msgid_plural,
    msgstr,
    msgstr_index: usize,
};

const Entry = struct {
    msgid: std.ArrayList(u8) = .empty,
    msgid_plural: std.ArrayList(u8) = .empty,
    msgstr: std.ArrayList(u8) = .empty,
    forms: std.ArrayList(std.ArrayList(u8)) = .empty,

    fn reset(self: *Entry) void {
        self.* = .{};
    }

    fn form(self: *Entry, allocator: std.mem.Allocator, index: usize) !*std.ArrayList(u8) {
        while (self.forms.items.len <= index) try self.forms.append(allocator, .empty);
        return &self.forms.items[index];
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("usage: zig run tools/check-translation-placeholders.zig -- <catalog.po|pot>...\n", .{});
        std.process.exit(2);
    }

    var failed = false;
    for (args[1..]) |path| {
        var arena = std.heap.ArenaAllocator.init(init.gpa);
        defer arena.deinit();
        const allocator = arena.allocator();
        const bytes = std.Io.Dir.cwd().readFileAlloc(init.io, path, allocator, .limited(16 * 1024 * 1024)) catch |err| {
            std.debug.print("{s}: could not read: {s}\n", .{ path, @errorName(err) });
            failed = true;
            continue;
        };
        const result = checkCatalog(allocator, path, bytes) catch |err| {
            std.debug.print("{s}: validation failed: {s}\n", .{ path, @errorName(err) });
            failed = true;
            continue;
        };
        if (!result) failed = true;
    }
    if (failed) std.process.exit(1);
}

fn checkCatalog(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !bool {
    var entry: Entry = .{};
    var field: Field = .none;
    var checked: usize = 0;
    var ok = true;

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) {
            if (!finishEntry(allocator, path, &entry, &checked)) ok = false;
            entry.reset();
            field = .none;
            continue;
        }
        if (line[0] == '#') continue;

        if (std.mem.startsWith(u8, line, "msgid_plural ")) {
            field = .msgid_plural;
            try appendQuoted(allocator, &entry.msgid_plural, line, "msgid_plural ".len);
        } else if (std.mem.startsWith(u8, line, "msgid ")) {
            field = .msgid;
            try appendQuoted(allocator, &entry.msgid, line, "msgid ".len);
        } else if (std.mem.startsWith(u8, line, "msgctxt ")) {
            field = .msgctxt;
        } else if (std.mem.startsWith(u8, line, "msgstr[")) {
            const close = std.mem.indexOfScalar(u8, line, ']') orelse {
                std.debug.print("{s}: malformed msgstr index\n", .{path});
                ok = false;
                continue;
            };
            const index = std.fmt.parseInt(usize, line["msgstr[".len..close], 10) catch {
                std.debug.print("{s}: malformed msgstr index\n", .{path});
                ok = false;
                continue;
            };
            field = .{ .msgstr_index = index };
            const form = entry.form(allocator, index) catch {
                ok = false;
                continue;
            };
            try appendQuoted(allocator, form, line, close + 1);
        } else if (std.mem.startsWith(u8, line, "msgstr ")) {
            field = .msgstr;
            try appendQuoted(allocator, &entry.msgstr, line, "msgstr ".len);
        } else if (line[0] == '"') {
            switch (field) {
                .none, .msgctxt => {},
                .msgid => try appendContinuation(allocator, &entry.msgid, line),
                .msgid_plural => try appendContinuation(allocator, &entry.msgid_plural, line),
                .msgstr => try appendContinuation(allocator, &entry.msgstr, line),
                .msgstr_index => |index| {
                    const form = entry.form(allocator, index) catch {
                        ok = false;
                        continue;
                    };
                    try appendContinuation(allocator, form, line);
                },
            }
        }
    }
    if (!finishEntry(allocator, path, &entry, &checked)) ok = false;
    if (ok) std.debug.print("{s}: checked {d} entries\n", .{ path, checked });
    return ok;
}

fn finishEntry(allocator: std.mem.Allocator, path: []const u8, entry: *Entry, checked: *usize) bool {
    if (entry.msgid.items.len == 0) return true;
    checked.* += 1;
    const source = tokenize(allocator, entry.msgid.items) catch |err| {
        report(path, entry.msgid.items, @errorName(err));
        return false;
    };
    defer allocator.free(source);
    if (entry.msgid_plural.items.len > 0) {
        const plural = tokenize(allocator, entry.msgid_plural.items) catch |err| {
            report(path, entry.msgid.items, @errorName(err));
            return false;
        };
        defer allocator.free(plural);
        if (!placeholdersEqual(source, plural)) {
            report(path, entry.msgid.items, "singular/plural source placeholders differ");
            return false;
        }
    }

    var ok = true;
    if (entry.msgstr.items.len > 0 and !checkTranslation(allocator, path, entry.msgid.items, entry.msgstr.items, source)) ok = false;
    for (entry.forms.items) |form| {
        if (form.items.len > 0 and !checkTranslation(allocator, path, entry.msgid.items, form.items, source)) ok = false;
    }
    return ok;
}

fn checkTranslation(allocator: std.mem.Allocator, path: []const u8, msgid: []const u8, translation: []const u8, source: []const Placeholder) bool {
    const actual = tokenize(allocator, translation) catch |err| {
        report(path, msgid, @errorName(err));
        return false;
    };
    defer allocator.free(actual);
    if (!placeholdersEqual(source, actual)) {
        report(path, msgid, "translation placeholders differ from source");
        return false;
    }
    return true;
}

fn tokenize(allocator: std.mem.Allocator, text: []const u8) ![]Placeholder {
    var list: std.ArrayList(Placeholder) = .empty;
    errdefer list.deinit(allocator);
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '{' and index + 1 < text.len and text[index + 1] == '{') {
            index += 2;
            continue;
        }
        if (text[index] == '}' and index + 1 < text.len and text[index + 1] == '}') {
            index += 2;
            continue;
        }
        if (text[index] != '{') {
            index += 1;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, text, index + 1, '}') orelse return error.UnclosedPlaceholder;
        const token = text[index + 1 .. end];
        if (token.len == 0 or (token[0] != 'd' and token[0] != 's')) return error.UnsupportedPlaceholder;
        var placeholder: Placeholder = .{ .kind = token[0], .index = 0, .indexed = false };
        if (token.len > 1) {
            placeholder.index = std.fmt.parseInt(usize, token[1..], 10) catch return error.UnsupportedPlaceholder;
            placeholder.indexed = true;
        }
        try list.append(allocator, placeholder);
        index = end + 1;
    }
    if (list.items.len > 1) {
        for (list.items) |placeholder| {
            if (!placeholder.indexed) return error.UnindexedPlaceholder;
        }
    } else if (list.items.len == 1) {
        list.items[0].index = 0;
    }
    std.mem.sort(Placeholder, list.items, {}, Placeholder.lessThan);
    return list.toOwnedSlice(allocator);
}

fn appendQuoted(allocator: std.mem.Allocator, target: *std.ArrayList(u8), line: []const u8, key_len: usize) !void {
    const start = std.mem.indexOfScalarPos(u8, line, key_len, '"') orelse return;
    if (line.len < start + 2 or line[line.len - 1] != '"') return;
    try decodeInto(allocator, target, line[start + 1 .. line.len - 1]);
}

fn appendContinuation(allocator: std.mem.Allocator, target: *std.ArrayList(u8), line: []const u8) !void {
    if (line.len < 2 or line[line.len - 1] != '"') return;
    try decodeInto(allocator, target, line[1 .. line.len - 1]);
}

fn decodeInto(allocator: std.mem.Allocator, target: *std.ArrayList(u8), raw: []const u8) !void {
    var index: usize = 0;
    while (index < raw.len) {
        if (raw[index] != '\\' or index + 1 == raw.len) {
            try target.append(allocator, raw[index]);
            index += 1;
            continue;
        }
        index += 1;
        const escaped = raw[index];
        switch (escaped) {
            'n' => try target.append(allocator, '\n'),
            't' => try target.append(allocator, '\t'),
            'r' => try target.append(allocator, '\r'),
            '\\' => try target.append(allocator, '\\'),
            '"' => try target.append(allocator, '"'),
            else => {
                try target.append(allocator, '\\');
                try target.append(allocator, escaped);
            },
        }
        index += 1;
    }
}

fn report(path: []const u8, msgid: []const u8, message: []const u8) void {
    std.debug.print("{s}: msgid {s}: {s}\n", .{ path, msgid, message });
}
