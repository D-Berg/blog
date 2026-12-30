const std = @import("std");
const Io = std.Io;
const diagnostic = @import("diagnostic.zig");

pub const live_reload_script =
    "<script>(()=>{let r;const e=new EventSource(\"/_twig/reload\");" ++
    "e.onmessage=m=>{if(r!==undefined&&r!==m.data)location.reload();r=m.data};" ++
    "e.addEventListener(\"reload\",()=>location.reload())})();</script>";

pub fn formatRequestNote(buf: []u8, method: std.http.Method, path: []const u8) []const u8 {
    var safe_path_buf: [256]u8 = undefined;
    const safe_path = sanitizeLogText(&safe_path_buf, path);
    return std.fmt.bufPrint(buf, "while handling `{t} {s}`", .{ method, safe_path }) catch "while handling request";
}

pub fn logRequestError(
    io: Io,
    gpa: std.mem.Allocator,
    site_path: []const u8,
    method: std.http.Method,
    path: []const u8,
    message: []const u8,
) void {
    var note_buf: [320]u8 = undefined;
    const note = formatRequestNote(&note_buf, method, path);
    diagnostic.report(gpa, message, .{
        .level = .err,
        .note = note,
        .source = .{ .io = io, .site_path = site_path },
    });
}

pub fn respond(
    io: Io,
    req: *std.http.Server.Request,
    path: []const u8,
    site_path: []const u8,
    gpa: std.mem.Allocator,
    debug: bool,
    message: []const u8,
) !void {
    var note_buf: [320]u8 = undefined;
    const note = formatRequestNote(&note_buf, req.head.method, path);

    const formatted = diagnostic.formatPlain(gpa, message, .{
        .level = .err,
        .note = note,
        .source = .{ .io = io, .site_path = site_path },
    }) catch null;
    defer if (formatted) |f| gpa.free(f);

    if (formatted) |f| {
        diagnostic.writeStderr(f);
    } else {
        diagnostic.report(gpa, message, .{
            .level = .err,
            .note = note,
            .source = .{ .io = io, .site_path = site_path },
        });
    }

    var html: Io.Writer.Allocating = .init(gpa);
    defer html.deinit();
    const body = if (debug) debug_body: {
        writeDebugPage(&html.writer, @tagName(req.head.method), path, formatted orelse message, true) catch break :debug_body generic_page;
        break :debug_body html.written();
    } else generic_page;

    try req.respond(body, .{
        .status = .internal_server_error,
        .extra_headers = &.{
            .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
            .{ .name = "Cache-Control", .value = "no-store" },
        },
    });
}

fn writeDebugPage(
    out: *Io.Writer,
    method: []const u8,
    path: []const u8,
    message: []const u8,
    live_reload: bool,
) Io.Writer.Error!void {
    try out.writeAll(
        \\<!doctype html>
        \\<html lang="en">
        \\<head>
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width, initial-scale=1">
        \\<title>500 Internal Server Error</title>
        \\<style>
        \\:root { color-scheme: light dark; font: 1rem/1.55 system-ui, sans-serif; --d-err: #c92a2a; --d-warn: #b45309; --d-note: #0e7490; --d-gutter: #1d4ed8; }
        \\@media (prefers-color-scheme: dark) { :root { --d-err: #ff6b6b; --d-warn: #fbbf24; --d-note: #22d3ee; --d-gutter: #60a5fa; } }
        \\body { margin: 0; border-top: .4rem solid var(--d-err); }
        \\main { width: min(100% - 2rem, 62rem); margin: 3rem auto; }
        \\h1 { font-size: clamp(1.8rem, 5vw, 3rem); line-height: 1.1; }
        \\code, pre { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; overflow-wrap: anywhere; }
        \\pre { white-space: pre-wrap; padding: 1.1rem 1.25rem; border: 1px solid GrayText; border-radius: .4rem; line-height: 1.45; }
        \\.d-err { color: var(--d-err); font-weight: 700; }
        \\.d-warn { color: var(--d-warn); font-weight: 700; }
        \\.d-note { color: var(--d-note); font-weight: 700; }
        \\.d-gutter { color: var(--d-gutter); font-weight: 700; }
        \\.d-bold { font-weight: 700; }
        \\.hint { color: GrayText; font-size: .9rem; }
        \\</style>
        \\</head>
        \\<body><main>
        \\<h1>500 Internal Server Error</h1>
        \\<p><code>
    );
    try diagnostic.writeHtmlEscaped(out, method);
    try out.writeAll(" ");
    try diagnostic.writeHtmlEscaped(out, path);
    try out.writeAll("</code></p><pre>");
    try diagnostic.writeHtml(out, message);
    try out.writeAll("</pre>");
    if (live_reload) {
        try out.writeAll("<p class=\"hint\">Page reloads automatically on save.</p>");
        try out.writeAll(live_reload_script);
    }
    try out.writeAll("</main></body></html>\n");
}

pub fn sanitizeLogText(buf: []u8, text: []const u8) []const u8 {
    return diagnostic.sanitizeInline(buf, text);
}

const generic_page =
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>500 Internal Server Error</title>
    \\</head>
    \\<body><h1>500 Internal Server Error</h1><p>The server could not complete this request.</p></body>
    \\</html>
;

test "the development error page escapes paths and formats Rust diagnostics" {
    var buffer: [4096]u8 = undefined;
    var out = Io.Writer.fixed(&buffer);
    const formatted = try diagnostic.formatPlain(
        std.testing.allocator,
        "unexpected <script> &\nstack traceback:\n\t./main.lua:3: in function <./main.lua:1>",
        .{ .level = .err },
    );
    defer std.testing.allocator.free(formatted);

    try writeDebugPage(&out, "GET", "/<example>&", formatted, true);
    const page = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, page, "GET /&lt;example&gt;&amp;") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "<span class=\"d-err\">error</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "unexpected &lt;script&gt; &amp;") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "/_twig/reload") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "<script> &") == null);

    var log_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "/ok\\x1b[31m\\x0d\\x0afake",
        sanitizeLogText(&log_buf, "/ok\x1b[31m\r\nfake"),
    );
}
