const std = @import("std");
const build_options = @import("build_options");
const explorer = @import("../index/explorer.zig");
const models = @import("../core/models.zig");
const security_scan = @import("../analysis/security_scan.zig");
const unwrap_audit = @import("../analysis/unwrap_audit.zig");
const dead_code = @import("../analysis/dead_code.zig");
const test_coverage = @import("../analysis/test_coverage.zig");
const architecture = @import("../analysis/architecture.zig");
const crossref = @import("../analysis/crossref.zig");
const type_drift = @import("../analysis/type_drift.zig");
const db_schema = @import("../analysis/db_schema.zig");
const migration_parity = @import("../analysis/migration_parity.zig");
const manifest_compliance = @import("../analysis/manifest_compliance.zig");
const literal_scan = @import("../analysis/literal_scan.zig");
const coupling = @import("../analysis/coupling.zig");
const cycles = @import("../analysis/cycles.zig");
const duplication = @import("../analysis/duplication.zig");
const clones = @import("../analysis/clones.zig");
const near_clones = @import("../analysis/near_clones.zig");
const complexity = @import("../analysis/complexity.zig");
const plan_change = @import("../analysis/plan_change.zig");
const spawn_scan = @import("../analysis/spawn_scan.zig");
const dep_inventory = @import("../analysis/dep_inventory.zig");
const leak_shapes = @import("../analysis/leak_shapes.zig");
const logic_shapes = @import("../analysis/logic_shapes.zig");
const call_cost = @import("../analysis/call_cost.zig");
const field_contention = @import("../analysis/field_contention.zig");

const treesitter = @import("../parser/treesitter.zig");
const filter_mod = @import("../core/filter.zig");
const scanner = @import("../index/scanner.zig");
const io = @import("../core/io.zig");
const snapshot = @import("../storage/snapshot.zig");
const reload = @import("../core/reload.zig");
const conn_mod = @import("../core/conn.zig");
const watcher_mod = @import("../watcher.zig");

/// How main() indexes and watches a workspace the client named. Adoption goes
/// back to main() rather than being re-implemented here: the index build, the
/// snapshot, the gitignore filter and the file watcher all live there, and a
/// second copy of that sequence would drift from the first.
/// Returns the absolute root actually adopted (owned by main(), valid for the
/// rest of the process), or null when the candidate failed the same guards the
/// startup path applies.
pub const AdoptFn = *const fn (ctx: *anyopaque, path: []const u8) ?[]const u8;

pub const Server = struct {
    allocator: std.mem.Allocator,
    exp: *explorer.Explorer,
    parser: ?*treesitter.Parser = null,
    filter: ?*filter_mod.Filter = null,

    /// The absolute root of the tree being served, reported by `status`. A
    /// caller cannot tell a wrong-tree index from a right one without it: every
    /// tool answers confidently either way.
    workspace: []const u8 = ".",
    /// Why nothing is indexed, when nothing is. Set from main()'s startup
    /// guards, cleared when a workspace is adopted.
    dead_reason: ?[]const u8 = null,
    /// Whether a file watcher is actually running. `status` used to report
    /// `watcher: true` unconditionally, including on a refused workspace where
    /// no watcher thread was ever started.
    watcher_live: bool = false,
    /// True inside the workspace daemon, where `exp` is one index read by every
    /// connection at once. Two things the single-process server may do are then
    /// forbidden: freeing the index to rebuild it (a reader on another thread
    /// still holds a pointer into it) and re-pointing it at a different tree
    /// (one client must not move the tree another client is reading). A
    /// same-tree re-index runs over the live index instead — `add_file` and
    /// `remove_file` take the exclusive locks per file, so readers interleave.
    shared_index: bool = false,
    /// The client advertised `roots` at initialize, so it can be asked where
    /// the project is instead of the server guessing from a launch directory.
    client_has_roots: bool = false,
    /// True when the root came from a launch directory rather than from
    /// `--workspace`/CODEINDEX_WORKSPACE. A guess may be corrected by the
    /// client's roots; a root the caller named never is.
    workspace_is_guess: bool = false,
    /// Id of the outstanding roots/list request, so its reply is matched and a
    /// second request is not sent while one is in flight.
    roots_request_id: ?i64 = null,
    adopt: ?AdoptFn = null,
    adopt_ctx: ?*anyopaque = null,
    /// Guards the shared tree-sitter parser. Set by the daemon, where several
    /// connections and the file watcher reach for the same parser; null in the
    /// single-process server, which has only the watcher to contend with.
    parser_lock: ?*io.Mutex = null,

    pub fn init(allocator: std.mem.Allocator, exp: *explorer.Explorer) Server {
        return .{ .allocator = allocator, .exp = exp };
    }

    pub fn with_parser(self: *Server, p: *treesitter.Parser, f: *filter_mod.Filter) void {
        self.parser = p;
        self.filter = f;
    }

    /// Share the parser with other connections under this lock. Without it two
    /// concurrent `index_workspace` calls enter one tree-sitter parser, which
    /// keeps mutable scratch state and does not survive that.
    /// Read again each file of the served tree whose mtime or size differs
    /// from the read that the index holds, add new files and drop gone ones.
    pub fn refresh_own_tree(self: *Server) !scanner.Result {
        const parser = self.parser orelse return error.NoParser;
        const f = self.filter orelse return error.NoFilter;
        var stamps = snapshot.Stamps.init(self.allocator);
        defer stamps.deinit();
        {
            self.exp.file_lock.lockShared();
            defer self.exp.file_lock.unlockShared();
            self.exp.outline_lock.lockShared();
            defer self.exp.outline_lock.unlockShared();
            for (self.exp.files.items, 0..) |path, i| {
                const id: u32 = @intCast(i);
                if (self.exp.deleted_files.get(id) != null) continue;
                if (self.exp.outlines.get(id) == null) continue;
                // A file with no recorded stamp counts as changed and is read.
                const st = self.exp.stamp_of(id) orelse io.Stamp{ .mtime_ns = 0, .size = 0 };
                try stamps.put(path, st);
            }
        }
        if (self.parser_lock) |m| m.lock();
        defer if (self.parser_lock) |m| m.unlock();
        return scanner.reconcile_tree(self.allocator, self.exp, parser, f, self.workspace, 10 * 1024 * 1024, .{}, &stamps);
    }

    pub fn with_parser_lock(self: *Server, m: *io.Mutex) void {
        self.parser_lock = m;
    }

    /// Tell the server which tree it serves, whether that tree is alive, and
    /// whether the root was named by the caller or guessed from a launch
    /// directory. Only a guess may be replaced by what the client reports.
    pub fn with_workspace(self: *Server, abs: []const u8, dead_reason: ?[]const u8, is_guess: bool) void {
        self.workspace = abs;
        self.dead_reason = dead_reason;
        self.watcher_live = dead_reason == null;
        self.workspace_is_guess = is_guess;
    }

    /// Register the adoption path used when the client names a workspace.
    pub fn with_adopt(self: *Server, f: AdoptFn, ctx: *anyopaque) void {
        self.adopt = f;
        self.adopt_ctx = ctx;
    }

    /// Ask the client where the project is. MCP `roots` exists for exactly this
    /// asymmetry: the client knows the workspace, the server only knows the
    /// directory it was spawned in. Claude Code answers with the session's
    /// launch directory plus every directory added with --add-dir.
    ///
    /// Sent only while nothing is indexed, and only once per answer, so a
    /// healthy server never spends a round trip on it.
    fn request_roots(self: *Server, out_file: anytype) !void {
        if (!self.client_has_roots) return;
        if (self.adopt == null) return;
        if (self.roots_request_id != null) return;
        // Nothing to correct: the caller named this root explicitly, and it is
        // serving. Asking would spend a round trip to confirm what is already
        // known.
        if (self.dead_reason == null and !self.workspace_is_guess) return;
        const rid: i64 = 90001;
        self.roots_request_id = rid;
        var buf: [80]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"roots/list\"}}\n", .{rid}) catch return;
        try out_file.writeAll(msg);
        if (self.dead_reason) |reason| {
            std.debug.print("codeindex: nothing indexed ({s}); asking the client for its roots\n", .{reason});
        } else {
            std.debug.print("codeindex: workspace {s} was guessed from the launch directory; asking the client for its roots\n", .{self.workspace});
        }
    }

    /// A reply to a request this server sent. Only roots/list is ever sent, so
    /// an unmatched id is discarded rather than treated as an error: some
    /// clients reply to their own probes on the same channel.
    fn handle_client_reply(self: *Server, id: ?std.json.Value, obj: std.json.ObjectMap) void {
        const want = self.roots_request_id orelse return;
        const got = switch (id orelse return) {
            .integer => |n| n,
            else => return,
        };
        if (got != want) return;
        // Answered, for better or worse: never ask twice for the same answer.
        self.roots_request_id = null;
        const result = obj.get("result") orelse return; // an error reply: nothing to adopt
        self.adopt_first_usable_root(result);
    }

    /// Adopt the first root the startup guards allow. A client may list several
    /// (every --add-dir), and the first is the session's launch directory.
    fn adopt_first_usable_root(self: *Server, result: std.json.Value) void {
        const adopt = self.adopt orelse return;
        const ctx = self.adopt_ctx orelse return;
        const roots_val = switch (result) {
            .object => |o| o.get("roots") orelse return,
            else => return,
        };
        const roots = switch (roots_val) {
            .array => |a| a,
            else => return,
        };
        // A live index inside one of the client's roots is the right tree, even
        // when it is a subdirectory of one (a package in a monorepo) or a parent
        // of one (a repo the client opened a subfolder of). Leave it alone.
        if (self.dead_reason == null) {
            for (roots.items) |entry| {
                const uri = switch (entry) {
                    .object => |o| switch (o.get("uri") orelse continue) {
                        .string => |u| u,
                        else => continue,
                    },
                    else => continue,
                };
                const path = uri_to_path(self.allocator, uri) orelse continue;
                defer self.allocator.free(path);
                if (paths_related(self.workspace, path)) return;
            }
        }

        for (roots.items) |entry| {
            const uri = switch (entry) {
                .object => |o| switch (o.get("uri") orelse continue) {
                    .string => |u| u,
                    else => continue,
                },
                else => continue,
            };
            const path = uri_to_path(self.allocator, uri) orelse continue;
            defer self.allocator.free(path);
            if (self.dead_reason == null) {
                std.debug.print("codeindex: indexed tree {s} is outside every root the client reports; correcting to {s}\n", .{ self.workspace, path });
            }
            if (adopt(ctx, path)) |root| {
                self.workspace = root;
                self.dead_reason = null;
                self.watcher_live = true;
                self.exp.set_status("Workspace taken from the client's roots: the launch directory named a different tree, or none.");
                std.debug.print("codeindex: workspace adopted from the client's roots: {s}\n", .{root});
                return;
            }
        }
        std.debug.print("codeindex: no usable workspace among the client's roots\n", .{});
    }

    /// Serve MCP on this process's stdio. The single-process path.
    pub fn run_mcp(self: *Server) !void {
        return self.run_mcp_conn(.stdio, .stdio);
    }

    /// Serve MCP over one endpoint pair. `in` and `out` are the same socket in
    /// the daemon and this process's stdin/stdout in the single-process server.
    pub fn run_mcp_conn(self: *Server, in: conn_mod.Conn, out: conn_mod.Conn) !void {

        // Arm SIGHUP hot-reload: re-exec this binary in place on signal, keeping
        // the client's stdio socket, so a rebuilt binary rolls out to running
        // servers without a session restart. Safe only between requests — see
        // reload.zig; the enter_wait/leave_wait bracket around read() below marks
        // the one window where an immediate re-exec can't truncate a response.
        // Hot-reload re-execs this process in place, keeping the client's
        // stdio. A daemon has many clients and none of them own its stdio, so
        // re-execing there would drop every attached session at once. Arm it
        // for the single-process server only.
        if (in == .stdio) reload.arm(self.allocator);

        // Read stdin with a direct blocking syscall on fd 0 rather than through
        // the std.Io.Threaded backend. The index build + file watcher run that
        // backend concurrently on another thread; sharing it for the MCP read
        // loop starves/deadlocks the handshake. A raw read is the correct, fully
        // decoupled primitive for a line-oriented stdio server.
        var read_buf: [1024 * 1024]u8 = undefined;
        var carry = std.ArrayList(u8).empty;
        defer carry.deinit(self.allocator);

        while (true) {
            // Apply a reload that arrived mid-request (deferred so the prior
            // response flushed intact), then mark this thread parked so a signal
            // during the blocking read re-execs immediately.
            reload.check_pending();
            reload.enter_wait();
            const n = in.readSome(&read_buf) catch {
                reload.leave_wait();
                break;
            };
            reload.leave_wait();
            if (n == 0) break; // EOF

            try carry.appendSlice(self.allocator, read_buf[0..n]);

            // Process complete lines
            while (std.mem.indexOf(u8, carry.items, "\n")) |nl_pos| {
                // Trim a trailing CR. A client on Windows writing through a text
                // stream sends CRLF, and splitting on LF alone leaves the CR on
                // the end of the JSON, which the parser rejects — so every call
                // from such a client failed with no indication why. A
                // line-oriented protocol should accept either terminator.
                const line = std.mem.trimEnd(u8, carry.items[0..nl_pos], "\r");
                defer {
                    // Remove processed line + newline from carry
                    const remaining = carry.items[nl_pos + 1 ..];
                    std.mem.copyForwards(u8, carry.items[0..remaining.len], remaining);
                    carry.items.len = remaining.len;
                }

                if (line.len == 0) continue;

                const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch continue;
                defer parsed.deinit();

                const obj = parsed.value.object;
                const id = obj.get("id");

                // A message with no `method` is a REPLY to something this
                // server asked the client. The loop used to skip every such
                // line, which made a server-to-client request pointless: the
                // answer was read and thrown away. `roots/list` is the one
                // question this server asks — where is the project? — so the
                // reply has to be matched.
                const method_val = obj.get("method") orelse {
                    self.handle_client_reply(id, obj);
                    continue;
                };
                const method = switch (method_val) {
                    .string => |m| m,
                    else => continue,
                };

                if (std.mem.eql(u8, method, "initialize")) {
                    // Does this client answer roots/list? Only then is there a
                    // point in asking where the project is.
                    if (obj.get("params")) |params| {
                        self.client_has_roots = client_advertises_roots(params);
                    }
                    var buf = std.Io.Writer.Allocating.init(self.allocator);
                    defer buf.deinit();
                    const bw = &buf.writer;
                    try bw.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
                    try write_id(bw, id);
                    // The version comes from the build, like `--version` does.
                    // It was a literal here and said 0.1.0 while the binary
                    // answered 0.3.0, so every MCP client and every registry
                    // that reads serverInfo saw a version two releases stale.
                    try bw.writeAll(",\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"codeindex\",\"version\":\"" ++ build_options.version ++ "\"}}}\n");
                    try out.writeAll(buf.written());
                } else if (std.mem.eql(u8, method, "notifications/initialized")) {
                    // The handshake is complete, so the server may now send
                    // requests of its own. This is the moment to check the one
                    // thing the launch directory cannot answer: which tree the
                    // user is actually working in. request_roots decides
                    // whether asking is worth a round trip.
                    try self.request_roots(out);
                } else if (std.mem.eql(u8, method, "notifications/roots/list_changed")) {
                    // The user added or removed a working directory (--add-dir,
                    // /add-dir). Ask again — the answer may now cover a tree
                    // this server could not resolve before.
                    self.roots_request_id = null;
                    try self.request_roots(out);
                } else if (std.mem.eql(u8, method, "tools/list")) {
                    try self.write_tools_list(out, id);
                } else if (std.mem.eql(u8, method, "tools/call")) {
                    const params = obj.get("params") orelse continue;
                    const tool_name = (params.object.get("name") orelse continue).string;
                    const arguments = params.object.get("arguments");
                    try self.handle_tool_call(out, id, tool_name, arguments);
                } else if (id != null) {
                    // Any other REQUEST gets -32601. JSON-RPC 2.0 §5: every
                    // request must be answered; only notifications (no id) may
                    // be silently ignored.
                    //
                    // This chain used to just fall off the end. A client that
                    // probes `resources/list` or `prompts/list` on connect --
                    // both standard MCP, both absent here -- then waited
                    // forever for a reply that was never coming. Antigravity
                    // does exactly that, and reported "codeindex still
                    // connecting" until it gave up, taking the whole session
                    // with it. Every unknown method is covered, not just those
                    // two, because the next client will probe something else.
                    var buf = std.Io.Writer.Allocating.init(self.allocator);
                    defer buf.deinit();
                    const bw = &buf.writer;
                    try bw.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
                    try write_id(bw, id);
                    try bw.writeAll(",\"error\":{\"code\":-32601,\"message\":\"Method not found: ");
                    try std.json.Stringify.encodeJsonStringChars(method, .{}, bw);
                    try bw.writeAll("\"}}\n");
                    try out.writeAll(buf.written());
                }
            }
        }
    }

    fn handle_tool_call(self: *Server, writer: anytype, id: ?std.json.Value, tool: []const u8, args: ?std.json.Value) !void {
        // `status` is exempt from activity tracking, the indexing wait, and the
        // reprime: it reports counts from outlines (no postings needed) and must
        // stay a cheap health check that never blocks — and a client that only
        // polls status should still be allowed to go idle so the server evicts.
        if (!std.mem.eql(u8, tool, "status")) {
            // Reset the idle-eviction timer for real queries.
            self.exp.note_activity();
            // Wait for indexing to complete before processing query tools
            while (self.exp.is_indexing()) {
                io.sleep(100 * std.time.ns_per_ms);
            }
            // A prior idle period may have evicted the postings to reclaim RAM;
            // rebuild them before serving. No-op when not evicted.
            try self.exp.reprime_all();
        }

        var out = std.Io.Writer.Allocating.init(self.allocator);
        defer out.deinit();
        const w = &out.writer;

        // "Nothing indexed" and "nothing found" are different answers, and the
        // difference decides what the caller does next. Every query tool used to
        // say "No results." on an empty index, which reads as "that symbol does
        // not exist" — so a caller whose server had refused its launch
        // directory concluded the tools were useless, went back to grep for the
        // rest of the session, and never learned that one call fixes it.
        if (self.exp.file_count() == 0 and
            !std.mem.eql(u8, tool, "status") and
            !std.mem.eql(u8, tool, "index_workspace"))
        {
            try w.print(
                \\codeindex has no index, so this is an UNAVAILABLE answer, not a negative one.
                \\reason: {s}
                \\workspace: {s}
                \\fix it in one call: index_workspace with `path` set to the absolute path of the project you are working in, then repeat this call.
                \\until that succeeds, do not read this as "not found".
            , .{
                self.dead_reason orelse "the index holds 0 files — the indexed tree may contain no supported source files",
                self.workspace,
            });
            try self.write_tool_result(writer, id, out.written(), true);
            return;
        }

        if (std.mem.eql(u8, tool, "status")) {
            // Calculate token savings stats
            // Naive approach: cat all files = total bytes / 4 (rough tokens estimate)
            // Codeindex: outline = ~10 tokens/symbol, search result = ~20 tokens/hit
            const total_bytes = self.exp.total_content_bytes();
            const total_lines = self.exp.total_line_count();
            const naive_tokens = total_bytes / 4; // ~4 chars per token estimate
            const outline_tokens = self.exp.symbol_count() * 10; // ~10 tokens per symbol in outline
            // (naive - outline) / naive. Compute the saved delta directly so small
            // ratios don't truncate to 0 and report a bogus 100%.
            const savings_pct: u64 = if (naive_tokens > outline_tokens)
                (naive_tokens - outline_tokens) * 100 / naive_tokens
            else
                0;

            // `workspace` is not decoration: every tool answers just as
            // confidently about the wrong tree as the right one, and a client
            // that launches this server from a directory of its own choosing
            // (a plugin root, a config directory) is how the wrong tree gets
            // indexed. Naming it is what makes that visible.
            // `watcher` was the literal `true`, including on a refused
            // workspace where no watcher thread was ever started.
            try w.print("{{\"files\":{d},\"symbols\":{d},\"indexing\":{s},\"latest_seq\":{d},\"total_lines\":{d},\"total_bytes\":{d},\"naive_tokens\":{d},\"outline_tokens\":{d},\"savings_pct\":{d},\"watcher\":{s},\"watcher_backend\":\"" ++ watcher_mod.backend ++ "\",\"workspace\":", .{
                self.exp.file_count(),
                self.exp.symbol_count(),
                if (self.exp.is_indexing()) "true" else "false",
                self.exp.latest_seq(),
                total_lines,
                total_bytes,
                naive_tokens,
                outline_tokens,
                savings_pct,
                if (self.watcher_live) "true" else "false",
            });
            try write_json_string(w, self.workspace);
            if (self.exp.status_message) |msg| {
                try w.writeAll(",\"message\":\"");
                try w.writeAll(msg);
                try w.writeAll("\"");
            }
            try w.writeAll("}");
        } else if (std.mem.eql(u8, tool, "search")) {
            const query = get_string_arg(args, "query") orelse "";
            const limit = get_int_arg(args, "limit") orelse 50;
            if (query.len == 0) {
                try w.writeAll("No query provided.");
            } else {
                const results = try self.exp.search_content(query, limit);
                defer {
                    for (results) |r| self.allocator.free(r.line_text);
                    self.allocator.free(results);
                }
                if (results.len == 0) {
                    try w.writeAll("No results found.");
                } else {
                    for (results) |r| {
                        if (r.scope_name) |scope| {
                            try w.print("{s}:{d} [{s}:{s}] — {s}\n", .{
                                r.path,                                    r.line_num,
                                if (r.scope_kind) |k| k.as_str() else "?", scope,
                                std.mem.trim(u8, r.line_text, " \t\r"),
                            });
                        } else {
                            try w.print("{s}:{d} — {s}\n", .{
                                r.path,                                 r.line_num,
                                std.mem.trim(u8, r.line_text, " \t\r"),
                            });
                        }
                    }
                }
            }
        } else if (std.mem.eql(u8, tool, "find_symbol")) {
            const name = get_string_arg(args, "name") orelse "";
            const limit = get_int_arg(args, "limit") orelse 50;
            if (name.len == 0) {
                try w.writeAll("No name provided.");
            } else {
                const results = try self.exp.find_symbol(name, limit);
                defer self.allocator.free(results);
                if (results.len == 0) {
                    try w.writeAll("No symbols found.");
                } else {
                    for (results) |r| {
                        try w.print("{s}:{d}-{d} {s} {s}\n", .{
                            r.path,
                            r.symbol.start_1(),
                            r.symbol.end_1(),
                            r.symbol.kind.as_str(),
                            r.symbol.name,
                        });
                    }
                }
            }
        } else if (std.mem.eql(u8, tool, "plan_change")) {
            const symbol = get_string_arg(args, "symbol");
            const file = get_string_arg(args, "file");
            const fmt = get_string_arg(args, "format") orelse "";
            const want_json = std.mem.eql(u8, fmt, "json");
            if (symbol == null and file == null) {
                try w.writeAll("Provide `symbol` or `file`.");
            } else if (symbol != null and symbol.?.len > 0) {
                var plan = try plan_change.plan_symbol(self.allocator, self.exp, symbol.?);
                defer plan_change.free_symbol_plan(self.allocator, &plan);
                if (want_json) {
                    try render_symbol_plan_json(w, &plan);
                } else {
                    try render_symbol_plan(w, &plan);
                }
            } else if (try self.resolve_stored_path(w, file.?)) |stored| {
                var plan = try plan_change.plan_file(self.allocator, self.exp, stored);
                defer plan_change.free_file_plan(self.allocator, &plan);
                if (want_json) {
                    try render_file_plan_json(w, &plan);
                } else {
                    try render_file_plan(w, &plan);
                }
            }
        } else if (std.mem.eql(u8, tool, "find_callers")) {
            const name = get_string_arg(args, "name") orelse "";
            const limit = get_int_arg(args, "limit") orelse 100;
            if (name.len == 0) {
                try w.writeAll("No name provided.");
            } else {
                const results = try self.exp.find_callers(name, limit);
                defer {
                    for (results) |r| self.allocator.free(r.line_text);
                    self.allocator.free(results);
                }
                if (results.len == 0) {
                    try w.writeAll("No callers found.");
                } else {
                    for (results) |r| {
                        // `line_num` is already 1-based. The handler added one
                        // more, and every caller was reported a line late.
                        if (r.caller) |c| {
                            try w.print("{s}:{d} [{s}] in {s}: {s}\n", .{ r.path, r.line_num, r.context, c, r.line_text });
                        } else {
                            try w.print("{s}:{d} [{s}] {s}\n", .{ r.path, r.line_num, r.context, r.line_text });
                        }
                    }
                }
            }
        } else if (std.mem.eql(u8, tool, "find_word")) {
            const word = get_string_arg(args, "word") orelse "";
            const limit = get_int_arg(args, "limit") orelse 50;
            if (word.len == 0) {
                try w.writeAll("No word provided.");
            } else {
                const results = try self.exp.find_word(word, limit);
                defer self.allocator.free(results);
                if (results.len == 0) {
                    try w.writeAll("No occurrences found.");
                } else {
                    for (results) |r| {
                        // 0-based in the word index, 1-based on the wire.
                        try w.print("{s}:{d}\n", .{ r.path, r.line_num + 1 });
                    }
                }
            }
        } else if (std.mem.eql(u8, tool, "get_outline")) {
            const path = get_string_arg(args, "path") orelse "";
            const stored = try self.resolve_stored_path(w, path);
            if (stored == null) {
                // resolve_path wrote the reason.
            } else if (self.exp.get_outline(stored.?)) |outline| {
                try w.writeAll("{\"path\":");
                try write_json_string(w, outline.path);
                try w.print(",\"language\":\"{s}\",\"line_count\":{d},\"byte_size\":{d},\"symbols\":[", .{
                    @tagName(outline.language),
                    outline.line_count,
                    outline.byte_size,
                });
                for (outline.symbols, 0..) |sym, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"name\":");
                    try write_json_string(w, sym.name);
                    try w.print(",\"kind\":\"{s}\",\"line_start\":{d},\"line_end\":{d}}}", .{
                        sym.kind.as_str(), sym.start_1(), sym.end_1(),
                    });
                }
                try w.writeAll("]}");
            } else {
                try w.print("No outline found for: {s}", .{path});
            }
        } else if (std.mem.eql(u8, tool, "get_tree")) {
            const tree = try self.exp.get_tree();
            defer {
                for (tree) |*node| {
                    var n = node.*;
                    n.deinit(self.allocator);
                }
                self.allocator.free(tree);
            }
            try w.writeAll("[");
            for (tree, 0..) |node, i| {
                if (i > 0) try w.writeAll(",");
                try w.writeAll("{\"name\":");
                try write_json_string(w, node.name);
                try w.writeAll(",\"path\":");
                try write_json_string(w, node.path);
                try w.print(",\"symbols\":{d},\"language\":\"{s}\",\"lines\":{d}}}", .{
                    node.symbol_count orelse 0,
                    if (node.language) |l| @tagName(l) else "unknown",
                    node.line_count orelse 0,
                });
            }
            try w.writeAll("]");
        } else if (std.mem.eql(u8, tool, "get_imports")) {
            const path = get_string_arg(args, "path") orelse "";
            const stored = try self.resolve_stored_path(w, path);
            const ids = if (stored) |sp| self.exp.get_imports(sp) else &[_]u32{};
            if (stored == null) {
                // resolve_path wrote the reason.
            } else if (ids.len == 0) {
                try w.writeAll("No imports found.");
            } else {
                for (ids) |fid| {
                    if (self.exp.file_path(fid)) |p| {
                        try w.print("{s}\n", .{p});
                    }
                }
            }
        } else if (std.mem.eql(u8, tool, "get_imported_by")) {
            const path = get_string_arg(args, "path") orelse "";
            const stored = try self.resolve_stored_path(w, path);
            const ids = if (stored) |sp| self.exp.get_imported_by(sp) else &[_]u32{};
            if (stored == null) {
                // resolve_path wrote the reason.
            } else if (ids.len == 0) {
                try w.writeAll("No reverse dependencies found.");
            } else {
                for (ids) |fid| {
                    if (self.exp.file_path(fid)) |p| {
                        try w.print("{s}\n", .{p});
                    }
                }
            }
        } else if (std.mem.eql(u8, tool, "get_change_impact")) {
            const path_arg = get_string_arg(args, "path") orelse "";
            const max_depth = @as(usize, @intCast(get_int_arg(args, "max_depth") orelse 10));
            if (try self.resolve_stored_path(w, path_arg)) |path| {
                const impact = try self.exp.get_change_impact(path, max_depth);
                defer {
                    self.allocator.free(impact.direct);
                    self.allocator.free(impact.transitive);
                }
                try w.print("# Change impact for {s}\n", .{path});
                try w.print("Direct dependents: {d}, Total affected: {d}, Max depth: {d}\n\n", .{
                    impact.direct.len,
                    impact.transitive.len,
                    impact.depth_reached,
                });
                if (impact.direct.len > 0) {
                    try w.writeAll("## Direct (depth 1)\n");
                    for (impact.direct) |fid| {
                        if (self.exp.file_path(fid)) |p| {
                            try w.print("  {s}\n", .{p});
                        }
                    }
                }
                if (impact.transitive.len > impact.direct.len) {
                    try w.writeAll("\n## Transitive\n");
                    for (impact.transitive) |fid| {
                        // Skip direct deps (already printed)
                        var is_direct = false;
                        for (impact.direct) |did| {
                            if (fid == did) {
                                is_direct = true;
                                break;
                            }
                        }
                        if (!is_direct) {
                            if (self.exp.file_path(fid)) |p| {
                                try w.print("  {s}\n", .{p});
                            }
                        }
                    }
                }
                if (impact.transitive.len == 0) {
                    try w.writeAll("No dependents found — this file is a leaf.");
                }
            }
        } else if (std.mem.eql(u8, tool, "get_hot_files")) {
            const limit = get_int_arg(args, "limit") orelse 20;
            const files = self.exp.get_hot_files(limit);
            if (files.len == 0) {
                try w.writeAll("No change history.");
            } else {
                // Return newest first
                var i: usize = files.len;
                while (i > 0) {
                    i -= 1;
                    try w.print("{s} — {s} (seq {d})\n", .{
                        files[i].path,
                        @tagName(files[i].op),
                        files[i].seq,
                    });
                }
            }
        } else if (std.mem.eql(u8, tool, "index_workspace")) {
            const path = get_string_arg(args, "path");
            if (path != null) {
                if (index_refusal_reason(self.allocator, path.?)) |reason| {
                    try w.print("Indexing refused: {s}. Pass a specific project directory.", .{reason});
                    self.exp.mark_indexing_complete();
                    try self.write_tool_result(writer, id, out.written(), true);
                    return;
                }
            }
            // Prefer the same adoption path the client's roots use: it moves the
            // file watcher and the snapshot to the new root as well. Without it a
            // hand-fixed workspace was indexed once and never refreshed again,
            // and `status` went on naming the tree that had been refused.
            if (path != null) {
                if (self.adopt) |adopt| {
                    if (self.adopt_ctx) |ctx| {
                        if (adopt(ctx, path.?)) |root| {
                            self.workspace = root;
                            self.dead_reason = null;
                            self.watcher_live = true;
                            self.exp.set_status("Workspace set by an index_workspace call.");
                            // Adoption builds on a background thread; this tool
                            // has always answered with counts, so wait for them.
                            while (self.exp.is_indexing()) {
                                io.sleep(100 * std.time.ns_per_ms);
                            }
                            try w.print("Indexed {s} — {d} files, {d} symbols, watcher active", .{
                                root, self.exp.file_count(), self.exp.symbol_count(),
                            });
                            try self.write_tool_result(writer, id, out.written(), false);
                            return;
                        }
                    }
                }
            }
            if (path != null and self.shared_index and !same_tree(self.allocator, path.?, self.workspace)) {
                // The relay in front of the daemon moves the session to the
                // daemon of `path` when `path` is in a project. A call that
                // reaches here named a folder this daemon does not serve, and
                // this daemon cannot know why the session did not move: the
                // relay moves when it can start that project's daemon, and it
                // forwards when it cannot. Saying "no project marker" here was
                // wrong for a desk work folder that holds `.desk-work` and
                // `Cargo.toml`, and it sent the reader to the wrong place.
                try w.print("Refused: this daemon serves {s}, and the session did not move to the daemon of {s}, so the call arrived here. A folder codeindex can index on its own holds a project marker (.git, .desk-work, Cargo.toml, package.json, go.mod, …) in it or above it. Pass the root folder of one project.", .{ self.workspace, path.? });
                try self.write_tool_result(writer, id, out.written(), true);
                return;
            }
            if (path != null and self.shared_index) {
                // The daemon's own tree. Its build and its watcher keep this
                // index current for every session, and the relay sends this
                // call each time it moves a session here. A full scan for each
                // move took 25 s on a 505-file tree with the daemon warm. Wait
                // for the build when it still runs, then compare the stamp of
                // each file with the disk and read only the changed ones: a
                // change that the watcher missed stayed until a restart.
                while (self.exp.is_indexing()) {
                    io.sleep(100 * std.time.ns_per_ms);
                }
                if (self.refresh_own_tree()) |res| {
                    if (res.added + res.changed + res.removed > 0) {
                        try w.print("Refreshed {s}: +{d} new, {d} changed, -{d} gone. ", .{ self.workspace, res.added, res.changed, res.removed });
                    }
                } else |err| {
                    try w.print("Refresh of {s} failed ({s}); the index may hold older copies. ", .{ self.workspace, @errorName(err) });
                }
                try w.print("Indexed {s} — {d} files, {d} symbols, watcher active", .{
                    self.workspace, self.exp.file_count(), self.exp.symbol_count(),
                });
                try self.write_tool_result(writer, id, out.written(), false);
                return;
            }
            if (path != null and self.parser != null and self.filter != null) {
                // No adoption path, or a directory with no project marker: index
                // it in place. Unwatched, but a deliberate answer to an explicit
                // request. This process owns its index, so it starts empty.
                self.exp.deinit();
                self.exp.* = try explorer.Explorer.init(self.allocator);

                // One tree-sitter parser, shared with the watcher and, in the
                // daemon, with every other connection. Entering it twice
                // corrupts its scratch state, so the scan holds the lock.
                if (self.parser_lock) |m| m.lock();
                defer if (self.parser_lock) |m| m.unlock();

                const res = scanner.index_tree(self.allocator, self.exp, self.parser.?, self.filter.?, path.?, 10 * 1024 * 1024, .{}) catch {
                    try w.print("Failed to index: {s}", .{path.?});
                    self.exp.mark_indexing_complete();
                    try self.write_tool_result(writer, id, out.written(), true);
                    return;
                };
                if (res.capped) self.exp.set_status("Workspace too large — indexing stopped at the safety cap; results are partial.");
                self.exp.mark_indexing_complete();
                // `path` points into the request JSON, which is freed as soon as
                // this call returns; `status` reads self.workspace long after.
                if (self.allocator.dupe(u8, path.?)) |owned| self.workspace = owned else |_| {}
                self.dead_reason = null;
                if (res.capped) {
                    try w.print("Indexed {d} files — {d} symbols (stopped at safety cap; results partial)", .{
                        res.files, self.exp.symbol_count(),
                    });
                } else {
                    try w.print("Indexed {d} files — {d} symbols across {d} files", .{
                        res.files, self.exp.symbol_count(), self.exp.file_count(),
                    });
                }
            } else {
                try w.print("Indexed {d} files — {d} symbols", .{
                    self.exp.file_count(), self.exp.symbol_count(),
                });
            }
        } else if (std.mem.eql(u8, tool, "analyze")) {
            // An analysis reads a file the content cache evicted from disk, and
            // its findings keep slices of that content. Everything the call
            // allocates lives in this arena until the answer is written.
            var analysis_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer analysis_arena.deinit();
            const aa = analysis_arena.allocator();
            const analysis_type = get_string_arg(args, "analysis") orelse "";
            if (std.mem.eql(u8, analysis_type, "security")) {
                const findings = try security_scan.scan(aa, self.exp);
                defer security_scan.free_findings(aa, findings);
                const summary = security_scan.summarize(findings);
                try w.print("{{\"total\":{d},\"critical\":{d},\"high\":{d},\"medium\":{d},\"low\":{d},\"findings\":[", .{
                    summary.total, summary.critical, summary.high, summary.medium, summary.low,
                });
                for (findings, 0..) |f, fi| {
                    if (fi > 0) try w.writeAll(",");
                    try w.print("{{\"file\":\"{s}\",\"line\":{d},\"rule\":\"{s}\",\"severity\":\"{s}\",\"line_text\":", .{
                        f.file, f.line, f.rule, f.severity.as_str(),
                    });
                    try write_json_string(w, f.line_text);
                    try w.writeAll("}");
                }
                try w.writeAll("]}");
            } else if (std.mem.eql(u8, analysis_type, "dead_code")) {
                var report = try dead_code.find_dead_code(aa, self.exp);
                defer report.deinit(aa);
                const cap: usize = 500;
                try w.print("{{\"checked\":{d},\"dead_count\":{d},\"unused_public_api_count\":{d},\"symbols\":", .{
                    report.checked, report.dead.len, report.unused_public_api.len,
                });
                try write_dead_symbols(w, report.dead[0..@min(report.dead.len, cap)]);
                try w.writeAll(",\"unused_public_api\":");
                try write_dead_symbols(w, report.unused_public_api[0..@min(report.unused_public_api.len, cap)]);
                try w.print(",\"truncated\":{s}}}", .{
                    if (report.dead.len > cap or report.unused_public_api.len > cap) "true" else "false",
                });
            } else if (std.mem.eql(u8, analysis_type, "unwrap_audit")) {
                const findings = try unwrap_audit.audit(aa, self.exp);
                defer aa.free(findings);
                var by: [5]usize = .{ 0, 0, 0, 0, 0 };
                for (findings) |f| by[@intFromEnum(f.severity)] += 1;
                try w.print("{{\"total\":{d},\"critical\":{d},\"high\":{d},\"medium\":{d},\"low\":{d},\"info\":{d},\"findings\":[", .{
                    findings.len, by[0], by[1], by[2], by[3], by[4],
                });
                const cap: usize = 300;
                for (findings[0..@min(findings.len, cap)], 0..) |f, fi| {
                    if (fi > 0) try w.writeAll(",");
                    try w.writeAll("{\"file\":");
                    try write_json_string(w, f.file);
                    try w.print(",\"line\":{d},\"kind\":\"{s}\",\"severity\":\"{s}\",\"callers\":{d},\"reached_from\":", .{
                        f.line, f.kind.as_str(), f.severity.as_str(), f.callers,
                    });
                    if (f.reached_from) |r| try write_json_string(w, r) else try w.writeAll("null");
                    try w.writeAll(",\"line_text\":");
                    try write_json_string(w, f.line_text);
                    try w.writeAll(",\"scope\":");
                    try write_json_string(w, f.scope orelse "");
                    try w.writeAll("}");
                }
                try w.print("],\"truncated\":{s}}}", .{if (findings.len > cap) "true" else "false"});
            } else if (std.mem.eql(u8, analysis_type, "test_coverage")) {
                const modules = try test_coverage.analyze(aa, self.exp);
                defer aa.free(modules);
                try w.print("{{\"modules\":[", .{});
                for (modules, 0..) |m, mi| {
                    if (mi > 0) try w.writeAll(",");
                    try w.print("{{\"file\":\"{s}\",\"symbols\":{d},\"public\":{d},\"tests\":{d},\"referenced\":{d},\"coverage\":\"{s}\"}}", .{
                        m.file, m.total_symbols, m.public_symbols, m.test_symbols, m.referenced_in_tests, m.coverage_level.as_str(),
                    });
                }
                try w.writeAll("]}");
            } else if (std.mem.eql(u8, analysis_type, "architecture")) {
                const violations = try architecture.analyze(aa, self.exp);
                defer aa.free(violations);
                try w.print("{{\"violations\":{d},\"details\":[", .{violations.len});
                for (violations, 0..) |v, vi| {
                    if (vi > 0) try w.writeAll(",");
                    try w.print("{{\"from\":\"{s}\",\"to\":\"{s}\",\"from_layer\":\"{s}\",\"to_layer\":\"{s}\",\"description\":", .{
                        v.from_file, v.to_file, v.from_layer, v.to_layer,
                    });
                    try write_json_string(w, v.description);
                    try w.writeAll("}");
                }
                try w.writeAll("]}");
            } else if (std.mem.eql(u8, analysis_type, "crossref")) {
                const report = try crossref.analyze(aa, self.exp);
                defer aa.free(report.wired);
                defer aa.free(report.backend_only);
                defer aa.free(report.frontend_only);
                try w.print("{{\"wired\":{d},\"backend_only\":{d},\"frontend_only\":{d},\"backend_only_routes\":[", .{
                    report.wired_count, report.backend_only_count, report.frontend_only_count,
                });
                const xr_cap: usize = 200;
                const xbn = @min(report.backend_only.len, xr_cap);
                for (report.backend_only[0..xbn], 0..) |r, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"path\":");
                    try write_json_string(w, r.path);
                    try w.print(",\"method\":\"{s}\",\"file\":", .{r.method});
                    try write_json_string(w, r.file);
                    try w.print(",\"line\":{d}}}", .{r.line});
                }
                try w.writeAll("],\"frontend_only_calls\":[");
                const xfn = @min(report.frontend_only.len, xr_cap);
                for (report.frontend_only[0..xfn], 0..) |c, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"url\":");
                    try write_json_string(w, c.url);
                    try w.print(",\"method\":\"{s}\",\"file\":", .{c.method});
                    try write_json_string(w, c.file);
                    try w.print(",\"line\":{d}}}", .{c.line});
                }
                try w.writeAll("]}");
            } else if (std.mem.eql(u8, analysis_type, "type_drift")) {
                const report = try type_drift.analyze(aa, self.exp);
                defer aa.free(report.mismatches);
                defer aa.free(report.missing_fields);
                try w.print("{{\"types_found\":{d},\"mismatches\":{d},\"missing_fields\":{d},\"mismatch_details\":[", .{
                    report.types_found, report.mismatches.len, report.missing_fields.len,
                });
                const td_cap: usize = 200;
                const tmn = @min(report.mismatches.len, td_cap);
                for (report.mismatches[0..tmn], 0..) |m, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"type_name\":");
                    try write_json_string(w, m.type_name);
                    try w.writeAll(",\"field\":");
                    try write_json_string(w, m.field);
                    try w.writeAll(",\"lang_a\":");
                    try write_json_string(w, m.lang_a);
                    try w.writeAll(",\"type_a\":");
                    try write_json_string(w, m.type_a);
                    try w.writeAll(",\"lang_b\":");
                    try write_json_string(w, m.lang_b);
                    try w.writeAll(",\"type_b\":");
                    try write_json_string(w, m.type_b);
                    try w.writeAll("}");
                }
                try w.writeAll("],\"missing_field_details\":[");
                const tfn = @min(report.missing_fields.len, td_cap);
                for (report.missing_fields[0..tfn], 0..) |m, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"type_name\":");
                    try write_json_string(w, m.type_name);
                    try w.writeAll(",\"field\":");
                    try write_json_string(w, m.field);
                    try w.writeAll(",\"present_in\":");
                    try write_json_string(w, m.present_in);
                    try w.writeAll(",\"missing_from\":");
                    try write_json_string(w, m.missing_from);
                    try w.writeAll("}");
                }
                try w.writeAll("]}");
            } else if (std.mem.eql(u8, analysis_type, "db_schema")) {
                const report = try db_schema.analyze(aa, self.exp);
                defer aa.free(report.issues);
                try w.print("{{\"migration_files\":{d},\"tables_in_migrations\":{d},\"tables_in_code\":{d},\"issues\":{d},\"issue_details\":[", .{
                    report.migration_files, report.tables_in_migrations, report.tables_in_code, report.issues.len,
                });
                const ds_cap: usize = 200;
                const dsn = @min(report.issues.len, ds_cap);
                for (report.issues[0..dsn], 0..) |iss, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"table\":");
                    try write_json_string(w, iss.table);
                    try w.print(",\"issue_type\":\"{s}\",\"description\":", .{@tagName(iss.issue_type)});
                    try write_json_string(w, iss.description);
                    try w.writeAll(",\"file\":");
                    try write_json_string(w, iss.file);
                    try w.print(",\"line\":{d}}}", .{iss.line});
                }
                try w.writeAll("]}");
            } else if (std.mem.eql(u8, analysis_type, "migration_parity")) {
                const report = try migration_parity.analyze(aa, self.exp);
                defer aa.free(report.issues);
                try w.print("{{\"total_migrations\":{d},\"issues\":{d},\"issue_details\":[", .{
                    report.total_migrations, report.issues.len,
                });
                const mp_cap: usize = 200;
                const mpn = @min(report.issues.len, mp_cap);
                for (report.issues[0..mpn], 0..) |iss, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"issue_type\":\"{s}\",\"description\":", .{@tagName(iss.issue_type)});
                    try write_json_string(w, iss.description);
                    try w.writeAll(",\"file\":");
                    try write_json_string(w, iss.file);
                    try w.writeAll("}");
                }
                try w.writeAll("]}");
            } else if (std.mem.eql(u8, analysis_type, "manifest_compliance")) {
                const report = try manifest_compliance.analyze(aa, self.exp);
                defer aa.free(report.violations);
                try w.print("{{\"manifests_checked\":{d},\"violations\":{d},\"violation_details\":[", .{
                    report.manifests_checked, report.violations.len,
                });
                const mc_cap: usize = 200;
                const mcn = @min(report.violations.len, mc_cap);
                for (report.violations[0..mcn], 0..) |v, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"violation_type\":\"{s}\",\"file\":", .{v.violation_type.as_str()});
                    try write_json_string(w, v.file);
                    try w.print(",\"line\":{d},\"description\":", .{v.line});
                    try write_json_string(w, v.description);
                    try w.writeAll("}");
                }
                try w.writeAll("]}");
            } else if (std.mem.eql(u8, analysis_type, "literal_scan")) {
                const findings = try literal_scan.scan(aa, self.exp, self.workspace);
                defer literal_scan.free_findings(aa, findings);
                const s = literal_scan.summarize(findings);
                try w.print("{{\"total\":{d},\"urls\":{d},\"ips\":{d},\"localhosts\":{d},\"abs_paths\":{d},\"secrets\":{d},\"magic_ports\":{d},\"todos\":{d},\"findings\":[", .{
                    s.total, s.urls, s.ips, s.localhosts, s.paths, s.secrets, s.ports, s.todos,
                });
                const max_emit: usize = 200;
                const emit_n = @min(findings.len, max_emit);
                for (findings[0..emit_n], 0..) |f, fi| {
                    if (fi > 0) try w.writeAll(",");
                    try w.print("{{\"file\":\"{s}\",\"line\":{d},\"category\":\"{s}\",\"snippet\":\"{s}\"}}", .{
                        f.file, f.line, f.category.as_str(), f.snippet,
                    });
                }
                try w.print("],\"truncated\":{s}}}", .{if (findings.len > max_emit) "true" else "false"});
            } else if (std.mem.eql(u8, analysis_type, "coupling")) {
                var report = try coupling.analyze(aa, self.exp);
                defer coupling.free_report(aa, &report);
                try w.print("{{\"total_files\":{d},\"total_edges\":{d},\"god_modules\":[", .{
                    report.total_files, report.total_edges,
                });
                const top: usize = 15;
                const gn = @min(report.god_modules.len, top);
                for (report.god_modules[0..gn], 0..) |m, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"file\":\"{s}\",\"fan_in\":{d},\"fan_out\":{d},\"instability\":{d:.2}}}", .{
                        m.file, m.fan_in, m.fan_out, m.instability,
                    });
                }
                try w.writeAll("],\"stable_cores\":[");
                const sn = @min(report.stable_cores.len, top);
                for (report.stable_cores[0..sn], 0..) |m, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"file\":\"{s}\",\"fan_in\":{d},\"fan_out\":{d},\"instability\":{d:.2}}}", .{
                        m.file, m.fan_in, m.fan_out, m.instability,
                    });
                }
                try w.writeAll("],\"unstable_drivers\":[");
                const dn = @min(report.unstable_drivers.len, top);
                for (report.unstable_drivers[0..dn], 0..) |m, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"file\":\"{s}\",\"fan_in\":{d},\"fan_out\":{d},\"instability\":{d:.2}}}", .{
                        m.file, m.fan_in, m.fan_out, m.instability,
                    });
                }
                try w.print("],\"islands_count\":{d},\"islands_sample\":[", .{report.islands.len});
                const in = @min(report.islands.len, top);
                for (report.islands[0..in], 0..) |m, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"file\":\"{s}\",\"lines\":{d},\"symbols\":{d}}}", .{
                        m.file, m.line_count, m.symbol_count,
                    });
                }
                try w.writeAll("]}");
            } else if (std.mem.eql(u8, analysis_type, "cycles")) {
                var report = try cycles.analyze(aa, self.exp);
                defer cycles.free_report(aa, &report);
                try w.print("{{\"total_nodes\":{d},\"total_edges\":{d},\"cycle_count\":{d},\"cycles\":[", .{
                    report.total_nodes, report.total_edges, report.cycles.len,
                });
                const max_emit: usize = 50;
                const en = @min(report.cycles.len, max_emit);
                for (report.cycles[0..en], 0..) |c, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"size\":{d},\"files\":[", .{c.files.len});
                    for (c.files, 0..) |f, j| {
                        if (j > 0) try w.writeAll(",");
                        try w.print("\"{s}\"", .{f});
                    }
                    try w.writeAll("]}");
                }
                try w.print("],\"truncated\":{s}}}", .{if (report.cycles.len > max_emit) "true" else "false"});
            } else if (std.mem.eql(u8, analysis_type, "duplication")) {
                var report = try duplication.analyze(aa, self.exp);
                defer report.deinit(aa);
                try w.print("{{\"duplicate_names\":{d},\"clusters\":[", .{report.total_clusters});
                const top: usize = 50;
                const n = @min(report.clusters.len, top);
                for (report.clusters[0..n], 0..) |c, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"name\":");
                    try write_json_string(w, c.name);
                    try w.print(",\"kind\":\"{s}\",\"count\":{d},\"files\":[", .{ c.kind.as_str(), c.files.len });
                    for (c.files, 0..) |f, j| {
                        if (j >= 8) {
                            try w.writeAll(",\"...\"");
                            break;
                        }
                        if (j > 0) try w.writeAll(",");
                        try write_json_string(w, f);
                    }
                    try w.writeAll("]}");
                }
                try w.print("],\"truncated\":{s}}}", .{if (report.clusters.len > top) "true" else "false"});
            } else if (std.mem.eql(u8, analysis_type, "clones")) {
                var report = try clones.analyze(aa, self.exp);
                defer report.deinit(aa);
                try w.print("{{\"clone_groups\":{d},\"cloned_functions\":{d},\"groups\":[", .{
                    report.total_groups, report.total_cloned_fns,
                });
                const top: usize = 40;
                const n = @min(report.groups.len, top);
                for (report.groups[0..n], 0..) |g, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"lines\":{d},\"count\":{d},\"functions\":[", .{ g.lines, g.members.len });
                    for (g.members, 0..) |m, j| {
                        if (j >= 8) {
                            try w.writeAll(",\"...\"");
                            break;
                        }
                        if (j > 0) try w.writeAll(",");
                        try w.writeAll("{\"name\":");
                        try write_json_string(w, m.name);
                        try w.writeAll(",\"file\":");
                        try write_json_string(w, m.file);
                        try w.print(",\"line\":{d}}}", .{m.line});
                    }
                    try w.writeAll("]}");
                }
                try w.print("],\"truncated\":{s}}}", .{if (report.groups.len > top) "true" else "false"});
            } else if (std.mem.eql(u8, analysis_type, "near_clones")) {
                var report = try near_clones.analyze(aa, self.exp);
                defer report.deinit(aa);
                try w.print("{{\"families\":{d},\"pairs\":{d},\"groups\":[", .{ report.families.len, report.pairs.len });
                const top: usize = 40;
                const n = @min(report.families.len, top);
                for (report.families[0..n], 0..) |fam, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"max_containment_pct\":{d},\"max_shared_shingles\":{d},\"functions\":[", .{ fam.max_pct, fam.max_shared });
                    for (fam.members, 0..) |m, j| {
                        if (j > 0) try w.writeAll(",");
                        const mem = report.members[m];
                        try w.writeAll("{\"name\":");
                        try write_json_string(w, mem.name);
                        try w.writeAll(",\"file\":");
                        try write_json_string(w, mem.file);
                        try w.print(",\"line\":{d},\"end_line\":{d}}}", .{ mem.line, mem.end_line });
                    }
                    try w.writeAll("]}");
                }
                try w.print("],\"truncated\":{s}}}", .{if (report.families.len > top) "true" else "false"});
            } else if (std.mem.eql(u8, analysis_type, "complexity")) {
                var report = try complexity.analyze(aa, self.exp);
                defer report.deinit(aa);
                try w.print("{{\"measured_functions\":{d},\"limits\":{{\"lines\":{d},\"params\":{d},\"branches\":{d},\"depth\":{d},\"file_lines\":{d}}},\"over_limit\":{d},\"functions\":[", .{
                    report.measured,      complexity.max_lines,      complexity.max_params, complexity.max_branches,
                    complexity.max_depth, complexity.max_file_lines, report.functions.len,
                });
                const top: usize = 60;
                const n = @min(report.functions.len, top);
                for (report.functions[0..n], 0..) |f, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"name\":");
                    try write_json_string(w, f.name);
                    try w.writeAll(",\"file\":");
                    try write_json_string(w, f.file);
                    try w.print(",\"line\":{d},\"end_line\":{d},\"lines\":{d},\"params\":{d},\"branches\":{d},\"depth\":{d}}}", .{
                        f.line, f.end_line, f.measure.lines, f.measure.params, f.measure.branches, f.measure.depth,
                    });
                }
                try w.print("],\"large_files\":{d},\"files\":[", .{report.files.len});
                const fn_top = @min(report.files.len, top);
                for (report.files[0..fn_top], 0..) |f, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"file\":");
                    try write_json_string(w, f.file);
                    try w.print(",\"code_lines\":{d},\"functions\":{d}}}", .{ f.code_lines, f.functions });
                }
                try w.print("],\"truncated\":{s}}}", .{if (report.functions.len > top or report.files.len > top) "true" else "false"});
            } else if (std.mem.eql(u8, analysis_type, "health")) {
                // One-call repo health: structure + risk + waste, with a verdict.
                var dead = try dead_code.find_dead_code(aa, self.exp);
                defer dead.deinit(aa);
                const unwraps = try unwrap_audit.audit(aa, self.exp);
                defer aa.free(unwraps);
                // Test sites and `main.rs` are `info`; the count is what
                // production code can hit.
                var panic_sites: usize = 0;
                for (unwraps) |u| {
                    if (u.severity != .info) panic_sites += 1;
                }
                const sec_findings = try security_scan.scan(aa, self.exp);
                defer security_scan.free_findings(aa, sec_findings);
                const sec = security_scan.summarize(sec_findings);
                var cyc = try cycles.analyze(aa, self.exp);
                defer cycles.free_report(aa, &cyc);
                var coup = try coupling.analyze(aa, self.exp);
                defer coupling.free_report(aa, &coup);
                var dup = try duplication.analyze(aa, self.exp);
                defer dup.deinit(aa);
                var cln = try clones.analyze(aa, self.exp);
                defer cln.deinit(aa);
                var near = try near_clones.analyze(aa, self.exp);
                defer near.deinit(aa);
                var cx = try complexity.analyze(aa, self.exp);
                defer cx.deinit(aa);

                try w.print("{{\"files\":{d},\"symbols\":{d},\"dependency_edges\":{d}," ++
                    "\"security_critical\":{d},\"security_total\":{d},\"panic_sites\":{d}," ++
                    "\"circular_deps\":{d},\"god_modules\":{d},\"dead_symbols\":{d}," ++
                    "\"duplicate_names\":{d},\"clone_groups\":{d},\"cloned_functions\":{d}," ++
                    "\"near_clone_families\":{d},\"complex_functions\":{d},\"large_files\":{d},", .{
                    self.exp.file_count(), self.exp.symbol_count(), coup.total_edges,
                    sec.critical,          sec.total,               panic_sites,
                    cyc.cycles.len,        coup.god_modules.len,    dead.dead.len,
                    dup.total_clusters,    cln.total_groups,        cln.total_cloned_fns,
                    near.families.len,     cx.functions.len,        cx.files.len,
                });
                // Top reinvented/duplicated definitions — the "are we reusing?" answer.
                try w.writeAll("\"top_duplication\":[");
                const dn = @min(dup.clusters.len, 8);
                for (dup.clusters[0..dn], 0..) |c, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"name\":");
                    try write_json_string(w, c.name);
                    try w.print(",\"defined_in_files\":{d}}}", .{c.files.len});
                }
                // Top god-modules — the "is structure ok?" answer.
                // Biggest copy-paste clones — the "did we paste this?" answer.
                try w.writeAll("],\"top_clones\":[");
                const cn = @min(cln.groups.len, 8);
                for (cln.groups[0..cn], 0..) |g, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"lines\":{d},\"copies\":{d},\"example\":", .{ g.lines, g.members.len });
                    try write_json_string(w, g.members[0].name);
                    try w.writeAll("}");
                }
                // The largest files: a file of thousands of lines is a god
                // module whatever its imports say.
                try w.writeAll("],\"top_large_files\":[");
                const ln = @min(cx.files.len, 8);
                for (cx.files[0..ln], 0..) |f, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"file\":");
                    try write_json_string(w, f.file);
                    try w.print(",\"code_lines\":{d}}}", .{f.code_lines});
                }
                try w.writeAll("],\"top_god_modules\":[");
                const gn = @min(coup.god_modules.len, 8);
                for (coup.god_modules[0..gn], 0..) |m, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"file\":");
                    try write_json_string(w, m.file);
                    try w.print(",\"fan_in\":{d},\"fan_out\":{d}}}", .{ m.fan_in, m.fan_out });
                }
                try w.writeAll("]}");
            } else if (std.mem.eql(u8, analysis_type, "spawn_scan")) {
                const findings = try spawn_scan.scan(aa, self.exp);
                defer spawn_scan.free_findings(aa, findings);
                const s = spawn_scan.summarize(findings);
                try w.print("{{\"total\":{d},\"with_known_rate\":{d},\"with_long_lived_peer\":{d},\"findings\":[", .{
                    s.total, s.with_known_rate, s.with_long_lived_peer,
                });
                const cap: usize = 100;
                const n = @min(findings.len, cap);
                for (findings[0..n], 0..) |f, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"file\":");
                    try write_json_string(w, f.file);
                    try w.print(",\"line\":{d},\"runtime\":\"{s}\",\"language\":\"{s}\",\"loop_line\":{d},\"cost_score\":{d},", .{
                        f.line, f.runtime, f.language, f.loop_line, f.cost_score,
                    });
                    if (f.period_secs) |p| {
                        try w.print("\"period_secs\":{d},\"spawns_per_hour\":{d},", .{ p, f.spawns_per_hour.? });
                    } else {
                        try w.writeAll("\"period_secs\":null,\"spawns_per_hour\":null,");
                    }
                    try w.writeAll("\"via\":");
                    if (f.via) |v| try write_json_string(w, v) else try w.writeAll("null");
                    try w.writeAll(",\"long_lived_peer\":");
                    if (f.long_lived_peer) |p| try write_json_string(w, p) else try w.writeAll("null");
                    try w.writeAll("}");
                }
                try w.print("],\"truncated\":{s}}}", .{if (findings.len > cap) "true" else "false"});
            } else if (std.mem.eql(u8, analysis_type, "deps")) {
                var report = try dep_inventory.analyze(aa, self.exp);
                defer report.deinit(aa);
                try w.print("{{\"manifests\":{d},\"direct_dependencies\":{d},\"locked_packages\":{d}," ++
                    "\"duplicate_count\":{d},\"unreferenced_count\":{d},\"single_reference_count\":{d},", .{
                    report.manifests,      report.direct_dependencies, report.locked_packages,
                    report.duplicates.len, report.unreferenced.len,    report.single_reference.len,
                });
                try w.writeAll("\"duplicates\":[");
                const dcap: usize = 100;
                const dn = @min(report.duplicates.len, dcap);
                for (report.duplicates[0..dn], 0..) |d, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"ecosystem\":\"{s}\",\"name\":", .{d.ecosystem.as_str()});
                    try write_json_string(w, d.name);
                    try w.writeAll(",\"versions\":[");
                    for (d.versions, 0..) |v, vi| {
                        if (vi > 0) try w.writeAll(",");
                        try write_json_string(w, v);
                    }
                    try w.writeAll("]}");
                }
                try w.writeAll("],\"unreferenced\":[");
                for (report.unreferenced, 0..) |d, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"ecosystem\":\"{s}\",\"name\":", .{d.ecosystem.as_str()});
                    try write_json_string(w, d.name);
                    try w.writeAll(",\"manifest\":");
                    try write_json_string(w, d.manifest);
                    try w.writeAll("}");
                }
                try w.writeAll("],\"single_reference\":[");
                for (report.single_reference, 0..) |d, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.print("{{\"ecosystem\":\"{s}\",\"name\":", .{d.ecosystem.as_str()});
                    try write_json_string(w, d.name);
                    try w.writeAll(",\"manifest\":");
                    try write_json_string(w, d.manifest);
                    try w.writeAll("}");
                }
                try w.print("],\"duplicates_truncated\":{s},\"reference_scope\":", .{
                    if (report.duplicates.len > dcap) "true" else "false",
                });
                try write_json_string(w, report.reference_scope);
                try w.writeAll(",\"confirm_unused_with\":");
                try write_json_string(w, report.confirm_unused_with);
                try w.writeAll(",\"not_measured\":\"release binary size and resident text size are build and runtime facts, not source facts\"}");
            } else if (std.mem.eql(u8, analysis_type, "leak_shapes")) {
                const findings = try leak_shapes.scan(aa, self.exp, self.workspace);
                defer leak_shapes.free_findings(aa, findings);
                const s = leak_shapes.summarize(findings);
                try w.print("{{\"total\":{d},\"leaked_allocation\":{d},\"growing_container\":{d}," ++
                    "\"unbounded_cache\":{d},\"unbounded_channel\":{d},\"detached_spawn_in_loop\":{d}," ++
                    "\"confidence\":\"shape\",\"findings\":[", .{
                    s.total,           s.leaked_allocation, s.growing_container,
                    s.unbounded_cache, s.unbounded_channel, s.detached_spawn_in_loop,
                });
                const cap: usize = 200;
                const n = @min(findings.len, cap);
                for (findings[0..n], 0..) |f, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"file\":");
                    try write_json_string(w, f.file);
                    try w.print(",\"line\":{d},\"shape\":\"{s}\",\"confidence\":\"shape\",\"subject\":", .{ f.line, f.shape.as_str() });
                    if (f.subject) |sub| try write_json_string(w, sub) else try w.writeAll("null");
                    try w.writeAll(",\"evidence\":");
                    try write_json_string(w, f.evidence);
                    try w.writeAll(",\"runtime_check\":");
                    try write_json_string(w, f.shape.runtime_check());
                    try w.writeAll("}");
                }
                try w.print("],\"truncated\":{s}}}", .{if (findings.len > cap) "true" else "false"});
            } else if (std.mem.eql(u8, analysis_type, "call_cost")) {
                var report = try call_cost.analyze(aa, self.exp);
                defer report.deinit(aa);
                try w.print("{{\"total\":{d},\"functions_with_round_trips\":{d},\"calls\":{d},\"resolved_calls\":{d},\"ambiguous_calls\":{d},\"findings\":[", .{
                    report.findings.len, report.functions_with_round_trips, report.graph.calls, report.graph.resolved, report.graph.ambiguous,
                });
                const cap: usize = 200;
                const site_cap: usize = 5;
                for (report.findings[0..@min(report.findings.len, cap)], 0..) |f, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"file\":");
                    try write_json_string(w, f.file);
                    try w.print(",\"line\":{d},\"round_trips\":{d},\"header\":", .{ f.line, f.round_trips });
                    try write_json_string(w, f.header);
                    try w.writeAll(",\"sites\":[");
                    for (f.sites[0..@min(f.sites.len, site_cap)], 0..) |site, si| {
                        if (si > 0) try w.writeAll(",");
                        try w.print("{{\"line\":{d},\"round_trips\":{d},\"callee\":", .{ site.line, site.round_trips });
                        try write_json_string(w, site.callee);
                        if (site.callee_file.len > 0) {
                            try w.writeAll(",\"callee_file\":");
                            try write_json_string(w, site.callee_file);
                            try w.print(",\"callee_line\":{d}", .{site.callee_line});
                        }
                        try w.writeAll(",\"via\":");
                        try write_json_string(w, site.via);
                        try w.writeAll("}");
                    }
                    try w.print("],\"more_sites\":{d}}}", .{f.sites.len -| site_cap});
                }
                try w.print("],\"truncated\":{s},\"runtime_check\":", .{if (report.findings.len > cap) "true" else "false"});
                try write_json_string(w, "the size of the collection the loop walks: round_trips is per element");
                try w.writeAll("}");
            } else if (std.mem.eql(u8, analysis_type, "logic_shapes")) {
                var report = try logic_shapes.analyze(aa, self.exp);
                defer report.deinit(aa);
                try w.print("{{\"total\":{d},\"declared_limits\":{d},\"limits\":[", .{
                    report.findings.len, report.limits.len,
                });
                const lcap: usize = 20;
                const ln = @min(report.limits.len, lcap);
                for (report.limits[0..ln], 0..) |l, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"file\":");
                    try write_json_string(w, l.file);
                    try w.print(",\"line\":{d},\"bytes\":{d},\"text\":", .{ l.line, l.bytes });
                    try write_json_string(w, l.text);
                    try w.writeAll("}");
                }
                try w.writeAll("],\"findings\":[");
                const cap: usize = 200;
                const n = @min(report.findings.len, cap);
                for (report.findings[0..n], 0..) |f, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"file\":");
                    try write_json_string(w, f.file);
                    try w.print(",\"line\":{d},\"kind\":\"{s}\",\"confidence\":\"{s}\",\"subject\":", .{
                        f.line, f.kind.as_str(), f.kind.confidence(),
                    });
                    try write_json_string(w, f.subject);
                    try w.writeAll(",\"detail\":");
                    try write_json_string(w, f.detail);
                    try w.writeAll(",\"evidence\":");
                    try write_json_string(w, f.evidence);
                    if (f.kind.runtime_check().len > 0) {
                        try w.writeAll(",\"runtime_check\":");
                        try write_json_string(w, f.kind.runtime_check());
                    }
                    if (f.constant_bytes) |b| {
                        try w.print(",\"constant_bytes\":{d},\"percent_of_limit\":", .{b});
                        if (f.percent_of_limit) |pct| try w.print("{d}", .{pct}) else try w.writeAll("null");
                    }
                    if (f.demand) |d| try w.print(",\"demand\":{d},\"capacity\":{d}", .{ d, f.capacity.? });
                    try w.writeAll("}");
                }
                try w.print("],\"truncated\":{s}}}", .{if (report.findings.len > cap) "true" else "false"});
            } else if (std.mem.eql(u8, analysis_type, "field_contention")) {
                var report = try field_contention.analyze(aa, self.exp);
                defer report.deinit(aa);
                try w.print("{{\"total_writers\":{d},\"contended_fields\":{d},\"contended\":[", .{
                    report.total_writers, report.contended.len,
                });
                for (report.contended, 0..) |c, i| {
                    if (i > 0) try w.writeAll(",");
                    try w.writeAll("{\"field\":");
                    try write_json_string(w, c.field);
                    try w.print(",\"owner_count\":{d},\"writers\":[", .{c.owner_count});
                    const wcap: usize = 40;
                    const wn = @min(c.writers.len, wcap);
                    for (c.writers[0..wn], 0..) |wr, wi| {
                        if (wi > 0) try w.writeAll(",");
                        try w.print("{{\"owner\":\"{s}\",\"file\":", .{wr.owner.as_str()});
                        try write_json_string(w, wr.file);
                        try w.print(",\"line\":{d},\"declares_field_manager\":{s},\"evidence\":", .{
                            wr.line, if (wr.declares_field_manager) "true" else "false",
                        });
                        try write_json_string(w, wr.evidence);
                        try w.writeAll("}");
                    }
                    try w.writeAll("]}");
                }
                try w.writeAll("]}");
            } else {
                try w.print("Unknown analysis: {s}. Available: security, dead_code, unwrap_audit, test_coverage, architecture, crossref, type_drift, db_schema, migration_parity, manifest_compliance, literal_scan, coupling, cycles, duplication, clones, near_clones, complexity, spawn_scan, deps, leak_shapes, logic_shapes, call_cost, field_contention, health", .{analysis_type});
            }
        } else if (std.mem.eql(u8, tool, "read_file")) {
            const path = get_string_arg(args, "path") orelse "";
            if (try self.resolve_path(w, path)) |file_id| try self.write_file_content(w, file_id, args);
        } else if (std.mem.eql(u8, tool, "read_symbol")) {
            const name = get_string_arg(args, "name") orelse "";
            const path_filter = get_string_arg(args, "path");
            const context_lines = get_int_arg(args, "context") orelse 0;
            const max_lines = get_int_arg(args, "max_lines") orelse default_symbol_lines;
            if (name.len == 0) {
                try w.writeAll("No symbol name provided.");
            } else {
                // Exact names first. The substring search stops at its limit, so
                // an exact definition past the first ten partial matches was
                // never considered and a longer name was read in its place.
                const exact = try self.exp.find_symbol_exact(name);
                defer self.allocator.free(exact);
                const partial = if (exact.len == 0) try self.exp.find_symbol(name, 50) else &[_]explorer.SymbolResult{};
                defer if (exact.len == 0) self.allocator.free(partial);
                const results = if (exact.len > 0) exact else partial;

                var best: ?usize = null;
                var matching: usize = 0;
                for (results, 0..) |r, i| {
                    if (path_filter) |pf| {
                        if (std.mem.indexOf(u8, r.path, pf) == null) continue;
                    }
                    matching += 1;
                    if (best == null or symbol_read_rank(r.symbol.kind) < symbol_read_rank(results[best.?].symbol.kind)) best = i;
                }
                if (results.len == 0) {
                    try w.print("Symbol not found: {s}", .{name});
                } else if (best) |idx| {
                    const r = results[idx];
                    const fid = self.exp.file_map.get(r.path);
                    const cached = if (fid) |f| self.exp.content_cache.get(f) else null;
                    const content = cached orelse (if (fid) |f| self.exp.content_of(self.allocator, f) else null);
                    defer if (cached == null) if (content) |c| self.allocator.free(c);
                    if (content) |c| {
                        // write_lines counts from 1, so convert the symbol's
                        // 0-based range before widening it; feeding it the raw
                        // range returned a window one line early, which cut the
                        // closing brace.
                        const first = r.symbol.start_1();
                        const start = if (first > context_lines) first - context_lines else 1;
                        const end = r.symbol.end_1() + context_lines;
                        // A 1,035-line function came back whole as 66 KB. The
                        // limit keeps one call inside a normal tool result, and
                        // the footer names the call that reads the rest.
                        const shown_end = if (max_lines > 0 and end - start + 1 > max_lines) start + max_lines - 1 else end;
                        try w.print("# {s} ({s}) in {s}\n", .{ r.symbol.name, r.symbol.kind.as_str(), r.path });
                        try self.write_lines(w, c, start, shown_end);
                        if (shown_end < end) {
                            try w.print("... {d} more lines to line {d}. Pass max_lines=0 for the whole symbol, or call read_file with start_line={d}.\n", .{
                                end - shown_end, end, shown_end + 1,
                            });
                        }
                        if (matching > 1) {
                            try w.print("\n{d} other definitions match. Pass `path` to choose one:\n", .{matching - 1});
                            var listed: usize = 0;
                            for (results, 0..) |o, i| {
                                if (i == idx) continue;
                                if (path_filter) |pf| {
                                    if (std.mem.indexOf(u8, o.path, pf) == null) continue;
                                }
                                if (listed == 8) break;
                                try w.print("  {s}:{d} ({s} {s})\n", .{ o.path, o.symbol.start_1(), o.symbol.kind.as_str(), o.symbol.name });
                                listed += 1;
                            }
                        }
                    } else {
                        try w.print("The file could not be read: {s}", .{r.path});
                    }
                } else {
                    try w.print("Symbol '{s}' found but not in path '{s}'", .{ name, path_filter orelse "" });
                }
            }
        } else {
            try w.print("Unknown tool: {s}", .{tool});
        }

        try self.write_tool_result(writer, id, out.written(), false);
    }

    /// The file a tool's `path` argument names, or null after writing why it
    /// names none. Every file-scoped tool resolves through here: `read_file`
    /// used an exact lookup of its own, so the workspace-relative path that
    /// `get_outline` accepted came back from `read_file` as "File not found".
    fn resolve_path(self: *Server, w: anytype, path: []const u8) !?u32 {
        if (path.len == 0) {
            try w.writeAll("No path provided.");
            return null;
        }
        switch (self.exp.lookup_file(path)) {
            .found => |id| return id,
            .ambiguous => |n| {
                try w.print("{d} indexed files end with {s}. Pass more of the path to name one of them.", .{ n, path });
                return null;
            },
            .missing => {
                try w.print("File not found in index: {s}", .{path});
                return null;
            },
        }
    }

    /// `resolve_path`, answered with the stored path of the file.
    fn resolve_stored_path(self: *Server, w: anytype, path: []const u8) !?[]const u8 {
        const id = (try self.resolve_path(w, path)) orelse return null;
        return self.exp.file_path(id);
    }

    fn write_file_content(self: *Server, w: anytype, file_id: u32, args: ?std.json.Value) !void {
        const cached = self.exp.content_cache.get(file_id);
        const content = cached orelse (self.exp.content_of(self.allocator, file_id) orelse {
            try w.writeAll("The file could not be read.");
            return;
        });
        defer if (cached == null) self.allocator.free(content);
        const start_line = @as(usize, @intCast(get_int_arg(args, "start_line") orelse 1));
        const end_line_arg = get_int_arg(args, "end_line");
        const end_line: usize = if (end_line_arg) |e| @intCast(e) else std.math.maxInt(usize);
        try self.write_lines(w, content, start_line, end_line);
    }

    fn write_lines(_: *Server, w: anytype, content: []const u8, start: usize, end: usize) !void {
        var line_num: usize = 1;
        var line_it = std.mem.splitScalar(u8, content, '\n');
        while (line_it.next()) |line| {
            if (line_num >= start and line_num <= end) {
                try w.print("{d}\t{s}\n", .{ line_num, line });
            }
            if (line_num > end) break;
            line_num += 1;
        }
    }

    fn write_tool_result(self: *Server, file: conn_mod.Conn, id: ?std.json.Value, text: []const u8, is_error: bool) !void {
        // Build the full response into a buffer, then write it atomically
        var buf = std.Io.Writer.Allocating.init(self.allocator);
        defer buf.deinit();
        const bw = &buf.writer;

        try bw.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try write_id(bw, id);
        try bw.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
        try write_json_string(bw, text);
        try bw.writeAll("}],\"isError\":");
        try bw.writeAll(if (is_error) "true" else "false");
        try bw.writeAll("}}\n");

        try file.writeAll(buf.written());
    }

    fn write_response(self: *Server, file: conn_mod.Conn, id: ?std.json.Value, result: anytype) !void {
        var buf = std.Io.Writer.Allocating.init(self.allocator);
        defer buf.deinit();
        const bw = &buf.writer;

        try bw.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try write_id(bw, id);
        try bw.print(",\"result\":{f}}}\n", .{std.json.fmt(result, .{})});

        try file.writeAll(buf.written());
    }

    fn write_tools_list(self: *Server, file: conn_mod.Conn, id: ?std.json.Value) !void {
        var buf = std.Io.Writer.Allocating.init(self.allocator);
        defer buf.deinit();
        const bw = &buf.writer;

        try bw.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try write_id(bw, id);
        try bw.writeAll(",\"result\":{\"tools\":[");
        // Every tool carries the three MCP review hints explicitly. Directories
        // that review servers (the ChatGPT app submission among them) refuse a
        // tool whose hints are absent, even though the protocol has defaults.
        // All but index_workspace only read: the index, or files under the
        // workspace. index_workspace rebuilds the index, which is derived data,
        // so it is not read-only and not destructive. Nothing here reaches
        // outside the machine, so openWorldHint is false throughout.
        const tool_defs = [_][]const u8{
            // status — no params
            "{\"name\":\"status\",\"description\":\"Get index status: file count, symbol count, indexing state\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // search
            "{\"name\":\"search\",\"description\":\"Search file contents using trigram-accelerated full-text search\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\",\"description\":\"Search query string\"},\"limit\":{\"type\":\"integer\",\"description\":\"Max results (default 50)\"}},\"required\":[\"query\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // find_symbol
            "{\"name\":\"find_symbol\",\"description\":\"Find symbol definitions (functions, structs, classes, etc.) by name across all indexed files\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"Symbol name to search for\"},\"limit\":{\"type\":\"integer\",\"description\":\"Max results (default 50)\"}},\"required\":[\"name\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // find_word
            "{\"name\":\"find_word\",\"description\":\"Look up an exact word/identifier in the inverted word index\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"word\":{\"type\":\"string\",\"description\":\"Exact word/identifier to find\"},\"limit\":{\"type\":\"integer\",\"description\":\"Max results (default 50)\"}},\"required\":[\"word\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // get_outline
            "{\"name\":\"get_outline\",\"description\":\"Get the structural outline (symbols, line counts) of a specific file\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path relative to workspace root\"}},\"required\":[\"path\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // get_tree — no params
            "{\"name\":\"get_tree\",\"description\":\"Get the directory tree of the indexed workspace with file metadata\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // get_imports
            "{\"name\":\"get_imports\",\"description\":\"Get which files the given file imports/depends on\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path relative to workspace root\"}},\"required\":[\"path\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // get_imported_by
            "{\"name\":\"get_imported_by\",\"description\":\"Get which files import/depend on the given file (reverse dependencies)\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path relative to workspace root\"}},\"required\":[\"path\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // find_callers
            "{\"name\":\"find_callers\",\"description\":\"Callers of a symbol: call sites the parser recorded, plus path, import and re-export references, each with the function that holds it. Excludes the defining body and names spelled in strings or comments. Matches by name, so a different definition with the same name is included.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"Symbol name\"},\"limit\":{\"type\":\"integer\",\"description\":\"Max results (default 100)\"}},\"required\":[\"name\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // plan_change
            "{\"name\":\"plan_change\",\"description\":\"Given a symbol name or file path, produce a full edit plan: definition(s), callers, file role (god/stable-core/driver/island), hardcoded-literal heads-up, and transitive blast radius. Use before refactors.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"symbol\":{\"type\":\"string\",\"description\":\"Symbol name to plan around\"},\"file\":{\"type\":\"string\",\"description\":\"Or a file path to plan around\"}}},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // get_hot_files
            "{\"name\":\"get_hot_files\",\"description\":\"Get recently changed files sorted by recency\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\",\"description\":\"Max results (default 20)\"}}},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // index_workspace
            "{\"name\":\"index_workspace\",\"description\":\"Index or re-index a project directory. If you work in another checkout than the one this session started in (a second worktree, a work folder), pass its root: the session moves to that project's index and every later call answers from it.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Absolute path of the project root to index\"}},\"required\":[\"path\"]},\"annotations\":{\"readOnlyHint\":false,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // analyze
            "{\"name\":\"analyze\",\"description\":\"Run code analysis. Types: security, dead_code, unwrap_audit, test_coverage, architecture, crossref, type_drift, db_schema, migration_parity, manifest_compliance, literal_scan, coupling, cycles, duplication, clones, near_clones, complexity, spawn_scan, deps, leak_shapes, logic_shapes, call_cost, field_contention, health\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"analysis\":{\"type\":\"string\",\"description\":\"Analysis type: security, dead_code, unwrap_audit, test_coverage, architecture, crossref, type_drift, db_schema, migration_parity, manifest_compliance, literal_scan, coupling, cycles, duplication, clones, near_clones, complexity, spawn_scan, deps, leak_shapes, logic_shapes, call_cost, field_contention, health\"}},\"required\":[\"analysis\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // read_file
            "{\"name\":\"read_file\",\"description\":\"Read file contents with optional line range. Returns content with line numbers.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path relative to workspace root\"},\"start_line\":{\"type\":\"integer\",\"description\":\"Start line (1-based, default 1)\"},\"end_line\":{\"type\":\"integer\",\"description\":\"End line (inclusive, default: end of file)\"}},\"required\":[\"path\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // read_symbol
            "{\"name\":\"read_symbol\",\"description\":\"Read the source code of a specific symbol (function, struct, etc). Returns the symbol's code with line numbers.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"Symbol name to read\"},\"path\":{\"type\":\"string\",\"description\":\"File path to disambiguate (optional)\"},\"context\":{\"type\":\"integer\",\"description\":\"Extra context lines before/after (default 0)\"},\"max_lines\":{\"type\":\"integer\",\"description\":\"Most lines to return (default 300, 0 for the whole symbol)\"}},\"required\":[\"name\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
            // get_change_impact
            "{\"name\":\"get_change_impact\",\"description\":\"Show what breaks if a file changes. Follows the full reverse dependency chain transitively.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path to analyze impact for\"},\"max_depth\":{\"type\":\"integer\",\"description\":\"Max traversal depth (default 10)\"}},\"required\":[\"path\"]},\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false,\"destructiveHint\":false}}",
        };
        for (tool_defs, 0..) |def, i| {
            if (i > 0) try bw.writeAll(",");
            try bw.writeAll(def);
        }
        try bw.writeAll("]}}\n");

        try file.writeAll(buf.written());
    }
};

// ── Renderers ────────────────────────────────────────────────────────────────

fn render_symbol_plan(w: anytype, plan: *plan_change.SymbolPlan) !void {
    try w.print("# Change plan: `{s}`\n\n", .{plan.target_name});

    // Definitions + ambiguity
    if (plan.definitions.len == 0) {
        try w.writeAll("## Definition\n- No matching definition found.\n\n");
    } else {
        try w.print("## Definition ({d})\n", .{plan.definitions.len});
        for (plan.definitions) |d| {
            try w.print("- {s}:{d}-{d}  [{s}]\n", .{ d.path, d.line_start, d.line_end, d.kind.as_str() });
        }
        if (plan.definitions.len > 1) {
            try w.writeAll("  ⚠ Ambiguous — multiple definitions share this name.\n");
        }
        try w.writeAll("\n");
    }

    // Callers — grouped by file
    try w.print("## Call sites: {d} total across {d} files\n", .{ plan.callers_total, plan.caller_groups.len });
    const max_files: usize = 20;
    const shown = @min(plan.caller_groups.len, max_files);
    for (plan.caller_groups[0..shown]) |g| {
        try w.print("- {s}  ({d} hit{s})\n", .{ g.path, g.count, if (g.count == 1) @as([]const u8, "") else @as([]const u8, "s") });
        for (g.samples) |s| {
            try w.print("    {d}  [{s}]  {s}\n", .{ s.line_num, s.context, s.snippet });
        }
    }
    if (plan.caller_groups.len > max_files) {
        try w.print("- ... ({d} more files omitted)\n", .{plan.caller_groups.len - max_files});
    }
    if (plan.callers_total == 0) try w.writeAll("- None found via heuristic context filter.\n");
    if (plan.indexer_missed_def) {
        try w.writeAll("  ⚠ Outline didn't capture a definition for this name, but callers exist — indexer likely missed it (known gap: tree-sitter tags.scm for TS/JS only captures .d.ts-style signatures). The first-listed file is the best guess for where it's defined.\n");
    }
    try w.writeAll("\n");

    // File context
    if (plan.primary_file) |pf| {
        try w.print("## File context: {s}\n", .{pf});
        try w.print("- Role: {s}  (fan_in={d}, fan_out={d})\n", .{ plan.file_role.as_str(), plan.fan_in, plan.fan_out });
        try render_literals(w, plan.literals);
        try w.writeAll("\n");
    }

    // Impact
    try w.print("## Blast radius (files affected if this file changes)\n", .{});
    try w.print("- Direct: {d}\n", .{plan.direct_impact.len});
    for (plan.direct_impact) |p| try w.print("  - {s}\n", .{p});
    try w.print("- Transitive: {d} (depth reached {d})\n", .{ plan.transitive_impact.len, plan.max_depth_reached });
    for (plan.transitive_impact) |p| try w.print("  - {s}\n", .{p});
    try w.writeAll("\n");

    try render_heads_up(w, plan.file_role, plan.literals);
}

fn render_file_plan(w: anytype, plan: *plan_change.FilePlan) !void {
    try w.print("# Change plan: `{s}`\n\n", .{plan.target_path});
    try w.print("## Role: {s}  (fan_in={d}, fan_out={d})\n\n", .{ plan.file_role.as_str(), plan.fan_in, plan.fan_out });

    try w.print("## Symbols in file ({d})\n", .{plan.symbols_in_file.len});
    const max_sym: usize = 40;
    const n = @min(plan.symbols_in_file.len, max_sym);
    for (plan.symbols_in_file[0..n]) |s| {
        try w.print("- {d}: [{s}] {s}\n", .{ s.start_1(), s.kind.as_str(), s.name });
    }
    if (plan.symbols_in_file.len > max_sym) try w.print("... ({d} more)\n", .{plan.symbols_in_file.len - max_sym});
    try w.writeAll("\n");

    try render_literals(w, plan.literals);
    try w.writeAll("\n");

    try w.print("## Blast radius (files affected if this file changes)\n", .{});
    try w.print("- Direct: {d}\n", .{plan.direct_impact.len});
    for (plan.direct_impact) |p| try w.print("  - {s}\n", .{p});
    try w.print("- Transitive: {d} (depth reached {d})\n", .{ plan.transitive_impact.len, plan.max_depth_reached });
    for (plan.transitive_impact) |p| try w.print("  - {s}\n", .{p});
    try w.writeAll("\n");

    try render_heads_up(w, plan.file_role, plan.literals);
}

fn render_file_plan_json(w: anytype, plan: *plan_change.FilePlan) !void {
    try w.writeAll("{\"target\":");
    try write_json_string(w, plan.target_path);
    try w.print(",\"file_role\":\"{s}\",\"fan_in\":{d},\"fan_out\":{d},\"direct\":{d},\"transitive\":{d},\"max_depth\":{d},\"direct_files\":[", .{
        @tagName(plan.file_role), plan.fan_in, plan.fan_out, plan.direct_impact.len, plan.transitive_impact.len, plan.max_depth_reached,
    });
    const cap: usize = 40;
    const dn = @min(plan.direct_impact.len, cap);
    for (plan.direct_impact[0..dn], 0..) |f, i| {
        if (i > 0) try w.writeAll(",");
        try write_json_string(w, f);
    }
    try w.writeAll("]}");
}

fn render_symbol_plan_json(w: anytype, plan: *plan_change.SymbolPlan) !void {
    try w.writeAll("{\"target\":");
    try write_json_string(w, plan.target_name);
    try w.print(",\"file_role\":\"{s}\",\"fan_in\":{d},\"fan_out\":{d},\"callers_total\":{d},\"direct\":{d},\"transitive\":{d},\"max_depth\":{d},\"primary_file\":", .{
        @tagName(plan.file_role), plan.fan_in, plan.fan_out, plan.callers_total, plan.direct_impact.len, plan.transitive_impact.len, plan.max_depth_reached,
    });
    try write_json_string(w, plan.primary_file orelse "");
    try w.writeAll("}");
}

fn render_literals(w: anytype, l: plan_change.LiteralSummary) !void {
    const total = l.urls + l.localhosts + l.ips + l.secrets + l.magic_ports + l.abs_paths + l.todos;
    if (total == 0) return;
    try w.print("- Hardcoded literals: urls={d}, localhost={d}, magic_ports={d}, abs_paths={d}, todos={d}\n", .{
        l.urls, l.localhosts, l.magic_ports, l.abs_paths, l.todos,
    });
}

fn render_heads_up(w: anytype, role: plan_change.FileRole, l: plan_change.LiteralSummary) !void {
    var any = false;
    try w.writeAll("## Heads-up\n");
    switch (role) {
        .god_module => {
            try w.writeAll("- ⚠ **God module** — many files depend on this AND it imports widely. High blast radius.\n");
            any = true;
        },
        .stable_core => {
            try w.writeAll("- Stable core (contract/trait file). Changes here likely require call-site updates in every dependent.\n");
            any = true;
        },
        .island => {
            try w.writeAll("- ⚠ Island — nothing imports this and it imports nothing. Possibly dead.\n");
            any = true;
        },
        .driver => {
            try w.writeAll("- Driver — entry point / aggregator. Few depend on it but it wires many things together.\n");
            any = true;
        },
        .regular => {},
    }
    if (l.urls > 0 or l.magic_ports > 0 or l.abs_paths > 0) {
        try w.print("- ⚠ Hardcoded configuration detected ({d} URLs, {d} ports, {d} abs paths). Consider pulling into config.\n", .{
            l.urls, l.magic_ports, l.abs_paths,
        });
        any = true;
    }
    if (l.todos > 0) {
        try w.print("- {d} TODO/FIXME markers in this file.\n", .{l.todos});
        any = true;
    }
    if (!any) try w.writeAll("- No architectural tells detected.\n");
}

// ── Helpers ──────────────────────────────────────────────────────────────────

fn write_id(writer: anytype, id: ?std.json.Value) !void {
    if (id) |id_val| {
        switch (id_val) {
            .integer => |n| try writer.print("{d}", .{n}),
            .string => |s| try writer.print("\"{s}\"", .{s}),
            else => try writer.writeAll("null"),
        }
    } else {
        try writer.writeAll("null");
    }
}

/// Two paths name the same tree when they are equal after trailing slashes are
/// dropped. Used to tell "re-index what this daemon serves" from "index some
/// other directory", which a shared index must refuse.
///
/// The relay resolves the folder of an `index_workspace` call to its real path
/// and forwards the call here when that path is the tree of this daemon. The
/// call itself still holds the text the agent sent: `/var/...` on macOS, where
/// /var links to /private/var, and `C:\...` on Windows, where the daemon holds
/// `C:/...`. Such a text is compared by its real path.
pub fn same_tree(allocator: std.mem.Allocator, a: []const u8, b: []const u8) bool {
    if (same_text(a, b)) return true;
    const real_a = io.realpathAlloc(allocator, a) catch return false;
    defer allocator.free(real_a);
    const real_b = io.realpathAlloc(allocator, b) catch return false;
    defer allocator.free(real_b);
    return same_text(real_a, real_b);
}

/// Two paths with the trailing separators dropped and `\` read as `/`.
pub fn same_text(a: []const u8, b: []const u8) bool {
    const x = std.mem.trimEnd(u8, a, "/\\");
    const y = std.mem.trimEnd(u8, b, "/\\");
    if (x.len != y.len) return false;
    for (x, y) |c, d| {
        if ((if (c == '\\') '/' else c) != (if (d == '\\') '/' else d)) return false;
    }
    return true;
}

/// Mirror of main.zig's startup workspace guard. The `index_workspace` tool
/// accepts an arbitrary path, so the home/root refusal must run here too —
/// an explicit tool-call path used to bypass the startup check and scan all
/// of $HOME at 100% CPU until the caller's timeout killed the process.
fn index_refusal_reason(allocator: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const eff = io.realpathAlloc(allocator, path) catch return null;
    defer allocator.free(eff);
    if (eff.len <= 1) return "path resolves to the filesystem root";
    const home = io.getEnv(allocator, "HOME");
    defer if (home) |h| allocator.free(h);
    if (home != null and std.mem.eql(u8, eff, home.?)) return "path resolves to your home directory";
    return null;
}

/// True when the client declared the `roots` capability at initialize. Asking a
/// client that did not is a request it will answer with an error at best, and
/// silence at worst — and silence would leave a request permanently in flight.
fn client_advertises_roots(params: std.json.Value) bool {
    const caps = switch (params) {
        .object => |o| o.get("capabilities") orelse return false,
        else => return false,
    };
    return switch (caps) {
        .object => |o| o.get("roots") != null,
        else => false,
    };
}

/// True when one path contains the other, or they are equal. Compared on
/// directory boundaries, so `/a/repo-old` is not "inside" `/a/repo`.
pub fn paths_related(a: []const u8, b: []const u8) bool {
    const x = std.mem.trimEnd(u8, a, "/");
    const y = std.mem.trimEnd(u8, b, "/");
    if (std.mem.eql(u8, x, y)) return true;
    const long, const short = if (x.len > y.len) .{ x, y } else .{ y, x };
    if (short.len == 0) return false;
    return std.mem.startsWith(u8, long, short) and long[short.len] == '/';
}

/// A file:// URI as a filesystem path, or null when it is not a local path.
/// Roots are URIs, so a path with a space arrives as %20 and a path adopted
/// without decoding would not exist. Caller owns the result.
pub fn uri_to_path(allocator: std.mem.Allocator, uri: []const u8) ?[]u8 {
    // file:///abs/path — three slashes, an empty (localhost) authority. A URI
    // with a real host names another machine's disk, which is not indexable.
    if (!std.mem.startsWith(u8, uri, "file://")) return null;
    var rest = uri["file://".len..];
    if (rest.len == 0) return null;
    if (rest[0] == '/') {
        // file:///C:/repo on Windows: the leading slash precedes a drive letter.
        if (rest.len >= 3 and rest[2] == ':') rest = rest[1..];
    } else if (rest.len >= 2 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':') {
        // file://C:/repo — the drive written where the authority belongs. Not
        // the spelling the spec asks for, and a colon cannot appear in a host
        // name, so it is unambiguous. Accept it: the alternative is refusing
        // the only root a client offered and staying dead for the session.
    } else {
        return null; // file://host/path — another machine's disk.
    }

    var out = allocator.alloc(u8, rest.len) catch return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < rest.len) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            const hi = std.fmt.charToDigit(rest[i + 1], 16) catch {
                out[n] = rest[i];
                n += 1;
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(rest[i + 2], 16) catch {
                out[n] = rest[i];
                n += 1;
                i += 1;
                continue;
            };
            out[n] = @as(u8, hi) * 16 + @as(u8, lo);
            n += 1;
            i += 3;
            continue;
        }
        out[n] = rest[i];
        n += 1;
        i += 1;
    }
    if (n == 0) {
        allocator.free(out);
        return null;
    }
    return allocator.realloc(out, n) catch out[0..n];
}

fn write_dead_symbols(w: anytype, symbols: []const dead_code.DeadSymbol) !void {
    try w.writeAll("[");
    for (symbols, 0..) |s, i| {
        if (i > 0) try w.writeAll(",");
        try w.writeAll("{\"name\":");
        try write_json_string(w, s.name);
        try w.print(",\"kind\":\"{s}\",\"visibility\":\"{s}\",\"file\":", .{ s.kind.as_str(), @tagName(s.visibility) });
        try write_json_string(w, s.file);
        try w.print(",\"line\":{d}}}", .{s.line});
    }
    try w.writeAll("]");
}

/// Lines `read_symbol` returns when the caller does not say.
const default_symbol_lines: usize = 300;

/// Which definition `read_symbol` reads when several share a name: the one
/// that holds code. A struct field named `snippet` was read in place of the
/// function `snippet` in the same file, and the one-line declaration
/// `mod spawn_agent;` in place of the method `spawn_agent`.
fn symbol_read_rank(kind: models.SymbolKind) u8 {
    return switch (kind) {
        .function, .method, .@"test" => 0,
        .@"struct", .class, .@"enum", .@"union", .trait, .interface, .impl, .type_alias, .macro => 1,
        .module => 2,
        .constant => 3,
        .variable => 4,
        else => 5,
    };
}

fn get_string_arg(args: ?std.json.Value, key: []const u8) ?[]const u8 {
    const a = args orelse return null;
    const val = a.object.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn get_int_arg(args: ?std.json.Value, key: []const u8) ?usize {
    const a = args orelse return null;
    const val = a.object.get(key) orelse return null;
    return switch (val) {
        .integer => |n| @intCast(n),
        else => null,
    };
}

pub fn write_json_string(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{c});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}
