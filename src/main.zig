const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const builtin = @import("builtin");

const zalloc = @import("zalloc");

const Cache = @import("Cache.zig");
const files = @import("files.zig");
const http = @import("http.zig");

const log = std.log.scoped(.server);
var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
const PUBLIC_DIR = "public";

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .Debug => .debug,
        else => .info,
    },
};

const ADDRESS = "0.0.0.0";
const PORT = 6969;

const Context = struct {
    gpa: Allocator,
    cache: *Cache,
    io: Io,
};

pub fn main() !void {
    const gpa, const is_debug = gpa: {
        break :gpa switch (builtin.mode) {
            .Debug, .ReleaseSafe => .{ debug_allocator.allocator(), true },
            .ReleaseFast, .ReleaseSmall => .{ std.heap.smp_allocator, false },
        };
    };
    defer log.info("All resources shut down, goodbye", .{});
    defer if (is_debug) {
        const check = debug_allocator.deinit();
        if (check == .leak) {
            log.err("leaked memory", .{});
        } else {
            log.info("no leaks", .{});
        }
    };

    var cache: Cache = .empty;
    defer cache.deinit(gpa);

    var threaded_io: Io.Threaded = .init(gpa);
    defer threaded_io.deinit();

    const io = threaded_io.io();

    var server: http.Server(Context) = .init(Context{
        .cache = &cache,
        .gpa = gpa,
        .io = io,
    });
    defer server.deinit(gpa);

    // set allocator for c libs
    zalloc.allocator = gpa;

    // call our shutdown function (below) when
    // SIGINT or SIGTERM are received
    // std.posix.sigaction(std.posix.SIG.INT, &.{
    //     .handler = .{ .handler = shutdown },
    //     .mask = std.posix.empty_sigset,
    //     .flags = 0,
    // }, null);
    // std.posix.sigaction(std.posix.SIG.TERM, &.{
    //     .handler = .{ .handler = shutdown },
    //     .mask = std.posix.empty_sigset,
    //     .flags = 0,
    // }, null);

    {
        var timer = try std.time.Timer.start();
        try cache.addDirectory(io, gpa, PUBLIC_DIR);

        const elapsed = timer.read();
        log.info("cache took {} ms to generate", .{elapsed / std.time.ns_per_ms});
    }

    var cache_it = cache.entries.iterator();
    while (cache_it.next()) |entry| {
        log.debug("cache contain: {s}", .{entry.key_ptr.*});
    }

    // We pass a "void" handler. This is the simplest, but limits what we can do
    // The last parameter is an instance of our handler. Since we have
    // a void handler, we pass a void value: i.e. {}.

    // Register routes. The last parameter is a Route Config. For these basic
    // examples, we aren't using it.
    // Other support methods: post, put, delete, head, trace, options and all
    try server.router.get(gpa, "/*", index);

    // Starts the server, this is blocking.
    try server.listen(io, gpa, ADDRESS, PORT);

    std.debug.print("main closed\n", .{});
}

fn index(arena: Allocator, req: *std.http.Server.Request, ctx: *Context) !void {
    _ = arena;
    const cache = ctx.cache;
    const gpa = ctx.gpa;
    const io = ctx.io;

    var update_future = io.async(Cache.update, .{ cache, io, gpa, PUBLIC_DIR });
    defer update_future.cancel(io) catch {};

    var log_client_future = io.async(logClient, .{req});
    defer log_client_future.cancel(io);

    try update_future.await(io);
    log_client_future.await(io);

    const path = req.head.target;

    if (std.mem.eql(u8, path, "/")) {
        try req.respond(cache.get("index").?.content, .{});
    } else if (std.mem.eql(u8, path, "/style.css")) {
        // res.content = files.STYLE;
        // res.content_type = .@"text/css";
        try req.respond(files.STYLE, .{});
    } else if (std.mem.eql(u8, path, "/favicon.ico")) {
        // res.content = files.FAVICON;
        // res.content_type = .@"image/x-icon";
        try req.respond(files.STYLE, .{});
    } else if (cache.get(path)) |file| {
        // log.debug("found file for path {s}", .{path});
        try req.respond(file.content, .{});
    } else {
        try req.respond(files.NOT_FOUND, .{});
    }
}

/// Logs the client ip and port forwarded by caddy
fn logClient(req: *std.http.Server.Request) void {
    var h_it = req.iterateHeaders();
    while (h_it.next()) |header| {
        if (std.mem.eql(u8, "x-forwarded-for", header.name)) {
            const caddy_origin = header.value;
            log.info("requested from: {s}", .{caddy_origin});
        }
    }
}

test "all" {
    std.testing.refAllDeclsRecursive(@This());
}
