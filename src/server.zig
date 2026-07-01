const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const net = Io.net;
const log = std.log;
const assert = std.debug.assert;

const zlua = @import("zlua");

const http = @import("http.zig");
const Router = http.Router;
const Method = http.Method;
const Url = http.Url;

const etlua = @embedFile("etlua");

const Event = union(enum) {
    connection: Io.net.Stream,
    should_close,
};

const Config = struct {
    addr: []const u8,
    port: u16,
};

// blocks
pub fn listen(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    path: []const u8,
) !void {
    const main_lua_path = try std.fs.path.joinZ(arena, &.{ path, "main.lua" });

    const main_lua = Io.Dir.cwd().readFileAlloc(
        io,
        main_lua_path,
        arena,
        .limited(4 * 1024 * 1024),
    ) catch |err| {
        log.err("Failed to open {f} with error: {t}", .{ std.fs.path.fmtJoin(&.{ path, "main.lua" }), err });
        return err;
    };

    var config: Config = .{ .addr = "localhost", .port = 8000 };

    // preload and compile main.lua to error fast
    var main_lua_compiled_writer: std.Io.Writer.Allocating = .init(arena);
    {
        var lua: zlua.State = .{ .gpa = gpa };
        try lua.new(0);
        defer lua.close();

        lua.loadFile(io, main_lua_path) catch |err| {
            log.err("{t}: {s}", .{ err, lua.toLString(-1) });
            return err;
        };
        try lua.dump(&main_lua_compiled_writer.writer, false);
        lua.pop(1); // pop main.lua

        lua.doFile(io, try std.fs.path.joinZ(arena, &.{ path, "config.lua" })) catch |err| {
            log.debug("missing or malformed config.lua, {t}: {s}", .{ err, lua.toLString(-1) });
        };

        const lua_config = lua.getTop();
        switch (lua.getField(lua_config, "address")) {
            .string => {
                config.addr = try arena.dupe(u8, lua.toLString(-1));
            },
            else => |kind| {
                log.warn("Invalid address type of {t}, expected string", .{kind});
            },
        }
        lua.pop(1);

        switch (lua.getField(lua_config, "port")) {
            .number => {
                const num = lua.toInteger(-1);
                if (num <= std.math.maxInt(u16)) {
                    config.port = @intCast(num);
                } else {
                    log.warn("port number of {d} is too big, using default port of {d}", .{ num, config.port });
                }
            },
            .string => {
                const str = lua.toLString(-1);
                if (std.fmt.parseInt(@TypeOf(config.port), str, 0)) |port| {
                    config.port = port;
                } else |err| {
                    log.warn("Failed to parse port {s}, {t}", .{ str, err });
                }
            },
            else => |kind| log.warn("Invalid port type of {t}, expected string or number", .{kind}),
        }
        lua.pop(1);
    }

    const address = try net.IpAddress.parseIp4(config.addr, config.port);

    const n_workers = 4 * (std.Thread.getCpuCount() catch 1);

    const queue_size = 65_546;

    const work_queue_buf = try gpa.alloc(Io.net.Stream, @max(n_workers, queue_size));
    defer gpa.free(work_queue_buf);

    log.debug("allocated {B}", .{work_queue_buf.len * @sizeOf(net.Stream)});
    var work_queue: Io.Queue(Io.net.Stream) = .init(work_queue_buf);

    var tcp_server = try address.listen(io, .{
        .mode = .stream,
        .protocol = .tcp,
        .kernel_backlog = 1024,
        .reuse_address = true,
    });
    defer tcp_server.deinit(io);

    log.info("listening on {f}", .{address});

    var group: Io.Group = .init;
    defer group.cancel(io);

    for (0..n_workers) |_| {
        try group.concurrent(io, Worker, .{
            io,
            gpa,
            &work_queue,
            path,
            main_lua,
            main_lua_compiled_writer.written(),
        });
    }

    var event_queue_buf: [100]Event = undefined;
    var event_queue: Io.Queue(Event) = .init(&event_queue_buf);

    var accept_loop = try io.concurrent(acceptLoop, .{ io, &tcp_server, &event_queue });
    defer accept_loop.cancel(io) catch {};

    var signal_handler = try io.concurrent(signalHandler, .{ io, &event_queue });
    defer signal_handler.cancel(io) catch {};

    while (event_queue.getOne(io)) |event| switch (event) {
        .connection => |stream| {
            errdefer stream.close(io);
            try work_queue.putOne(io, stream);
        },
        .should_close => {
            log.info("got shutdown request, shutting down", .{});
            return;
        },
    } else |_| return;

    log.info("all workers joined", .{});
}

fn acceptLoop(io: Io, io_server: *Io.net.Server, event_queue: *Io.Queue(Event)) !void {
    while (true) {
        const stream = try io_server.accept(io);
        errdefer stream.close(io);

        try event_queue.putOne(io, .{ .connection = stream });
    }
}

var should_close: std.atomic.Value(bool) = .init(false);
var n_reqs: std.atomic.Value(usize) = .init(0);
fn shutdown(_: std.posix.SIG) callconv(.c) void {
    should_close.store(true, .release);
    if (n_reqs.fetchAdd(1, .acquire) > 1) std.process.exit(1);
}

fn signalHandler(io: Io, event_queue: *Io.Queue(Event)) !void {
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

    while (!should_close.load(.acquire)) {
        try io.sleep(.fromMilliseconds(10), .real);
    }
    try event_queue.putOne(io, .should_close);
}

fn Worker(
    io: Io,
    gpa: Allocator,
    work_queue: *Io.Queue(Io.net.Stream),
    path: []const u8,
    lua_script: []const u8,
    lua_script_compiled: []const u8,
) Io.Cancelable!void {
    defer log.debug("worker shutdown", .{});
    workerInner(io, gpa, work_queue, path, lua_script, lua_script_compiled) catch |err| {
        switch (err) {
            Io.Cancelable.Canceled => {},
            else => {
                log.err("Worker failed with error {t}", .{err});
                std.debug.dumpCurrentStackTrace(.{});
            },
        }
        return Io.Cancelable.Canceled;
    };
}

fn workerInner(
    io: Io,
    gpa: Allocator,
    work_queue: *Io.Queue(Io.net.Stream),
    path: []const u8,
    lua_script: []const u8,
    lua_script_compiled: []const u8,
) !void {
    var arena_impl: std.heap.ArenaAllocator = .init(gpa);
    defer arena_impl.deinit();

    const arena = arena_impl.allocator();

    const read_buf: []u8 = gpa.alloc(u8, 8192) catch |err| {
        log.err("couldnt allocate read buf: {t}", .{err});
        return;
    };
    defer gpa.free(read_buf);

    const write_buf: []u8 = gpa.alloc(u8, 8192) catch |err| {
        log.err("couldnt allocate write buf: {t}", .{err});
        return;
    };
    defer gpa.free(write_buf);

    var lua: zlua.State = .{ .gpa = gpa };
    try lua.new(0);
    defer lua.close();

    lua.openLibs();

    lua.loadBuffer(lsx_runtime, "@lsx-runtime") catch |err| {
        log.err("Failed to load LSX runtime {t}: {s}", .{ err, lua.toLString(-1) });
        return err;
    };
    lua.pcall(0, 0, 0) catch |err| {
        log.err("Failed to initialize LSX runtime {t}: {s}", .{ err, lua.toLString(-1) });
        return err;
    };

    _ = lua.getGlobal("package");
    _ = lua.getField(-1, "preload");
    const preload = lua.getTop();

    var router: Router = .empty;
    defer router.deinit(gpa);

    const ctx: LuaContext = .{ .gpa = gpa, .router = &router };
    lua.pushLightUserdata(@constCast(&ctx));

    lua.pushCClosure(luaopen_twig, 1);
    lua.setField(preload, "twig");

    // The script was loaded from the configured site path by listen().
    lua.loadBuffer(lua_script_compiled, "@main.lua") catch {
        log.err("{s}\n{s}", .{ lua.toLString(-1), lua_script });
        return Io.Cancelable.Canceled;
    };

    lua.pcall(0, 0, 0) catch |err| {
        log.err("{s}", .{lua.toLString(-1)});
        // return err;
        std.debug.panic("failed to lua pcall, {t}", .{err});
    };

    log.info("lua setup succeded", .{});

    while (true) {
        const stream = work_queue.getOne(io) catch |err| switch (err) {
            Io.Cancelable.Canceled => |e| return e, // propegate cancelation
            else => break,
        };
        defer stream.close(io);

        var reader = stream.reader(io, read_buf);
        const in = &reader.interface;

        var writer = stream.writer(io, write_buf);
        const out = &writer.interface;

        try handleConnection(io, arena, lua, &router, in, out);

        if (!arena_impl.reset(.{ .retain_with_limit = 1024 * 1024 })) {
            log.warn("arena failed to reset", .{});
        }
    }
}

fn handleConnection(io: Io, arena: Allocator, lua: zlua.State, router: *const Router, in: *Io.Reader, out: *Io.Writer) !void {
    var s = std.http.Server.init(in, out);

    var keep_alive: bool = true;
    while (keep_alive) {
        try io.checkCancel();
        log.debug("waiting to recieve req", .{});

        const Sel = Io.Select(union(enum) {
            req: std.http.Server.ReceiveHeadError!std.http.Server.Request,
            timeout: Io.Cancelable!void,
        });

        var buffer: [2]Sel.Union = undefined;
        var sel = Sel.init(io, &buffer);
        defer sel.cancelDiscard();

        try sel.concurrent(.req, std.http.Server.receiveHead, .{&s});
        try sel.concurrent(.timeout, Io.sleep, .{ io, Io.Duration.fromSeconds(5), Io.Clock.real });

        const winner = try sel.await();

        const req_or_err = switch (winner) {
            .req => |req| req,
            .timeout => {
                log.info("req timeout", .{});
                continue;
            },
        };
        var req = req_or_err catch |err| switch (err) {
            error.HttpConnectionClosing,
            error.ReadFailed,
            => return,
            else => {
                log.err("Failed to recieve head: {t}", .{err});
                return;
            },
        };
        keep_alive = req.head.keep_alive;
        log.debug("recieved req", .{});

        var params: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        if (try router.findHandler(
            arena,
            req.head.target,
            req.head.method,
            &params,
        )) |handler| {
            log.debug("found handler for {s}", .{req.head.target});

            const lua_stack_count = lua.getTop();

            _ = lua.rawGetI(zlua.REGISTRYINDEX, @intCast(handler));

            lua.createTable(0, 1);
            const lua_self = lua.getTop();

            lua.createTable(0, params.count());
            const lua_params = lua.getTop();

            var params_it = params.iterator();
            while (params_it.next()) |entry| {
                log.debug("key = {s}, value = {s}", .{ entry.key_ptr.*, entry.value_ptr.* });
                _ = lua.pushLString(entry.key_ptr.*);
                _ = lua.pushLString(entry.value_ptr.*);
                lua.setTable(lua_params);
            }

            lua.setField(lua_self, "params");

            lua.pcall(1, 1, 0) catch |err| {
                log.err("{s} failed in with error {t}: {s}", .{ req.head.target, err, lua.toLString(-1) });
                lua.pop(-1); // pop lua err msg
                return err;
            };

            const content = lua.toLString(lua.getTop());
            log.debug("Handler responed with {s}", .{content});

            try req.respond(content, .{});

            lua.pop(1); // pop content

            assert(lua_stack_count == lua.getTop());
        } else {
            log.err("COULDNT FIND HANDLER for '{s}'", .{req.head.target});
        }
    }
}

const LuaContext = struct {
    gpa: std.mem.Allocator,
    io: Io,
    site_path: []const u8,
    router: *Router,
};

// TODO: better error handling instead of panicking
fn luaopen_twig(s: ?*zlua.LuaState) callconv(.c) c_int {
    log.debug("TWIIG LOAD WAS CALLED", .{});
    const lua: zlua.State = .{ .inner = s.? };

    lua.loadBuffer(
        \\local M = table.create(0, 3)
        \\M.get = function(path, handler)
        \\  return M.route(path, "GET", handler)
        \\end
        \\
        \\M.post = function(path, handler)
        \\  return M.route(path, "POST", handler)
        \\end
        \\
        \\return M
    , "@twig.lua") catch |err| @panic(@errorName(err));

    lua.pcall(0, 1, 0) catch |err| @panic(@errorName(err));

    const twig = lua.getTop();

    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch {
        @panic("Failed toUserdataT");
    };

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_register_route, 1);
    lua.setField(twig, "route");

    return 1;
}

fn twig_register_route(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch {
        @panic("Failed toUserdataT");
    };

    const path = lua.checkLString(1);
    const method_str = lua.checkLString(2);
    lua.checkType(3, .function);
    lua.pushValue(3); // copy handler function onto stack

    const handler = lua.ref(zlua.REGISTRYINDEX); // store handler into registry

    // TODO: return lua error
    const method = std.meta.stringToEnum(std.http.Method, method_str) orelse @panic("Unknown method");

    log.debug("Called twig.route({s}, {t})", .{ path, method });

    ctx.router.addRoute(ctx.gpa, path, handler, method) catch {
        @panic("Failed to register route");
    };

    return 0;
}

const not_found =
    \\<html>
    \\  <h1>404 not found!</h1>
    \\</html>
    \\
;
