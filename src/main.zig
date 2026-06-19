const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const builtin = @import("builtin");
const build_options = @import("build_options");
const etlua = @embedFile("etlua");

const zalloc = @import("zalloc");

const Cache = @import("Cache.zig");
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

const KiB = 1024;
const MiB = 1024 * KiB;

var global_buf: [build_options.fba_size * MiB]u8 = undefined;
var fba_impl: std.heap.FixedBufferAllocator = .init(&global_buf);

const ADDRESS = "0.0.0.0";
const PORT = 6969;

const Context = struct {
    gpa: Allocator,
    cache: *Cache,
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

    var lua: zlua.State = .{ .gpa = gpa };
    try lua.new(0);
    defer lua.close();

    lua.openLibs();

    _ = lua.getGlobal("package");
    _ = lua.getField(-1, "preload");
    const preload = lua.getTop();

    try lua.loadBuffer(etlua, "@etlua.lua");
    lua.setField(preload, "etlua");

    const index_template = try std.Io.Dir.readFileAlloc(
        .cwd(),
        io,
        "templates/index.html",
        arena,
        .unlimited,
    );
    const article_template = try std.Io.Dir.readFileAlloc(
        .cwd(),
        io,
        "templates/article_template.html",
        arena,
        .unlimited,
    );

    const load_etlua = try std.fmt.allocPrint(arena,
        \\global assert, require
        \\local etlua = require("etlua")
        \\global IndexTemplate = assert(etlua.compile([[{s}]]))
        \\global ArticleTemplate = assert(etlua.compile([[{s}]]))
    , .{
        index_template,
        article_template,
    });
    lua.loadBuffer(load_etlua, "@load_etlua.lua") catch |err| {
        log.err("{s}\n{s}", .{ lua.toLString(-1), load_etlua });
        return err;
    };

    lua.pcall(0, 0, 0) catch |err| {
        log.err("{s}", .{lua.toLString(-1)});
        return err;
    };

    var cache: Cache = .empty;
    defer cache.deinit(gpa);

    var server: http.Server(Context) = .init(Context{
        .cache = &cache,
        .gpa = gpa,
        .io = io,
    });
    defer server.deinit(gpa);

    // set allocator for c libs
    zalloc.allocator = gpa;
    zalloc.io = io;

    {
        const start = Io.Clock.real.now(io);
        try cache.addDirectory(io, gpa, PUBLIC_DIR, &lua);

        const elapsed = std.Io.Timestamp.durationTo(start, Io.Clock.real.now(io));
        log.info("cache took {f} to generate", .{elapsed});
    }

    var update_cache_fut = try io.concurrent(updateCache, .{ &cache, io, gpa, &lua });
    defer update_cache_fut.cancel(io) catch {};

    var cache_it = cache.entries.iterator();
    while (cache_it.next()) |entry| {
        log.debug("cache contain: {s}", .{entry.key_ptr.*});
    }

    try server.router.get(gpa, "/", indexHandler);
    try server.router.get(gpa, "/style.css", indexHandler);
    try server.router.get(gpa, "/favicon.ico", indexHandler);

    try server.router.get(gpa, "/article/:id", articleHandler);
    if (builtin.mode == .Debug) {
        try server.router.get(gpa, "/events", eventHandler);
    }

    // Starts the server, this is blocking.
    try server.listen(io, gpa, ADDRESS, PORT);
}

fn indexHandler(req: *http.Request, ctx: *Context) !void {
    const cache = ctx.cache;
    // const gpa = ctx.gpa;
    const io = ctx.io;

    var log_client_future = io.async(logClient, .{&req.http_req});
    defer log_client_future.cancel(io);

    const path = req.http_req.head.target;

    if (std.mem.eql(u8, path, "/")) {
        try req.http_req.respond(cache.get(io, "index").?.content, .{});
    } else if (std.mem.eql(u8, path, "/style.css")) {
        try req.http_req.respond("", .{});
    } else if (std.mem.eql(u8, path, "/favicon.ico")) {
        try req.http_req.respond("", .{});
    } else if (cache.get(io, path)) |file| {
        try req.http_req.respond(file.content, .{});
    } else {
        log.warn("404: {s}", .{path});
        // try req.respond(files.NOT_FOUND, .{});
    }

    log_client_future.await(io);
}

fn articleHandler(req: *http.Request, ctx: *Context) !void {
    _ = req;
    _ = ctx;
    log.debug("article handler", .{});
}

fn eventHandler(req: *http.Request, ctx: *Context) !void {
    _ = ctx;
    _ = req;

    // log.info("EVEEEEEENT", .{});
    // try req.respond(
    //     \\data: reload
    //     \\
    //     \\
    // , .{
    //     .extra_headers = &.{
    //         .{ .name = "Content-Type", .value = "text/event-stream" },
    //     },
    //     .status = .ok,
    //     .keep_alive = true,
    // });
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

const zlua = @import("zlua");
test "lua templating" {
    const gpa = std.testing.allocator;
    var lua: zlua.State = .{ .gpa = gpa };
    try lua.new(0);
    defer lua.close();

    lua.openLibs();

    _ = lua.getGlobal("package");
    _ = lua.getField(-1, "preload");
    const preload = lua.getTop();

    try lua.loadBuffer(etlua, "@etlua.lua");
    lua.setField(preload, "etlua");

    lua.pop(2);

    try lua.loadBuffer(
        \\local etlua = require("etlua")
        \\local template = etlua.compile([[
        \\Hello <%= name %>,
        \\Here are your items:
        \\<% for i, item in pairs(items) do %>
        \\ * <%= item .. " " .. i -%>
        \\<% end %>
        \\]])
        \\return template({
        \\  name = "leafo",
        \\  items = { "Shoe", "Reflector", "Scarf" }
        \\})
        \\
    , "@test.lua");

    lua.pcall(0, 1, 0) catch |err| {
        std.debug.print("{s}\n", .{lua.toLString(-1)});
        return err;
    };

    try std.testing.expectEqualStrings(
        \\Hello leafo,
        \\Here are your items:
        \\
        \\ * Shoe 1
        \\ * Reflector 2
        \\ * Scarf 3
        \\
    , lua.toLString(-1));
}

fn updateCache(cache: *Cache, io: Io, gpa: Allocator, lua: *const zlua.State) !void {
    while (true) {
        try cache.update(io, gpa, PUBLIC_DIR, lua);
        try io.sleep(.fromSeconds(60 * 10), .real);
    }
}
