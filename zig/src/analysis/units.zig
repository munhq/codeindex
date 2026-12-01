//! The functions of the production code, and a lexer for their bodies.
//!
//! `near_clones` and `complexity` judge the code that ships. A test, a
//! benchmark, an example or a vendored tree is not that code, so both take
//! their functions from here, with one rule for what counts as a test.

const std = @import("std");
const explorer = @import("../index/explorer.zig");
const models = @import("../core/models.zig");
const io = @import("../core/io.zig");
const text = @import("text.zig");

/// One function or method of the production code.
pub const Unit = struct {
    name: []const u8, // borrowed from the outline
    file: []const u8, // borrowed from the outline
    language: models.Language,
    /// 0-based, inclusive: the signature line and the last line.
    line_start: usize,
    line_end: usize,
};

/// The lines of one file, read once for all its units.
pub const FileLines = struct {
    content: []u8,
    lines: [][]const u8,

    pub fn read(allocator: std.mem.Allocator, path: []const u8) !FileLines {
        const content = try io.readFileAlloc(allocator, path, 10 * 1024 * 1024);
        errdefer allocator.free(content);
        return .{ .content = content, .lines = try text.split_lines(allocator, content) };
    }

    pub fn deinit(self: *FileLines, allocator: std.mem.Allocator) void {
        allocator.free(self.lines);
        allocator.free(self.content);
    }
};

/// Languages with functions whose bodies this module can read.
pub fn has_functions(lang: models.Language) bool {
    return switch (lang) {
        .rust, .python, .vyper, .go, .typescript, .javascript, .zig, .c, .cpp, .java, .ruby, .c_sharp, .kotlin, .lua, .scala, .swift, .dart, .php, .solidity => true,
        else => false,
    };
}

/// True when the file holds code that does not ship: tests, benchmarks,
/// examples, vendored and generated trees.
pub fn is_foreign_file(path: []const u8) bool {
    if (text.is_excluded_path(path)) return true;
    return std.mem.endsWith(u8, path, "/tests.rs");
}

/// True when `sym` is test code inside a production file: a Rust function with
/// a test attribute, or any item inside a `#[cfg(test)]` module.
pub fn is_test_code(outline: models.FileOutline, lines: []const []const u8, sym: models.Symbol) bool {
    if (sym.kind == .@"test") return true;
    if (outline.language != .rust) return false;
    if (attribute_above(lines, sym.line_start, &.{ "#[test]", "#[tokio::test", "#[rstest", "#[bench]" })) return true;
    for (outline.symbols) |m| {
        if (m.kind != .module) continue;
        if (m.line_start >= sym.line_start or m.line_end < sym.line_end) continue;
        if (attribute_above(lines, m.line_start, &.{"#[cfg(test)]"})) return true;
    }
    return false;
}

/// True when one of the attribute lines directly above the 0-based `line`
/// holds one of `needles`.
fn attribute_above(lines: []const []const u8, line: usize, needles: []const []const u8) bool {
    var i = line;
    while (i > 0) {
        i -= 1;
        if (i >= lines.len) return false;
        const t = std.mem.trim(u8, lines[i], " \t\r");
        if (t.len == 0) continue;
        if (!std.mem.startsWith(u8, t, "#[") and !std.mem.startsWith(u8, t, "//")) return false;
        if (text.contains_any(t, needles)) return true;
    }
    return false;
}

/// The production functions and methods of every file, in a stable order:
/// by path, then by line.
pub fn collect(allocator: std.mem.Allocator, exp: *explorer.Explorer) ![]Unit {
    var units = std.ArrayList(Unit).empty;
    errdefer units.deinit(allocator);

    var it = exp.outlines.iterator();
    while (it.next()) |entry| {
        if (exp.deleted_files.get(entry.key_ptr.*) != null) continue;
        const outline = entry.value_ptr.*;
        if (!has_functions(outline.language) or is_foreign_file(outline.path)) continue;

        var has_function = false;
        for (outline.symbols) |s| {
            if (s.kind == .function or s.kind == .method) {
                has_function = true;
                break;
            }
        }
        if (!has_function) continue;

        var fl = FileLines.read(allocator, outline.path) catch continue;
        defer fl.deinit(allocator);
        for (outline.symbols) |sym| {
            if (sym.kind != .function and sym.kind != .method) continue;
            if (sym.line_end <= sym.line_start) continue;
            if (is_test_code(outline, fl.lines, sym)) continue;
            try units.append(allocator, .{
                .name = sym.name,
                .file = outline.path,
                .language = outline.language,
                .line_start = sym.line_start,
                .line_end = sym.line_end,
            });
        }
    }

    const items = try units.toOwnedSlice(allocator);
    std.mem.sort(Unit, items, {}, unit_less);
    return items;
}

fn unit_less(_: void, a: Unit, b: Unit) bool {
    const order = std.mem.order(u8, a.file, b.file);
    if (order != .eq) return order == .lt;
    return a.line_start < b.line_start;
}

// ── Lexer ────────────────────────────────────────────────────────────────────

pub const TokenKind = enum { ident, number, string, punct };

pub const Token = struct {
    kind: TokenKind,
    text: []const u8,
};

/// True when `#` starts a comment in `lang`.
fn hash_comments(lang: models.Language) bool {
    return switch (lang) {
        .python, .vyper, .ruby, .bash, .perl, .r, .elixir => true,
        else => false,
    };
}

/// True when `'` opens a string in `lang`. In Rust it opens a lifetime or a
/// char, in C-like languages a char; both read well as punctuation.
fn single_quote_strings(lang: models.Language) bool {
    return switch (lang) {
        .python, .vyper, .ruby, .javascript, .typescript, .php, .lua, .dart => true,
        else => false,
    };
}

/// The tokens of one line. A line comment ends the line. A string literal is
/// one token, whatever it holds.
pub const LineLexer = struct {
    line: []const u8,
    lang: models.Language,
    i: usize = 0,

    pub fn next(self: *LineLexer) ?Token {
        const l = self.line;
        while (self.i < l.len) {
            const c = l[self.i];
            if (c == ' ' or c == '\t' or c == '\r') {
                self.i += 1;
                continue;
            }
            if (c == '/' and self.i + 1 < l.len and l[self.i + 1] == '/') return null;
            if (c == '#' and hash_comments(self.lang)) return null;
            const start = self.i;
            if (c == '"' or (c == '\'' and single_quote_strings(self.lang))) {
                var j = self.i + 1;
                while (j < l.len and l[j] != c) : (j += 1) {
                    if (l[j] == '\\') j += 1;
                }
                self.i = @min(j + 1, l.len);
                return .{ .kind = .string, .text = l[start..self.i] };
            }
            if (std.ascii.isDigit(c)) {
                var j = self.i + 1;
                while (j < l.len and (text.ident_char(l[j]) or l[j] == '.')) : (j += 1) {
                    // `0..n` is a range: the number ends before the two dots.
                    if (l[j] == '.' and j + 1 < l.len and l[j + 1] == '.') break;
                }
                self.i = j;
                return .{ .kind = .number, .text = l[start..j] };
            }
            if (std.ascii.isAlphabetic(c) or c == '_') {
                var j = self.i + 1;
                while (j < l.len and text.ident_char(l[j])) j += 1;
                self.i = j;
                return .{ .kind = .ident, .text = l[start..j] };
            }
            // Two-character operators that the analyses count.
            if (self.i + 1 < l.len) {
                const two = l[self.i .. self.i + 2];
                if (std.mem.eql(u8, two, "&&") or std.mem.eql(u8, two, "||") or std.mem.eql(u8, two, "=>")) {
                    self.i += 2;
                    return .{ .kind = .punct, .text = two };
                }
            }
            self.i += 1;
            return .{ .kind = .punct, .text = l[start..self.i] };
        }
        return null;
    }
};

/// True when the trimmed line holds no code: blank, or a comment only.
pub fn is_blank_or_comment(line: []const u8, lang: models.Language) bool {
    const t = std.mem.trim(u8, line, " \t\r");
    if (t.len == 0) return true;
    if (text.is_comment(t, lang)) return true;
    return hash_comments(lang) and t[0] == '#';
}

const testing = std.testing;

test "units: the lexer keeps a string as one token and stops at a comment" {
    var lx = LineLexer{ .line = "let s = \"a, b // c\"; // note", .lang = .rust };
    var kinds = std.ArrayList(TokenKind).empty;
    defer kinds.deinit(testing.allocator);
    while (lx.next()) |t| try kinds.append(testing.allocator, t.kind);
    try testing.expectEqualSlices(TokenKind, &.{ .ident, .ident, .punct, .string, .punct }, kinds.items);
}

test "units: a range ends the number before the two dots" {
    var lx = LineLexer{ .line = "0..255", .lang = .rust };
    try testing.expectEqualStrings("0", lx.next().?.text);
    try testing.expectEqualStrings(".", lx.next().?.text);
}

test "units: a function under #[cfg(test)] is test code" {
    const lines = [_][]const u8{ "fn real() {}", "#[cfg(test)]", "mod tests {", "    #[test]", "    fn t() {}", "}" };
    var syms = [_]models.Symbol{
        .{ .name = "real", .kind = .function, .line_start = 0, .line_end = 0 },
        .{ .name = "tests", .kind = .module, .line_start = 2, .line_end = 5 },
        .{ .name = "t", .kind = .function, .line_start = 4, .line_end = 4 },
    };
    const outline = models.FileOutline{ .path = "src/a.rs", .language = .rust, .line_count = 6, .byte_size = 0, .symbols = &syms, .imports = &.{} };
    try testing.expect(!is_test_code(outline, &lines, syms[0]));
    try testing.expect(is_test_code(outline, &lines, syms[2]));
}
