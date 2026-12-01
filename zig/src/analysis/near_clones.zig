//! Near clones: functions that hold the same code with small changes.
//!
//! `clones` finds two bodies that are equal after the whitespace and the
//! comments go. A copy that changed one bound, one constant or the order of
//! two statements is not equal, and that is the usual copy: a loop ported to a
//! second pool with its own limits. This analysis compares the token sequences
//! of the bodies. Each body becomes a set of shingles (runs of `shingle_len`
//! tokens, with every number and string as one token). Two functions are near
//! clones when one of them shares most of its shingles with the other.
//!
//! Each shingle goes into one sorted list with the function that holds it, so
//! the work is the sum of the posting lengths. It does not grow with the square of the function
//! count. A shingle in more than `max_posting` functions is a common idiom of
//! the language (`.checked_mul(x)?`), and it does not count.

const std = @import("std");
const explorer = @import("../index/explorer.zig");
const models = @import("../core/models.zig");
const units = @import("units.zig");

/// Tokens in one shingle. Measured on three ports of one Newton loop (other
/// bounds, `one` against `e18()`, `u(2)` against `U256::from(2u8)`): four
/// tokens kept 53% to 60% of the smaller body shared, five tokens 44% to 57%.
const shingle_len: usize = 4;

/// Functions with fewer body tokens are wrappers and getters, which
/// legitimately look alike.
const min_tokens: usize = 60;

/// A shingle in more functions than this is an idiom of the language.
const max_posting: usize = 32;

/// A pair must share this many shingles: about five statements of code.
const min_shared: u32 = 40;

/// A pair is a near clone when the shared shingles are at least this
/// percentage of the smaller body.
const min_containment_pct: u32 = 40;

/// The smaller body must be at least this percentage of the larger one.
/// Without it, a 10-line helper whose statements appear in a 600-line function
/// joined that function, and through it the families of all helpers joined
/// into one (17 functions on a 157k-line Rust repository).
const min_size_ratio_pct: u32 = 25;

pub const Member = struct {
    name: []const u8,
    file: []const u8,
    /// 1-based, inclusive.
    line: usize,
    end_line: usize,
};

pub const Pair = struct {
    /// Indexes into `Report.members`.
    a: u32,
    b: u32,
    shared: u32,
    /// The shared shingles as a percentage of the smaller body.
    containment_pct: u32,
};

pub const Family = struct {
    /// Indexes into `Report.members`, by file and line.
    members: []u32,
    /// The highest containment of a pair in the family.
    max_pct: u32,
    /// The shingles of the largest pair: the size of the copied code.
    max_shared: u32,
};

pub const Report = struct {
    members: []Member,
    pairs: []Pair,
    families: []Family,

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        for (self.families) |f| allocator.free(f.members);
        allocator.free(self.families);
        allocator.free(self.pairs);
        allocator.free(self.members);
    }
};

/// One shingle of one function.
const Posting = struct {
    hash: u64,
    unit: u32,

    fn less(_: void, x: Posting, y: Posting) bool {
        if (x.hash != y.hash) return x.hash < y.hash;
        return x.unit < y.unit;
    }
};

/// Hash one token for the shingles. A number or a string is the same token
/// whatever its value: a copy with another constant is still a copy.
fn token_hash(t: units.Token) u64 {
    return switch (t.kind) {
        .number => 0x6e756d,
        .string => 0x737472,
        .ident, .punct => std.hash.Wyhash.hash(0, t.text),
    };
}

/// The distinct shingles of the body of `u`, sorted. The signature line does
/// not count, so a renamed copy still matches.
fn shingles_of(allocator: std.mem.Allocator, u: units.Unit, lines: []const []const u8, out: *std.ArrayList(u64)) !void {
    out.clearRetainingCapacity();
    var tokens = std.ArrayList(u64).empty;
    defer tokens.deinit(allocator);
    var i = u.line_start + 1;
    while (i <= u.line_end and i < lines.len) : (i += 1) {
        var lx = units.LineLexer{ .line = lines[i], .lang = u.language };
        while (lx.next()) |t| try tokens.append(allocator, token_hash(t));
    }
    if (tokens.items.len < min_tokens) return;
    var k: usize = 0;
    while (k + shingle_len <= tokens.items.len) : (k += 1) {
        try out.append(allocator, std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(tokens.items[k .. k + shingle_len])));
    }
    std.mem.sort(u64, out.items, {}, std.sort.asc(u64));
    var w: usize = 0;
    for (out.items) |h| {
        if (w > 0 and out.items[w - 1] == h) continue;
        out.items[w] = h;
        w += 1;
    }
    out.shrinkRetainingCapacity(w);
}

pub fn analyze(allocator: std.mem.Allocator, exp: *explorer.Explorer) !Report {
    const all = try units.collect(allocator, exp);
    defer allocator.free(all);

    var members = std.ArrayList(Member).empty;
    errdefer members.deinit(allocator);
    var postings = std.ArrayList(Posting).empty;
    defer postings.deinit(allocator);
    var shingles = std.ArrayList(u64).empty;
    defer shingles.deinit(allocator);

    // `collect` sorts by file, so each file is read once.
    var current: ?units.FileLines = null;
    var current_path: []const u8 = "";
    defer if (current) |*c| c.deinit(allocator);
    for (all) |u| {
        if (current == null or !std.mem.eql(u8, current_path, u.file)) {
            if (current) |*c| c.deinit(allocator);
            current = null;
            current = units.FileLines.read(allocator, u.file) catch continue;
            current_path = u.file;
        }
        try shingles_of(allocator, u, current.?.lines, &shingles);
        if (shingles.items.len == 0) continue;
        const id: u32 = @intCast(members.items.len);
        try members.append(allocator, .{ .name = u.name, .file = u.file, .line = u.line_start + 1, .end_line = u.line_end + 1 });
        for (shingles.items) |h| try postings.append(allocator, .{ .hash = h, .unit = id });
    }

    const n = members.items.len;
    const kept = try allocator.alloc(u32, n);
    defer allocator.free(kept);
    @memset(kept, 0);

    std.mem.sort(Posting, postings.items, {}, Posting.less);

    // Shared shingles of each pair, keyed `a << 32 | b` with a < b.
    var shared = std.AutoHashMap(u64, u32).init(allocator);
    defer shared.deinit();
    var g: usize = 0;
    while (g < postings.items.len) {
        var e = g + 1;
        while (e < postings.items.len and postings.items[e].hash == postings.items[g].hash) e += 1;
        const group = postings.items[g..e];
        g = e;
        if (group.len > max_posting) continue;
        for (group) |p| kept[p.unit] += 1;
        for (group, 0..) |p, x| {
            for (group[x + 1 ..]) |q| {
                const key = (@as(u64, p.unit) << 32) | q.unit;
                const gop = try shared.getOrPut(key);
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
            }
        }
    }

    var pairs = std.ArrayList(Pair).empty;
    errdefer pairs.deinit(allocator);
    var sit = shared.iterator();
    while (sit.next()) |entry| {
        const count = entry.value_ptr.*;
        if (count < min_shared) continue;
        const a: u32 = @intCast(entry.key_ptr.* >> 32);
        const b: u32 = @truncate(entry.key_ptr.*);
        const smaller = @min(kept[a], kept[b]);
        if (smaller == 0) continue;
        if (smaller * 100 / @max(kept[a], kept[b]) < min_size_ratio_pct) continue;
        const pct = count * 100 / smaller;
        if (pct < min_containment_pct) continue;
        if (nested(members.items[a], members.items[b])) continue;
        try pairs.append(allocator, .{ .a = a, .b = b, .shared = count, .containment_pct = @min(pct, 100) });
    }
    std.mem.sort(Pair, pairs.items, {}, pair_less);

    const families = try group_families(allocator, n, pairs.items);
    return .{
        .members = try members.toOwnedSlice(allocator),
        .pairs = try pairs.toOwnedSlice(allocator),
        .families = families,
    };
}

/// Two ranges of one file where one holds the other: a closure or an inner
/// function shares its own code with the function around it.
fn nested(x: Member, y: Member) bool {
    if (!std.mem.eql(u8, x.file, y.file)) return false;
    return (x.line <= y.line and y.end_line <= x.end_line) or (y.line <= x.line and x.end_line <= y.end_line);
}

fn pair_less(_: void, x: Pair, y: Pair) bool {
    if (x.shared != y.shared) return x.shared > y.shared;
    if (x.a != y.a) return x.a < y.a;
    return x.b < y.b;
}

fn find(parent: []u32, x: u32) u32 {
    var r = x;
    while (parent[r] != r) r = parent[r];
    var c = x;
    while (parent[c] != r) {
        const next = parent[c];
        parent[c] = r;
        c = next;
    }
    return r;
}

/// Join the pairs into families: three copies of one loop are one finding.
fn group_families(allocator: std.mem.Allocator, n: usize, pairs: []const Pair) ![]Family {
    const parent = try allocator.alloc(u32, n);
    defer allocator.free(parent);
    for (parent, 0..) |*p, i| p.* = @intCast(i);
    for (pairs) |p| {
        const ra = find(parent, p.a);
        const rb = find(parent, p.b);
        if (ra != rb) parent[@max(ra, rb)] = @min(ra, rb);
    }

    var by_root = std.AutoHashMap(u32, usize).init(allocator);
    defer by_root.deinit();
    var lists = std.ArrayList(std.ArrayList(u32)).empty;
    defer {
        for (lists.items) |*l| l.deinit(allocator);
        lists.deinit(allocator);
    }
    var stats = std.ArrayList([2]u32).empty;
    defer stats.deinit(allocator);

    for (pairs) |p| {
        const root = find(parent, p.a);
        const gop = try by_root.getOrPut(root);
        if (!gop.found_existing) {
            gop.value_ptr.* = lists.items.len;
            try lists.append(allocator, std.ArrayList(u32).empty);
            try stats.append(allocator, .{ 0, 0 });
        }
        const slot = gop.value_ptr.*;
        for ([_]u32{ p.a, p.b }) |m| {
            if (std.mem.indexOfScalar(u32, lists.items[slot].items, m) == null) try lists.items[slot].append(allocator, m);
        }
        stats.items[slot][0] = @max(stats.items[slot][0], p.containment_pct);
        stats.items[slot][1] = @max(stats.items[slot][1], p.shared);
    }

    var families = std.ArrayList(Family).empty;
    errdefer {
        for (families.items) |f| allocator.free(f.members);
        families.deinit(allocator);
    }
    for (lists.items, stats.items) |*l, s| {
        std.mem.sort(u32, l.items, {}, std.sort.asc(u32));
        try families.append(allocator, .{ .members = try allocator.dupe(u32, l.items), .max_pct = s[0], .max_shared = s[1] });
    }
    std.mem.sort(Family, families.items, {}, family_less);
    return families.toOwnedSlice(allocator);
}

fn family_less(_: void, x: Family, y: Family) bool {
    const wx = x.max_shared * @as(u32, @intCast(x.members.len));
    const wy = y.max_shared * @as(u32, @intCast(y.members.len));
    if (wx != wy) return wx > wy;
    return x.members[0] < y.members[0];
}

const testing = std.testing;

test "near_clones: a loop copied with other bounds and constants is one family" {
    const lines_a = [_][]const u8{
        "fn a(x: u64, d: u64) -> Option<u64> {",
        "    if x > 1000 { return None; }",
        "    let mut y = d * d / (x * 4);",
        "    for _ in 0..255 {",
        "        let prev = y;",
        "        let k0 = x.checked_mul(y)?.checked_mul(2)?.checked_div(d)?;",
        "        let s = x.checked_add(y)?;",
        "        let g = gamma.checked_add(k0)?.checked_sub(s)?;",
        "        y = if g > s { prev / 2 } else { g - s };",
        "        if y.abs_diff(prev) < 100 { return Some(y); }",
        "    }",
        "    None",
        "}",
    };
    const lines_b = [_][]const u8{
        "fn b(x: u64, d: u64) -> Option<u64> {",
        "    if x > 50 || d < 7 { return None; }",
        "    let mut y = d * d / (x * 9);",
        "    for _ in 0..64 {",
        "        let prev = y;",
        "        let k0 = x.checked_mul(y)?.checked_mul(3)?.checked_div(d)?;",
        "        let s = x.checked_add(y)?;",
        "        let g = gamma.checked_add(k0)?.checked_sub(s)?;",
        "        y = if g > s { prev / 2 } else { g - s };",
        "        if y.abs_diff(prev) < 7 { return Some(y); }",
        "    }",
        "    None",
        "}",
    };
    var sa = std.ArrayList(u64).empty;
    defer sa.deinit(testing.allocator);
    var sb = std.ArrayList(u64).empty;
    defer sb.deinit(testing.allocator);
    try shingles_of(testing.allocator, .{ .name = "a", .file = "a.rs", .language = .rust, .line_start = 0, .line_end = lines_a.len - 1 }, &lines_a, &sa);
    try shingles_of(testing.allocator, .{ .name = "b", .file = "b.rs", .language = .rust, .line_start = 0, .line_end = lines_b.len - 1 }, &lines_b, &sb);
    try testing.expect(sa.items.len > 0);
    var common: usize = 0;
    for (sa.items) |h| {
        if (std.mem.indexOfScalar(u64, sb.items, h) != null) common += 1;
    }
    // Most of the smaller body is shared: the numbers are one token.
    try testing.expect(common * 100 / @min(sa.items.len, sb.items.len) >= min_containment_pct);
}

test "near_clones: three linked pairs make one family" {
    const pairs = [_]Pair{
        .{ .a = 0, .b = 1, .shared = 40, .containment_pct = 80 },
        .{ .a = 1, .b = 2, .shared = 35, .containment_pct = 70 },
        .{ .a = 3, .b = 4, .shared = 31, .containment_pct = 60 },
    };
    const fams = try group_families(testing.allocator, 5, &pairs);
    defer {
        for (fams) |f| testing.allocator.free(f.members);
        testing.allocator.free(fams);
    }
    try testing.expectEqual(@as(usize, 2), fams.len);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, fams[0].members);
    try testing.expectEqual(@as(u32, 80), fams[0].max_pct);
}
