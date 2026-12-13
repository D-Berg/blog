const std = @import("std");

// Port of ../bhp/transpile.go, with filename normalization from
// ../bhp/lualib.go's safeFilename/SafeName helpers.

pub const TranspileError = error{
    // The parser intentionally exposes one syntax error for now. The Go version
    // also has TODOs around richer diagnostics. Keeping the error coarse makes
    // the port small while the parser is still evolving.
    BadSyntax,
    // Included because most parser operations append to ArrayLists or allocate
    // generated indentation strings.
    OutOfMemory,
};

// Sentinel token used by the parser to represent end-of-file. Empty string is
// safe because real Lua tokens produced by the lexer are never empty.
const eof = "";

// Match the Go port's filename normalization so source nodes can use stable
// slash-separated keys regardless of the host platform.
pub fn safeName(allocator: std.mem.Allocator, filename: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, allocator, filename, "\\", "/");
}

// LSX is Lua with HTML-like expressions. The transpiler preserves normal Lua
// chunks verbatim and replaces tags with Lua tables consumed by the BHP runtime.
pub fn transpileLSX(allocator: std.mem.Allocator, source: []const u8, filename: []const u8) ![]u8 {
    var unused_offset: usize = 0;
    return transpileLSXWithOffset(allocator, source, filename, &unused_offset);
}

pub fn transpileLSXWithOffset(
    allocator: std.mem.Allocator,
    source: []const u8,
    filename: []const u8,
    error_offset: *usize,
) ![]u8 {
    var tr = Transpiler.init(allocator, source, filename);
    errdefer {
        error_offset.* = tr.cur;
        tr.deinit();
    }
    try tr.skipWhitespace();
    try tr.parseBlock();
    try tr.expect(eof);
    if (tr.lua_chunk_start >= 0) {
        const start: usize = @intCast(tr.lua_chunk_start);
        try tr.out.appendSlice(allocator, source[start..]);
    }
    return tr.out.toOwnedSlice(allocator);
}

pub const Transpiler = struct {
    // All output and temporary allocations go through this allocator. The top
    // level `transpileLSX` returns ownership of `out` to the caller.
    allocator: std.mem.Allocator,

    // Original LSX source. The parser mostly returns slices into this
    // buffer instead of allocating token strings.
    source: []const u8,

    // Normalized filename used in generated source nodes.
    filename: []const u8,

    // Current byte offset into `source`.
    cur: usize = 0,

    // Start offset of the most recently consumed token. Used for diagnostics
    // and for some span calculations.
    last_cur: usize = 0,

    // True while scanning HTML text/children rather than Lua grammar.
    in_html: bool = false,
    // Start offset of the current verbatim Lua chunk. A negative value means
    // the parser is currently emitting generated Lua for HTML.
    lua_chunk_start: isize = 0,
    whitespace_start: usize = 0,
    // Used only for readable generated Lua; it tracks indentation after the
    // most recent newline while lexing.
    indent: []const u8 = "",
    out: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, source: []const u8, filename: []const u8) Transpiler {
        return .{ .allocator = allocator, .source = source, .filename = filename };
    }

    pub fn deinit(self: *Transpiler) void {
        self.out.deinit(self.allocator);
    }

    fn fail(self: *Transpiler) TranspileError {
        _ = self;
        return error.BadSyntax;
    }

    // Flush pending Lua text before emitting generated HTML-node tables.
    fn switchToHTML(self: *Transpiler) !void {
        if (self.lua_chunk_start >= 0) {
            const start: usize = @intCast(self.lua_chunk_start);
            try self.out.appendSlice(self.allocator, self.source[start..self.cur]);
            self.lua_chunk_start = -1;
        }
        self.in_html = true;
    }

    // Resume verbatim Lua output from the current source position.
    fn switchToLua(self: *Transpiler) void {
        if (self.in_html) self.lua_chunk_start = @intCast(self.cur);
        self.in_html = false;
    }

    fn nextIs(self: *Transpiler, s: []const u8) bool {
        // Bounds-check before slicing. This helper is used heavily by the lexer
        // for both token matching and raw HTML delimiter matching.
        return self.source.len - self.cur >= s.len and std.mem.eql(u8, self.source[self.cur .. self.cur + s.len], s);
    }

    // Skip whitespace and Lua comments when parsing Lua grammar. In HTML mode,
    // whitespace is content and must not be skipped, so comments are not treated
    // specially there.
    fn skipWhitespace(self: *Transpiler) !void {
        self.whitespace_start = self.cur;
        var indent_start: ?usize = null;
        while (self.cur < self.source.len) {
            if (!self.in_html and self.nextIs("--")) {
                // Lua comments are treated as whitespace by the parser.
                self.cur += 2;
                const long = self.nextIs("[[");
                if (long) self.cur += 2;
                while (self.cur < self.source.len) {
                    if (!long and self.source[self.cur] == '\n') {
                        self.cur += 1;
                        break;
                    }
                    if (long and self.nextIs("]]")) {
                        self.cur += 2;
                        break;
                    }
                    self.cur += 1;
                }
            } else if (isSpace(self.source[self.cur])) {
                const c = self.source[self.cur];
                self.cur += 1;
                if (c == '\n') indent_start = self.cur;
            } else break;
        }
        if (indent_start) |start| self.indent = self.source[start..self.cur];
    }

    fn unwindWhitespace(self: *Transpiler) void {
        // Some tag parsing needs to consume a delimiter with token helpers, but
        // then preserve the exact whitespace as source text. Rewinding to the
        // whitespace start lets emitted source ranges include that whitespace.
        self.cur = self.whitespace_start;
    }

    // Peeking intentionally ignores whitespace/comments but restores the input
    // cursor, matching the simple recursive-descent style of the Go version.
    fn peekToken(self: *Transpiler) ![]const u8 {
        const original = self.cur;
        defer self.cur = original;
        try self.skipWhitespace();
        if (self.cur >= self.source.len) return eof;
        const c = self.source[self.cur];
        if (isAlpha(c) or c == '_') return self.lexName();
        if (isDigit(c)) return self.lexNumber();
        if (c == '\'' or c == '"') return self.lexString(c);
        if (self.nextIs("[=")) return self.fail();
        if (self.nextIs("[[")) return self.lexLongString();
        if (self.source.len - self.cur >= 2 and c == '.' and isDigit(self.source[self.cur + 1])) {
            const n = self.lexNumberAt(self.cur + 1);
            return self.source[self.cur .. self.cur + 1 + n.len];
        }
        for (operators) |op| if (self.nextIs(op)) return op;
        return self.fail();
    }

    fn peekToken2(self: *Transpiler) ![]const u8 {
        // Convenience lookahead for simple grammar decisions. It mutates the
        // cursor temporarily, then restores it.
        const original = self.cur;
        _ = try self.nextToken();
        const res = try self.peekToken();
        self.cur = original;
        return res;
    }

    fn peekTokenN(self: *Transpiler, n: usize) ![]const u8 {
        // Same as peekToken2 but for deeper lookahead. This is mostly used for
        // recognizing exact closing tags inside script/style text.
        const original = self.cur;
        var i: usize = 0;
        while (i < n - 1) : (i += 1) _ = try self.nextToken();
        const res = try self.peekToken();
        self.cur = original;
        return res;
    }

    fn expectRaw(self: *Transpiler, s: []const u8) !void {
        // Raw expectations match exact bytes instead of Lua tokens. This matters
        // for HTML delimiters such as `>` and `}}`, which should not be parsed
        // as Lua operators in some contexts.
        if (!self.nextIs(s)) return self.fail();
        self.last_cur = self.cur;
        self.cur += s.len;
        try self.skipWhitespace();
    }

    fn nextToken(self: *Transpiler) ![]const u8 {
        // Return the next Lua token and advance past it. Tokens are slices into
        // `source`; no allocation occurs here.
        try self.skipWhitespace();
        const tok = try self.peekToken();
        self.last_cur = self.cur;
        self.cur += tok.len;
        try self.skipWhitespace();
        return tok;
    }

    fn expect(self: *Transpiler, s: []const u8) !void {
        // Token-level assertion used by the recursive descent parser.
        const tok = try self.nextToken();
        if (!std.mem.eql(u8, tok, s)) return self.fail();
    }

    fn expectName(self: *Transpiler) ![]const u8 {
        // Lua identifiers only. HTML tag/attribute names use expectTagOrAttName
        // because they may contain dashes or colons.
        const tok = try self.nextToken();
        if (!isName(tok)) return self.fail();
        return tok;
    }

    // Lua table keys can be arbitrary strings, but HTML names commonly contain
    // dashes or namespaces. Keep the full raw span for later code generation.
    fn expectTagOrAttName(self: *Transpiler) ![]const u8 {
        try self.skipWhitespace();
        const start = self.cur;
        const first = try self.expectName();
        var end = start + first.len;
        while (std.mem.eql(u8, try self.peekToken(), "-") or std.mem.eql(u8, try self.peekToken(), ":")) {
            const sep = try self.nextToken();
            const name = try self.expectName();
            end += sep.len + name.len;
        }
        return self.source[start..end];
    }

    fn maybe(self: *Transpiler, s: []const u8) !void {
        // Optional token consumer for semicolons and other grammar punctuation.
        if (std.mem.eql(u8, try self.peekToken(), s)) _ = try self.nextToken();
    }

    // Parse one Lua statement. Return true when the statement must end the
    // current block (`break`), matching the Go parser's control flow.
    //
    // This is not a full Lua compiler. It only validates enough Lua structure to
    // know where embedded tags begin/end and to emit the original Lua text
    // unchanged around generated tag tables.
    fn parseStat(self: *Transpiler) anyerror!bool {
        const tok = try self.peekToken();
        if (std.mem.eql(u8, tok, ";")) {
            _ = try self.nextToken();
            return false;
        } else if (std.mem.eql(u8, tok, "if")) {
            try self.parseCondAndBlock();
            while (std.mem.eql(u8, try self.peekToken(), "elseif")) try self.parseCondAndBlock();
            if (std.mem.eql(u8, try self.peekToken(), "else")) {
                _ = try self.nextToken();
                try self.parseBlock();
            }
            try self.expect("end");
            return false;
        } else if (std.mem.eql(u8, tok, "while")) {
            _ = try self.nextToken();
            try self.parseSubexp();
            try self.expect("do");
            try self.parseBlock();
            try self.expect("end");
            return false;
        } else if (std.mem.eql(u8, tok, "for")) {
            // Numeric `for i = a,b[,c]` and generic `for k,v in iter` are both
            // supported because examples/components use ordinary Lua loops.
            _ = try self.nextToken();
            _ = try self.expectName();
            const next = try self.peekToken();
            if (std.mem.eql(u8, next, "=")) {
                try self.expect("=");
                try self.parseSubexp();
                try self.expect(",");
                try self.parseSubexp();
                if (std.mem.eql(u8, try self.peekToken(), ",")) try self.parseSubexp();
            } else if (std.mem.eql(u8, next, ",") or std.mem.eql(u8, next, "in")) {
                while (std.mem.eql(u8, try self.peekToken(), ",")) {
                    _ = try self.nextToken();
                    _ = try self.expectName();
                }
                try self.expect("in");
                try self.parseExpList();
            } else return self.fail();
            try self.expect("do");
            try self.parseBlock();
            try self.expect("end");
            return false;
        } else if (std.mem.eql(u8, tok, "function")) {
            _ = try self.nextToken();
            try self.parseFuncName();
            try self.parseFuncBody();
            return false;
        } else if (std.mem.eql(u8, tok, "local")) {
            // Local declarations either define a local function or one/more
            // local variables with an optional expression list initializer.
            _ = try self.nextToken();
            if (std.mem.eql(u8, try self.peekToken(), "function")) {
                _ = try self.nextToken();
                _ = try self.expectName();
                try self.parseFuncBody();
            } else {
                _ = try self.expectName();
                while (std.mem.eql(u8, try self.peekToken(), ",")) {
                    _ = try self.nextToken();
                    _ = try self.expectName();
                }
                if (std.mem.eql(u8, try self.peekToken(), "=")) {
                    _ = try self.nextToken();
                    try self.parseExpList();
                }
            }
            return false;
        } else if (std.mem.eql(u8, tok, "break")) {
            _ = try self.nextToken();
            return true;
        } else if (std.mem.eql(u8, tok, "do") or std.mem.eql(u8, tok, "repeat") or std.mem.eql(u8, tok, "::") or std.mem.eql(u8, tok, "return") or std.mem.eql(u8, tok, "goto")) {
            // These are not implemented in this minimal port. `return` is
            // handled at block level because Lua requires it to be final.
            return self.fail();
        } else {
            try self.parseExprStat();
            return false;
        }
    }

    fn parseCondAndBlock(self: *Transpiler) anyerror!void {
        // Parse `if <expr> then <block>` or `elseif <expr> then <block>`; the
        // caller handles the exact leading keyword and any following clauses.
        _ = try self.nextToken();
        try self.parseSubexp();
        try self.expect("then");
        try self.parseBlock();
    }

    fn parseExprStat(self: *Transpiler) anyerror!void {
        // Lua expression statements are either function calls or assignments.
        // The parser first consumes the shared prefix, then checks for `=`/`,`.
        try self.parseSuffixedExp();
        const tok = try self.peekToken();
        if (std.mem.eql(u8, tok, "=") or std.mem.eql(u8, tok, ",")) try self.parseAssignment();
    }

    fn parseAssignment(self: *Transpiler) anyerror!void {
        // Assignment grammar is recursive because the lhs can be a comma list:
        // `a, b.c, t[i] = ...`.
        if (std.mem.eql(u8, try self.peekToken(), ",")) {
            _ = try self.nextToken();
            try self.parseSuffixedExp();
            try self.parseAssignment();
        } else {
            try self.expect("=");
            try self.parseExpList();
        }
    }

    fn parseFuncName(self: *Transpiler) anyerror!void {
        // Supports `foo`, `foo.bar`, and method syntax `foo:bar`.
        _ = try self.expectName();
        while (std.mem.eql(u8, try self.peekToken(), ".")) {
            _ = try self.nextToken();
            _ = try self.expectName();
        }
        if (std.mem.eql(u8, try self.peekToken(), ":")) {
            _ = try self.nextToken();
            _ = try self.expectName();
        }
    }

    fn parseFuncBody(self: *Transpiler) anyerror!void {
        // Parse `(args...) <block> end`. Function bodies are important because
        // component examples define functions that return LSX tags.
        try self.expect("(");
        while (true) {
            if (std.mem.eql(u8, try self.peekToken(), ")")) {
                _ = try self.nextToken();
                break;
            }
            const name = try self.nextToken();
            if (!isName(name) and !std.mem.eql(u8, name, "...")) return self.fail();
            if (std.mem.eql(u8, try self.peekToken(), ",")) {
                _ = try self.nextToken();
                continue;
            }
            try self.expect(")");
            break;
        }
        try self.parseBlock();
        try self.expect("end");
    }

    fn parseBlock(self: *Transpiler) anyerror!void {
        // Parse statements until a block terminator. A top-level file is just a
        // block ending at EOF.
        while (true) {
            const tok = try self.peekToken();
            if (std.mem.eql(u8, tok, "else") or std.mem.eql(u8, tok, "elseif") or std.mem.eql(u8, tok, "end") or std.mem.eql(u8, tok, eof) or std.mem.eql(u8, tok, "until")) return;
            if (std.mem.eql(u8, tok, "return")) {
                // Lua requires return to be the final statement in a block, so
                // once parsed we stop scanning this block.
                _ = try self.nextToken();
                try self.parseExpList();
                try self.maybe(";");
                break;
            } else {
                const is_last = try self.parseStat();
                try self.maybe(";");
                if (is_last) break;
            }
        }
    }

    fn parseExpList(self: *Transpiler) anyerror!void {
        // One or more expressions separated by commas.
        try self.parseSubexp();
        while (std.mem.eql(u8, try self.peekToken(), ",")) {
            _ = try self.nextToken();
            try self.parseSubexp();
        }
    }

    fn parsePrimaryExp(self: *Transpiler) anyerror!void {
        // Primary expression base: a variable name or a parenthesized expression.
        const tok = try self.peekToken();
        if (std.mem.eql(u8, tok, "(")) {
            _ = try self.nextToken();
            try self.parseSubexp();
            _ = try self.nextToken();
        } else if (isName(tok)) {
            _ = try self.nextToken();
        } else return self.fail();
    }

    fn parseSuffixedExp(self: *Transpiler) anyerror!void {
        // Parse postfix operations on a primary expression: field access,
        // indexing, method calls, regular calls, table-call syntax, and string
        // call syntax. This covers common Lua idioms used in examples.
        try self.parsePrimaryExp();
        while (true) {
            const tok = try self.peekToken();
            if (std.mem.eql(u8, tok, ".")) {
                _ = try self.nextToken();
                _ = try self.expectName();
            } else if (std.mem.eql(u8, tok, "[")) {
                _ = try self.nextToken();
                try self.parseSubexp();
                try self.expect("]");
            } else if (std.mem.eql(u8, tok, ":")) {
                _ = try self.nextToken();
                _ = try self.expectName();
                try self.parseFuncArgs();
            } else if (std.mem.eql(u8, tok, "(") or std.mem.eql(u8, tok, "{")) {
                try self.parseFuncArgs();
            } else if (isString(tok)) {
                try self.parseFuncArgs();
                return;
            } else return;
        }
    }

    fn parseFuncArgs(self: *Transpiler) anyerror!void {
        // Function-call arguments can be parenthesized expressions, a table
        // literal, or a single string literal.
        const tok = try self.peekToken();
        if (std.mem.eql(u8, tok, "(")) {
            _ = try self.nextToken();
            if (std.mem.eql(u8, try self.peekToken(), ")")) {
                _ = try self.nextToken();
                return;
            }
            try self.parseExpList();
            try self.expect(")");
        } else if (std.mem.eql(u8, tok, "{")) {
            try self.parseTable();
        } else if (isString(tok)) {
            _ = try self.nextToken();
        } else return self.fail();
    }

    fn parseSubexp(self: *Transpiler) anyerror!void {
        const tok = try self.peekToken();
        if (isUnop(tok)) {
            _ = try self.nextToken();
            try self.parseSubexp();
        } else try self.parseSimpleExp();
        // This intentionally mirrors the Go parser and does not implement Lua's
        // real precedence table; it only needs enough shape to find tag bounds.
        while (isBinop(try self.peekToken())) {
            _ = try self.nextToken();
            try self.parseSubexp();
        }
    }

    fn parseSimpleExp(self: *Transpiler) anyerror!void {
        // Simple expressions are where LSX integrates into Lua: seeing `<` in
        // expression position switches to tag parsing and emits a Lua table.
        const tok = try self.peekToken();
        if (std.mem.eql(u8, tok, "nil") or std.mem.eql(u8, tok, "true") or std.mem.eql(u8, tok, "false") or std.mem.eql(u8, tok, "...")) {
            _ = try self.nextToken();
        } else if (std.mem.eql(u8, tok, "{")) {
            try self.parseTable();
        } else if (std.mem.eql(u8, tok, "<")) {
            try self.parseTag(self.indent, true);
        } else if (std.mem.eql(u8, tok, "function")) {
            _ = try self.nextToken();
            try self.parseFuncBody();
        } else if (isNumber(tok) or isString(tok)) {
            _ = try self.nextToken();
        } else try self.parseSuffixedExp();
    }

    fn parseTable(self: *Transpiler) anyerror!void {
        // Parse enough Lua table syntax for BHP pages: array entries, `name =`,
        // and `[expr] =` fields. Values can themselves contain LSX tags.
        try self.expect("{");
        while (true) {
            if (std.mem.eql(u8, try self.peekToken(), "}")) {
                _ = try self.nextToken();
                break;
            }
            if (std.mem.eql(u8, try self.peekToken2(), "=")) {
                _ = try self.expectName();
                _ = try self.nextToken();
                try self.parseSubexp();
            } else if (std.mem.eql(u8, try self.peekToken(), "[")) {
                _ = try self.nextToken();
                try self.parseSubexp();
                try self.expect("]");
                _ = try self.nextToken();
                try self.parseSubexp();
            } else try self.parseSubexp();
            if (std.mem.eql(u8, try self.peekToken(), ",") or std.mem.eql(u8, try self.peekToken(), ";")) {
                _ = try self.nextToken();
                continue;
            }
            try self.expect("}");
            break;
        }
    }

    // Emit the Lua table representation of one LSX tag. Lowercase tags become
    // HTML nodes; capitalized tags become custom component calls at render time.
    fn parseTag(self: *Transpiler, indent: []const u8, from_lua: bool) anyerror!void {
        if (from_lua) {
            // We reached a tag while parsing Lua. Flush the Lua text that came
            // before it, then emit generated Lua for the tag node.
            try self.switchToHTML();
            defer {
                self.lua_chunk_start = @intCast(self.cur);
                self.in_html = false;
            }
        }
        try self.expect("<");
        if (self.nextIs(">")) {
            // Fragment shorthand: <>children</>.
            try self.expectRaw(">");
            self.unwindWhitespace();
            try self.out.appendSlice(self.allocator, "{\n");
            try self.emitIndent(indent, 1);
            try self.out.appendSlice(self.allocator, "type = \"fragment\",\n");
            try self.emitIndent(indent, 1);
            try self.out.appendSlice(self.allocator, "children = ");
            const child_indent = try std.fmt.allocPrint(self.allocator, "{s}    ", .{indent});
            defer self.allocator.free(child_indent);
            try self.parseTagChildren("", true, child_indent);
            try self.out.appendSlice(self.allocator, ",\n");
            try self.out.appendSlice(self.allocator, indent);
            try self.out.append(self.allocator, '}');
        } else if (std.mem.eql(u8, try self.peekToken(), "!")) {
            // Special tag support is intentionally tiny: only <!DOCTYPE html>.
            try self.expect("!");
            const special = try self.expectName();
            if (!std.mem.eql(u8, special, "DOCTYPE")) return self.fail();
            const doctype = try self.expectName();
            if (!std.mem.eql(u8, doctype, "html")) return self.fail();
            try self.expectRaw(">");
            try self.out.appendSlice(self.allocator, "{ type = \"doctype\" }");
        } else {
            // Normal named tag. Parse tag name, attributes, and children.
            const tag_name = try self.expectTagOrAttName();
            var attrs: std.ArrayList(TagAttribute) = .empty;
            defer attrs.deinit(self.allocator);
            while (isName(try self.peekToken())) {
                // Attribute without a value becomes boolean true. Attribute with
                // a quoted value preserves the Lua string literal. Attribute with
                // `{ expr }` emits the Lua expression directly.
                const name = try self.expectTagOrAttName();
                var value: []const u8 = "true";
                var literal = false;
                if (std.mem.eql(u8, try self.peekToken(), "=")) {
                    _ = try self.nextToken();
                    if (isString(try self.peekToken())) {
                        value = try self.nextToken();
                        literal = true;
                    } else if (std.mem.eql(u8, try self.peekToken(), "{")) {
                        _ = try self.nextToken();
                        const exp_start = self.cur;
                        try self.parseSubexp();
                        const exp_end = self.cur;
                        try self.expect("}");
                        value = std.mem.trim(u8, self.source[exp_start..exp_end], " \t\r\n");
                    }
                }
                try attrs.append(self.allocator, .{ .name = name, .value = value, .literal = literal });
            }
            const custom = tag_name.len > 0 and tag_name[0] >= 'A' and tag_name[0] <= 'Z';
            // Capitalized names are component functions. Lowercase names are raw
            // HTML elements. This mirrors JSX conventions and the Go BHP parser.
            try self.out.appendSlice(self.allocator, "{\n");
            try self.emitIndent(indent, 1);
            if (custom) {
                try self.out.appendSlice(self.allocator, "type = \"custom\",\n");
                try self.emitIndent(indent, 1);
                try self.out.print(self.allocator, "func = {s},\n", .{tag_name});
            } else {
                try self.out.appendSlice(self.allocator, "type = \"html\",\n");
                try self.emitIndent(indent, 1);
                try self.out.print(self.allocator, "name = \"{s}\",\n", .{tag_name});
            }
            try self.emitIndent(indent, 1);
            try self.out.appendSlice(self.allocator, "atts = ");
            if (attrs.items.len > 0) {
                try self.out.appendSlice(self.allocator, "{\n");
                for (attrs.items) |attr| {
                    try self.emitIndent(indent, 2);
                    // Dashes, colons, and Lua keywords need bracket notation in
                    // generated Lua tables, e.g. ["data-id"] = value.
                    if (isKeyword(attr.name) or std.mem.indexOfScalar(u8, attr.name, '-') != null or std.mem.indexOfScalar(u8, attr.name, ':') != null) {
                        try self.out.print(self.allocator, "[\"{s}\"] = ", .{attr.name});
                    } else {
                        try self.out.print(self.allocator, "{s} = ", .{attr.name});
                    }
                    if (attr.literal and !custom) {
                        try self.out.print(self.allocator, "bhp._literal_attr({s}),\n", .{attr.value});
                    } else {
                        try self.out.print(self.allocator, "{s},\n", .{attr.value});
                    }
                }
                try self.emitIndent(indent, 1);
                try self.out.appendSlice(self.allocator, "},\n");
            } else try self.out.appendSlice(self.allocator, "{},\n");

            var has_children = true;
            if (std.mem.eql(u8, try self.peekToken(), "/")) {
                // Self-closing tag: <img /> or <Component />.
                _ = try self.nextToken();
                has_children = false;
            }
            try self.expectRaw(">");
            self.unwindWhitespace();
            try self.emitIndent(indent, 1);
            try self.out.appendSlice(self.allocator, "children = ");
            if (has_children) {
                const child_indent = try std.fmt.allocPrint(self.allocator, "{s}    ", .{indent});
                defer self.allocator.free(child_indent);
                try self.parseTagChildren(tag_name, !(std.mem.eql(u8, tag_name, "script") or std.mem.eql(u8, tag_name, "style")), child_indent);
            } else try self.out.appendSlice(self.allocator, "{ len = 0 }");
            try self.out.appendSlice(self.allocator, ",\n");
            try self.out.appendSlice(self.allocator, indent);
            try self.out.append(self.allocator, '}');
        }
        // After finishing a generated node, resume verbatim Lua from the new
        // source cursor position.
        self.lua_chunk_start = @intCast(self.cur);
    }

    // Parse child content until the current tag closes.
    //
    // HTML text becomes `source` nodes pointing back into the original file;
    // nested tags become nested node tables; `{ expr }` emits the Lua expression
    // directly as a child. The explicit `len` field records the
    // number of children even when some child expressions evaluate to nil.
    fn parseTagChildren(self: *Transpiler, tag_name: []const u8, allow_tags: bool, indent: []const u8) anyerror!void {
        try self.out.appendSlice(self.allocator, "{\n");
        var text_start = self.cur;
        var n: usize = 0;
        while (self.cur < self.source.len) {
            if (self.nextIs("{{") or self.nextIs("{")) {
                try self.emitTextNode(text_start, indent, &n);
                try self.emitIndent(indent, 1);
                // Braces switch from HTML text back into one Lua expression
                // whose value becomes a child node. Double braces are kept for
                // compatibility with the earlier examples.
                try self.expectRaw("{");
                const double_brace = self.nextIs("{");
                if (double_brace) try self.expectRaw("{");
                const expr_start = self.cur;
                self.in_html = false;
                try self.parseSubexp();
                self.in_html = true;
                const expr = std.mem.trim(u8, self.source[expr_start..self.cur], " \t\r\n");
                try self.out.appendSlice(self.allocator, expr);
                self.skipRawSpaces();
                try self.expectRaw("}");
                if (double_brace) {
                    self.skipRawSpaces();
                    try self.expectRaw("}");
                }
                try self.out.appendSlice(self.allocator, ",\n");
                text_start = self.cur;
                n += 1;
                continue;
            }
            // In script/style content, '<' is normal text unless it is the exact
            // closing tag for the current element.
            const is_opening = if (allow_tags) self.nextIs("<") else false;
            const is_closing = if (allow_tags)
                self.nextIs("<") and std.mem.eql(u8, try self.peekToken2(), "/")
            else
                self.nextIs("<") and std.mem.eql(u8, try self.peekToken2(), "/") and isName(try self.peekTokenN(3)) and std.mem.eql(u8, try self.peekTokenN(3), tag_name) and std.mem.eql(u8, try self.peekTokenN(4), ">");
            const is_comment = self.nextIs("<") and std.mem.eql(u8, try self.peekToken2(), "!") and std.mem.eql(u8, try self.peekTokenN(3), "--");
            if (is_closing) {
                // Closing tag. Flush any preceding text, consume the close, and
                // return to the caller that opened this children table.
                try self.emitTextNode(text_start, indent, &n);
                try self.expect("<");
                try self.expect("/");
                if (tag_name.len != 0) {
                    const name = try self.expectName();
                    if (!std.mem.eql(u8, name, tag_name)) return self.fail();
                }
                try self.expect(">");
                self.unwindWhitespace();
                break;
            } else if (is_comment) {
                // Comments are omitted from output. Text before the comment is
                // preserved; text after the comment starts a new source range.
                try self.emitTextNode(text_start, indent, &n);
                try self.expect("<");
                try self.expect("!");
                try self.expect("--");
                while (self.cur + 3 <= self.source.len and !std.mem.eql(u8, self.source[self.cur .. self.cur + 3], "-->")) self.cur += 1;
                if (self.cur + 3 > self.source.len) return self.fail();
                self.cur += 3;
                text_start = self.cur;
            } else if (is_opening) {
                // Nested tag. Flush text before it, recursively emit the nested
                // node table, then continue scanning children.
                try self.emitTextNode(text_start, indent, &n);
                try self.emitIndent(indent, 1);
                try self.parseTag(indent, false);
                try self.out.appendSlice(self.allocator, ",\n");
                n += 1;
                text_start = self.cur;
            } else self.cur += 1;
        }
        try self.emitIndent(indent, 0);
        // Store child count explicitly as `len`; Lua's # operator is unreliable
        // for arrays containing nil child expressions.
        try self.out.print(self.allocator, "len = {d}", .{n});
        try self.out.appendSlice(self.allocator, indent);
        try self.out.append(self.allocator, '}');
    }

    fn emitTextNode(self: *Transpiler, start: usize, indent: []const u8, n: *usize) !void {
        if (start == self.cur) return;
        try self.emitIndent(indent, 1);
        // Store source ranges instead of copying text into generated Lua. The
        // renderer slices the original source when producing the final output.
        try self.out.print(self.allocator, "{{ type = \"source\", file = \"{s}\", {d}, {d} }},\n", .{ self.filename, start, self.cur });
        n.* += 1;
    }

    fn skipRawSpaces(self: *Transpiler) void {
        while (self.cur < self.source.len and isSpace(self.source[self.cur])) self.cur += 1;
    }

    fn emitIndent(self: *Transpiler, indent: []const u8, extra: usize) !void {
        // Generated Lua does not need to be pretty, but readable output is very
        // useful because main.zig prints the transpiled Lua for debugging.
        try self.out.appendSlice(self.allocator, indent);
        var i: usize = 0;
        while (i < extra) : (i += 1) try self.out.appendSlice(self.allocator, "    ");
    }

    fn lexName(self: *Transpiler) []const u8 {
        // Lua identifier: [A-Za-z_][A-Za-z0-9_]*. The first-character check is
        // performed by callers before entering this function.
        var end = self.cur;
        while (end < self.source.len and (isAlpha(self.source[end]) or isDigit(self.source[end]) or self.source[end] == '_')) end += 1;
        return self.source[self.cur..end];
    }

    fn lexNumber(self: *Transpiler) []const u8 {
        // Normal number lexing starts at the current cursor.
        return self.lexNumberAt(self.cur);
    }

    fn lexNumberAt(self: *Transpiler, start: usize) []const u8 {
        // Supports the same broad numeric forms as the Go port: decimal,
        // exponent notation, and Lua hexadecimal floats such as 0x1.8p+1. The
        // lexer only needs to find the token boundary; Lua validates semantics.
        var end = start;
        if (self.source.len - end >= 2 and self.source[end] == '0' and (self.source[end + 1] == 'x' or self.source[end + 1] == 'X')) {
            end += 2;
            while (end < self.source.len) {
                const c = self.source[end];
                if (c == '.' or isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F')) end += 1 else if (c == 'p' or c == 'P') {
                    end += 1;
                    if (end < self.source.len and (self.source[end] == '-' or self.source[end] == '+')) end += 1;
                } else break;
            }
        } else {
            while (end < self.source.len) {
                const c = self.source[end];
                if (c == '.' or isDigit(c)) end += 1 else if (c == 'e' or c == 'E') {
                    end += 1;
                    if (end < self.source.len and (self.source[end] == '-' or self.source[end] == '+')) end += 1;
                } else break;
            }
        }
        return self.source[start..end];
    }

    fn lexString(self: *Transpiler, delim: u8) []const u8 {
        // Lex a single- or double-quoted Lua string. Escape handling is only to
        // avoid treating an escaped quote as the terminator; the contents are
        // preserved exactly for Lua to interpret later.
        var end = self.cur + 1;
        var escaping = false;
        while (end < self.source.len) {
            if (escaping) {
                end += 1;
                escaping = false;
            } else if (self.source[end] == '\\') {
                escaping = true;
                end += 1;
            } else if (self.source[end] == delim) {
                end += 1;
                break;
            } else end += 1;
        }
        return self.source[self.cur..end];
    }

    fn lexLongString(self: *Transpiler) []const u8 {
        // Minimal Lua long-string support for [[...]]. Extended delimiters such
        // as [=[...]=] are intentionally not implemented yet, matching current
        // parser limitations.
        var end = self.cur + 2;
        while (end + 1 < self.source.len) {
            if (self.source[end] == ']' and self.source[end + 1] == ']') {
                end += 2;
                break;
            }
            end += 1;
        }
        return self.source[self.cur..end];
    }
};

// Temporary representation of an HTML attribute while parseTag is collecting
// attributes before it emits the final Lua table.
const TagAttribute = struct { name: []const u8, value: []const u8, literal: bool };

// Operator tokens, ordered with longer/more-specific tokens first where needed.
// The lexer tries these after identifiers, numbers, and strings.
const operators = [_][]const u8{
    "!",
    "--",
    "...",
    "..",
    ".",
    "+",
    "-",
    "*",
    "/",
    "%",
    "^",
    "#",
    "==",
    "~=",
    "<=",
    ">=",
    "<",
    ">",
    "=",
    "(",
    ")",
    "{",
    "}",
    "[",
    "]",
    "::",
    ";",
    ":",
    ",",
};

// ASCII-only helpers. Lua identifiers are treated as ASCII in this port because
// the original parser has the same simple byte-oriented behavior.
fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}
fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

// Lua whitespace characters from the Lua grammar.
fn isSpace(c: u8) bool {
    return c == ' ' or c == '\x0c' or c == '\n' or c == '\r' or c == '\t' or c == '\x0b';
}

// Name/number/string checks operate on already-lexed token slices. They only
// inspect the first byte because the lexer guarantees token shape.
fn isName(tok: []const u8) bool {
    return tok.len > 0 and (isAlpha(tok[0]) or tok[0] == '_');
}
fn isNumber(tok: []const u8) bool {
    return tok.len > 0 and isDigit(tok[0]);
}
fn isString(tok: []const u8) bool {
    return tok.len > 0 and (tok[0] == '\'' or tok[0] == '"' or tok[0] == '[');
}

fn isBinop(tok: []const u8) bool {
    // Binary operator set used by parseSubexp. This is intentionally only a
    // boundary-finding parser, not a precedence-correct evaluator.
    inline for (.{ "+", "-", "*", "/", "^", "%", "..", "<", "<=", ">", ">=", "==", "~=", "and", "or" }) |op| if (std.mem.eql(u8, tok, op)) return true;
    return false;
}

fn isUnop(tok: []const u8) bool {
    // Unary operators that can start a subexpression.
    return std.mem.eql(u8, tok, "-") or std.mem.eql(u8, tok, "not") or std.mem.eql(u8, tok, "#");
}

fn isKeyword(tok: []const u8) bool {
    // Used when emitting attribute names. If an attribute is named `end`, `for`,
    // `class`, etc., it may need bracket syntax to be valid Lua table syntax.
    inline for (.{ "do", "while", "repeat", "until", "for", "in", "if", "then", "elseif", "else", "end", "function", "local", "return", "break", "nil", "false", "true", "and", "or", "not" }) |kw| if (std.mem.eql(u8, tok, kw)) return true;
    return false;
}

test "transpile simple self-closing tag" {
    // Basic smoke test for normal attributes, boolean attributes, and a
    // self-closing HTML element.
    const got = try transpileLSX(std.testing.allocator, "local tag = <div foo=\"bar\" baz bing />", "simple");
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "type = \"html\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "name = \"div\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "foo = bhp._literal_attr(\"bar\")") != null);
}

test "transpile nested text and expressions" {
    // Ensures text becomes `source` nodes and child expressions are
    // preserved in generated Lua.
    const got = try transpileLSX(std.testing.allocator, "return <div>Hello { firstname }</div>", "expr");
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "firstname") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "type = \"source\"") != null);
}

test "transpile legacy double-brace child expressions" {
    const got = try transpileLSX(std.testing.allocator, "return <div>{{ firstname }}</div>", "expr");
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "firstname") != null);
}

test "safe name" {
    // Windows-style separators normalize to slash-separated source keys.
    const got = try safeName(std.testing.allocator, "foo\\bar.lsx");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("foo/bar.lsx", got);
}
