const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const builtin = @import("builtin");
const build_options = @import("build_options");

const zalloc = @import("zalloc");
const zlua = @import("zlua");

const Cache = @import("Cache.zig");
const http = @import("http.zig");

const server = @import("server.zig");

const log = std.log.scoped(.server);
var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
const PUBLIC_DIR = "public";

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .Debug => .debug,
        else => .info,
    },
};

const KiB = 1024;
const MiB = 1024 * KiB;

var global_buf: [build_options.fba_size * MiB]u8 = undefined;
var fba_impl: std.heap.FixedBufferAllocator = .init(&global_buf);

// TODO: get from config.zon or config.lua
const ADDRESS = "0.0.0.0";
const PORT = 6969;

const Context = struct {
    gpa: Allocator,
    io: Io,
};

var n_reqs: usize = 0;
pub fn main(init: std.process.Init) !void {
    log.info("version: {f}", .{build_options.version});
    defer if (builtin.mode == .Debug) {
        log.info("All resources shut down, goodbye", .{});
    };

    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;

    // TODO: actual arg parsing
    var args_it = try init.minimal.args.iterateAllocator(arena);

    _ = args_it.next().?;

    const path = args_it.next() orelse ".";

    std.log.debug("path = {s}", .{path});

    // set allocator for c libs
    zalloc.allocator = gpa;
    zalloc.io = io;

    // Starts the server, this is blocking.
    try server.listen(io, gpa, arena, ADDRESS, PORT, path);
}

/// Logs the client ip and port forwarded by caddy
fn logClient(req: *std.http.Server.Request) void {
    var h_it = req.iterateHeaders();
    while (h_it.next()) |header| {
        // get the ip origin with caddy
        if (std.mem.eql(u8, "x-forwarded-for", header.name)) {
            const caddy_origin = header.value;
            log.info("requested from: {s}", .{caddy_origin});
        }
    }
}

test "all" {
    std.testing.refAllDecls(@This());
}

fn updateCache(cache: *Cache, io: Io, gpa: Allocator, lua: *const zlua.State) !void {
    while (true) {
        try cache.update(io, gpa, PUBLIC_DIR, lua);
        try io.sleep(.fromSeconds(60 * 10), .real);
    }
}
