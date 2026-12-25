//! Static lookups in associative arrays with one literal compound assignment.
//! Every other form is rejected instead of being guessed.
const std = @import("std");
const shell_word = @import("word.zig");
const shell_scan = @import("shell_scan.zig");
const expansion = @import("expansion.zig");
const variables = @import("variables.zig");
const PkgbuildParser = @import("parser.zig").PkgbuildParser;

pub const Element = struct {
    name: []const u8,
    key: []const u8,
    /// Text between the subscript and the closing brace.
    operation: []const u8,
    declaration: ?shell_word.Assignment,
};

/// Null unless `text` selects one element of an array that `content` declares
/// associative before the reference.
pub fn match_element(self: PkgbuildParser, content: []const u8, text: []const u8) !?Element {
    return match_literal_element(self, content, text) catch |err| indexed_fallback(err, text);
}

/// Decimal subscripts of arrays this module cannot resolve keep the indexed
/// resolver's behavior, which can defer them to the reviewed evaluation.
fn indexed_fallback(err: anyerror, text: []const u8) !?Element {
    if (err == error.UnsupportedArrayExpansion and (expansion.match_array_element(text) catch null) != null) return null;
    return err;
}

fn match_literal_element(self: PkgbuildParser, content: []const u8, text: []const u8) !?Element {
    if (!std.mem.startsWith(u8, text, "${") or !std.mem.endsWith(u8, text, "}")) return null;
    const end = shell_scan.scan_word_chars(text, 2);
    if (end == 2 or text[end] != '[') return null;
    const name = text[2..end];
    const close = std.mem.indexOfScalarPos(u8, text, end + 1, ']') orelse return null;
    const key = text[end + 1 .. close];
    if (std.mem.eql(u8, key, "@") or std.mem.eql(u8, key, "*")) return null;
    var declared = false;
    var bare_offset: ?usize = null;
    var declaration: ?shell_word.Assignment = null;
    var assignments = shell_word.Assignments{ .input = content, .include_associative = true };
    while (try assignments.next(self.allocator)) |assignment| {
        if (!std.mem.eql(u8, assignment.name, name)) continue;
        if (assignment.associative) declared = true;
        if (!declared) continue;
        if (assignment.deferred) return error.UnsupportedArrayExpansion;
        if (assignment.associative and assignment.raw.len == 0) {
            bare_offset = assignment.offset;
            continue;
        }
        if (declaration != null or assignment.append or !std.mem.startsWith(u8, assignment.raw, "("))
            return error.UnsupportedArrayExpansion;
        declaration = assignment;
    }
    if (!declared) return null;
    const value_offset = if (declaration) |assignment| assignment.offset else null;
    if (try has_other_use(content, name, &.{ bare_offset, value_offset })) return error.UnsupportedArrayExpansion;
    return .{ .name = name, .key = key, .operation = text[close + 1 .. text.len - 1], .declaration = declaration };
}

/// Return the owned value of the element, or null when a decimal subscript
/// selects a value that needs Bash. As in Bash, a missing key is empty.
pub fn resolve_element(self: PkgbuildParser, content: []const u8, vars: *std.StringHashMap([]const u8), element: Element) anyerror!?[]const u8 {
    return resolve_literal_element(self, content, vars, element) catch |err| {
        if (err == error.UnsupportedArrayExpansion and is_decimal(element.key)) return null;
        return err;
    };
}

fn resolve_literal_element(self: PkgbuildParser, content: []const u8, vars: *std.StringHashMap([]const u8), element: Element) anyerror!?[]const u8 {
    if (self.package_body) |body| if (try key_may_change(body, element.key)) return error.UnsupportedArrayExpansion;
    const wanted = try resolve_key(self, element.key, vars);
    defer self.allocator.free(wanted);
    const declaration = element.declaration orelse return try self.allocator.dupe(u8, "");
    if (self.array_expansion_depth >= 32) return error.ArrayExpansionTooDeep;

    var unresolved = std.StringHashMap(void).init(self.allocator);
    defer unresolved.deinit();
    var at_declaration = self;
    at_declaration.array_expansion_depth += 1;
    at_declaration.unresolved_variables = &unresolved;
    at_declaration.package_body = null;
    // Snapshots hold the final shell state, not the state at the declaration.
    at_declaration.dynamic_overrides = null;
    at_declaration.dynamic_unsets = null;
    at_declaration.dynamic_array_overrides = null;
    at_declaration.dynamic_array_unsets = null;
    const prefix = content[0..declaration.offset];
    var values = try variables.build_var_hashmap(at_declaration, prefix);
    defer variables.free_vars(self.allocator, &values);
    at_declaration.array_reference_content = prefix;

    var found: ?expansion.WordValue = null;
    errdefer if (found) |value| self.allocator.free(value.value);
    const body = declaration.raw[1 .. declaration.raw.len - 1];
    var pos: usize = 0;
    while (true) {
        pos = shell_scan.skip_ws(body, pos);
        if (pos == body.len) break;
        if (body[pos] == '#') {
            pos = std.mem.indexOfScalarPos(u8, body, pos, '\n') orelse body.len;
            continue;
        }
        const word = try shell_word.read(self.allocator, body, pos);
        defer word.deinit(self.allocator);
        const item = body[pos..word.end];
        if (item.len == 0 or item[0] != '[') return error.UnsupportedArrayExpansion;
        const close = std.mem.indexOf(u8, item, "]=") orelse return error.UnsupportedArrayExpansion;
        for (word.parts) |part| {
            // Bash expands an unquoted tilde, and `$'...'` is not a plain dollar.
            if (part.kind == .unquoted and std.mem.indexOfAny(u8, body[part.start..part.end], "~$") != null)
                return error.UnsupportedArrayExpansion;
        }
        if (try has_unknown_write(self, prefix, item)) return error.UnsupportedArrayExpansion;
        const key = try resolve_key(at_declaration, item[1..close], &values);
        defer self.allocator.free(key);
        const value = try expansion.resolve_word(at_declaration, item[close + 2 ..], &values);
        if (std.mem.eql(u8, key, wanted)) {
            if (found) |old| self.allocator.free(old.value);
            found = value;
        } else self.allocator.free(value.value);
        pos = word.end;
    }
    const value = found orelse return try self.allocator.dupe(u8, "");
    if (value.unresolved) return error.UnsupportedArrayExpansion;
    return value.value;
}

fn is_decimal(key: []const u8) bool {
    for (key) |c| if (!std.ascii.isDigit(c)) return false;
    return key.len > 0;
}

/// True when a variable in `raw` may be set by something other than a plain
/// assignment, such as `export name=value` or `printf -v name`.
fn has_unknown_write(self: PkgbuildParser, prefix: []const u8, raw: []const u8) !bool {
    var search: usize = 0;
    while (std.mem.indexOfScalarPos(u8, raw, search, '$')) |dollar| {
        const start = if (std.mem.startsWith(u8, raw[dollar + 1 ..], "{")) dollar + 2 else dollar + 1;
        search = shell_scan.scan_word_chars(raw, start);
        if (search == start) continue;
        const name = raw[start..search];
        var known: std.ArrayList(?usize) = .empty;
        defer known.deinit(self.allocator);
        var assignments = shell_word.Assignments{ .input = prefix, .include_associative = true };
        while (try assignments.next(self.allocator)) |assignment| {
            if (std.mem.eql(u8, assignment.name, name)) try known.append(self.allocator, assignment.offset);
        }
        if (try has_other_use(prefix, name, known.items)) return true;
    }
    return false;
}

fn key_may_change(body: []const u8, raw: []const u8) !bool {
    var search: usize = 0;
    while (std.mem.indexOfScalarPos(u8, raw, search, '$')) |dollar| {
        const start = if (std.mem.startsWith(u8, raw[dollar + 1 ..], "{")) dollar + 2 else dollar + 1;
        search = shell_scan.scan_word_chars(raw, start);
        if (search > start and try has_other_use(body, raw[start..search], &.{})) return true;
    }
    return false;
}

fn resolve_key(self: PkgbuildParser, raw: []const u8, vars: *std.StringHashMap([]const u8)) ![]const u8 {
    for (raw) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_.+-\"'${}", c) == null)
        return error.UnsupportedArrayExpansion;
    if (std.mem.indexOf(u8, raw, "$'") != null or std.mem.indexOf(u8, raw, "$\"") != null) return error.UnsupportedArrayExpansion;
    const key = try expansion.resolve_word(self, raw, vars);
    if (key.unresolved or key.value.len == 0) {
        self.allocator.free(key.value);
        return error.UnsupportedArrayExpansion;
    }
    return key.value;
}

/// Reads such as `${name[key]}` are harmless. Any other mention could change
/// the array (`name[key]=`, `unset name`, `declare -n ref=name`).
fn has_other_use(content: []const u8, name: []const u8, known: []const ?usize) !bool {
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, content, search, name)) |start| {
        const end = start + name.len;
        search = end;
        if (start > 0 and shell_scan.is_word(content[start - 1])) continue;
        if (end < content.len and shell_scan.is_word(content[end])) continue;
        if (std.mem.indexOfScalar(?usize, known, start) != null) continue;
        const line_start = if (std.mem.lastIndexOfScalar(u8, content[0..start], '\n')) |newline| newline + 1 else 0;
        const before = content[line_start..start];
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, before, " \t"), "#")) continue;
        if (std.mem.endsWith(u8, before, "$")) continue;
        inline for (.{ "${", "${!", "${#" }) |opening| {
            if (std.mem.endsWith(u8, before, opening)) {
                const expression_end = try shell_word.expressionEnd(content, start - opening.len);
                // `${name[key]:=value}` assigns.
                const expression = content[end..expression_end];
                if (std.mem.indexOf(u8, expression, ":=") != null or std.mem.indexOf(u8, expression, "]=") != null) return true;
                break;
            }
        } else return true;
    }
    return false;
}
