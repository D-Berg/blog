const std = @import("std");
const Io = std.Io;
const log = std.log.scoped(.server);

pub const live_reload_script =
    "<script>(()=>{let r;const e=new EventSource(\"/_twig/reload\");" ++
    "e.onmessage=m=>{if(r!==undefined&&r!==m.data)location.reload();r=m.data};" ++
    "e.addEventListener(\"reload\",()=>location.reload())})();</script>";

pub fn respond(
    req: *std.http.Server.Request,
    path: []const u8,
    gpa: std.mem.Allocator,
    debug: bool,
    message: []const u8,
) !void {
    var safe_path_buf: [256]u8 = undefined;
    var safe_msg_buf: [512]u8 = undefined;
    log.err("{t} {s} failed: {s}", .{
        req.head.method,
        sanitizeLogText(&safe_path_buf, path),
        sanitizeLogText(&safe_msg_buf, message),
    });

    var html: Io.Writer.Allocating = .init(gpa);
    defer html.deinit();
    const body = if (debug) debug_body: {
        writeDebugPage(&html.writer, @tagName(req.head.method), path, message, true) catch break :debug_body generic_page;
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
        \\:root { color-scheme: light dark; font: 1rem/1.55 system-ui, sans-serif; }
        \\body { margin: 0; border-top: .4rem solid #b74636; }
        \\main { width: min(100% - 2rem, 62rem); margin: 3rem auto; }
        \\h1 { font-size: clamp(1.8rem, 5vw, 3rem); line-height: 1.1; }
        \\code, pre { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; overflow-wrap: anywhere; }
        \\pre { white-space: pre-wrap; padding: 1.1rem 1.25rem; border: 1px solid GrayText; border-radius: .4rem; line-height: 1.45; }
        \\.hint { color: GrayText; font-size: .9rem; }
        \\</style>
        \\</head>
        \\<body><main>
        \\<h1>500 Internal Server Error</h1>
        \\<p><code>
    );
    try writeEscaped(out, method);
    try out.writeAll(" ");
    try writeEscaped(out, path);
    try out.writeAll("</code></p><pre>");
    try writeEscaped(out, message);
    try out.writeAll("</pre>");
    if (live_reload) {
        try out.writeAll("<p class=\"hint\">Page reloads automatically on save.</p>");
        try out.writeAll(live_reload_script);
    }
    try out.writeAll("</main></body></html>\n");
}

fn writeEscaped(out: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    var start: usize = 0;
    for (text, 0..) |byte, index| {
        const entity = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            else => continue,
        };
        try out.writeAll(text[start..index]);
        try out.writeAll(entity);
        start = index + 1;
    }
    try out.writeAll(text[start..]);
}

pub fn sanitizeLogText(buf: []u8, text: []const u8) []const u8 {
    var out_len: usize = 0;
    for (text) |b| {
        if (b < 0x20 or b == 0x7f) {
            if (out_len + 4 > buf.len) break;
            const hex = "0123456789abcdef";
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

test "the development error page escapes paths and Lua errors" {
    var buffer: [4096]u8 = undefined;
    var out = Io.Writer.fixed(&buffer);
    try writeDebugPage(&out, "GET", "/<example>&", "unexpected <script> &\nstack traceback:", true);
    const page = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, page, "GET /&lt;example&gt;&amp;") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "unexpected &lt;script&gt; &amp;\nstack traceback:") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "/_twig/reload") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "<script> &") == null);

    var log_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "/ok\\x1b[31m\\x0d\\x0afake",
        sanitizeLogText(&log_buf, "/ok\x1b[31m\r\nfake"),
    );
}
