const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const stdlib = @import("stdlib.zig");

pub const Level = enum {
    err,
    warn,

    pub fn asText(self: Level) []const u8 {
        return switch (self) {
            .err => "error",
            .warn => "warning",
        };
    }
};

pub const SourceLookup = struct {
    io: Io,
    site_path: []const u8,
};

pub const Options = struct {
    level: Level = .err,
    note: ?[]const u8 = null,
    source: ?SourceLookup = null,
};

const max_source_scan_bytes: usize = 4 * 1024 * 1024;
const max_source_line_len: usize = 240;

const Location = struct {
    file: []const u8,
    line: usize,
    rest: []const u8,
};

const Style = enum {
    normal,
    bold,
    err,
    warn,
    note,
    gutter,
};

const Section = enum {
    err,
    warn,
    note,
};

/// Sanitizes untrusted single-line log text into a fixed buffer, escaping all
/// C0 control characters (including CR, LF, and ESC) and DEL as `\xNN`.
pub fn sanitizeInline(buf: []u8, text: []const u8) []const u8 {
    var out_len: usize = 0;
    const hex = "0123456789abcdef";
    for (text) |b| {
        if (b < 0x20 or b == 0x7f) {
            if (out_len + 4 > buf.len) break;
            buf[out_len] = '\\';
            buf[out_len + 1] = 'x';
            buf[out_len + 2] = hex[b >> 4];
            buf[out_len + 3] = hex[b & 0x0f];
            out_len += 4;
        } else {
            if (out_len + 1 > buf.len) break;
            buf[out_len] = b;
            out_len += 1;
        }
    }
    return buf[0..out_len];
}

/// Formats an LSX diagnostic, Lua error, or general message into canonical
/// plain-text Rust (`rustc`) diagnostic format.
pub fn formatPlain(allocator: Allocator, raw_message: []const u8, options: Options) (Allocator.Error || Io.Writer.Error)![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    const split = splitTraceback(raw_message);
    const body = std.mem.trimEnd(u8, split.body, "\r\n");

    var frames: std.ArrayList([]const u8) = .empty;
    defer frames.deinit(allocator);
    if (split.traceback) |tb| {
        var it = std.mem.splitScalar(u8, tb, '\n');
        while (it.next()) |raw_frame| {
            const frame = std.mem.trim(u8, raw_frame, " \t\r");
            if (frame.len > 0) try frames.append(allocator, frame);
        }
    }

    if (isRustDiagnostic(body)) {
        const gutter = detectGutter(body);
        const has_snippet = hasSnippetLines(body);
        var line_it = std.mem.splitScalar(u8, body, '\n');
        var first = true;
        var last_line: []const u8 = "";
        while (line_it.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (first and options.level == .warn and std.mem.startsWith(u8, line, "error: ")) {
                try w.writeAll("warning: ");
                try writeSanitizedLine(w, line["error: ".len..], false);
            } else {
                try writeSanitizedLine(w, line, true);
            }
            try w.writeByte('\n');
            last_line = line;
            first = false;
        }

        if (options.note != null or frames.items.len > 0) {
            if (has_snippet and !isEmptyGutterLine(last_line)) {
                try writeSpaces(w, gutter);
                try w.writeAll(" |\n");
            }
            try writeFooterNotes(w, gutter, &.{}, options.note, frames.items);
        }
        return out.toOwnedSlice();
    }

    var body_lines = std.mem.splitScalar(u8, body, '\n');
    const first_line = std.mem.trimEnd(u8, body_lines.next() orelse "", "\r");
    const extra_body = body_lines.rest();

    var loc: ?Location = parseLuaLocation(first_line);
    const title_first = if (loc) |l| l.rest else first_line;
    if (loc == null or isInternalLocation(loc.?.file)) {
        if (firstUserFrameLocation(frames.items)) |user_loc| {
            loc = user_loc;
        }
    }

    const display_title = if (title_first.len != 0) title_first else "unknown error";
    try w.print("{s}: ", .{options.level.asText()});
    try writeSanitizedLine(w, display_title, false);
    try w.writeByte('\n');

    var help_lines: std.ArrayList([]const u8) = .empty;
    defer help_lines.deinit(allocator);
    if (extra_body.len > 0) {
        var extra_it = std.mem.splitScalar(u8, extra_body, '\n');
        while (extra_it.next()) |raw_extra| {
            const extra = std.mem.trimEnd(u8, raw_extra, "\r");
            if (std.mem.startsWith(u8, extra, "help: ")) {
                try help_lines.append(allocator, extra["help: ".len..]);
            } else {
                try writeSanitizedLine(w, extra, true);
                try w.writeByte('\n');
            }
        }
    }

    var gutter: usize = 1;
    var has_snippet = false;

    if (loc) |l| {
        var line_buf: [max_source_line_len + 3]u8 = undefined;
        const source_line = if (options.source) |src|
            readSourceLine(&line_buf, src, l.file, l.line)
        else
            null;

        if (source_line) |src_line| {
            gutter = digitCount(l.line);
            has_snippet = true;

            try writeSpaces(w, gutter);
            try w.writeAll("--> ");
            try writeSanitizedLine(w, l.file, false);
            try w.print(":{d}\n", .{l.line});

            try writeSpaces(w, gutter);
            try w.writeAll(" |\n");

            try w.print("{d} | ", .{l.line});
            try writeSanitizedLine(w, src_line, true);
            try w.writeByte('\n');

            try writeSpaces(w, gutter);
            try w.writeAll(" | ");
            try writeLineUnderline(w, src_line);
            try w.writeByte('\n');
        } else {
            try w.writeAll(" --> ");
            try writeSanitizedLine(w, l.file, false);
            try w.print(":{d}\n", .{l.line});
        }
    }

    if (help_lines.items.len > 0 or options.note != null or frames.items.len > 0) {
        if (has_snippet) {
            try writeSpaces(w, gutter);
            try w.writeAll(" |\n");
        }
        try writeFooterNotes(w, gutter, help_lines.items, options.note, frames.items);
    }

    return out.toOwnedSlice();
}

/// Formats and writes a Rust-style diagnostic atomically to stderr using
/// Zig's synchronized stderr terminal (with automatic TTY / NO_COLOR support).
pub fn report(allocator: Allocator, raw_message: []const u8, options: Options) void {
    const formatted = formatPlain(allocator, raw_message, options) catch {
        var msg_buf: [256]u8 = undefined;
        const fallback = sanitizeInline(&msg_buf, raw_message);
        const io = std.Options.debug_io;
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        var buf: [256]u8 = undefined;
        const stderr = std.debug.lockStderr(&buf).terminal();
        defer std.debug.unlockStderr();
        stderr.writer.print("{s}: {s}\n", .{ options.level.asText(), fallback }) catch {};
        return;
    };
    defer allocator.free(formatted);
    writeStderr(formatted);
}

/// Writes a pre-formatted plain-text Rust diagnostic to stderr with terminal colors.
pub fn writeStderr(plain_diagnostic: []const u8) void {
    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    var buffer: [512]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();
    writeTerminal(stderr, plain_diagnostic) catch {};
    stderr.writer.writeByte('\n') catch {};
}

/// Renders a canonical plain-text Rust diagnostic to an `Io.Terminal`, applying
/// authentic `rustc`-style colors while neutralizing any stray control bytes.
pub fn writeTerminal(t: Io.Terminal, plain_diagnostic: []const u8) Io.Writer.Error!void {
    const trimmed = std.mem.trimEnd(u8, plain_diagnostic, "\r\n");
    if (trimmed.len == 0) return;

    var section: Section = .err;
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        try writeStyledLineTerminal(t, line, &section);
        try t.writer.writeByte('\n');
    }
}

/// Renders a canonical plain-text Rust diagnostic as HTML-escaped spans inside `<pre>`.
pub fn writeHtml(out: *Io.Writer, plain_diagnostic: []const u8) Io.Writer.Error!void {
    const trimmed = std.mem.trimEnd(u8, plain_diagnostic, "\r\n");
    if (trimmed.len == 0) return;

    var section: Section = .err;
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    var first = true;
    while (lines.next()) |raw_line| {
        if (!first) try out.writeByte('\n');
        first = false;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        try writeStyledLineHtml(out, line, &section);
    }
}

fn writeStyledLineTerminal(t: Io.Terminal, line: []const u8, section: *Section) Io.Writer.Error!void {
    const emitter = TerminalEmitter{ .t = t };
    try emitStyledLine(emitter, line, section);
}

fn writeStyledLineHtml(out: *Io.Writer, line: []const u8, section: *Section) Io.Writer.Error!void {
    const emitter = HtmlEmitter{ .out = out };
    try emitStyledLine(emitter, line, section);
}

const TerminalEmitter = struct {
    t: Io.Terminal,

    fn span(self: TerminalEmitter, style: Style, text: []const u8, allow_tab: bool) Io.Writer.Error!void {
        if (text.len == 0) return;
        applyTerminalStyle(self.t, style);
        try writeSanitizedLine(self.t.writer, text, allow_tab);
        if (style != .normal) self.t.setColor(.reset) catch {};
    }
};

const HtmlEmitter = struct {
    out: *Io.Writer,

    fn span(self: HtmlEmitter, style: Style, text: []const u8, allow_tab: bool) Io.Writer.Error!void {
        _ = allow_tab;
        if (text.len == 0) return;
        const class_name: ?[]const u8 = switch (style) {
            .normal => null,
            .bold => "d-bold",
            .err => "d-err",
            .warn => "d-warn",
            .note => "d-note",
            .gutter => "d-gutter",
        };
        if (class_name) |cls| {
            try self.out.print("<span class=\"{s}\">", .{cls});
            try writeHtmlEscaped(self.out, text);
            try self.out.writeAll("</span>");
        } else {
            try writeHtmlEscaped(self.out, text);
        }
    }
};

fn emitStyledLine(emitter: anytype, line: []const u8, section: *Section) Io.Writer.Error!void {
    if (std.mem.startsWith(u8, line, "error: ")) {
        section.* = .err;
        try emitter.span(.err, "error", false);
        try emitter.span(.bold, line["error".len..], false);
        return;
    }
    if (std.mem.startsWith(u8, line, "warning: ")) {
        section.* = .warn;
        try emitter.span(.warn, "warning", false);
        try emitter.span(.bold, line["warning".len..], false);
        return;
    }
    if (std.mem.startsWith(u8, line, "note: ")) {
        section.* = .note;
        try emitter.span(.note, "note", false);
        try emitter.span(.bold, line["note".len..], false);
        return;
    }
    if (std.mem.startsWith(u8, line, "help: ")) {
        section.* = .note;
        try emitter.span(.note, "help", false);
        try emitter.span(.bold, line["help".len..], false);
        return;
    }

    const lead_spaces = countLeadingSpaces(line);
    const after_spaces = line[lead_spaces..];

    if (std.mem.startsWith(u8, after_spaces, "--> ")) {
        const arrow_end = lead_spaces + 3;
        try emitter.span(.gutter, line[0..arrow_end], false);
        try emitter.span(.normal, line[arrow_end..], false);
        return;
    }

    if (std.mem.startsWith(u8, after_spaces, "= note: ") or std.mem.startsWith(u8, after_spaces, "= help: ")) {
        const eq_end = lead_spaces + 1;
        const label_end = eq_end + 5; // " note" or " help"
        try emitter.span(.gutter, line[0..eq_end], false);
        try emitter.span(.bold, line[eq_end..label_end], false);
        try emitter.span(.normal, line[label_end..], false);
        return;
    }

    if (std.mem.eql(u8, after_spaces, "|")) {
        try emitter.span(.gutter, line, false);
        return;
    }

    // Source line: `<spaces><digits> | ...`
    var digit_end = lead_spaces;
    while (digit_end < line.len and std.ascii.isDigit(line[digit_end])) : (digit_end += 1) {}
    if (digit_end > lead_spaces and digit_end + 2 <= line.len and std.mem.eql(u8, line[digit_end .. digit_end + 2], " |")) {
        const pipe_end = digit_end + 2;
        if (pipe_end == line.len or line[pipe_end] == ' ') {
            try emitter.span(.gutter, line[0..pipe_end], false);
            try emitter.span(.normal, line[pipe_end..], true);
            return;
        }
    }

    // Underline line: `<spaces>| <ws><^^^ or --->[ <label>]`
    if (std.mem.startsWith(u8, after_spaces, "| ")) {
        const pipe_end = lead_spaces + 1;
        const after_pipe = line[pipe_end..];
        var ws_end: usize = 0;
        while (ws_end < after_pipe.len and (after_pipe[ws_end] == ' ' or after_pipe[ws_end] == '\t')) : (ws_end += 1) {}
        if (ws_end < after_pipe.len and (after_pipe[ws_end] == '^' or after_pipe[ws_end] == '-')) {
            const underline_style: Style = switch (section.*) {
                .err => .err,
                .warn => .warn,
                .note => .gutter,
            };
            try emitter.span(.gutter, line[0..pipe_end], false);
            try emitter.span(.normal, after_pipe[0..ws_end], true);
            try emitter.span(underline_style, after_pipe[ws_end..], false);
            return;
        }
    }

    try emitter.span(.normal, line, true);
}

fn applyTerminalStyle(t: Io.Terminal, style: Style) void {
    if (t.mode == .no_color or style == .normal) return;
    if (builtin.os.tag == .windows and t.mode == .windows_api) {
        const color: Io.Terminal.Color = switch (style) {
            .normal => return,
            .bold => .bright_white,
            .err => .bright_red,
            .warn => .bright_yellow,
            .note => .bright_cyan,
            .gutter => .bright_blue,
        };
        t.setColor(color) catch {};
        return;
    }

    switch (style) {
        .normal => {},
        .bold => t.setColor(.bold) catch {},
        .err => {
            t.setColor(.red) catch {};
            t.setColor(.bold) catch {};
        },
        .warn => {
            t.setColor(.yellow) catch {};
            t.setColor(.bold) catch {};
        },
        .note => {
            t.setColor(.cyan) catch {};
            t.setColor(.bold) catch {};
        },
        .gutter => {
            t.setColor(.blue) catch {};
            t.setColor(.bold) catch {};
        },
    }
}

fn writeFooterNotes(
    w: *Io.Writer,
    gutter: usize,
    helps: []const []const u8,
    note: ?[]const u8,
    frames: []const []const u8,
) Io.Writer.Error!void {
    for (helps) |help| {
        try writeSpaces(w, gutter);
        try w.writeAll(" = help: ");
        try writeSanitizedLine(w, help, false);
        try w.writeByte('\n');
    }
    if (note) |n| {
        try writeSpaces(w, gutter);
        try w.writeAll(" = note: ");
        try writeSanitizedLine(w, n, false);
        try w.writeByte('\n');
    }
    if (frames.len > 0) {
        try writeSpaces(w, gutter);
        try w.writeAll(" = note: stack traceback:\n");
        for (frames) |frame| {
            try writeSpaces(w, gutter + 9);
            try writeSanitizedLine(w, frame, false);
            try w.writeByte('\n');
        }
    }
}

fn writeLineUnderline(w: *Io.Writer, src_line: []const u8) Io.Writer.Error!void {
    var first_non_ws: usize = 0;
    while (first_non_ws < src_line.len and (src_line[first_non_ws] == ' ' or src_line[first_non_ws] == '\t')) : (first_non_ws += 1) {
        try w.writeByte(src_line[first_non_ws]);
    }
    var last_non_ws = src_line.len;
    while (last_non_ws > first_non_ws and (src_line[last_non_ws - 1] == ' ' or src_line[last_non_ws - 1] == '\t')) : (last_non_ws -= 1) {}
    const span = if (last_non_ws > first_non_ws) last_non_ws - first_non_ws else 1;
    for (0..span) |_| try w.writeByte('^');
}

fn writeSanitizedLine(w: *Io.Writer, text: []const u8, allow_tab: bool) Io.Writer.Error!void {
    const hex = "0123456789abcdef";
    var start: usize = 0;
    for (text, 0..) |b, i| {
        if ((b < 0x20 and !(allow_tab and b == '\t')) or b == 0x7f) {
            if (i > start) try w.writeAll(text[start..i]);
            try w.writeAll(&.{ '\\', 'x', hex[b >> 4], hex[b & 0x0f] });
            start = i + 1;
        }
    }
    if (start < text.len) try w.writeAll(text[start..]);
}

pub fn writeHtmlEscaped(out: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    var start: usize = 0;
    for (text, 0..) |byte, index| {
        const entity = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue,
        };
        try out.writeAll(text[start..index]);
        try out.writeAll(entity);
        start = index + 1;
    }
    try out.writeAll(text[start..]);
}

fn splitTraceback(raw: []const u8) struct { body: []const u8, traceback: ?[]const u8 } {
    if (std.mem.indexOf(u8, raw, "\nstack traceback:")) |idx| {
        const rest = raw[idx + "\nstack traceback:".len ..];
        return .{
            .body = raw[0..idx],
            .traceback = std.mem.trimStart(u8, rest, "\r\n"),
        };
    }
    return .{ .body = raw, .traceback = null };
}

fn isRustDiagnostic(body: []const u8) bool {
    return std.mem.startsWith(u8, body, "error: ") or
        std.mem.startsWith(u8, body, "warning: ");
}

fn detectGutter(body: []const u8) usize {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const spaces = countLeadingSpaces(line);
        const rest = line[spaces..];
        if (std.mem.startsWith(u8, rest, "--> ")) return @max(spaces, 1);
        if (std.mem.eql(u8, rest, "|") and spaces > 0) return @max(spaces - 1, 1);
    }
    return 1;
}

fn hasSnippetLines(body: []const u8) bool {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const spaces = countLeadingSpaces(line);
        const rest = line[spaces..];
        if (std.mem.eql(u8, rest, "|") or std.mem.startsWith(u8, rest, "| ")) return true;
    }
    return false;
}

fn isEmptyGutterLine(line: []const u8) bool {
    const spaces = countLeadingSpaces(line);
    return std.mem.eql(u8, line[spaces..], "|");
}

fn parseLuaLocation(line: []const u8) ?Location {
    if (line.len < 4) return null;
    var i: usize = 1;
    while (i < line.len) : (i += 1) {
        if (line[i] != ':') continue;
        // Stop if we hit ": " before finding a numeric line segment.
        if (i + 1 < line.len and line[i + 1] == ' ') return null;

        var d = i + 1;
        while (d < line.len and std.ascii.isDigit(line[d])) : (d += 1) {}
        if (d > i + 1 and d < line.len and line[d] == ':') {
            const line_num = std.fmt.parseInt(usize, line[i + 1 .. d], 10) catch continue;
            if (line_num == 0) continue;
            const file = line[0..i];
            if (file.len == 0) continue;
            var rest = line[d + 1 ..];
            if (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
            return .{ .file = file, .line = line_num, .rest = rest };
        }
    }
    return null;
}

fn isInternalLocation(file: []const u8) bool {
    return std.mem.eql(u8, file, "[C]") or
        std.mem.eql(u8, file, "twig.lua") or
        std.mem.eql(u8, file, "@twig.lua") or
        std.mem.startsWith(u8, file, "twig/") or
        std.mem.startsWith(u8, file, "@twig/");
}

fn firstUserFrameLocation(frames: []const []const u8) ?Location {
    for (frames) |frame| {
        const loc = parseLuaLocation(frame) orelse continue;
        if (isInternalLocation(loc.file)) continue;
        return loc;
    }
    return null;
}

fn toSafeRelativePath(site_path: []const u8, raw_file: []const u8) ?[]const u8 {
    var file = raw_file;
    if (std.mem.startsWith(u8, file, "@")) file = file[1..];
    if (file.len == 0) return null;

    var site = site_path;
    while (site.len > 1 and site[site.len - 1] == '/') site = site[0 .. site.len - 1];

    var rel: []const u8 = file;
    if (std.mem.eql(u8, site, ".")) {
        if (std.mem.startsWith(u8, rel, "./")) rel = rel[2..];
    } else if (std.mem.startsWith(u8, rel, site) and rel.len > site.len and rel[site.len] == '/') {
        rel = rel[site.len + 1 ..];
    } else if (std.mem.startsWith(u8, site, "./")) {
        const trimmed_site = site[2..];
        if (std.mem.startsWith(u8, rel, trimmed_site) and rel.len > trimmed_site.len and rel[trimmed_site.len] == '/') {
            rel = rel[trimmed_site.len + 1 ..];
        }
    }

    if (rel.len == 0 or !stdlib.isSafeRelativePath(rel)) return null;
    return rel;
}

fn readSourceLine(out_buf: []u8, lookup: SourceLookup, raw_file: []const u8, target_line: usize) ?[]const u8 {
    if (target_line == 0) return null;
    const rel = toSafeRelativePath(lookup.site_path, raw_file) orelse return null;
    const file = stdlib.openSafeSiteFile(lookup.io, lookup.site_path, rel) catch return null;
    defer file.close(lookup.io);

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(lookup.io, &read_buf);

    var current_line: usize = 1;
    var total_read: usize = 0;
    var out_len: usize = 0;
    var truncated = false;
    var saw_target = (target_line == 1);
    var saw_any_byte_on_target = false;

    while (total_read < max_source_scan_bytes) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return null,
        };
        const take = @min(chunk.len, max_source_scan_bytes - total_read);
        const bytes = chunk[0..take];

        for (bytes) |b| {
            if (current_line == target_line) {
                saw_target = true;
                if (b == '\n') {
                    if (out_len > 0 and out_buf[out_len - 1] == '\r') out_len -= 1;
                    if (truncated and out_len + 3 <= out_buf.len) {
                        @memcpy(out_buf[out_len .. out_len + 3], "...");
                        out_len += 3;
                    }
                    return out_buf[0..out_len];
                }
                saw_any_byte_on_target = true;
                if (out_len < max_source_line_len and out_len < out_buf.len) {
                    out_buf[out_len] = b;
                    out_len += 1;
                } else {
                    truncated = true;
                }
            } else if (b == '\n') {
                current_line += 1;
                if (current_line == target_line) saw_target = true;
            }
        }

        reader.interface.toss(take);
        total_read += take;
    }

    if (saw_target and saw_any_byte_on_target) {
        if (out_len > 0 and out_buf[out_len - 1] == '\r') out_len -= 1;
        if (truncated and out_len + 3 <= out_buf.len) {
            @memcpy(out_buf[out_len .. out_len + 3], "...");
            out_len += 3;
        }
        return out_buf[0..out_len];
    }
    return null;
}

fn countLeadingSpaces(line: []const u8) usize {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') : (i += 1) {}
    return i;
}

fn digitCount(n: usize) usize {
    var v = n;
    var digits: usize = 1;
    while (v >= 10) : (v /= 10) digits += 1;
    return digits;
}

fn writeSpaces(w: *Io.Writer, count: usize) Io.Writer.Error!void {
    for (0..count) |_| try w.writeByte(' ');
}

test "preserves multi-line LSX diagnostics and appends request note with alignment" {
    const lsx_err =
        \\error: mismatched closing tag `</head>`, expected `</meta>`
        \\ --> ./templates/index.lsx:8:1
        \\  |
        \\8 | </head>
        \\  | ^^^^^^^ expected `</meta>`
        \\  |
        \\note: opening `<meta>` starts here
        \\ --> ./templates/index.lsx:6:1
        \\  |
        \\6 | <meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\  | ^^^^^^
        \\
    ;

    const plain = try formatPlain(std.testing.allocator, lsx_err, .{
        .level = .err,
        .note = "while handling `GET /`",
    });
    defer std.testing.allocator.free(plain);

    const expected =
        \\error: mismatched closing tag `</head>`, expected `</meta>`
        \\ --> ./templates/index.lsx:8:1
        \\  |
        \\8 | </head>
        \\  | ^^^^^^^ expected `</meta>`
        \\  |
        \\note: opening `<meta>` starts here
        \\ --> ./templates/index.lsx:6:1
        \\  |
        \\6 | <meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\  | ^^^^^^
        \\  |
        \\  = note: while handling `GET /`
        \\
    ;
    try std.testing.expectEqualStrings(expected, plain);
}

test "formats Lua runtime errors with source snippets, carets, and traceback notes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "main.lua",
        .data =
        \\twig.get("/", function(req)
        \\    local user = nil
        \\    return user.name
        \\end)
        \\
        ,
    });

    const site_path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer std.testing.allocator.free(site_path);

    const raw = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/main.lua:3: attempt to index a nil value (local 'user')\nstack traceback:\n\t{s}/main.lua:3: in function <{s}/main.lua:1>",
        .{ site_path, site_path, site_path },
    );
    defer std.testing.allocator.free(raw);

    const plain = try formatPlain(std.testing.allocator, raw, .{
        .level = .err,
        .note = "while handling `GET /`",
        .source = .{ .io = io, .site_path = site_path },
    });
    defer std.testing.allocator.free(plain);

    try std.testing.expect(std.mem.indexOf(u8, plain, "error: attempt to index a nil value (local 'user')\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "3 |     return user.name\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "  |     ^^^^^^^^^^^^^^^^\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "  = note: while handling `GET /`\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "  = note: stack traceback:\n") != null);
}

test "refuses to read source snippets outside the site directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const site_path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer std.testing.allocator.free(site_path);

    const plain = try formatPlain(std.testing.allocator, "/etc/passwd:1: boom", .{
        .level = .err,
        .source = .{ .io = io, .site_path = site_path },
    });
    defer std.testing.allocator.free(plain);

    try std.testing.expectEqualStrings(
        "error: boom\n --> /etc/passwd:1\n",
        plain,
    );
}

test "colors Rust diagnostics for ANSI terminals and neutralizes injected escape codes" {
    const lsx_err =
        \\error: bad tag
        \\ --> ./templates/index.lsx:2:1
        \\  |
        \\2 | </head>
        \\  | ^^^^^^^ expected `</div>`
        \\  |
        \\note: opening starts here
        \\ --> ./templates/index.lsx:1:1
        \\  |
        \\1 | <div>
        \\  | ^^^^^
        \\  |
        \\  = note: while handling `GET /ok\x1b[31m\x0afake`
        \\
    ;

    var color_buf: [2048]u8 = undefined;
    var color_writer = Io.Writer.fixed(&color_buf);
    try writeTerminal(.{ .writer = &color_writer, .mode = .escape_codes }, lsx_err);
    const colored = color_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, colored, "\x1b[31m\x1b[1merror\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, "\x1b[34m\x1b[1m -->\x1b[0m ./templates/index.lsx:2:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, "\x1b[36m\x1b[1mnote\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored, "\x1b[34m\x1b[1m^^^^^\x1b[0m") != null);

    // Ensure raw control sequences in user input are escaped in no_color mode too.
    const malicious = try formatPlain(std.testing.allocator, "bad\x1b[31m\rinput", .{
        .level = .err,
        .note = "while handling `GET /ok\x1b[31m\r\nfake`",
    });
    defer std.testing.allocator.free(malicious);

    var plain_buf: [1024]u8 = undefined;
    var plain_writer = Io.Writer.fixed(&plain_buf);
    try writeTerminal(.{ .writer = &plain_writer, .mode = .no_color }, malicious);
    const plain_out = plain_writer.buffered();
    try std.testing.expect(std.mem.indexOfScalar(u8, plain_out, 0x1b) == null);
    try std.testing.expect(std.mem.indexOf(u8, plain_out, "\\x1b[31m\\x0dinput") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_out, "\\x1b[31m\\x0d\\x0afake") != null);
}

test "writeHtml escapes HTML while highlighting Rust diagnostic tokens" {
    const plain =
        \\error: mismatched `</head>`
        \\ --> ./templates/index.lsx:8:1
        \\  |
        \\8 | </head>
        \\  | ^^^^^^^ expected `</meta>`
        \\
    ;
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try writeHtml(&out, plain);
    const html = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html, "<span class=\"d-err\">error</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<span class=\"d-gutter\"> --&gt;</span> ./templates/index.lsx:8:1") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "&lt;/head&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "</head>") == null);
}

test "blames first user frame when Lua error originates in internal twig helper and renders help footer" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "templates");
    try tmp.dir.writeFile(io, .{
        .sub_path = "templates/instructor.lsx",
        .data =
        \\local twig = require("twig")
        \\return <a href={twig.url_for("index")}>Start</a>
        \\
        ,
    });

    const site_path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer std.testing.allocator.free(site_path);

    const raw = try std.fmt.allocPrint(
        std.testing.allocator,
        "twig/web.lua:33: unknown route name `index`\nhelp: registered route names: `home`\nstack traceback:\n\t[C]: in upvalue 'pattern_for'\n\ttwig/web.lua:33: in field 'url_for'\n\t{s}/templates/instructor.lsx:2: in function <{s}/templates/instructor.lsx:1>",
        .{ site_path, site_path },
    );
    defer std.testing.allocator.free(raw);

    const plain = try formatPlain(std.testing.allocator, raw, .{
        .level = .err,
        .note = "while handling `GET /instructor`",
        .source = .{ .io = io, .site_path = site_path },
    });
    defer std.testing.allocator.free(plain);

    try std.testing.expect(std.mem.indexOf(u8, plain, "error: unknown route name `index`\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "--> ") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "templates/instructor.lsx:2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "2 | return <a href={twig.url_for(\"index\")}>Start</a>\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "  = help: registered route names: `home`\n") != null);
}
