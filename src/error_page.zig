const std = @import("std");
const Io = std.Io;
const log = std.log.scoped(.server);

pub fn respond(
    req: *std.http.Server.Request,
    path: []const u8,
    gpa: std.mem.Allocator,
    debug: bool,
    message: []const u8,
) !void {
    log.err("{t} {s} failed: {s}", .{ req.head.method, path, message });

    var html: Io.Writer.Allocating = .init(gpa);
    defer html.deinit();
    const body = if (debug) debug_body: {
        writeDebugPage(&html.writer, @tagName(req.head.method), path, message) catch break :debug_body generic_page;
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

fn writeDebugPage(out: *Io.Writer, method: []const u8, path: []const u8, message: []const u8) Io.Writer.Error!void {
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
        \\main { width: min(100% - 2rem, 58rem); margin: 3rem auto; }
        \\h1 { font-size: clamp(1.8rem, 5vw, 3rem); line-height: 1.1; }
        \\code, pre { overflow-wrap: anywhere; }
        \\pre { white-space: pre-wrap; padding: 1rem; border: 1px solid GrayText; border-radius: .4rem; }
        \\</style>
        \\</head>
        \\<body><main>
        \\<p>Twig development server</p>
        \\<h1>500 Internal Server Error</h1>
        \\<p><code>
    );
    try writeEscaped(out, method);
    try out.writeAll(" ");
    try writeEscaped(out, path);
    try out.writeAll("</code></p><h2>Lua error</h2><pre>");
    try writeEscaped(out, message);
    try out.writeAll("</pre></main></body></html>\n");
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
    var buffer: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buffer);
    try writeDebugPage(&out, "GET", "/<example>&", "unexpected <script> &\nstack traceback:");
    const page = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, page, "GET /&lt;example&gt;&amp;") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "unexpected &lt;script&gt; &amp;\nstack traceback:") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "<script>") == null);
}
