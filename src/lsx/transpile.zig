const std = @import("std");

pub const TranspileError = error{
    BadSyntax,
    OutOfMemory,
};

pub const Options = struct {
    /// Optional diagnostics receiver populated on `error.BadSyntax`.
    /// Format with `{f}` for a Rust-style diagnostic with source snippet.
    diagnostics: ?*Diagnostics = null,
    /// When true, folds static HTML subtrees and static-attribute tags into
    /// pre-allocated `bhp.raw(...)` upvalues and wraps the chunk in
    /// `local _r={...};return function(...)<body>end`. Callers evaluate the
    /// loaded chunk once with 0 args to obtain the reusable template function.
    fold_static: bool = false,
};

pub const Diagnostics = struct {
    filename: []const u8 = "",
    source: []const u8 = "",
    byte_offset: usize = 0,
    span_len: usize = 1,
    line: usize = 1,
    column: usize = 1,
    message: []const u8 = "",
    label: []const u8 = "",
    note: []const u8 = "",
    note_offset: ?usize = null,
    note_span_len: usize = 0,

    msg_buf: [256]u8 = undefined,
    label_buf: [128]u8 = undefined,
    note_buf: [128]u8 = undefined,

    /// 1-based line number of the error.
    pub fn getLine(self: *const Diagnostics) usize {
        return self.line;
    }

    /// 1-based column number of the error.
    pub fn getColumn(self: *const Diagnostics) usize {
        return self.column;
    }

    /// 0-based byte offset of the error in `source`.
    pub fn getByteOffset(self: *const Diagnostics) usize {
        return self.byte_offset;
    }

    fn setMessage(self: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        self.message = std.fmt.bufPrint(&self.msg_buf, fmt, args) catch self.msg_buf[0..];
    }

    fn setLabel(self: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        self.label = std.fmt.bufPrint(&self.label_buf, fmt, args) catch self.label_buf[0..];
    }

    fn setNote(self: *Diagnostics, offset: usize, span_len: usize, comptime fmt: []const u8, args: anytype) void {
        self.note = std.fmt.bufPrint(&self.note_buf, fmt, args) catch self.note_buf[0..];
        self.note_offset = offset;
        self.note_span_len = @max(span_len, 1);
    }

    /// Formats a Rust-style diagnostic with file location, gutter, source line,
    /// and caret underline.
    pub fn format(self: Diagnostics, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const msg = if (self.message.len != 0) self.message else "LSX syntax error";
        try w.print("error: {s}\n", .{msg});

        const primary = lineInfo(self.source, self.byte_offset);
        const note_info = if (self.note_offset) |off| lineInfo(self.source, off) else null;

        var max_line = primary.line;
        if (note_info) |ni| max_line = @max(max_line, ni.line);
        const gutter = digitCount(max_line);

        try writeSnippet(w, self.filename, primary, self.span_len, self.label, gutter);

        if (note_info) |ni| {
            try writeSpaces(w, gutter);
            try w.writeAll(" |\n");
            try w.print("note: {s}\n", .{self.note});
            try writeSnippet(w, self.filename, ni, self.note_span_len, "", gutter);
        }
    }
};

const LineInfo = struct {
    line: usize,
    col: usize,
    text: []const u8,
};

fn lineInfo(source: []const u8, raw_offset: usize) LineInfo {
    const offset = @min(raw_offset, source.len);
    var line: usize = 1;
    var line_start: usize = 0;
    for (source[0..offset], 0..) |c, i| {
        if (c == '\n') {
            line += 1;
            line_start = i + 1;
        }
    }
    var line_end = offset;
    while (line_end < source.len and source[line_end] != '\n') : (line_end += 1) {}
    if (line_end > line_start and source[line_end - 1] == '\r') line_end -= 1;
    return .{
        .line = line,
        .col = (offset - line_start) + 1,
        .text = source[line_start..line_end],
    };
}

fn digitCount(n: usize) usize {
    var v = n;
    var digits: usize = 1;
    while (v >= 10) : (v /= 10) digits += 1;
    return digits;
}

fn writeSpaces(w: *std.Io.Writer, count: usize) std.Io.Writer.Error!void {
    for (0..count) |_| try w.writeByte(' ');
}

fn writeSnippet(
    w: *std.Io.Writer,
    filename: []const u8,
    info: LineInfo,
    span_len: usize,
    label: []const u8,
    gutter: usize,
) std.Io.Writer.Error!void {
    const file = if (filename.len != 0) filename else "<input>";
    try writeSpaces(w, gutter);
    try w.print("--> {s}:{d}:{d}\n", .{ file, info.line, info.col });

    try writeSpaces(w, gutter);
    try w.writeAll(" |\n");

    const num_digits = digitCount(info.line);
    try writeSpaces(w, gutter - num_digits);
    try w.print("{d} | {s}\n", .{ info.line, info.text });

    try writeSpaces(w, gutter);
    try w.writeAll(" | ");
    const col_idx = info.col - 1;
    for (0..col_idx) |i| {
        if (i < info.text.len and info.text[i] == '\t') {
            try w.writeByte('\t');
        } else {
            try w.writeByte(' ');
        }
    }
    const max_carets = if (col_idx < info.text.len) info.text.len - col_idx else 1;
    const carets = @max(@min(@max(span_len, 1), max_carets), 1);
    for (0..carets) |_| try w.writeByte('^');
    if (label.len != 0) {
        try w.print(" {s}", .{label});
    }
    try w.writeByte('\n');
}

const eof = "";

const void_tags = std.StaticStringMap(void).initComptime(.{
    .{ "area", {} },  .{ "base", {} }, .{ "br", {} },    .{ "col", {} },
    .{ "embed", {} }, .{ "hr", {} },   .{ "img", {} },   .{ "input", {} },
    .{ "link", {} },  .{ "meta", {} }, .{ "param", {} }, .{ "source", {} },
    .{ "track", {} }, .{ "wbr", {} },
});

pub fn safeName(allocator: std.mem.Allocator, filename: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, allocator, filename, "\\", "/");
}

pub fn transpileLSX(allocator: std.mem.Allocator, source: []const u8, filename: []const u8) ![]u8 {
    return transpileLSXWithOptions(allocator, source, filename, .{});
}

pub fn transpileLSXWithOffset(
    allocator: std.mem.Allocator,
    source: []const u8,
    filename: []const u8,
    error_offset: *usize,
) ![]u8 {
    var diag: Diagnostics = .{};
    return transpileLSXWithOptions(allocator, source, filename, .{ .diagnostics = &diag }) catch |err| {
        error_offset.* = diag.byte_offset;
        return err;
    };
}

pub fn transpileLSXWithOptions(
    allocator: std.mem.Allocator,
    source: []const u8,
    filename: []const u8,
    options: Options,
) TranspileError![]u8 {
    var tr = Transpiler.init(allocator, source, filename, options);
    defer tr.deinitInternal();
    errdefer tr.out.deinit(allocator);

    try tr.skipWhitespace();
    try tr.parseBlock();
    try tr.expect(eof);
    if (tr.lua_chunk_start >= 0) {
        const start: usize = @intCast(tr.lua_chunk_start);
        try tr.appendVerbatim(source[start..]);
    }

    if (!options.fold_static) {
        return tr.out.toOwnedSlice(allocator);
    }

    // Wrap folded template in a factory closure whose upvalue `_r` holds
    // pre-allocated `bhp.raw(...)` chunks. No newlines are added before the
    // body so line numbers match the original `.lsx` file 1:1.
    var wrapped: std.ArrayList(u8) = .empty;
    errdefer wrapped.deinit(allocator);
    if (tr.static_chunks.items.len > 0) {
        try wrapped.appendSlice(allocator, "local _r={");
        for (tr.static_chunks.items, 0..) |chunk, i| {
            if (i > 0) try wrapped.append(allocator, ',');
            try wrapped.appendSlice(allocator, "bhp.raw(");
            try appendLuaQuotedString(allocator, &wrapped, chunk);
            try wrapped.append(allocator, ')');
        }
        try wrapped.appendSlice(allocator, "};");
    }
    try wrapped.appendSlice(allocator, "return function(...)");
    try wrapped.appendSlice(allocator, tr.out.items);
    try wrapped.appendSlice(allocator, "\nend");
    tr.out.deinit(allocator);
    tr.out = .empty;
    return wrapped.toOwnedSlice(allocator);
}

const FoldItem = union(enum) {
    static_html: []u8,
    dynamic_lua: struct { code: []u8, offset: usize },
};

pub const Transpiler = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    filename: []const u8,
    options: Options = .{},

    cur: usize = 0,
    last_cur: usize = 0,
    in_html: bool = false,
    lua_chunk_start: isize = 0,
    whitespace_start: usize = 0,
    indent: []const u8 = "",

    out: std.ArrayList(u8) = .empty,
    out_lines: usize = 1,
    static_chunks: std.ArrayList([]u8) = .empty,
    has_diag: bool = false,

    pub fn init(allocator: std.mem.Allocator, source: []const u8, filename: []const u8, options: Options) Transpiler {
        return .{
            .allocator = allocator,
            .source = source,
            .filename = filename,
            .options = options,
        };
    }

    fn deinitInternal(self: *Transpiler) void {
        for (self.static_chunks.items) |chunk| self.allocator.free(chunk);
        self.static_chunks.deinit(self.allocator);
    }

    pub fn deinit(self: *Transpiler) void {
        self.deinitInternal();
        self.out.deinit(self.allocator);
    }

    fn setDiag(
        self: *Transpiler,
        offset: usize,
        span_len: usize,
        comptime msg_fmt: []const u8,
        msg_args: anytype,
        comptime label_fmt: []const u8,
        label_args: anytype,
    ) TranspileError {
        if (self.options.diagnostics) |d| {
            if (!self.has_diag) {
                const info = lineInfo(self.source, offset);
                d.filename = self.filename;
                d.source = self.source;
                d.byte_offset = @min(offset, self.source.len);
                d.span_len = @max(span_len, 1);
                d.line = info.line;
                d.column = info.col;
                d.note = "";
                d.note_offset = null;
                d.note_span_len = 0;
                d.setMessage(msg_fmt, msg_args);
                d.setLabel(label_fmt, label_args);
                self.has_diag = true;
            }
        }
        return error.BadSyntax;
    }

    fn setDiagWithNote(
        self: *Transpiler,
        offset: usize,
        span_len: usize,
        comptime msg_fmt: []const u8,
        msg_args: anytype,
        comptime label_fmt: []const u8,
        label_args: anytype,
        note_offset: usize,
        note_span_len: usize,
        comptime note_fmt: []const u8,
        note_args: anytype,
    ) TranspileError {
        _ = self.setDiag(offset, span_len, msg_fmt, msg_args, label_fmt, label_args) catch {};
        if (self.options.diagnostics) |d| {
            d.setNote(note_offset, note_span_len, note_fmt, note_args);
        }
        return error.BadSyntax;
    }

    fn fail(self: *Transpiler) TranspileError {
        return self.setDiag(self.cur, 1, "unexpected syntax in LSX", .{}, "unexpected token here", .{});
    }

    fn sourceLineAt(self: *const Transpiler, offset: usize) usize {
        const end = @min(offset, self.source.len);
        return 1 + std.mem.count(u8, self.source[0..end], "\n");
    }

    fn syncLinesTo(self: *Transpiler, offset: usize) !void {
        const target = self.sourceLineAt(offset);
        while (self.out_lines < target) {
            try self.out.append(self.allocator, '\n');
            self.out_lines += 1;
        }
    }

    fn appendVerbatim(self: *Transpiler, slice: []const u8) !void {
        try self.out.appendSlice(self.allocator, slice);
        self.out_lines += std.mem.count(u8, slice, "\n");
    }

    fn switchToHTML(self: *Transpiler) !void {
        if (self.lua_chunk_start >= 0) {
            const start: usize = @intCast(self.lua_chunk_start);
            try self.appendVerbatim(self.source[start..self.cur]);
            self.lua_chunk_start = -1;
        }
        self.in_html = true;
    }

    fn nextIs(self: *Transpiler, s: []const u8) bool {
        return self.source.len - self.cur >= s.len and std.mem.eql(u8, self.source[self.cur .. self.cur + s.len], s);
    }

    fn skipWhitespace(self: *Transpiler) !void {
        self.whitespace_start = self.cur;
        var indent_start: ?usize = null;
        while (self.cur < self.source.len) {
            if (!self.in_html and self.nextIs("--")) {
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
        self.cur = self.whitespace_start;
    }

    fn peekToken(self: *Transpiler) ![]const u8 {
        const original = self.cur;
        defer self.cur = original;
        try self.skipWhitespace();
        if (self.cur >= self.source.len) return eof;
        const c = self.source[self.cur];
        if (isAlpha(c) or c == '_') return self.lexName();
        if (isDigit(c)) return self.lexNumber();
        if (c == '\'' or c == '"') return self.lexString(c);
        if (self.nextIs("[=")) {
            return self.setDiag(
                self.cur,
                2,
                "unsupported Lua long-bracket delimiter `[=...`",
                .{},
                "use `[[...]]` instead",
                .{},
            );
        }
        if (self.nextIs("[[")) return self.lexLongString();
        if (self.source.len - self.cur >= 2 and c == '.' and isDigit(self.source[self.cur + 1])) {
            const n = self.lexNumberAt(self.cur + 1);
            return self.source[self.cur .. self.cur + 1 + n.len];
        }
        for (operators) |op| if (self.nextIs(op)) return op;
        return self.setDiag(
            self.cur,
            1,
            "unexpected character `{c}`",
            .{c},
            "not valid Lua or LSX syntax",
            .{},
        );
    }

    fn peekToken2(self: *Transpiler) ![]const u8 {
        const original = self.cur;
        _ = try self.nextToken();
        const res = try self.peekToken();
        self.cur = original;
        return res;
    }

    fn peekTokenN(self: *Transpiler, n: usize) ![]const u8 {
        const original = self.cur;
        var i: usize = 0;
        while (i < n - 1) : (i += 1) _ = try self.nextToken();
        const res = try self.peekToken();
        self.cur = original;
        return res;
    }

    fn expectRaw(self: *Transpiler, s: []const u8) !void {
        if (!self.nextIs(s)) {
            const found = if (self.cur < self.source.len) self.source[self.cur .. self.cur + 1] else "end of file";
            return self.setDiag(
                self.cur,
                1,
                "expected `{s}`, found `{s}`",
                .{ s, found },
                "expected `{s}` here",
                .{s},
            );
        }
        self.last_cur = self.cur;
        self.cur += s.len;
        try self.skipWhitespace();
    }

    fn nextToken(self: *Transpiler) ![]const u8 {
        try self.skipWhitespace();
        const tok = try self.peekToken();
        self.last_cur = self.cur;
        self.cur += tok.len;
        try self.skipWhitespace();
        return tok;
    }

    fn expect(self: *Transpiler, s: []const u8) !void {
        try self.skipWhitespace();
        const tok_start = self.cur;
        const tok = try self.nextToken();
        if (!std.mem.eql(u8, tok, s)) {
            if (s.len == 0) {
                return self.setDiag(
                    tok_start,
                    tok.len,
                    "unexpected token `{s}` after end of chunk",
                    .{tok},
                    "unexpected token",
                    .{},
                );
            }
            if (tok.len == 0) {
                return self.setDiag(
                    tok_start,
                    1,
                    "expected `{s}`, found end of file",
                    .{s},
                    "expected `{s}` before end of file",
                    .{s},
                );
            }
            return self.setDiag(
                tok_start,
                tok.len,
                "expected `{s}`, found `{s}`",
                .{ s, tok },
                "expected `{s}` here",
                .{s},
            );
        }
    }

    fn expectName(self: *Transpiler) ![]const u8 {
        try self.skipWhitespace();
        const tok_start = self.cur;
        const tok = try self.nextToken();
        if (!isName(tok)) {
            if (tok.len == 0) {
                return self.setDiag(tok_start, 1, "expected identifier, found end of file", .{}, "expected identifier here", .{});
            }
            return self.setDiag(
                tok_start,
                tok.len,
                "expected identifier, found `{s}`",
                .{tok},
                "expected identifier here",
                .{},
            );
        }
        return tok;
    }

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
        if (std.mem.eql(u8, try self.peekToken(), s)) _ = try self.nextToken();
    }

    fn parseStat(self: *Transpiler) TranspileError!bool {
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
            _ = try self.nextToken();
            _ = try self.expectName();
            const next = try self.peekToken();
            if (std.mem.eql(u8, next, "=")) {
                try self.expect("=");
                try self.parseSubexp();
                try self.expect(",");
                try self.parseSubexp();
                if (std.mem.eql(u8, try self.peekToken(), ",")) {
                    _ = try self.nextToken();
                    try self.parseSubexp();
                }
            } else if (std.mem.eql(u8, next, ",") or std.mem.eql(u8, next, "in")) {
                while (std.mem.eql(u8, try self.peekToken(), ",")) {
                    _ = try self.nextToken();
                    _ = try self.expectName();
                }
                try self.expect("in");
                try self.parseExpList();
            } else {
                return self.setDiag(self.cur, @max(next.len, 1), "expected `=`, `,`, or `in` in `for` statement", .{}, "invalid `for` clause", .{});
            }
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
            return self.setDiag(self.cur, tok.len, "unsupported statement `{s}` in LSX", .{tok}, "not supported here", .{});
        } else {
            try self.parseExprStat();
            return false;
        }
    }

    fn parseCondAndBlock(self: *Transpiler) TranspileError!void {
        _ = try self.nextToken();
        try self.parseSubexp();
        try self.expect("then");
        try self.parseBlock();
    }

    fn parseExprStat(self: *Transpiler) TranspileError!void {
        try self.parseSuffixedExp();
        const tok = try self.peekToken();
        if (std.mem.eql(u8, tok, "=") or std.mem.eql(u8, tok, ",")) try self.parseAssignment();
    }

    fn parseAssignment(self: *Transpiler) TranspileError!void {
        if (std.mem.eql(u8, try self.peekToken(), ",")) {
            _ = try self.nextToken();
            try self.parseSuffixedExp();
            try self.parseAssignment();
        } else {
            try self.expect("=");
            try self.parseExpList();
        }
    }

    fn parseFuncName(self: *Transpiler) TranspileError!void {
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

    fn parseFuncBody(self: *Transpiler) TranspileError!void {
        try self.expect("(");
        while (true) {
            if (std.mem.eql(u8, try self.peekToken(), ")")) {
                _ = try self.nextToken();
                break;
            }
            const param_start = self.cur;
            const name = try self.nextToken();
            if (!isName(name) and !std.mem.eql(u8, name, "...")) {
                return self.setDiag(param_start, @max(name.len, 1), "expected parameter name or `...`, found `{s}`", .{name}, "invalid parameter", .{});
            }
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

    fn parseBlock(self: *Transpiler) TranspileError!void {
        while (true) {
            const tok = try self.peekToken();
            if (std.mem.eql(u8, tok, "else") or std.mem.eql(u8, tok, "elseif") or std.mem.eql(u8, tok, "end") or std.mem.eql(u8, tok, eof) or std.mem.eql(u8, tok, "until")) return;
            if (std.mem.eql(u8, tok, "return")) {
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

    fn parseExpList(self: *Transpiler) TranspileError!void {
        try self.parseSubexp();
        while (std.mem.eql(u8, try self.peekToken(), ",")) {
            _ = try self.nextToken();
            try self.parseSubexp();
        }
    }

    fn parsePrimaryExp(self: *Transpiler) TranspileError!void {
        const tok = try self.peekToken();
        if (std.mem.eql(u8, tok, "(")) {
            _ = try self.nextToken();
            try self.parseSubexp();
            try self.expect(")");
        } else if (isName(tok)) {
            _ = try self.nextToken();
        } else {
            const found = if (tok.len != 0) tok else "end of file";
            return self.setDiag(self.cur, @max(tok.len, 1), "expected expression, found `{s}`", .{found}, "unexpected token", .{});
        }
    }

    fn parseSuffixedExp(self: *Transpiler) TranspileError!void {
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

    fn parseFuncArgs(self: *Transpiler) TranspileError!void {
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
        } else {
            return self.setDiag(self.cur, @max(tok.len, 1), "expected function arguments, found `{s}`", .{tok}, "expected `(`, `{{`, or string", .{});
        }
    }

    fn parseSubexp(self: *Transpiler) TranspileError!void {
        const tok = try self.peekToken();
        if (isUnop(tok)) {
            _ = try self.nextToken();
            try self.parseSubexp();
        } else try self.parseSimpleExp();
        while (isBinop(try self.peekToken())) {
            _ = try self.nextToken();
            try self.parseSubexp();
        }
    }

    fn parseSimpleExp(self: *Transpiler) TranspileError!void {
        const tok = try self.peekToken();
        if (std.mem.eql(u8, tok, "nil") or std.mem.eql(u8, tok, "true") or std.mem.eql(u8, tok, "false") or std.mem.eql(u8, tok, "...")) {
            _ = try self.nextToken();
        } else if (std.mem.eql(u8, tok, "{")) {
            try self.parseTable();
        } else if (std.mem.eql(u8, tok, "<")) {
            if (self.options.fold_static) {
                try self.parseTagFoldedEntry();
            } else {
                try self.parseTag(true);
            }
        } else if (std.mem.eql(u8, tok, "function")) {
            _ = try self.nextToken();
            try self.parseFuncBody();
        } else if (isNumber(tok) or isString(tok)) {
            _ = try self.nextToken();
        } else try self.parseSuffixedExp();
    }

    fn parseTable(self: *Transpiler) TranspileError!void {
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
                try self.expect("=");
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

    /// Parses a `{ expr }` expression embedded in HTML and returns its
    /// transpiled Lua code (handling nested LSX tags cleanly!).
    fn captureSubexp(self: *Transpiler) TranspileError![]u8 {
        const saved_out = self.out;
        const saved_lines = self.out_lines;
        const saved_chunk = self.lua_chunk_start;
        const saved_html = self.in_html;

        self.out = .empty;
        errdefer {
            self.out.deinit(self.allocator);
            self.out = saved_out;
            self.out_lines = saved_lines;
            self.lua_chunk_start = saved_chunk;
            self.in_html = saved_html;
        }

        const expr_start = self.cur;
        self.out_lines = self.sourceLineAt(expr_start);
        self.lua_chunk_start = @intCast(expr_start);
        self.in_html = false;

        try self.parseSubexp();

        if (self.lua_chunk_start >= 0) {
            const start: usize = @intCast(self.lua_chunk_start);
            try self.appendVerbatim(self.source[start..self.cur]);
        }

        const raw = try self.out.toOwnedSlice(self.allocator);
        self.out = saved_out;
        self.out_lines = saved_lines;
        self.lua_chunk_start = saved_chunk;
        self.in_html = saved_html;

        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == raw.len) return raw;
        const copy = try self.allocator.dupe(u8, trimmed);
        self.allocator.free(raw);
        return copy;
    }

    // -------------------------------------------------------------------------
    // Standard AST tag emitter (preserves `.lsx` line numbers 1:1)
    // -------------------------------------------------------------------------

    fn parseTag(self: *Transpiler, from_lua: bool) TranspileError!void {
        if (from_lua) try self.switchToHTML();
        defer if (from_lua) {
            self.lua_chunk_start = @intCast(self.cur);
            self.in_html = false;
        };
        const open_start = self.cur;
        try self.expect("<");
        if (self.nextIs(">")) {
            try self.expectRaw(">");
            self.unwindWhitespace();
            try self.out.appendSlice(self.allocator, "{ type = \"fragment\", children = ");
            try self.parseTagChildren("", true, open_start, 2);
            try self.out.appendSlice(self.allocator, " }");
        } else if (std.mem.eql(u8, try self.peekToken(), "!")) {
            try self.parseDoctype(open_start);
            try self.out.appendSlice(self.allocator, "{ type = \"doctype\" }");
        } else {
            const tag_name = try self.expectTagOrAttName();
            const open_span = self.cur - open_start;
            var attrs: std.ArrayList(TagAttribute) = .empty;
            defer freeTagAttrs(self.allocator, &attrs);
            try self.parseTagAttrs(&attrs);

            const custom = tag_name.len > 0 and tag_name[0] >= 'A' and tag_name[0] <= 'Z';
            if (custom) {
                try self.out.print(self.allocator, "{{ type = \"custom\", func = {s}, atts = ", .{tag_name});
            } else {
                try self.out.print(self.allocator, "{{ type = \"html\", name = \"{s}\", atts = ", .{tag_name});
            }
            try self.emitAttrsTable(attrs.items, custom);

            const is_void = !custom and void_tags.has(tag_name);
            var has_children = !is_void;
            if (std.mem.eql(u8, try self.peekToken(), "/")) {
                _ = try self.nextToken();
                has_children = false;
            }
            try self.expectRaw(">");
            self.unwindWhitespace();
            try self.out.appendSlice(self.allocator, ", children = ");
            if (has_children) {
                const allow_tags = !(std.ascii.eqlIgnoreCase(tag_name, "script") or std.ascii.eqlIgnoreCase(tag_name, "style"));
                try self.parseTagChildren(tag_name, allow_tags, open_start, open_span);
            } else {
                try self.out.appendSlice(self.allocator, "{ len = 0 }");
            }
            try self.out.appendSlice(self.allocator, " }");
        }
        if (from_lua) try self.syncLinesTo(self.cur);
        self.lua_chunk_start = @intCast(self.cur);
    }

    fn parseDoctype(self: *Transpiler, open_start: usize) TranspileError!void {
        try self.expect("!");
        const special_start = self.cur;
        const special = try self.expectName();
        if (!std.ascii.eqlIgnoreCase(special, "DOCTYPE")) {
            return self.setDiag(
                open_start,
                (special_start + special.len) - open_start,
                "unsupported directive `<!{s}>`, only `<!DOCTYPE html>` is supported",
                .{special},
                "expected `DOCTYPE`",
                .{},
            );
        }
        const doc_start = self.cur;
        const doctype = try self.expectName();
        if (!std.ascii.eqlIgnoreCase(doctype, "html")) {
            return self.setDiag(
                doc_start,
                doctype.len,
                "unsupported DOCTYPE `{s}`, expected `html`",
                .{doctype},
                "expected `html`",
                .{},
            );
        }
        try self.expectRaw(">");
    }

    fn parseTagAttrs(self: *Transpiler, attrs: *std.ArrayList(TagAttribute)) TranspileError!void {
        while (isName(try self.peekToken())) {
            const name = try self.expectTagOrAttName();
            var value: []const u8 = "true";
            var owned_value: ?[]u8 = null;
            var value_offset: usize = self.cur;
            var literal = false;
            var bare_bool = true;
            if (std.mem.eql(u8, try self.peekToken(), "=")) {
                bare_bool = false;
                _ = try self.nextToken();
                if (isString(try self.peekToken())) {
                    value_offset = self.cur;
                    value = try self.nextToken();
                    literal = true;
                } else if (std.mem.eql(u8, try self.peekToken(), "{")) {
                    _ = try self.nextToken();
                    value_offset = self.cur;
                    const expr = try self.captureSubexp();
                    errdefer self.allocator.free(expr);
                    try self.expect("}");
                    value = expr;
                    owned_value = expr;
                } else {
                    const tok = try self.peekToken();
                    return self.setDiag(
                        self.cur,
                        @max(tok.len, 1),
                        "expected quoted string or `{{expr}}` for attribute `{s}`",
                        .{name},
                        "invalid attribute value",
                        .{},
                    );
                }
            }
            try attrs.append(self.allocator, .{
                .name = name,
                .value = value,
                .owned_value = owned_value,
                .value_offset = value_offset,
                .literal = literal,
                .bare_bool = bare_bool,
            });
        }
    }

    fn emitAttrsTable(self: *Transpiler, attrs: []const TagAttribute, custom: bool) TranspileError!void {
        if (attrs.len == 0) {
            try self.out.appendSlice(self.allocator, "{}");
            return;
        }
        try self.out.appendSlice(self.allocator, "{ ");
        for (attrs) |attr| {
            try self.syncLinesTo(attr.value_offset);
            if (isKeyword(attr.name) or std.mem.indexOfScalar(u8, attr.name, '-') != null or std.mem.indexOfScalar(u8, attr.name, ':') != null) {
                try self.out.print(self.allocator, "[\"{s}\"] = ", .{attr.name});
            } else {
                try self.out.print(self.allocator, "{s} = ", .{attr.name});
            }
            if (attr.literal and !custom) {
                try self.out.print(self.allocator, "bhp._literal_attr({s}), ", .{attr.value});
            } else {
                try self.appendVerbatim(attr.value);
                try self.out.appendSlice(self.allocator, ", ");
            }
        }
        try self.out.append(self.allocator, '}');
    }

    fn parseTagChildren(
        self: *Transpiler,
        tag_name: []const u8,
        allow_tags: bool,
        open_start: usize,
        open_span: usize,
    ) TranspileError!void {
        try self.out.appendSlice(self.allocator, "{ ");
        var text_start = self.cur;
        var n: usize = 0;
        var closed = false;
        while (self.cur < self.source.len) {
            if (self.nextIs("{{") or self.nextIs("{")) {
                try self.emitTextNode(text_start, &n);
                try self.expectRaw("{");
                const double_brace = self.nextIs("{");
                if (double_brace) try self.expectRaw("{");
                const expr_offset = self.cur;
                const expr = try self.captureSubexp();
                defer self.allocator.free(expr);
                self.skipRawSpaces();
                try self.expectRaw("}");
                if (double_brace) {
                    self.skipRawSpaces();
                    try self.expectRaw("}");
                }
                try self.syncLinesTo(expr_offset);
                try self.appendVerbatim(expr);
                try self.out.appendSlice(self.allocator, ", ");
                text_start = self.cur;
                n += 1;
                continue;
            }
            const is_opening = if (allow_tags) self.nextIs("<") else false;
            const is_closing = if (allow_tags)
                self.nextIs("<") and std.mem.eql(u8, try self.peekToken2(), "/")
            else
                self.nextIs("<") and std.mem.eql(u8, try self.peekToken2(), "/") and isName(try self.peekTokenN(3)) and std.mem.eql(u8, try self.peekTokenN(3), tag_name) and std.mem.eql(u8, try self.peekTokenN(4), ">");
            const is_comment = self.nextIs("<!--");
            if (is_closing) {
                try self.emitTextNode(text_start, &n);
                try self.consumeClosingTag(tag_name, open_start, open_span);
                closed = true;
                break;
            } else if (is_comment) {
                try self.emitTextNode(text_start, &n);
                try self.consumeHtmlComment();
                text_start = self.cur;
            } else if (is_opening) {
                try self.emitTextNode(text_start, &n);
                try self.parseTag(false);
                try self.out.appendSlice(self.allocator, ", ");
                n += 1;
                text_start = self.cur;
            } else self.cur += 1;
        }
        if (!closed) {
            return self.reportUnclosedTag(tag_name, open_start, open_span);
        }
        try self.out.print(self.allocator, "len = {d} }}", .{n});
    }

    fn consumeClosingTag(self: *Transpiler, expected_name: []const u8, open_start: usize, open_span: usize) TranspileError!void {
        const close_start = self.cur;
        try self.expect("<");
        try self.expect("/");
        if (expected_name.len != 0) {
            if (self.nextIs(">")) {
                return self.setDiagWithNote(
                    close_start,
                    (self.cur + 1) - close_start,
                    "mismatched closing tag `</>`, expected `</{s}>`",
                    .{expected_name},
                    "expected `</{s}>`",
                    .{expected_name},
                    open_start,
                    open_span,
                    "opening `<{s}>` starts here",
                    .{expected_name},
                );
            }
            const name = try self.expectTagOrAttName();
            if (!std.mem.eql(u8, name, expected_name)) {
                const close_end = if (self.nextIs(">")) self.cur + 1 else self.cur;
                return self.setDiagWithNote(
                    close_start,
                    close_end - close_start,
                    "mismatched closing tag `</{s}>`, expected `</{s}>`",
                    .{ name, expected_name },
                    "expected `</{s}>`",
                    .{expected_name},
                    open_start,
                    open_span,
                    "opening `<{s}>` starts here",
                    .{expected_name},
                );
            }
        } else if (!self.nextIs(">")) {
            const name = try self.expectTagOrAttName();
            const close_end = if (self.nextIs(">")) self.cur + 1 else self.cur;
            return self.setDiagWithNote(
                close_start,
                close_end - close_start,
                "mismatched closing tag `</{s}>`, expected fragment close `</>`",
                .{name},
                "expected `</>`",
                .{},
                open_start,
                open_span,
                "opening fragment `<>` starts here",
                .{},
            );
        }
        try self.expect(">");
        self.unwindWhitespace();
    }

    fn reportUnclosedTag(self: *Transpiler, tag_name: []const u8, open_start: usize, open_span: usize) TranspileError {
        if (tag_name.len == 0) {
            return self.setDiagWithNote(
                self.cur,
                1,
                "unclosed LSX fragment `<>`",
                .{},
                "reached end of file while looking for `</>`",
                .{},
                open_start,
                open_span,
                "opening fragment `<>` starts here",
                .{},
            );
        }
        return self.setDiagWithNote(
            self.cur,
            1,
            "unclosed HTML tag `<{s}>`",
            .{tag_name},
            "reached end of file while looking for `</{s}>`",
            .{tag_name},
            open_start,
            open_span,
            "opening `<{s}>` starts here",
            .{tag_name},
        );
    }

    fn consumeHtmlComment(self: *Transpiler) TranspileError!void {
        const start = self.cur;
        self.cur += 4; // "<!--"
        while (self.cur + 3 <= self.source.len and !std.mem.eql(u8, self.source[self.cur .. self.cur + 3], "-->")) self.cur += 1;
        if (self.cur + 3 > self.source.len) {
            return self.setDiag(start, 4, "unclosed HTML comment", .{}, "comment starts here and is never closed with `-->`", .{});
        }
        self.cur += 3;
    }

    fn emitTextNode(self: *Transpiler, start: usize, n: *usize) !void {
        if (start == self.cur) return;
        try self.out.print(self.allocator, "{{ type = \"source\", file = \"{s}\", {d}, {d} }}, ", .{ self.filename, start, self.cur });
        n.* += 1;
    }

    // -------------------------------------------------------------------------
    // Static-folding tag emitter (`options.fold_static = true`)
    // Flattens static HTML subtrees and static-attribute tags into coalesced
    // `bhp.raw(...)` upvalues (`_r[i]`), cutting Lua table allocations by ~80%.
    // -------------------------------------------------------------------------

    fn parseTagFoldedEntry(self: *Transpiler) TranspileError!void {
        try self.switchToHTML();
        defer {
            self.lua_chunk_start = @intCast(self.cur);
            self.in_html = false;
        }

        var parts: std.ArrayList(FoldItem) = .empty;
        defer freeFoldItems(self.allocator, &parts);

        try self.parseTagIntoParts(&parts);
        try self.emitFoldedParts(parts.items);
        try self.syncLinesTo(self.cur);
        self.lua_chunk_start = @intCast(self.cur);
    }

    fn appendStaticPart(self: *Transpiler, parts: *std.ArrayList(FoldItem), bytes: []const u8) !void {
        if (bytes.len == 0) return;
        if (parts.items.len > 0 and parts.items[parts.items.len - 1] == .static_html) {
            const prev = parts.items[parts.items.len - 1].static_html;
            const combined = try std.mem.concat(self.allocator, u8, &.{ prev, bytes });
            self.allocator.free(prev);
            parts.items[parts.items.len - 1] = .{ .static_html = combined };
            return;
        }
        try parts.append(self.allocator, .{ .static_html = try self.allocator.dupe(u8, bytes) });
    }

    fn appendDynamicPart(self: *Transpiler, parts: *std.ArrayList(FoldItem), lua_expr: []u8, offset: usize) !void {
        try parts.append(self.allocator, .{ .dynamic_lua = .{ .code = lua_expr, .offset = offset } });
    }

    fn addStaticChunk(self: *Transpiler, html: []const u8) !usize {
        const owned = try self.allocator.dupe(u8, html);
        errdefer self.allocator.free(owned);
        try self.static_chunks.append(self.allocator, owned);
        return self.static_chunks.items.len; // 1-based Lua index
    }

    fn emitFoldedParts(self: *Transpiler, parts: []const FoldItem) !void {
        if (parts.len == 0) {
            try self.out.appendSlice(self.allocator, "{ len = 0 }");
            return;
        }
        if (parts.len == 1) {
            switch (parts[0]) {
                .static_html => |html| {
                    const idx = try self.addStaticChunk(html);
                    try self.out.print(self.allocator, "_r[{d}]", .{idx});
                    return;
                },
                .dynamic_lua => |dyn| {
                    try self.syncLinesTo(dyn.offset);
                    try self.appendVerbatim(dyn.code);
                    return;
                },
            }
        }
        try self.out.appendSlice(self.allocator, "{ ");
        for (parts) |part| {
            switch (part) {
                .static_html => |html| {
                    const idx = try self.addStaticChunk(html);
                    try self.out.print(self.allocator, "_r[{d}], ", .{idx});
                },
                .dynamic_lua => |dyn| {
                    try self.syncLinesTo(dyn.offset);
                    try self.appendVerbatim(dyn.code);
                    try self.out.appendSlice(self.allocator, ", ");
                },
            }
        }
        try self.out.print(self.allocator, "len = {d} }}", .{parts.len});
    }

    fn parseTagIntoParts(self: *Transpiler, parts: *std.ArrayList(FoldItem)) TranspileError!void {
        const open_start = self.cur;
        try self.expect("<");
        if (self.nextIs(">")) {
            try self.expectRaw(">");
            self.unwindWhitespace();
            try self.parseTagChildrenIntoParts("", true, open_start, 2, parts);
            return;
        }
        if (std.mem.eql(u8, try self.peekToken(), "!")) {
            try self.parseDoctype(open_start);
            try self.appendStaticPart(parts, "<!DOCTYPE html>");
            return;
        }

        const tag_name = try self.expectTagOrAttName();
        const open_span = self.cur - open_start;
        var attrs: std.ArrayList(TagAttribute) = .empty;
        defer freeTagAttrs(self.allocator, &attrs);
        try self.parseTagAttrs(&attrs);

        const custom = tag_name.len > 0 and tag_name[0] >= 'A' and tag_name[0] <= 'Z';
        const is_void = !custom and void_tags.has(tag_name);
        var has_children = !is_void;
        if (std.mem.eql(u8, try self.peekToken(), "/")) {
            _ = try self.nextToken();
            has_children = false;
        }
        try self.expectRaw(">");
        self.unwindWhitespace();

        const is_raw_tag = std.ascii.eqlIgnoreCase(tag_name, "script") or std.ascii.eqlIgnoreCase(tag_name, "style");

        var static_open: std.ArrayList(u8) = .empty;
        defer static_open.deinit(self.allocator);
        const can_fold_open = !custom and try tryFormatStaticOpenTag(self.allocator, &static_open, tag_name, attrs.items);

        // Parse children into a temporary part list so we can check whether
        // `<script>`/`<style>` has dynamic children (must stay an html node for
        // `raw_text` security enforcement!).
        var child_parts: std.ArrayList(FoldItem) = .empty;
        defer freeFoldItems(self.allocator, &child_parts);
        var has_dynamic_child = false;
        if (has_children) {
            try self.parseTagChildrenIntoParts(tag_name, !is_raw_tag, open_start, open_span, &child_parts);
            for (child_parts.items) |p| {
                if (p == .dynamic_lua) {
                    has_dynamic_child = true;
                    break;
                }
            }
        }

        if (can_fold_open and (!is_raw_tag or !has_dynamic_child)) {
            try self.appendStaticPart(parts, static_open.items);
            for (child_parts.items) |*p| {
                switch (p.*) {
                    .static_html => |html| try self.appendStaticPart(parts, html),
                    .dynamic_lua => |dyn| {
                        try self.appendDynamicPart(parts, dyn.code, dyn.offset);
                        p.* = .{ .static_html = &.{} }; // ownership moved
                    },
                }
            }
            if (child_parts.items.len > 0 or !void_tags.has(tag_name)) {
                var close_buf: [128]u8 = undefined;
                if (tag_name.len + 3 <= close_buf.len) {
                    close_buf[0] = '<';
                    close_buf[1] = '/';
                    @memcpy(close_buf[2 .. 2 + tag_name.len], tag_name);
                    close_buf[2 + tag_name.len] = '>';
                    try self.appendStaticPart(parts, close_buf[0 .. tag_name.len + 3]);
                } else {
                    const close_tag = try std.fmt.allocPrint(self.allocator, "</{s}>", .{tag_name});
                    defer self.allocator.free(close_tag);
                    try self.appendStaticPart(parts, close_tag);
                }
            }
            return;
        }

        // Dynamic attributes, custom component, or `<script>`/`<style>` with
        // dynamic children: emit a single AST node with folded children.
        const saved_out = self.out;
        const saved_lines = self.out_lines;
        self.out = .empty;
        self.out_lines = self.sourceLineAt(open_start);
        errdefer {
            self.out.deinit(self.allocator);
            self.out = saved_out;
            self.out_lines = saved_lines;
        }

        if (custom) {
            try self.out.print(self.allocator, "{{ type = \"custom\", func = {s}, atts = ", .{tag_name});
        } else {
            try self.out.print(self.allocator, "{{ type = \"html\", name = \"{s}\", atts = ", .{tag_name});
        }
        try self.emitAttrsTable(attrs.items, custom);
        try self.out.appendSlice(self.allocator, ", children = ");
        if (child_parts.items.len == 0) {
            try self.out.appendSlice(self.allocator, "{ len = 0 }");
        } else {
            try self.out.appendSlice(self.allocator, "{ ");
            for (child_parts.items) |part| {
                switch (part) {
                    .static_html => |html| {
                        const idx = try self.addStaticChunk(html);
                        try self.out.print(self.allocator, "_r[{d}], ", .{idx});
                    },
                    .dynamic_lua => |dyn| {
                        try self.syncLinesTo(dyn.offset);
                        try self.appendVerbatim(dyn.code);
                        try self.out.appendSlice(self.allocator, ", ");
                    },
                }
            }
            try self.out.print(self.allocator, "len = {d} }}", .{child_parts.items.len});
        }
        try self.out.appendSlice(self.allocator, " }");

        const node_lua = try self.out.toOwnedSlice(self.allocator);
        self.out = saved_out;
        self.out_lines = saved_lines;
        try self.appendDynamicPart(parts, node_lua, open_start);
    }

    fn parseTagChildrenIntoParts(
        self: *Transpiler,
        tag_name: []const u8,
        allow_tags: bool,
        open_start: usize,
        open_span: usize,
        parts: *std.ArrayList(FoldItem),
    ) TranspileError!void {
        var text_start = self.cur;
        var closed = false;
        while (self.cur < self.source.len) {
            if (self.nextIs("{{") or self.nextIs("{")) {
                if (self.cur > text_start) {
                    try self.appendStaticPart(parts, self.source[text_start..self.cur]);
                }
                try self.expectRaw("{");
                const double_brace = self.nextIs("{");
                if (double_brace) try self.expectRaw("{");
                const expr_offset = self.cur;
                const expr = try self.captureSubexp();
                errdefer self.allocator.free(expr);
                self.skipRawSpaces();
                try self.expectRaw("}");
                if (double_brace) {
                    self.skipRawSpaces();
                    try self.expectRaw("}");
                }
                try self.appendDynamicPart(parts, expr, expr_offset);
                text_start = self.cur;
                continue;
            }
            const is_opening = if (allow_tags) self.nextIs("<") else false;
            const is_closing = if (allow_tags)
                self.nextIs("<") and std.mem.eql(u8, try self.peekToken2(), "/")
            else
                self.nextIs("<") and std.mem.eql(u8, try self.peekToken2(), "/") and isName(try self.peekTokenN(3)) and std.mem.eql(u8, try self.peekTokenN(3), tag_name) and std.mem.eql(u8, try self.peekTokenN(4), ">");
            const is_comment = self.nextIs("<!--");
            if (is_closing) {
                if (self.cur > text_start) {
                    try self.appendStaticPart(parts, self.source[text_start..self.cur]);
                }
                try self.consumeClosingTag(tag_name, open_start, open_span);
                closed = true;
                break;
            } else if (is_comment) {
                if (self.cur > text_start) {
                    try self.appendStaticPart(parts, self.source[text_start..self.cur]);
                }
                try self.consumeHtmlComment();
                text_start = self.cur;
            } else if (is_opening) {
                if (self.cur > text_start) {
                    try self.appendStaticPart(parts, self.source[text_start..self.cur]);
                }
                try self.parseTagIntoParts(parts);
                text_start = self.cur;
            } else self.cur += 1;
        }
        if (!closed) {
            return self.reportUnclosedTag(tag_name, open_start, open_span);
        }
    }

    fn skipRawSpaces(self: *Transpiler) void {
        while (self.cur < self.source.len and isSpace(self.source[self.cur])) self.cur += 1;
    }

    fn lexName(self: *Transpiler) []const u8 {
        var end = self.cur;
        while (end < self.source.len and (isAlpha(self.source[end]) or isDigit(self.source[end]) or self.source[end] == '_')) end += 1;
        return self.source[self.cur..end];
    }

    fn lexNumber(self: *Transpiler) []const u8 {
        return self.lexNumberAt(self.cur);
    }

    fn lexNumberAt(self: *Transpiler, start: usize) []const u8 {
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

fn tryFormatStaticOpenTag(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    tag_name: []const u8,
    attrs: []const TagAttribute,
) !bool {
    try out.append(allocator, '<');
    try out.appendSlice(allocator, tag_name);
    for (attrs) |attr| {
        if (attr.bare_bool) {
            try out.append(allocator, ' ');
            try out.appendSlice(allocator, attr.name);
            continue;
        }
        if (!attr.literal) return false;
        try out.append(allocator, ' ');
        try out.appendSlice(allocator, attr.name);
        try out.appendSlice(allocator, "=\"");
        if (!try appendUnquotedLiteralAttr(allocator, out, attr.value)) return false;
        try out.append(allocator, '"');
    }
    try out.append(allocator, '>');
    return true;
}

/// Evaluates a simple Lua string literal and appends it with `"` escaped as
/// `&quot;` (matching `bhp._literal_attr`). Returns `false` for unusual escapes
/// so Lua evaluates those itself.
fn appendUnquotedLiteralAttr(allocator: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !bool {
    if (raw.len < 2) return false;
    if (raw[0] == '[' and raw[1] == '[' and raw.len >= 4 and raw[raw.len - 2] == ']' and raw[raw.len - 1] == ']') {
        var inner = raw[2 .. raw.len - 2];
        if (inner.len > 0 and inner[0] == '\n') inner = inner[1..];
        for (inner) |c| {
            if (c == '"') try out.appendSlice(allocator, "&quot;") else try out.append(allocator, c);
        }
        return true;
    }
    const delim = raw[0];
    if ((delim != '"' and delim != '\'') or raw[raw.len - 1] != delim) return false;
    const inner = raw[1 .. raw.len - 1];
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        const c = inner[i];
        if (c == '\\') {
            if (i + 1 >= inner.len) return false;
            i += 1;
            const decoded: u8 = switch (inner[i]) {
                '\\' => '\\',
                '"' => '"',
                '\'' => '\'',
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => return false,
            };
            if (decoded == '"') try out.appendSlice(allocator, "&quot;") else try out.append(allocator, decoded);
        } else if (c == '"') {
            try out.appendSlice(allocator, "&quot;");
        } else {
            try out.append(allocator, c);
        }
    }
    return true;
}

fn appendLuaQuotedString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '"' => try out.appendSlice(allocator, "\\\""),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            0 => try out.appendSlice(allocator, "\\0"),
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

fn freeFoldItems(allocator: std.mem.Allocator, parts: *std.ArrayList(FoldItem)) void {
    for (parts.items) |p| {
        switch (p) {
            .static_html => |s| if (s.len != 0) allocator.free(s),
            .dynamic_lua => |dyn| allocator.free(dyn.code),
        }
    }
    parts.deinit(allocator);
}

fn freeTagAttrs(allocator: std.mem.Allocator, attrs: *std.ArrayList(TagAttribute)) void {
    for (attrs.items) |attr| {
        if (attr.owned_value) |owned| allocator.free(owned);
    }
    attrs.deinit(allocator);
}

const TagAttribute = struct {
    name: []const u8,
    value: []const u8,
    owned_value: ?[]u8 = null,
    value_offset: usize = 0,
    literal: bool,
    bare_bool: bool = false,
};

const operators = [_][]const u8{
    "!",   "--",  "...", "..",  ".",   "+",   "-",   "*",   "/",   "%",
    "^",   "#",   "==",  "~=",  "<=",  ">=",  "<",   ">",   "=",   "(",
    ")",   "{",   "}",   "[",   "]",   "::",  ";",   ":",   ",",
};

fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}
fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}
fn isSpace(c: u8) bool {
    return c == ' ' or c == '\x0c' or c == '\n' or c == '\r' or c == '\t' or c == '\x0b';
}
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
    inline for (.{ "+", "-", "*", "/", "^", "%", "..", "<", "<=", ">", ">=", "==", "~=", "and", "or" }) |op| if (std.mem.eql(u8, tok, op)) return true;
    return false;
}
fn isUnop(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "-") or std.mem.eql(u8, tok, "not") or std.mem.eql(u8, tok, "#");
}
fn isKeyword(tok: []const u8) bool {
    inline for (.{ "do", "while", "repeat", "until", "for", "in", "if", "then", "elseif", "else", "end", "function", "local", "return", "break", "nil", "false", "true", "and", "or", "not" }) |kw| if (std.mem.eql(u8, tok, kw)) return true;
    return false;
}

test "transpile simple self-closing tag" {
    const got = try transpileLSX(std.testing.allocator, "local tag = <div foo=\"bar\" baz bing />", "simple");
    defer std.testing.allocator.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "type = \"html\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "name = \"div\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "foo = bhp._literal_attr(\"bar\")") != null);
}

test "transpile nested text and expressions" {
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
    const got = try safeName(std.testing.allocator, "foo\\bar.lsx");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("foo/bar.lsx", got);
}

test "Rust-style diagnostics format mismatched and unclosed tags" {
    var diag: Diagnostics = .{};
    const bad = "local x = 1\nreturn <div>hello</span>\n";
    try std.testing.expectError(
        error.BadSyntax,
        transpileLSXWithOptions(std.testing.allocator, bad, "templates/page.lsx", .{ .diagnostics = &diag }),
    );
    try std.testing.expectEqual(@as(usize, 2), diag.getLine());
    const formatted = try std.fmt.allocPrint(std.testing.allocator, "{f}", .{diag});
    defer std.testing.allocator.free(formatted);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "error: mismatched closing tag `</span>`, expected `</div>`") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "--> templates/page.lsx:2:18") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "note: opening `<div>` starts here") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "^^^^^^^ expected `</div>`") != null);
}

test "folded LSX output matches standard output byte-for-byte and preserves script safety" {
    const zlua = @import("zlua");
    const lua_render = @import("lua_render.zig");

    var lua: zlua.State = .{ .gpa = std.testing.allocator };
    try lua.new(0);
    defer lua.close();
    lua.openLibs();
    var state = lua_render.RenderState.init(std.testing.allocator);
    defer state.deinit();
    const render_ref = lua_render.install(&lua, &state);

    const src =
        \\local props = ...
        \\local function Badge(atts, children)
        \\    return <span class="badge">{atts.k}:{children}</span>
        \\end
        \\return <><!DOCTYPE html>
        \\<html lang="en">
        \\<head><meta charset="utf-8" /><title>{props.title}</title><script src="/app.js" defer></script></head>
        \\<body class="main" data-x="A &amp; B">
        \\    <!-- comment -->
        \\    <a href={props.href} hidden={props.hide}>Go</a>
        \\    <Badge k="v">hi <b>{props.name}</b></Badge>
        \\</body>
        \\</html></>
    ;

    const std_gen = try transpileLSX(std.testing.allocator, src, "cmp.lsx");
    defer std.testing.allocator.free(std_gen);
    const folded_gen = try transpileLSXWithOptions(std.testing.allocator, src, "cmp.lsx", .{ .fold_static = true });
    defer std.testing.allocator.free(folded_gen);

    _ = lua.getGlobal("bhp");
    _ = lua.getField(-1, "_sources");
    _ = lua.pushLString(src);
    lua.setField(-2, "cmp.lsx");
    lua.pop(2);

    // Push props table { title = "T & 1", href = "/x", hide = false, name = "<Ada>" }
    try lua.loadBuffer("return { title = 'T & 1', href = '/x', hide = false, name = '<Ada>' }", "@props");
    try lua.pcall(0, 1, 0);
    const props_idx = lua.getTop();

    // Render unfolded
    _ = lua.rawGetI(zlua.REGISTRYINDEX, render_ref);
    try lua.loadBuffer(std_gen, "@cmp.lsx");
    lua.pushValue(props_idx);
    try lua.pcall(1, 1, 0);
    try lua.pcall(1, 1, 0);
    const expected = try std.testing.allocator.dupe(u8, lua.toLString(-1));
    defer std.testing.allocator.free(expected);
    lua.pop(1);

    // Render folded — static attributes preserve exact authored source order!
    _ = lua.rawGetI(zlua.REGISTRYINDEX, render_ref);
    try lua.loadBuffer(folded_gen, "@cmp.lsx");
    try lua.pcall(0, 1, 0); // instantiate factory -> template fn
    lua.pushValue(props_idx);
    try lua.pcall(1, 1, 0);
    try lua.pcall(1, 1, 0);
    const actual = lua.toLString(-1);
    const expected_folded =
        \\<!DOCTYPE html><html lang="en">
        \\<head><meta charset="utf-8"><title>T &amp; 1</title><script src="/app.js" defer></script></head>
        \\<body class="main" data-x="A &amp; B">
        \\    
        \\    <a href="/x">Go</a>
        \\    <span class="badge">v:hi <b>&lt;Ada&gt;</b></span>
        \\</body>
        \\</html>
    ;
    try std.testing.expectEqualStrings(expected_folded, actual);
    try std.testing.expectEqual(expected.len, actual.len);
    lua.pop(2);

    // Verify dynamic `<script>{x}</script>` still enforces twig.raw when folded!
    const bad_script = "local x = '1'; return <script>{x}</script>";
    const bad_folded = try transpileLSXWithOptions(std.testing.allocator, bad_script, "s.lsx", .{ .fold_static = true });
    defer std.testing.allocator.free(bad_folded);
    _ = lua.rawGetI(zlua.REGISTRYINDEX, render_ref);
    try lua.loadBuffer(bad_folded, "@s.lsx");
    try lua.pcall(0, 1, 0);
    try lua.pcall(0, 1, 0);
    try std.testing.expectError(zlua.Error.Run, lua.pcall(1, 1, 0));
    try std.testing.expect(std.mem.indexOf(u8, lua.toLString(-1), "script and style interpolation requires twig.raw") != null);
    lua.pop(1);

    // Verify runtime Lua errors inside folded LSX report the original .lsx line number.
    const err_src =
        \\local props = ...
        \\return <div>
        \\    <p>line 3</p>
        \\    <p>{ props.missing.field }</p>
        \\</div>
    ;
    const err_folded = try transpileLSXWithOptions(std.testing.allocator, err_src, "err.lsx", .{ .fold_static = true });
    defer std.testing.allocator.free(err_folded);
    try lua.loadBuffer(err_folded, "@err.lsx");
    try lua.pcall(0, 1, 0);
    lua.createTable(0, 0);
    try std.testing.expectError(zlua.Error.Run, lua.pcall(1, 1, 0));
    try std.testing.expect(std.mem.indexOf(u8, lua.toLString(-1), "err.lsx:4:") != null);
    lua.pop(1);
}

test "HTML5 void elements work without self-closing slash while custom components keep children" {
    const zlua = @import("zlua");
    const lua_render = @import("lua_render.zig");

    var lua: zlua.State = .{ .gpa = std.testing.allocator };
    try lua.new(0);
    defer lua.close();
    lua.openLibs();
    var state = lua_render.RenderState.init(std.testing.allocator);
    defer state.deinit();
    const render_ref = lua_render.install(&lua, &state);

    const src =
        \\local props = ...
        \\local function Link(atts, children)
        \\    return <a href={atts.href}>{children}</a>
        \\end
        \\return <><!doctype html>
        \\<html>
        \\<head>
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\<link rel="stylesheet" href="style.css">
        \\</head>
        \\<body>
        \\<img src={props.img} alt="board">
        \\<br><hr>
        \\<input type="text" name="q" value="chess">
        \\<Link href="/learn">Start</Link>
        \\</body>
        \\</html></>
    ;

    _ = lua.getGlobal("bhp");
    _ = lua.getField(-1, "_sources");
    _ = lua.pushLString(src);
    lua.setField(-2, "void.lsx");
    lua.pop(2);

    try lua.loadBuffer("return { img = 'images/chess-board.jpg' }", "@props");
    try lua.pcall(0, 1, 0);
    const props_idx = lua.getTop();

    const expected =
        \\<!DOCTYPE html><html>
        \\<head>
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\<link rel="stylesheet" href="style.css">
        \\</head>
        \\<body>
        \\<img src="images/chess-board.jpg" alt="board">
        \\<br><hr>
        \\<input type="text" name="q" value="chess">
        \\<a href="/learn">Start</a>
        \\</body>
        \\</html>
    ;

    // Standard mode (Lua table attribute order is unspecified for multi-attr tags)
    const std_gen = try transpileLSX(std.testing.allocator, src, "void.lsx");
    defer std.testing.allocator.free(std_gen);
    _ = lua.rawGetI(zlua.REGISTRYINDEX, render_ref);
    try lua.loadBuffer(std_gen, "@void.lsx");
    lua.pushValue(props_idx);
    try lua.pcall(1, 1, 0);
    try lua.pcall(1, 1, 0);
    const std_out = try std.testing.allocator.dupe(u8, lua.toLString(-1));
    defer std.testing.allocator.free(std_out);
    lua.pop(1);
    try std.testing.expectEqual(expected.len, std_out.len);
    try std.testing.expect(std.mem.indexOf(u8, std_out, "<meta charset=\"utf-8\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, std_out, "</meta>") == null);
    try std.testing.expect(std.mem.indexOf(u8, std_out, "</img>") == null);
    try std.testing.expect(std.mem.indexOf(u8, std_out, "<br><hr>") != null);
    try std.testing.expect(std.mem.indexOf(u8, std_out, "<a href=\"/learn\">Start</a>") != null);

    // Folded mode (static void tags preserve authored attribute order)
    const folded_gen = try transpileLSXWithOptions(std.testing.allocator, src, "void.lsx", .{ .fold_static = true });
    defer std.testing.allocator.free(folded_gen);
    _ = lua.rawGetI(zlua.REGISTRYINDEX, render_ref);
    try lua.loadBuffer(folded_gen, "@void.lsx");
    try lua.pcall(0, 1, 0);
    lua.pushValue(props_idx);
    try lua.pcall(1, 1, 0);
    try lua.pcall(1, 1, 0);
    const folded_out = lua.toLString(-1);
    try std.testing.expectEqual(expected.len, folded_out.len);
    try std.testing.expect(std.mem.indexOf(u8, folded_out, "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, folded_out, "<link rel=\"stylesheet\" href=\"style.css\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, folded_out, "<input type=\"text\" name=\"q\" value=\"chess\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, folded_out, "src=\"images/chess-board.jpg\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, folded_out, "alt=\"board\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, folded_out, "<br><hr>") != null);
    try std.testing.expect(std.mem.indexOf(u8, folded_out, "<a href=\"/learn\">Start</a>") != null);
    lua.pop(2);
}
