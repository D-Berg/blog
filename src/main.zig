const std = @import("std");
const log = std.log.scoped(.@"server");
const httpz = @import("httpz");
const Allocator = std.mem.Allocator;

const path = "public/index.html";
const greeting = @embedFile(path);
const lorem = @embedFile("public/lorem.html");
const css = @embedFile("public/styles.css");

const builtin = @import("builtin");

const ADDRESS = switch (builtin.mode) {
    .Debug => "127.0.0.1", // Localhost
    else  => "0.0.0.0"
};

const PORT = switch (builtin.mode) {
    .Debug => 8000,
    else => 80
};

var server_instance: ?*httpz.Server(void) = null;

pub fn main() !void {

    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const allocator = gpa.allocator();

    // We pass a "void" handler. This is the simplest, but limits what we can do
    // The last parameter is an instance of our handler. Since we have
    // a void handler, we pass a void value: i.e. {}.
    var server = try httpz.Server(void).init(allocator, .{
        .address = ADDRESS,
        .port = 8000,
        .workers = .{ .count = 8 },
    }, {});
    defer server.deinit();

    // ensures a clean shutdown, finishing off any existing requests
    // see 09_shutdown.zig for how to to break server.listen with an interrupt
    defer server.stop();

    var router = server.router(.{});

    // Register routes. The last parameter is a Route Config. For these basic
    // examples, we aren't using it.
    // Other support methods: post, put, delete, head, trace, options and all
    router.get("/", index, .{});
    router.get("/text", text, .{});
    router.get("/styles.css", style, .{});

    std.debug.print("listening http://{s}:{d}/\n", .{ADDRESS, PORT});

    // Starts the server, this is blocking.
    server_instance = &server;
    try server.listen();


}

fn index(_: *httpz.Request, res: *httpz.Response) !void {
    log.debug("requested index", .{});
    res.body = greeting;
}


fn style(_: *httpz.Request, res: *httpz.Response) !void {
    log.debug("requested stylesheet", .{});
    res.content_type = .CSS;
    res.body = css;
}

fn text(_: *httpz.Request, res: *httpz.Response) !void {
    res.body = lorem;
}
