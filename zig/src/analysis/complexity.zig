//! Complexity: functions and files that are too large to read and to change.
//!
//! The limits are the defaults of the common linters, so a finding here is a
//! finding there too:
//!
//! | Measure  | Limit | Source                                          |
//! |----------|-------|-------------------------------------------------|
//! | lines    | 100   | clippy `too_many_lines`                         |
//! | params   | 7     | clippy `too_many_arguments`                     |
//! | branches | 15    | McCabe complexity, upper limit of NIST SP 500-235 |
//! | depth    | 4     | ESLint `max-depth`                              |
//! | file     | 1000  | code lines of one file                          |
//!
//! A function is over a limit when its measure is larger than the limit.

const std = @import("std");
const explorer = @import("../index/explorer.zig");
const models = @import("../core/models.zig");
const units = @import("units.zig");

pub const max_lines: u32 = 100;
pub const max_params: u32 = 7;
pub const max_branches: u32 = 15;
pub const max_depth: u32 = 4;
pub const max_file_lines: u32 = 1000;

pub const Measure = struct {
    /// Code lines: no blank line and no comment line.
    lines: u32 = 0,
    params: u32 = 0,
    /// Decision points: `if`, a loop, a `case` or match arm, `catch`, `&&`, `||`
    /// (`and` and `or` in Python and Vyper).
    branches: u32 = 0,
    /// The deepest block inside the body; the body itself is depth 0.
    depth: u32 = 0,

    pub fn over(self: Measure) bool {
        return self.lines > max_lines or self.params > max_params or
            self.branches > max_branches or self.depth > max_depth;
    }

    /// How far over the limits: the sum of each ratio above 1, in percent.
    pub fn excess_pct(self: Measure) u32 {
        var e: u32 = 0;
        if (self.lines > max_lines) e += (self.lines - max_lines) * 100 / max_lines;
        if (self.params > max_params) e += (self.params - max_params) * 100 / max_params;
        if (self.branches > max_branches) e += (self.branches - max_branches) * 100 / max_branches;
        if (self.depth > max_depth) e += (self.depth - max_depth) * 100 / max_depth;
        return e;
    }
};

pub const FunctionFinding = struct {
    name: []const u8,
    file: []const u8,
    /// 1-based, inclusive.
    line: usize,
    end_line: usize,
    measure: Measure,
};

pub const FileFinding = struct {
    file: []const u8,
    code_lines: u32,
    functions: u32,
};

pub const Report = struct {
    functions: []FunctionFinding,
    files: []FileFinding,
    /// Production functions measured.
    measured: usize,

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        allocator.free(self.functions);
        allocator.free(self.files);
    }
};

fn branch_word(lang: models.Language, w: []const u8) bool {
    const common = [_][]const u8{ "if", "elif", "for", "while", "case", "catch", "except", "foreach" };
    for (&common) |c| {
        if (std.mem.eql(u8, w, c)) return true;
    }
    if (lang == .python or lang == .vyper) {
        if (std.mem.eql(u8, w, "and") or std.mem.eql(u8, w, "or")) return true;
    }
    return lang == .rust and std.mem.eql(u8, w, "loop");
}

fn brace_language(lang: models.Language) bool {
    return switch (lang) {
        .python, .vyper, .ruby, .lua => false,
        else => true,
    };
}

/// Measure one function from its lines.
pub fn measure(u: units.Unit, lines: []const []const u8) Measure {
    var m = Measure{ .params = count_params(u, lines) };
    const end = @min(u.line_end, lines.len -| 1);
    if (u.line_start >= lines.len) return m;

    const sig_indent = indent_of(lines[u.line_start]);
    var unit_indent: usize = 0;
    var brace_depth: i32 = 0;
    var body_depth: ?i32 = null;
    var i = u.line_start;
    while (i <= end) : (i += 1) {
        const line = lines[i];
        if (units.is_blank_or_comment(line, u.language)) continue;
        if (i > u.line_start) m.lines += 1;

        if (!brace_language(u.language) and i > u.line_start) {
            const ind = indent_of(line);
            if (ind > sig_indent) {
                if (unit_indent == 0) unit_indent = ind - sig_indent;
                const level: u32 = @intCast((ind - sig_indent) / unit_indent);
                if (level > 0) m.depth = @max(m.depth, level - 1);
            }
        }

        var lx = units.LineLexer{ .line = line, .lang = u.language };
        while (lx.next()) |t| {
            switch (t.kind) {
                .ident => {
                    if (i > u.line_start and branch_word(u.language, t.text)) m.branches += 1;
                },
                .punct => {
                    if (std.mem.eql(u8, t.text, "&&") or std.mem.eql(u8, t.text, "||")) {
                        m.branches += 1;
                    } else if (u.language == .rust and std.mem.eql(u8, t.text, "=>")) {
                        m.branches += 1;
                    } else if (brace_language(u.language) and std.mem.eql(u8, t.text, "{")) {
                        brace_depth += 1;
                        if (body_depth == null) {
                            body_depth = brace_depth;
                        } else {
                            m.depth = @max(m.depth, @as(u32, @intCast(brace_depth - body_depth.?)));
                        }
                    } else if (brace_language(u.language) and std.mem.eql(u8, t.text, "}")) {
                        brace_depth -= 1;
                    }
                },
                else => {},
            }
        }
    }
    return m;
}

fn indent_of(line: []const u8) usize {
    var n: usize = 0;
    for (line) |c| {
        if (c == ' ') {
            n += 1;
        } else if (c == '\t') {
            n += 4;
        } else break;
    }
    return n;
}

/// The parameters of the signature: the top-level commas between the first
/// `(` and its `)`, plus one when the list is not empty.
fn count_params(u: units.Unit, lines: []const []const u8) u32 {
    var depth: i32 = 0;
    var started = false;
    var commas: u32 = 0;
    var tokens_in_segment: u32 = 0;
    var i = u.line_start;
    while (i <= u.line_end and i < lines.len) : (i += 1) {
        var lx = units.LineLexer{ .line = lines[i], .lang = u.language };
        while (lx.next()) |t| {
            if (t.kind == .punct and t.text.len == 1) {
                const c = t.text[0];
                if (c == '(' or c == '[' or c == '{' or (c == '<' and started)) {
                    if (c == '(' and !started) {
                        started = true;
                        depth = 1;
                        continue;
                    }
                    if (started) depth += 1;
                } else if (started and (c == ')' or c == ']' or c == '}' or c == '>')) {
                    // `->` and `=>` hold a `>` that closes nothing.
                    if (c == '>' and depth == 1) continue;
                    depth -= 1;
                    if (depth == 0) return if (tokens_in_segment > 0) commas + 1 else commas;
                } else if (started and depth == 1 and c == ',') {
                    if (tokens_in_segment > 0) commas += 1;
                    tokens_in_segment = 0;
                    continue;
                }
            }
            if (started and depth >= 1) tokens_in_segment += 1;
        }
    }
    return 0;
}

pub fn analyze(allocator: std.mem.Allocator, exp: *explorer.Explorer) !Report {
    const all = try units.collect(allocator, exp);
    defer allocator.free(all);

    var functions = std.ArrayList(FunctionFinding).empty;
    errdefer functions.deinit(allocator);
    var files = std.ArrayList(FileFinding).empty;
    errdefer files.deinit(allocator);

    var current: ?units.FileLines = null;
    var current_path: []const u8 = "";
    defer if (current) |*c| c.deinit(allocator);
    var file_functions: u32 = 0;
    for (all, 0..) |u, idx| {
        if (current == null or !std.mem.eql(u8, current_path, u.file)) {
            if (current) |*c| c.deinit(allocator);
            current = null;
            current = units.FileLines.read(allocator, u.file) catch continue;
            current_path = u.file;
            file_functions = 0;
        }
        const m = measure(u, current.?.lines);
        file_functions += 1;
        if (m.over()) {
            try functions.append(allocator, .{ .name = u.name, .file = u.file, .line = u.line_start + 1, .end_line = u.line_end + 1, .measure = m });
        }
        // The last unit of the file: measure the file.
        const last = idx + 1 == all.len or !std.mem.eql(u8, all[idx + 1].file, u.file);
        if (last) {
            var code: u32 = 0;
            for (current.?.lines) |l| {
                if (!units.is_blank_or_comment(l, u.language)) code += 1;
            }
            if (code > max_file_lines) try files.append(allocator, .{ .file = u.file, .code_lines = code, .functions = file_functions });
        }
    }

    std.mem.sort(FunctionFinding, functions.items, {}, function_less);
    std.mem.sort(FileFinding, files.items, {}, file_less);
    return .{
        .functions = try functions.toOwnedSlice(allocator),
        .files = try files.toOwnedSlice(allocator),
        .measured = all.len,
    };
}

fn function_less(_: void, a: FunctionFinding, b: FunctionFinding) bool {
    const ea = a.measure.excess_pct();
    const eb = b.measure.excess_pct();
    if (ea != eb) return ea > eb;
    const order = std.mem.order(u8, a.file, b.file);
    if (order != .eq) return order == .lt;
    return a.line < b.line;
}

fn file_less(_: void, a: FileFinding, b: FileFinding) bool {
    if (a.code_lines != b.code_lines) return a.code_lines > b.code_lines;
    return std.mem.order(u8, a.file, b.file) == .lt;
}

const testing = std.testing;

test "complexity: a Rust function with nine parameters and deep nesting" {
    const lines = [_][]const u8{
        "fn f(a: u8, b: HashMap<u8, u8>, c: u8, d: u8, e: u8, f: u8, g: u8, h: u8, i: u8) -> Option<u8> {",
        "    if a > 0 && b.len() > 0 {",
        "        for x in 0..3 {",
        "            while c > 0 {",
        "                match d {",
        "                    0 => { if e > 0 { return None; } }",
        "                    _ => {}",
        "                }",
        "            }",
        "        }",
        "    }",
        "    None",
        "}",
    };
    const m = measure(.{ .name = "f", .file = "a.rs", .language = .rust, .line_start = 0, .line_end = lines.len - 1 }, &lines);
    try testing.expectEqual(@as(u32, 9), m.params);
    // if, &&, for, while, two arms, the inner if.
    try testing.expectEqual(@as(u32, 7), m.branches);
    // if → for → while → match → arm → inner if: six blocks below the body.
    try testing.expectEqual(@as(u32, 6), m.depth);
    try testing.expectEqual(@as(u32, 12), m.lines);
    try testing.expect(m.over());
}

test "complexity: a Python function reads its depth from the indentation" {
    const lines = [_][]const u8{
        "def f(self, a, b):",
        "    # comment",
        "    for x in a:",
        "        if x and b:",
        "            return x",
        "    return None",
    };
    const m = measure(.{ .name = "f", .file = "a.py", .language = .python, .line_start = 0, .line_end = lines.len - 1 }, &lines);
    try testing.expectEqual(@as(u32, 3), m.params);
    try testing.expectEqual(@as(u32, 2), m.depth);
    try testing.expectEqual(@as(u32, 4), m.lines);
    try testing.expect(!m.over());
}
