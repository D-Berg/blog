const std = @import("std");
const builtin = @import("builtin");
const log = std.log.scoped(.server);
const httpz = @import("httpz");
const Allocator = std.mem.Allocator;
var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
const zalloc = @import("zalloc");
pub const parse_markdown = @import("parse_markdown.zig");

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
    mutex: std.Thread.Mutex,
    entries: std.StringHashMapUnmanaged(File),

    const empty = Cache{
        .mutex = .{},
        .entries = .empty,
    };

    const File = struct {
        handle: ?std.fs.File = null, // doesnt need to be tied to a physical file
        content: []const u8,

        fn deinit(self: *File, gpa: Allocator) void {
            gpa.free(self.content);
            if (self.handle) |handle| handle.close();
        }
    };

    fn deinit(self: *Cache, gpa: Allocator) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            entry.value_ptr.deinit(gpa);
        }
        self.entries.deinit(gpa);
    }

    fn get(self: *Cache, path: []const u8) ?File {
        return self.entries.get(path);
    }

    /// Iterates over a phhysical dir and adds its content to root
    fn addDirectory(
        self: *Cache,
        gpa: Allocator,
        path: []const u8,
    ) !void {
        const progress = std.Progress.start(.{ .root_name = path });
        defer progress.end();

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();

        var dir = try std.fs.cwd().openDir(path, .{});
        defer dir.close();

        try self.iterateDir(gpa, arena.allocator(), dir, "", progress);
    }

    fn iterateDir(
        self: *Cache,
        gpa: Allocator,
        arena: Allocator,
        dir: std.fs.Dir,
        dir_path: []const u8,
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

                    const sub_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, entry.name });

                    try self.iterateDir(gpa, arena, sub_dir, sub_path, sub_progress);
                },
                .file => {
                    const sub_progress = progress.start(entry.name, 0);
                    defer sub_progress.end();

                    const file_handle = try dir.openFile(entry.name, .{ .mode = .read_only });

                    const key = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir_path, entry.name });
                    const content = try file_handle.readToEndAlloc(gpa, 1024 * 1024);

                    try self.entries.put(gpa, key, .{
                        .content = content,
                        .handle = file_handle,
                    });
                },

                else => {},
            }
        }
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

    try cache.addDirectory(gpa, "public");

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
    router.get("/*", index, .{});

    log.info("listening http://{s}:{d}/\n", .{ ADDRESS, PORT });

    // Starts the server, this is blocking.
    server_instance = &server;
    try server.listen();
}

fn index(cache: *Cache, req: *httpz.Request, res: *httpz.Response) !void {
    logClient(req);
    log.debug("url = {s}", .{req.url.path});
    const path = req.url.path;

    if (std.mem.eql(u8, path, "/")) {
        res.body = INDEX_TEMPLATE;
    } else if (std.mem.eql(u8, path, "/style.css")) {
        res.body = STYLE;
        res.content_type = .CSS;
    } else if (std.mem.eql(u8, path, "/favicon.ico")) {
        res.body = FAVICON;
        res.content_type = .ICO;
    } else if (cache.get(path)) |file| {
        log.debug("found file for path {s}", .{path});
        res.body = try res.arena.dupe(u8, file.content);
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

test "all" {
    std.testing.refAllDeclsRecursive(@This());
}
