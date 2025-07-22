const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const httpz = @import("httpz");
const zalloc = @import("zalloc");

const Cache = @import("Cache.zig");
const files = @import("files.zig");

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

var server_instance: ?*httpz.Server(Context) = null;

const Context = struct {
    gpa: Allocator,
    cache: *Cache,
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

    // set allocator for c libs
    zalloc.allocator = gpa;

    // call our shutdown function (below) when
    // SIGINT or SIGTERM are received
    std.posix.sigaction(std.posix.SIG.INT, &.{
        .handler = .{ .handler = shutdown },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    }, null);
    std.posix.sigaction(std.posix.SIG.TERM, &.{
        .handler = .{ .handler = shutdown },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    }, null);

    var cache: Cache = .empty;
    defer cache.deinit(gpa);

    {
        var timer = try std.time.Timer.start();
        try cache.addDirectory(gpa, PUBLIC_DIR);

        const elapsed = timer.read();

        log.info("cache took {} ms to generate", .{elapsed / std.time.ns_per_ms});
    }

    var cache_it = cache.entries.iterator();
    while (cache_it.next()) |entry| {
        log.debug("cache contain: {s}", .{entry.key_ptr.*});
    }

    const worker_count = std.Thread.getCpuCount() catch 2;
    log.info("starting server with {d} workers", .{worker_count});

    // We pass a "void" handler. This is the simplest, but limits what we can do
    // The last parameter is an instance of our handler. Since we have
    // a void handler, we pass a void value: i.e. {}.
    var server = try httpz.Server(Context).init(gpa, .{
        .address = ADDRESS,
        .port = PORT,
        .workers = .{ .count = @intCast(worker_count) },
    }, .{ .gpa = gpa, .cache = &cache });
    defer server.deinit();

    var router = try server.router(.{});

    // Register routes. The last parameter is a Route Config. For these basic
    // examples, we aren't using it.
    // Other support methods: post, put, delete, head, trace, options and all
    router.get("/*", index, .{});

    log.info("listening http://{s}:{d}/\n", .{ ADDRESS, PORT });

    // Starts the server, this is blocking.
    server_instance = &server;
    try server.listen();
}

fn index(ctx: Context, req: *httpz.Request, res: *httpz.Response) !void {
    const cache = ctx.cache;

    try cache.update(ctx.gpa, PUBLIC_DIR);

    logClient(req);
    log.debug("url = {s}", .{req.url.path});
    const path = req.url.path;

    if (std.mem.eql(u8, path, "/")) {
        res.body = cache.get("index").?.content;
    } else if (std.mem.eql(u8, path, "/style.css")) {
        res.body = files.STYLE;
        res.content_type = .CSS;
    } else if (std.mem.eql(u8, path, "/favicon.ico")) {
        res.body = files.FAVICON;
        res.content_type = .ICO;
    } else if (cache.get(path)) |file| {
        log.debug("found file for path {s}", .{path});
        res.body = try res.arena.dupe(u8, file.content);
    } else {
        res.body = files.NOT_FOUND;
    }
}

/// Logs the client ip and port forwarded by caddy
fn logClient(req: *httpz.Request) void {
    var buffer: [50]u8 = undefined;
    const origin = origin: {
        if (req.header("x-forwarded-for")) |caddy_origin| {
            break :origin caddy_origin;
        } else {
            if (std.fmt.bufPrint(&buffer, "{}", .{req.address})) |addr| {
                break :origin addr;
            } else |_| {
                break :origin "error: couldnt get address";
            }
        }
    };

    log.info("requested from: {s}", .{origin});
}

fn shutdown(_: c_int) callconv(.C) void {
    if (server_instance) |server| {
        log.info("shuting down...", .{});
        server_instance = null;
        server.stop();
    }
}

test "all" {
    std.testing.refAllDeclsRecursive(@This());
}
