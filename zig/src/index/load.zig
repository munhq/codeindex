//! Fill an index for one workspace: from its snapshot when one is there and
//! names this workspace, else by a full scan. The server and `codeindex check`
//! share this path, so both read the same index.

const std = @import("std");
const explorer = @import("explorer.zig");
const scanner = @import("scanner.zig");
const storage = @import("../storage/snapshot.zig");
const treesitter = @import("../parser/treesitter.zig");
const filter = @import("../core/filter.zig");

pub const Source = struct {
    root: []const u8,
    /// The absolute root, the identity written into the snapshot.
    root_abs: []const u8,
    snapshot_path: []const u8,
    snapshot_exists: bool,
    max_file_size: u64,
};

/// Fill `exp` in place and mark the index complete. A failure leaves a partial
/// or empty index and says why on stderr; it never ends the process.
pub fn fill(allocator: std.mem.Allocator, exp: *explorer.Explorer, parser: *treesitter.Parser, f: *const filter.Filter, src: Source) void {
    var loaded_ok = false;
    if (src.snapshot_exists) {
        std.debug.print("Loading from snapshot...\n", .{});
        var stamps = storage.Stamps.init(allocator);
        defer stamps.deinit();
        if (storage.Snapshot.load_into(exp, allocator, src.snapshot_path, src.root_abs, &stamps)) |_| {
            loaded_ok = true;
            // A snapshot describes the workspace as it was when saved. The
            // watcher covers changes from now on; this covers every change
            // made while no server was running.
            if (scanner.reconcile_tree(allocator, exp, parser, f, src.root, src.max_file_size, .{}, &stamps)) |res| {
                if (res.added + res.changed + res.removed > 0) {
                    std.debug.print("Snapshot reconciled: +{d} new, {d} changed, -{d} gone, {d} unchanged\n", .{ res.added, res.changed, res.removed, res.unchanged });
                    storage.Snapshot.save(exp, src.snapshot_path, src.root_abs) catch {};
                }
            } else |err| {
                std.debug.print("Reconcile failed ({s}); index reflects the snapshot, not the working tree\n", .{@errorName(err)});
            }
        } else |err| {
            // WorkspaceMismatch is the common one: a snapshot left by another
            // project, or by this directory in a previous life. Say so, then
            // index for real below.
            std.debug.print("Snapshot rejected ({s}), indexing fresh\n", .{@errorName(err)});
        }
    }
    // Only scan if the snapshot did not load AND nothing was partially
    // populated: a mid-load error must not leave duplicate entries.
    if (!loaded_ok and exp.file_count() == 0) {
        std.debug.print("Indexing {s}...\n", .{src.root});
        if (scanner.index_tree(allocator, exp, parser, f, src.root, src.max_file_size, .{})) |res| {
            if (res.capped) exp.set_status("Workspace too large — indexing stopped at the safety cap; results are partial. Narrow the scope with --workspace or CODEINDEX_WORKSPACE.");
            storage.Snapshot.save(exp, src.snapshot_path, src.root_abs) catch {};
            std.debug.print("Indexed {d} files, {d} symbols\n", .{ exp.file_count(), exp.symbol_count() });
        } else |err| {
            std.debug.print("Indexing failed: {}\n", .{err});
        }
    }
    exp.mark_indexing_complete();
}
