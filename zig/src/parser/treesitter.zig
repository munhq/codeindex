const std = @import("std");
const models = @import("../core/models.zig");
const import_scan = @import("import_scan.zig");
const io = @import("../core/io.zig");

const structure = @import("structure.zig");

pub const ts = @cImport({
    @cInclude("tree_sitter/api.h");
});

// Extern declarations for grammars
extern fn tree_sitter_rust() *const anyopaque;
extern fn tree_sitter_python() *const anyopaque;
extern fn tree_sitter_go() *const anyopaque;
extern fn tree_sitter_typescript() *const anyopaque;
extern fn tree_sitter_tsx() *const anyopaque;
extern fn tree_sitter_zig() *const anyopaque;
extern fn tree_sitter_c() *const anyopaque;
extern fn tree_sitter_cpp() *const anyopaque;
extern fn tree_sitter_java() *const anyopaque;
extern fn tree_sitter_ruby() *const anyopaque;
extern fn tree_sitter_bash() *const anyopaque;
extern fn tree_sitter_c_sharp() *const anyopaque;
extern fn tree_sitter_kotlin() *const anyopaque;
extern fn tree_sitter_lua() *const anyopaque;
extern fn tree_sitter_scala() *const anyopaque;
extern fn tree_sitter_elixir() *const anyopaque;
extern fn tree_sitter_r() *const anyopaque;
extern fn tree_sitter_toml() *const anyopaque;
extern fn tree_sitter_json() *const anyopaque;
extern fn tree_sitter_yaml() *const anyopaque;
extern fn tree_sitter_css() *const anyopaque;
extern fn tree_sitter_html() *const anyopaque;
extern fn tree_sitter_hcl() *const anyopaque;
extern fn tree_sitter_dockerfile() *const anyopaque;
extern fn tree_sitter_sql() *const anyopaque;
extern fn tree_sitter_make() *const anyopaque;
extern fn tree_sitter_nix() *const anyopaque;
extern fn tree_sitter_scss() *const anyopaque;
extern fn tree_sitter_swift() *const anyopaque;
extern fn tree_sitter_dart() *const anyopaque;
extern fn tree_sitter_jinja2() *const anyopaque;
extern fn tree_sitter_ini() *const anyopaque;
extern fn tree_sitter_ssh_config() *const anyopaque;
extern fn tree_sitter_git_commit() *const anyopaque;
extern fn tree_sitter_gitignore() *const anyopaque;
extern fn tree_sitter_diff() *const anyopaque;
extern fn tree_sitter_regex() *const anyopaque;
// comment grammar removed (broken scanner includes)
extern fn tree_sitter_haskell() *const anyopaque;
extern fn tree_sitter_markdown() *const anyopaque;
extern fn tree_sitter_solidity() *const anyopaque;
extern fn tree_sitter_proto() *const anyopaque;

// Embed tags.scm queries (symbol extraction)
const rust_tags = @embedFile("../../vendor/grammars/rust/queries/tags.scm");
const python_tags = @embedFile("../../vendor/grammars/python/queries/tags.scm");
const go_tags = @embedFile("../../vendor/grammars/go/queries/tags.scm");
// Custom (vendored typescript tags.scm only matched ambient/.d.ts signatures).
const ts_tags = @embedFile("queries/typescript_tags.scm");
const c_tags = @embedFile("../../vendor/grammars/c/queries/tags.scm");
const cpp_tags = @embedFile("../../vendor/grammars/cpp/queries/tags.scm");
const java_tags = @embedFile("../../vendor/grammars/java/queries/tags.scm");
const ruby_tags = @embedFile("../../vendor/grammars/ruby/queries/tags.scm");
const c_sharp_tags = @embedFile("../../vendor/grammars/c_sharp/queries/tags.scm");
const kotlin_tags = @embedFile("../../vendor/grammars/kotlin/queries/tags.scm");
const lua_tags = @embedFile("../../vendor/grammars/lua/queries/tags.scm");
const scala_tags = @embedFile("../../vendor/grammars/scala/queries/tags.scm");
const elixir_tags = @embedFile("../../vendor/grammars/elixir/queries/tags.scm");
const r_tags = @embedFile("../../vendor/grammars/r/queries/tags.scm");
const swift_tags = @embedFile("../../vendor/grammars/swift/queries/tags.scm");
const nix_tags = @embedFile("queries/nix_tags.scm");

// Custom tags queries written in-tree (upstream grammars ship none). Stored
// under src/parser/queries/ so they are version-controlled and survive a
// vendor re-fetch, unlike the embeds above which come from fetched grammars.
const zig_tags = @embedFile("queries/zig_tags.scm");
const json_tags = @embedFile("queries/json_tags.scm");
const toml_tags = @embedFile("queries/toml_tags.scm");
const yaml_tags = @embedFile("queries/yaml_tags.scm");
const css_tags = @embedFile("queries/css_tags.scm");
const scss_tags = @embedFile("queries/scss_tags.scm");
const html_tags = @embedFile("queries/html_tags.scm");
const sql_tags = @embedFile("queries/sql_tags.scm");
const bash_tags = @embedFile("queries/bash_tags.scm");
const hcl_tags = @embedFile("queries/hcl_tags.scm");
const dockerfile_tags = @embedFile("queries/dockerfile_tags.scm");
const make_tags = @embedFile("queries/make_tags.scm");
const markdown_tags = @embedFile("queries/markdown_tags.scm");
const ini_tags = @embedFile("queries/ini_tags.scm");
const solidity_tags = @embedFile("queries/solidity_tags.scm");
const proto_tags = @embedFile("queries/proto_tags.scm");

/// Identifies the symbol-extraction behaviour that produced an outline.
///
/// A snapshot stores outlines, not source, so it replays whatever this code
/// decided at save time. Change a tags query or the symbol pipeline and every
/// existing snapshot keeps serving the old answers for files that have not been
/// touched since — the fix ships, and nobody sees it. The snapshot records this
/// number and refuses to load when it differs.
///
/// BUMP THIS when symbol extraction changes: a tags query under
/// src/parser/queries/, `map_kind`, `drop_local_bindings`, or what
/// `structure.zig` records.
///
/// 3: symbols carry visibility and flags; outlines carry calls and loops;
///    `.tsx` and JavaScript parse with the TSX grammar.
pub const EXTRACTION_VERSION: u32 = 3;

pub const Parser = struct {
    allocator: std.mem.Allocator,
    parser: *ts.TSParser,
    /// Compiled tags queries, keyed by grammar. Compiling the Rust query took
    /// 7.5 ms of a 15 ms parse of a 433-line file, and it was compiled again
    /// for every file. A query is read-only once built. The key is the grammar,
    /// not the language: TypeScript and TSX share a query source and have
    /// different node ids.
    queries: std.AutoHashMap(usize, *ts.TSQuery),

    pub fn init(allocator: std.mem.Allocator) !Parser {
        const p = ts.ts_parser_new() orelse return error.TSParserInitFailed;
        return Parser{
            .allocator = allocator,
            .parser = p,
            .queries = std.AutoHashMap(usize, *ts.TSQuery).init(allocator),
        };
    }

    pub fn deinit(self: *Parser) void {
        var it = self.queries.valueIterator();
        while (it.next()) |q| ts.ts_query_delete(q.*);
        self.queries.deinit();
        ts.ts_parser_delete(self.parser);
    }

    /// The tags query for `lang`, compiled on first use. Null when it does
    /// not compile; the failure is logged once per grammar.
    fn query_for(self: *Parser, lang: *const anyopaque, language: models.Language, source: []const u8) ?*ts.TSQuery {
        const key = @intFromPtr(lang);
        if (self.queries.get(key)) |q| return q;
        var error_offset: u32 = 0;
        var error_type: ts.TSQueryError = ts.TSQueryErrorNone;
        const query = ts.ts_query_new(@ptrCast(lang), source.ptr, @intCast(source.len), &error_offset, &error_type) orelse {
            // A malformed query yields zero symbols silently otherwise — log
            // which language and byte offset failed so it can be fixed.
            std.debug.print(
                "codeindex: tags query failed to compile for {s} (ts error {d} at byte {d})\n",
                .{ @tagName(language), error_type, error_offset },
            );
            return null;
        };
        self.queries.put(key, query) catch {
            ts.ts_query_delete(query);
            return null;
        };
        return query;
    }

    pub fn parse_file(self: *Parser, path: []const u8, language: models.Language) !models.FileOutline {
        const content = try io.readFileAlloc(self.allocator, path, 1024 * 1024 * 10); // 10MB limit
        defer self.allocator.free(content);
        return self.parse_source(path, language, content);
    }

    /// Parse already-loaded source. Split out from parse_file so it can be
    /// tested directly with literal source (no temp files).
    pub fn parse_source(self: *Parser, path: []const u8, language: models.Language, content: []const u8) !models.FileOutline {
        const lang = try self.get_ts_language(language, path);
        if (!ts.ts_parser_set_language(self.parser, @ptrCast(lang))) {
            return error.TSLanguageSetFailed;
        }

        const tree = ts.ts_parser_parse_string(self.parser, null, content.ptr, @intCast(content.len)) orelse return error.TSParseFailed;
        defer ts.ts_tree_delete(tree);

        const root_node = ts.ts_tree_root_node(tree);
        const query_source = self.get_query_source(language);

        var symbols = std.ArrayList(models.Symbol).empty;
        var imports = std.ArrayList([]const u8).empty;
        errdefer {
            for (symbols.items) |*s| s.deinit(self.allocator);
            symbols.deinit(self.allocator);
            for (imports.items) |i| self.allocator.free(i);
            imports.deinit(self.allocator);
        }

        // Fill in imports via regex pre-pass — vendored tags.scm queries don't capture them.
        try import_scan.extract(self.allocator, language, content, &imports);

        if (query_source.len > 0) {
            const query = self.query_for(lang, language, query_source) orelse
                return self.create_outline(path, language, content, &symbols, &imports);

            const cursor = ts.ts_query_cursor_new() orelse return error.TSQueryCursorInitFailed;
            defer ts.ts_query_cursor_delete(cursor);

            ts.ts_query_cursor_exec(cursor, query, root_node);

            var match: ts.TSQueryMatch = undefined;
            while (ts.ts_query_cursor_next_match(cursor, &match)) {
                var current_kind: models.SymbolKind = .unknown;
                var current_name: ?[]const u8 = null;
                var name_node: ?ts.TSNode = null;
                var def_node: ?ts.TSNode = null;

                for (0..match.capture_count) |i| {
                    const capture = match.captures[i];
                    var capture_name_len: u32 = 0;
                    const capture_name_ptr = ts.ts_query_capture_name_for_id(query, capture.index, &capture_name_len);
                    const tag = capture_name_ptr[0..capture_name_len];

                    if (std.mem.eql(u8, tag, "name")) {
                        const start_byte = ts.ts_node_start_byte(capture.node);
                        const end_byte = ts.ts_node_end_byte(capture.node);
                        var nm = content[start_byte..end_byte];
                        // Strip surrounding quotes from string-based labels
                        // (HCL block labels, etc.) so symbols read cleanly.
                        if (nm.len >= 2 and nm[0] == '"' and nm[nm.len - 1] == '"') nm = nm[1 .. nm.len - 1];
                        current_name = nm;
                        name_node = capture.node;
                    } else if (std.mem.startsWith(u8, tag, "definition.")) {
                        const kind_str = tag["definition.".len..];
                        current_kind = self.map_kind(kind_str);
                        def_node = capture.node;
                    } else if (std.mem.startsWith(u8, tag, "reference.import")) {
                        const start_byte = ts.ts_node_start_byte(capture.node);
                        const end_byte = ts.ts_node_end_byte(capture.node);
                        try imports.append(self.allocator, try self.allocator.dupe(u8, content[start_byte..end_byte]));
                    }
                }

                // Only emit *definitions*. Tags queries also carry @reference.*
                // patterns (call-sites, import targets) for call-graph use; those
                // have a @name but no @definition, and must not become symbols.
                if (def_node) |node| {
                    if (current_name) |name| {
                        const line_start: usize = ts.ts_node_start_point(node).row;
                        // Dedupe: the same definition can match multiple patterns.
                        var dup = false;
                        for (symbols.items) |s| {
                            if (s.line_start == line_start and std.mem.eql(u8, s.name, name)) {
                                dup = true;
                                break;
                            }
                        }
                        if (!dup) {
                            const class = structure.classify(language, current_kind, content, node, name_node.?, name);
                            try symbols.append(self.allocator, models.Symbol{
                                .name = try self.allocator.dupe(u8, name),
                                .kind = current_kind,
                                .line_start = line_start,
                                .line_end = ts.ts_node_end_point(node).row,
                                .visibility = class.visibility,
                                .flags = class.flags,
                            });
                        }
                    }
                }
            }
        }

        if (language == .vyper) try structure.vyper_declarations(self.allocator, content, &symbols);
        try drop_local_bindings(self.allocator, &symbols);

        const extracted = try structure.extract(self.allocator, language, content, root_node);
        var outline = try self.create_outline(path, language, content, &symbols, &imports);
        outline.calls = extracted.calls;
        outline.call_names = extracted.call_names;
        outline.loops = extracted.loops;
        outline.blocks = extracted.blocks;
        return outline;
    }

    /// Drop `const`/`var` bindings that are function locals.
    ///
    /// A tags query matches its pattern at any depth, so a pattern written for
    /// container-level bindings also captures every local. Two shipped queries
    /// do exactly that — `zig_tags.scm` (`VarDecl`) and `typescript_tags.scm`
    /// (`variable_declarator`) — and the result is an outline where the locals
    /// outnumber the real definitions several times over. That inflates every
    /// `get_outline`, puts junk in `find_symbol`, lets `read_symbol` resolve to
    /// a one-line temporary, and overstates `symbol_count` in `status`.
    ///
    /// A local is a binding that sits inside a function body. The exception is a
    /// binding that encloses another definition: `const S = struct { … }` inside
    /// a function is a type declaration, which is real structure and stays. That
    /// test is what keeps a nested container while dropping `const w = &x.y;`,
    /// and it needs no per-grammar node names, so it also guards the other
    /// in-tree queries against the same mistake.
    fn drop_local_bindings(allocator: std.mem.Allocator, symbols: *std.ArrayList(models.Symbol)) !void {
        if (symbols.items.len < 2) return;

        // Bodies to test containment against, collected once: the inner loops
        // below run per candidate, and most files are mostly functions.
        var bodies = std.ArrayList(models.Symbol).empty;
        defer bodies.deinit(allocator);
        for (symbols.items) |s| {
            switch (s.kind) {
                .function, .method, .@"test" => try bodies.append(allocator, s),
                else => {},
            }
        }
        if (bodies.items.len == 0) return;

        var write: usize = 0;
        for (symbols.items, 0..) |sym, i| {
            var keep = true;
            if (sym.kind == .constant or sym.kind == .variable) {
                var inside_body = false;
                for (bodies.items) |b| {
                    // Strictly after the body's own first line: a binding on the
                    // signature line is the declaration itself, not a local.
                    if (b.line_start < sym.line_start and sym.line_end <= b.line_end) {
                        inside_body = true;
                        break;
                    }
                }
                if (inside_body) {
                    // A nested container is recognised by what it holds: fields
                    // or methods, which carry a different kind. A binding that
                    // holds only more bindings of its own kind is a multi-line
                    // initializer, not a declaration — `const p = blk: { … };`
                    // wrapping two locals must not pass as a struct.
                    var declares_container = false;
                    for (symbols.items, 0..) |other, j| {
                        if (i == j) continue;
                        if (other.kind == sym.kind) continue;
                        if (sym.line_start < other.line_start and other.line_end <= sym.line_end) {
                            declares_container = true;
                            break;
                        }
                    }
                    keep = declares_container;
                }
            }
            if (keep) {
                symbols.items[write] = sym;
                write += 1;
            } else {
                var dead = sym;
                dead.deinit(allocator);
            }
        }
        symbols.shrinkRetainingCapacity(write);
    }

    fn map_kind(self: *Parser, kind_str: []const u8) models.SymbolKind {
        _ = self;
        if (std.mem.eql(u8, kind_str, "function")) return .function;
        if (std.mem.eql(u8, kind_str, "method")) return .method;
        if (std.mem.eql(u8, kind_str, "class") or std.mem.eql(u8, kind_str, "interface")) return .class;
        if (std.mem.eql(u8, kind_str, "struct")) return .@"struct";
        if (std.mem.eql(u8, kind_str, "enum")) return .@"enum";
        if (std.mem.eql(u8, kind_str, "macro")) return .macro;
        if (std.mem.eql(u8, kind_str, "module")) return .module;
        if (std.mem.eql(u8, kind_str, "constant")) return .constant;
        if (std.mem.eql(u8, kind_str, "variable")) return .variable;
        if (std.mem.eql(u8, kind_str, "type")) return .type_alias;
        if (std.mem.eql(u8, kind_str, "impl") or std.mem.eql(u8, kind_str, "implementation")) return .impl;
        if (std.mem.eql(u8, kind_str, "union")) return .@"union";
        if (std.mem.eql(u8, kind_str, "trait")) return .trait;
        if (std.mem.eql(u8, kind_str, "test")) return .@"test";
        if (std.mem.eql(u8, kind_str, "import") or std.mem.eql(u8, kind_str, "use")) return .import;
        return .unknown;
    }

    fn create_outline(self: *Parser, path: []const u8, language: models.Language, content: []const u8, symbols: *std.ArrayList(models.Symbol), imports: *std.ArrayList([]const u8)) !models.FileOutline {
        return models.FileOutline{
            .path = try self.allocator.dupe(u8, path),
            .language = language,
            .line_count = std.mem.count(u8, content, "\n") + 1,
            .byte_size = content.len,
            .symbols = try symbols.toOwnedSlice(self.allocator),
            .imports = try imports.toOwnedSlice(self.allocator),
        };
    }

    fn get_ts_language(self: *Parser, language: models.Language, path: []const u8) !*const anyopaque {
        _ = self;
        // JSX is not TypeScript syntax: the TypeScript grammar parsed every
        // `.tsx` file into error nodes, and a component after the first JSX
        // expression lost its range. JavaScript has no `<T>x` cast for the TSX
        // grammar to misread, so all of it takes the TSX grammar.
        if (language == .javascript) return tree_sitter_tsx();
        if (language == .typescript) {
            const ext = std.fs.path.extension(path);
            if (std.ascii.eqlIgnoreCase(ext, ".tsx")) return tree_sitter_tsx();
            return tree_sitter_typescript();
        }
        return switch (language) {
            .rust => tree_sitter_rust(),
            // Vyper is a subset of the Python syntax: the Python grammar reads its
            // functions, decorators and statements. Its `struct`, `event`,
            // `interface` and `flag` blocks parse as errors, and
            // `vyper_declarations` in structure.zig reads them.
            .python, .vyper => tree_sitter_python(),
            .go => tree_sitter_go(),
            .zig => tree_sitter_zig(),
            .c => tree_sitter_c(),
            .cpp => tree_sitter_cpp(),
            .java => tree_sitter_java(),
            .ruby => tree_sitter_ruby(),
            .bash => tree_sitter_bash(),
            .c_sharp => tree_sitter_c_sharp(),
            .kotlin => tree_sitter_kotlin(),
            .lua => tree_sitter_lua(),
            .scala => tree_sitter_scala(),
            .elixir => tree_sitter_elixir(),
            .r => tree_sitter_r(),
            .toml => tree_sitter_toml(),
            .json => tree_sitter_json(),
            .yaml => tree_sitter_yaml(),
            .css => tree_sitter_css(),
            .html => tree_sitter_html(),
            .hcl => tree_sitter_hcl(),
            .dockerfile => tree_sitter_dockerfile(),
            .sql => tree_sitter_sql(),
            .make => tree_sitter_make(),
            .nix => tree_sitter_nix(),
            .scss => tree_sitter_scss(),
            .swift => tree_sitter_swift(),
            .dart => tree_sitter_dart(),
            .jinja2 => tree_sitter_jinja2(),
            .ini => tree_sitter_ini(),
            .diff => tree_sitter_diff(),
            .gitignore => tree_sitter_gitignore(),
            .haskell => tree_sitter_haskell(),
            .markdown => tree_sitter_markdown(),
            .solidity => tree_sitter_solidity(),
            .protobuf => tree_sitter_proto(),
            else => return error.UnsupportedLanguage,
        };
    }

    fn get_query_source(self: *Parser, language: models.Language) []const u8 {
        _ = self;
        return switch (language) {
            .rust => rust_tags,
            .python, .vyper => python_tags,
            .go => go_tags,
            .typescript, .javascript => ts_tags,
            .c => c_tags,
            .cpp => cpp_tags,
            .java => java_tags,
            .ruby => ruby_tags,
            .c_sharp => c_sharp_tags,
            .kotlin => kotlin_tags,
            .lua => lua_tags,
            .scala => scala_tags,
            .elixir => elixir_tags,
            .r => r_tags,
            .swift => swift_tags,
            .dart => @embedFile("../../vendor/grammars/dart/queries/tags.scm"),
            .nix => nix_tags,
            // Custom in-tree queries (upstream grammars ship no tags.scm).
            .zig => zig_tags,
            .json => json_tags,
            .toml => toml_tags,
            .yaml => yaml_tags,
            .css => css_tags,
            .scss => scss_tags,
            .html => html_tags,
            .sql => sql_tags,
            .bash => bash_tags,
            .hcl => hcl_tags,
            .dockerfile => dockerfile_tags,
            .make => make_tags,
            .markdown => markdown_tags,
            .ini => ini_tags,
            .solidity => solidity_tags,
            .protobuf => proto_tags,
            // Text-only indexing (have parser but no tags.scm)
            .haskell, .jinja2, .diff, .gitignore => "",
            else => "",
        };
    }
};

// A valid file parses with no error node, and the parse does not trap. A
// ReleaseSafe or Debug build checks calls through function pointers
// (-fsanitize=function); the scanner functions of the grammars are declared
// with empty parentheses, and every grammar with an external scanner trapped
// (SIGILL) on its first parse until build.zig turned that one check off for the
// vendored C (codeindex#3). Run this test in a ReleaseSafe build too.
fn root_has_error(language: models.Language, path: []const u8, source: []const u8) !bool {
    var p = try Parser.init(std.testing.allocator);
    defer p.deinit();
    const lang = try p.get_ts_language(language, path);
    try std.testing.expect(ts.ts_parser_set_language(p.parser, @ptrCast(lang)));
    const tree = ts.ts_parser_parse_string(p.parser, null, source.ptr, @intCast(source.len)) orelse return error.TSParseFailed;
    defer ts.ts_tree_delete(tree);
    return ts.ts_node_has_error(ts.ts_tree_root_node(tree));
}

test "parse: a valid file of a language with an external scanner has no error node" {
    try std.testing.expect(!try root_has_error(.go, "a.go", "package m\n\nfunc F() {}\n"));
    try std.testing.expect(!try root_has_error(.python, "a.py", "x = 1\n"));
    try std.testing.expect(!try root_has_error(.python, "a.py", "def f():\n    return 1\n"));
    try std.testing.expect(!try root_has_error(.rust, "a.rs", "fn f() {}\n"));
    try std.testing.expect(!try root_has_error(.typescript, "a.ts", "export const a = 1;\n"));
}
