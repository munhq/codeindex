//! `codeindex check`: the near clones and the complexity of a workspace, for a
//! person, a CI step or an agent hook.
//!
//!     codeindex check [--workspace DIR] [--base DIR] [--hook] [FILE[:START-END]...]
//!
//! With FILE arguments, only the findings that touch those files (or those
//! 1-based line ranges) are reported. With `--base`, a finding that the base
//! tree has too, and no worse, is not reported: only what the change adds. With
//! `--hook`, the input is the JSON of a Claude Code `PostToolUse` hook on stdin:
//! the edited file and its new text name the scope, and a finding goes back to
//! the agent as the reason of a `block` decision.
//!
//! Exit 0: no finding. Exit 1: findings. Exit 2: the arguments or the index failed.

const std = @import("std");
const explorer = @import("index/explorer.zig");
const load = @import("index/load.zig");
const treesitter = @import("parser/treesitter.zig");
const filter = @import("core/filter.zig");
const config = @import("core/config.zig");
const io = @import("core/io.zig");
const near_clones = @import("analysis/near_clones.zig");
const complexity = @import("analysis/complexity.zig");

/// A file of the scope, with an optional 1-based inclusive line range.
const Target = struct {
    path: []const u8,
    first: usize = 0,
    last: usize = std.math.maxInt(usize),

    fn touches(self: Target, file: []const u8, line: usize, end_line: usize) bool {
        if (!std.mem.eql(u8, self.path, file)) return false;
        return line <= self.last and end_line >= self.first;
    }
};

const Kind = enum { near_clone, complex_function, large_file };

const Finding = struct {
    kind: Kind,
    /// Identity across two trees: the kind, the paths relative to the root and
    /// the function names.
    key: []const u8,
    /// How bad it is; with `--base`, a finding is new when the base has no
    /// finding with its key, or one with a lower weight.
    weight: u32,
    text: []const u8,
    /// A near clone family is new when one of its pairs is new: a family that
    /// main has with one member more or less is not new.
    pair_keys: []const []const u8 = &.{},
};

const Args = struct {
    workspace: ?[]const u8 = null,
    base: ?[]const u8 = null,
    hook: bool = false,
    targets: std.ArrayList([]const u8) = .empty,
};

/// The arguments after `check` when the first argument is `check`, copied so
/// they outlive the iterator (on Windows the iterator owns its strings).
pub fn argv_of(allocator: std.mem.Allocator, args_vec: std.process.Args) ?[]const []const u8 {
    var it = if (comptime @import("builtin").os.tag == .windows)
        std.process.Args.Iterator.initAllocator(args_vec, allocator) catch return null
    else
        std.process.Args.Iterator.init(args_vec);
    defer it.deinit();
    _ = it.next();
    const first = it.next() orelse return null;
    if (!std.mem.eql(u8, first, "check")) return null;
    var list = std.ArrayList([]const u8).empty;
    while (it.next()) |a| {
        const copy = allocator.dupe(u8, a) catch return null;
        list.append(allocator, copy) catch return null;
    }
    return list.toOwnedSlice(allocator) catch null;
}

/// Run the command. `argv` starts after the word `check`.
pub fn run(allocator: std.mem.Allocator, argv: []const []const u8) u8 {
    return run_inner(allocator, argv) catch |err| {
        std.debug.print("codeindex check: {s}\n", .{@errorName(err)});
        return 2;
    };
}

fn usage() u8 {
    std.debug.print(
        \\usage: codeindex check [--workspace DIR] [--base DIR] [--hook] [FILE[:START-END]...]
        \\
        \\  --workspace DIR  the tree to check (default: the project around FILE or the current folder)
        \\  --base DIR       report only findings that DIR does not have, or has with a lower weight
        \\  --hook           read a Claude Code PostToolUse hook from stdin and answer as the hook
        \\
    , .{});
    return 2;
}

fn run_inner(allocator: std.mem.Allocator, argv: []const []const u8) !u8 {
    var args = Args{};
    defer args.targets.deinit(allocator);
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--workspace") or std.mem.eql(u8, a, "--base")) {
            if (i + 1 >= argv.len) return usage();
            i += 1;
            if (a[2] == 'w') args.workspace = argv[i] else args.base = argv[i];
        } else if (std.mem.eql(u8, a, "--hook")) {
            args.hook = true;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            _ = usage();
            return 0;
        } else if (std.mem.startsWith(u8, a, "--")) {
            return usage();
        } else {
            try args.targets.append(allocator, a);
        }
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var targets = std.ArrayList(Target).empty;
    if (args.hook) {
        const t = try hook_target(arena) orelse return 0;
        try targets.append(arena, t);
    } else {
        for (args.targets.items) |spec| try targets.append(arena, try parse_target(arena, spec));
    }

    const root = blk: {
        if (args.workspace) |w| break :blk try abs_path(arena, w);
        if (targets.items.len > 0) break :blk try project_root(arena, std.fs.path.dirname(targets.items[0].path) orelse ".");
        break :blk try project_root(arena, try abs_path(arena, "."));
    };

    const found = try findings_of(allocator, arena, root, targets.items);
    var report = found;
    if (args.base) |b| {
        const base_root = try abs_path(arena, b);
        const base_found = try findings_of(allocator, arena, base_root, &.{});
        report = try only_new(arena, found, base_found);
    }

    const out = try render(arena, root, report);
    if (args.hook) {
        if (report.len == 0) return 0;
        var json = std.ArrayList(u8).empty;
        try json.appendSlice(arena, "{\"decision\":\"block\",\"reason\":");
        try write_json_string(arena, &json, out);
        try json.appendSlice(arena, "}\n");
        try io.writeAll(io.stdout(), json.items);
        return 0;
    }
    try io.writeAll(io.stdout(), out);
    return if (report.len == 0) 0 else 1;
}

/// The absolute, normalized form of `p`.
fn abs_path(arena: std.mem.Allocator, p: []const u8) ![]u8 {
    const real = try io.realpathAlloc(arena, p);
    const owned = try arena.dupe(u8, real);
    io.normalizeKey(owned);
    return owned;
}

/// `path`, `path:START-END` or `path:LINE`.
fn parse_target(arena: std.mem.Allocator, spec: []const u8) !Target {
    if (std.mem.lastIndexOfScalar(u8, spec, ':')) |colon| {
        const range = spec[colon + 1 ..];
        if (range.len > 0 and std.ascii.isDigit(range[0])) {
            const dash = std.mem.indexOfScalar(u8, range, '-');
            const first = try std.fmt.parseInt(usize, if (dash) |d| range[0..d] else range, 10);
            const last = if (dash) |d| try std.fmt.parseInt(usize, range[d + 1 ..], 10) else first;
            return .{ .path = try abs_path(arena, spec[0..colon]), .first = first, .last = last };
        }
    }
    return .{ .path = try abs_path(arena, spec) };
}

/// The folder that holds the repository of `start`: the first folder upward
/// with `.git`, `.desk` or `.desk-work`, else the highest one with a build file.
fn project_root(arena: std.mem.Allocator, start: []const u8) ![]const u8 {
    const repo_markers = [_][]const u8{ ".git", ".desk", ".desk-work" };
    const build_markers = [_][]const u8{ "Cargo.toml", "package.json", "go.mod", "build.zig", "pyproject.toml", "foundry.toml" };
    var dir: []const u8 = start;
    var best: ?[]const u8 = null;
    while (true) {
        for (&repo_markers) |m| {
            if (io.stampFile(try std.fs.path.join(arena, &.{ dir, m })) != null) return dir;
        }
        for (&build_markers) |m| {
            if (io.stampFile(try std.fs.path.join(arena, &.{ dir, m })) != null) {
                best = dir;
                break;
            }
        }
        dir = std.fs.path.dirname(dir) orelse break;
        if (dir.len <= 1) break;
    }
    return best orelse start;
}

/// The scope of a `PostToolUse` hook: the edited file, and the lines that hold
/// the new text when the tool names it. Null when the tool wrote no code file.
fn hook_target(arena: std.mem.Allocator) !?Target {
    var input = std.ArrayList(u8).empty;
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try io.readSome(io.stdin(), &buf);
        if (n == 0) break;
        try input.appendSlice(arena, buf[0..n]);
    }
    const parsed = std.json.parseFromSlice(std.json.Value, arena, input.items, .{}) catch return null;
    const tool_input = switch (parsed.value) {
        .object => |o| o.get("tool_input") orelse return null,
        else => return null,
    };
    const ti = switch (tool_input) {
        .object => |o| o,
        else => return null,
    };
    const fp = ti.get("file_path") orelse ti.get("notebook_path") orelse return null;
    const file = switch (fp) {
        .string => |s| s,
        else => return null,
    };
    const path = abs_path(arena, file) catch return null;
    const content = io.readFileAlloc(arena, path, 10 * 1024 * 1024) catch return null;

    // The new text: `new_string` of Edit, each `new_string` of MultiEdit.
    // Write names the whole file.
    var texts = std.ArrayList([]const u8).empty;
    if (ti.get("new_string")) |v| if (v == .string) try texts.append(arena, v.string);
    if (ti.get("edits")) |v| if (v == .array) for (v.array.items) |e| {
        if (e == .object) if (e.object.get("new_string")) |ns| if (ns == .string) try texts.append(arena, ns.string);
    };
    if (texts.items.len == 0) return .{ .path = path };

    var first: usize = std.math.maxInt(usize);
    var last: usize = 0;
    for (texts.items) |t| {
        if (t.len == 0) continue;
        const at = std.mem.indexOf(u8, content, t) orelse continue;
        const line = std.mem.count(u8, content[0..at], "\n") + 1;
        first = @min(first, line);
        last = @max(last, line + std.mem.count(u8, t, "\n"));
    }
    // A deletion leaves no text to find: the scope is the file.
    if (last == 0) return .{ .path = path };
    return .{ .path = path, .first = first, .last = last };
}

/// Index `root` and collect its findings in the scope of `targets` (all when
/// empty). The findings live in `arena`.
fn findings_of(allocator: std.mem.Allocator, arena: std.mem.Allocator, root: []const u8, targets: []const Target) ![]Finding {
    var parser = try treesitter.Parser.init(allocator);
    defer parser.deinit();
    var f = filter.Filter.init(allocator);
    defer f.deinit();
    try f.load_gitignore(root);
    var exp = try explorer.Explorer.init(allocator);
    defer exp.deinit();

    const snapshot_path = try config.resolve_snapshot_path(arena, root);
    load.fill(allocator, &exp, &parser, &f, .{
        .root = root,
        .root_abs = root,
        .snapshot_path = snapshot_path,
        .snapshot_exists = io.stampFile(snapshot_path) != null,
        .max_file_size = (config.Config{}).max_file_size,
    });
    if (exp.file_count() == 0) return error.EmptyIndex;

    var out = std.ArrayList(Finding).empty;

    var nc = try near_clones.analyze(allocator, &exp);
    defer nc.deinit(allocator);
    const pair_keys = try pair_keys_of(arena, root, nc);
    for (nc.families, 0..) |fam, fam_index| {
        if (!family_in_scope(nc, fam, targets)) continue;
        var key = std.ArrayList(u8).empty;
        try key.appendSlice(arena, "near_clone");
        for (fam.members) |m| {
            const mem = nc.members[m];
            try key.print(arena, "\x00{s}:{s}", .{ rel(root, mem.file), mem.name });
        }
        var t = std.ArrayList(u8).empty;
        try t.print(arena, "near clone: {d} functions share code ({d}% of the smaller body, {d} shared shingles)\n", .{ fam.members.len, fam.max_pct, fam.max_shared });
        for (fam.members) |m| {
            const mem = nc.members[m];
            try t.print(arena, "  {s}:{d}-{d} {s}\n", .{ rel(root, mem.file), mem.line, mem.end_line, mem.name });
        }
        try t.appendSlice(arena, "  fix: move the shared code into one function and call it from each place\n");
        try out.append(arena, .{
            .kind = .near_clone,
            .key = key.items,
            .weight = fam.max_pct * @as(u32, @intCast(fam.members.len)),
            .text = t.items,
            .pair_keys = pair_keys[fam_index],
        });
    }

    var cx = try complexity.analyze(allocator, &exp);
    defer cx.deinit(allocator);
    for (cx.functions) |fun| {
        if (!in_scope(targets, fun.file, fun.line, fun.end_line)) continue;
        const m = fun.measure;
        var t = std.ArrayList(u8).empty;
        try t.print(arena, "complex function: {s}:{d}-{d} {s}:", .{ rel(root, fun.file), fun.line, fun.end_line, fun.name });
        if (m.lines > complexity.max_lines) try t.print(arena, " {d} code lines (limit {d})", .{ m.lines, complexity.max_lines });
        if (m.branches > complexity.max_branches) try t.print(arena, " {d} branches (limit {d})", .{ m.branches, complexity.max_branches });
        if (m.depth > complexity.max_depth) try t.print(arena, " depth {d} (limit {d})", .{ m.depth, complexity.max_depth });
        if (m.params > complexity.max_params) try t.print(arena, " {d} parameters (limit {d})", .{ m.params, complexity.max_params });
        try t.appendSlice(arena, "\n  fix: split it into functions with one task each\n");
        const key = try std.fmt.allocPrint(arena, "complex_function\x00{s}\x00{s}", .{ rel(root, fun.file), fun.name });
        try out.append(arena, .{ .kind = .complex_function, .key = key, .weight = m.excess_pct(), .text = t.items });
    }
    for (cx.files) |file| {
        if (!in_scope(targets, file.file, 1, std.math.maxInt(usize))) continue;
        const t = try std.fmt.allocPrint(arena, "large file: {s}: {d} code lines (limit {d}), {d} functions\n  fix: split it into modules by task\n", .{ rel(root, file.file), file.code_lines, complexity.max_file_lines, file.functions });
        const key = try std.fmt.allocPrint(arena, "large_file\x00{s}", .{rel(root, file.file)});
        try out.append(arena, .{ .kind = .large_file, .key = key, .weight = file.code_lines, .text = t });
    }
    return out.items;
}

/// The keys of the pairs of each family, by family index. A pair key names
/// both functions by path relative to the root and name, in sorted order.
fn pair_keys_of(arena: std.mem.Allocator, root: []const u8, nc: near_clones.Report) ![]const []const []const u8 {
    const family_of = try arena.alloc(usize, nc.members.len);
    for (nc.families, 0..) |fam, i| {
        for (fam.members) |m| family_of[m] = i;
    }
    const lists = try arena.alloc(std.ArrayList([]const u8), nc.families.len);
    for (lists) |*l| l.* = .empty;
    for (nc.pairs) |p| {
        const a = try std.fmt.allocPrint(arena, "{s}:{s}", .{ rel(root, nc.members[p.a].file), nc.members[p.a].name });
        const b = try std.fmt.allocPrint(arena, "{s}:{s}", .{ rel(root, nc.members[p.b].file), nc.members[p.b].name });
        const first, const second = if (std.mem.order(u8, a, b) == .lt) .{ a, b } else .{ b, a };
        try lists[family_of[p.a]].append(arena, try std.fmt.allocPrint(arena, "pair\x00{s}\x00{s}", .{ first, second }));
    }
    const out = try arena.alloc([]const []const u8, lists.len);
    for (lists, 0..) |l, i| out[i] = l.items;
    return out;
}

fn in_scope(targets: []const Target, file: []const u8, line: usize, end_line: usize) bool {
    if (targets.len == 0) return true;
    for (targets) |t| {
        if (t.touches(file, line, end_line)) return true;
    }
    return false;
}

fn family_in_scope(nc: near_clones.Report, fam: near_clones.Family, targets: []const Target) bool {
    for (fam.members) |m| {
        const mem = nc.members[m];
        if (in_scope(targets, mem.file, mem.line, mem.end_line)) return true;
    }
    return false;
}

/// `file` relative to `root`, for keys that match across two trees.
fn rel(root: []const u8, file: []const u8) []const u8 {
    if (std.mem.startsWith(u8, file, root) and file.len > root.len and file[root.len] == '/') return file[root.len + 1 ..];
    return file;
}

/// The findings of `found` that `base` does not have, or has with a lower
/// weight: a function that grew past its old size is a new finding.
fn only_new(arena: std.mem.Allocator, found: []const Finding, base: []const Finding) ![]Finding {
    var known = std.StringHashMap(u32).init(arena);
    for (base) |b| {
        try known.put(b.key, b.weight);
        for (b.pair_keys) |k| try known.put(k, 0);
    }
    var out = std.ArrayList(Finding).empty;
    for (found) |f| {
        if (f.kind == .near_clone) {
            for (f.pair_keys) |k| {
                if (!known.contains(k)) {
                    try out.append(arena, f);
                    break;
                }
            }
            continue;
        }
        if (known.get(f.key)) |w| {
            if (f.weight <= w) continue;
        }
        try out.append(arena, f);
    }
    return out.items;
}

fn render(arena: std.mem.Allocator, root: []const u8, report: []const Finding) ![]const u8 {
    var t = std.ArrayList(u8).empty;
    if (report.len == 0) {
        try t.print(arena, "codeindex check: no finding in {s}\n", .{root});
        return t.items;
    }
    try t.print(arena, "codeindex check: {d} finding(s) in {s}\n", .{ report.len, root });
    for ([_]Kind{ .near_clone, .complex_function, .large_file }) |k| {
        for (report) |f| {
            if (f.kind == k) try t.appendSlice(arena, f.text);
        }
    }
    return t.items;
}

fn write_json_string(arena: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(arena, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(arena, "\\\""),
            '\\' => try out.appendSlice(arena, "\\\\"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            0...8, 11, 12, 14...0x1f => try out.print(arena, "\\u{x:0>4}", .{c}),
            else => try out.append(arena, c),
        }
    }
    try out.append(arena, '"');
}

const testing = std.testing;

test "check: a base finding with the same weight is not new, a heavier one is" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = [_]Finding{
        .{ .kind = .complex_function, .key = "complex_function\x00a.rs\x00f", .weight = 50, .text = "" },
    };
    const found = [_]Finding{
        .{ .kind = .complex_function, .key = "complex_function\x00a.rs\x00f", .weight = 50, .text = "" },
        .{ .kind = .complex_function, .key = "complex_function\x00a.rs\x00g", .weight = 10, .text = "" },
        .{ .kind = .large_file, .key = "large_file\x00a.rs", .weight = 1200, .text = "" },
    };
    const fresh = try only_new(arena, &found, &base);
    try testing.expectEqual(@as(usize, 2), fresh.len);
    const base_family = [_]Finding{.{ .kind = .near_clone, .key = "near_clone\x00a\x00b", .weight = 1, .text = "", .pair_keys = &.{"pair\x00a\x00b"} }};
    const grown = [_]Finding{.{ .kind = .near_clone, .key = "near_clone\x00a\x00b\x00c", .weight = 1, .text = "", .pair_keys = &.{ "pair\x00a\x00b", "pair\x00a\x00c" } }};
    const same = [_]Finding{.{ .kind = .near_clone, .key = "near_clone\x00a\x00b\x00x", .weight = 1, .text = "", .pair_keys = &.{"pair\x00a\x00b"} }};
    // A new copy joins a known family: new. The known pair alone: not new.
    try testing.expectEqual(@as(usize, 1), (try only_new(arena, &grown, &base_family)).len);
    try testing.expectEqual(@as(usize, 0), (try only_new(arena, &same, &base_family)).len);
    const worse = [_]Finding{.{ .kind = .complex_function, .key = "complex_function\x00a.rs\x00f", .weight = 80, .text = "" }};
    try testing.expectEqual(@as(usize, 1), (try only_new(arena, &worse, &base)).len);
}

test "check: a target with a range touches only the functions it overlaps" {
    const t = Target{ .path = "/r/a.rs", .first = 10, .last = 20 };
    try testing.expect(t.touches("/r/a.rs", 15, 40));
    try testing.expect(!t.touches("/r/a.rs", 21, 40));
    try testing.expect(!t.touches("/r/b.rs", 1, 100));
}

test "check: the JSON string escapes quotes, newlines and control bytes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var out = std.ArrayList(u8).empty;
    try write_json_string(arena_state.allocator(), &out, "a\"b\n\x01");
    try testing.expectEqualStrings("\"a\\\"b\\n\\u0001\"", out.items);
}
