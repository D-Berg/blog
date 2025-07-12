const std = @import("std");
const builtin = @import("builtin");
const log = std.log.scoped(.server);
const httpz = @import("httpz");
const Allocator = std.mem.Allocator;
const md4c = @import("md4c");
var debug_allocator: std.heap.DebugAllocator(.{}) = .init;

const NOT_FOUND = @embedFile("not_found.html");
const INDEX_TEMPLATE = @embedFile("index.html");
const STYLE = @embedFile("style.css");
const FAVICON = @embedFile("favicon.ico");

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .Debug => .debug,
        else => .info,
    },
};

const ADDRESS = "0.0.0.0";
const PORT = 6969;

var server_instance: ?*httpz.Server(*Cache) = null;

const Cache = struct {
    entries: std.StringHashMapUnmanaged([]const u8),

    const empty = Cache{
        .entries = .empty,
    };

    fn deinit(self: *Cache, gpa: Allocator) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            gpa.free(entry.value_ptr.*);
        }

        self.entries.deinit(gpa);
    }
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

    // TODO: save files in cache
    var cache: Cache = .empty;
    defer cache.deinit(gpa);

    try addFiles(gpa, &cache);

    var cache_it = cache.entries.iterator();
    while (cache_it.next()) |entry| {
        log.debug("cache contain: {s}", .{entry.key_ptr.*});
    }

    // We pass a "void" handler. This is the simplest, but limits what we can do
    // The last parameter is an instance of our handler. Since we have
    // a void handler, we pass a void value: i.e. {}.
    var server = try httpz.Server(*Cache).init(gpa, .{
        .address = ADDRESS,
        .port = PORT,
        .workers = .{ .count = 8 },
    }, &cache);
    defer server.deinit();

    var router = try server.router(.{});

    // Register routes. The last parameter is a Route Config. For these basic
    // examples, we aren't using it.
    // Other support methods: post, put, delete, head, trace, options and all
    router.get("/", index, .{});
    router.get("/style.css", style, .{});
    router.get("/favicon.ico", favicon, .{});
    router.get("articles/:article", getArticle, .{});

    log.info("listening http://{s}:{d}/\n", .{ ADDRESS, PORT });

    // Starts the server, this is blocking.
    server_instance = &server;
    try server.listen();
}

fn index(cache: *Cache, req: *httpz.Request, res: *httpz.Response) !void {
    _ = cache;
    logClient(req);
    res.body = INDEX_TEMPLATE;
}

fn style(_: *Cache, _: *httpz.Request, res: *httpz.Response) !void {
    // logClient(req);
    res.content_type = .CSS;
    res.body = STYLE;
}

fn favicon(_: *Cache, _: *httpz.Request, res: *httpz.Response) !void {
    // logClient(req);
    res.content_type = .ICO;
    res.body = FAVICON;
}

fn getArticle(cache: *Cache, req: *httpz.Request, res: *httpz.Response) !void {
    logClient(req);

    if (req.param("article")) |name| {
        if (cache.entries.get(name)) |content| {
            res.body = try res.arena.dupe(u8, content);
        } else {
            res.body = NOT_FOUND;
        }
    } else {
        res.body = NOT_FOUND;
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

fn addFiles(
    gpa: Allocator,
    cache: *Cache,
) !void {
    const path = "public";

    const progress = std.Progress.start(.{ .root_name = path });
    defer progress.end();

    var public_dir = try std.fs.cwd().openDir(path, .{});
    defer public_dir.close();

    try iterateDir(gpa, public_dir, cache, progress);
}

fn iterateDir(
    gpa: Allocator,
    dir: std.fs.Dir,
    cache: *Cache,
    progress: std.Progress.Node,
) !void {
    var dir_it = dir.iterate();

    while (try dir_it.next()) |entry| {
        switch (entry.kind) {
            .directory => {
                const sub_progress = progress.start(entry.name, 0);
                defer sub_progress.end();

                var sub_dir = try dir.openDir(entry.name, .{});
                defer sub_dir.close();

                try iterateDir(gpa, sub_dir, cache, sub_progress);
            },
            .file => {
                const sub_progress = progress.start(entry.name, 0);
                defer sub_progress.end();
                std.Thread.sleep(std.time.ns_per_s * 2);

                const file = try dir.openFile(entry.name, .{ .mode = .read_only });
                defer file.close();

                const dot = std.mem.lastIndexOfScalar(u8, entry.name, '.') orelse entry.name.len;

                const key = try gpa.dupe(u8, entry.name[0..dot]);
                const content = try file.readToEndAlloc(gpa, 1024 * 1024);

                try cache.entries.put(gpa, key, content);
            },

            else => {},
        }
    }
}
