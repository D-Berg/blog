const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const builtin = @import("builtin");
const build_options = @import("build_options");

const zalloc = @import("zalloc");

const Cache = @import("Cache.zig");
const files = @import("files.zig");
const http = @import("http.zig");

const log = @import("log.zig").scoped(.server);
var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
const PUBLIC_DIR = "public";

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .Debug => .debug,
        else => .info,
    },
};

const MiB = 1024 * 1024;

// TODO: set build option of size
var global_buf: [16 * MiB]u8 = undefined;
var fba_impl: std.heap.FixedBufferAllocator = .init(&global_buf);

const ADDRESS = "0.0.0.0";
const PORT = 6969;

const Context = struct {
    gpa: Allocator,
    cache: *Cache,
    io: Io,
};

var n_reqs: usize = 0;

fn shutdown(_: std.posix.SIG) callconv(.c) void {
    http.should_shutdown.* = true;
    n_reqs += 1;
    if (n_reqs > 1) std.process.exit(1);
}

pub fn main() !void {
    std.posix.sigaction(std.posix.SIG.INT, &.{
        .handler = .{ .handler = shutdown },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, null);
    std.posix.sigaction(std.posix.SIG.TERM, &.{
        .handler = .{ .handler = shutdown },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, null);

    log.info("version: {f}", .{build_options.version});
    const gpa, const is_debug = gpa: {
        if (!build_options.use_heap) {
            log.info("using fixed buffer allocator of {B}", .{global_buf.len});
            break :gpa .{ fba_impl.threadSafeAllocator(), false };
        }
        log.info("using heap allocator", .{});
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

    {
        var timer = try std.time.Timer.start();
        try cache.addDirectory(io, gpa, PUBLIC_DIR);

        const elapsed = timer.read();
        log.info("cache took {D} to generate", .{elapsed});
    }

    var update_cache_fut = io.async(updateCache, .{ &cache, io, gpa });
    defer update_cache_fut.cancel(io) catch {};

    var cache_it = cache.entries.iterator();
    while (cache_it.next()) |entry| {
        log.debug("cache contain: {s}", .{entry.key_ptr.*});
    }

    try server.router.get(gpa, "/*", index);

    // Starts the server, this is blocking.
    try server.listen(io, gpa, ADDRESS, PORT);
}

fn index(arena: Allocator, req: *std.http.Server.Request, ctx: *Context) !void {
    _ = arena;
    const cache = ctx.cache;
    // const gpa = ctx.gpa;
    const io = ctx.io;

    var log_client_future = io.async(logClient, .{req});
    defer log_client_future.cancel(io);

    log_client_future.await(io);

    const path = req.head.target;

    if (std.mem.eql(u8, path, "/")) {
        try req.respond(cache.get(io, "index").?.content, .{});
    } else if (std.mem.eql(u8, path, "/style.css")) {
        try req.respond(files.STYLE, .{});
    } else if (std.mem.eql(u8, path, "/favicon.ico")) {
        try req.respond(files.STYLE, .{});
    } else if (cache.get(io, path)) |file| {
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

fn updateCache(cache: *Cache, io: Io, gpa: Allocator) !void {
    while (!io.cancelRequested()) {
        try cache.update(io, gpa, PUBLIC_DIR);
        try io.sleep(.fromSeconds(60 * 10), .real);
    }
}
