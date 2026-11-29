const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const net = Io.net;
const log = std.log;
const assert = std.debug.assert;

const zlua = @import("zlua");

const http = @import("http.zig");
const Router = http.Router;
const lsx = @import("lsx.zig");
const Watcher = @import("watch.zig");

const etlua = @embedFile("etlua");
const lsx_runtime = @embedFile("lsx/render.lua");

const Event = union(enum) {
    connection: Io.net.Stream,
    should_close,
    worker_failed: usize,
};

const Config = struct {
    addr: []const u8,
    port: u16,
};

const Site = struct {
    path: []const u8,
    main_path: []const u8,
    chunk_name: [:0]const u8,
    initial_script: []const u8,
    revision: Watcher.Revision = .init(0),
};

// blocks
pub fn listen(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    path: []const u8,
    watch: bool,
) !void {
    var watcher = if (watch) try Watcher.init(io, gpa, path) else null;
    defer if (watcher) |*w| w.deinit();

    const main_lua_path = try std.fs.path.join(arena, &.{ path, "main.lua" });
    var site: Site = .{
        .path = path,
        .main_path = main_lua_path,
        .chunk_name = try std.fmt.allocPrintSentinel(arena, "@{s}", .{main_lua_path}, 0),
        .initial_script = &.{},
    };
    var config: Config = .{ .addr = "127.0.0.1", .port = 8000 };

    // preload and compile main.lua to error fast for syntax errors
    var main_lua_compiled_writer: std.Io.Writer.Allocating = .init(arena);
    load_main_and_config: {
        var lua: zlua.State = .{ .gpa = gpa };
        try lua.new(0);
        defer lua.close();

        try loadMain(io, gpa, &lua, &site);
        try lua.dump(&main_lua_compiled_writer.writer, false);
        lua.pop(1); // pop main.lua

        // load config
        lua.doFile(io, try std.fs.path.join(arena, &.{ path, "config.lua" })) catch |err| {
            log.debug("missing or malformed config.lua, {t}: {s}", .{ err, luaErrorMessage(&lua) });
            break :load_main_and_config;
        };

        const lua_config = lua.getTop();
        if (lua_config == 0 or lua.typeOf(lua_config) != .table) {
            log.warn("config.lua must return a table, using defaults", .{});
            break :load_main_and_config;
        }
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
                if (num >= 0 and num <= std.math.maxInt(u16)) {
                    config.port = @intCast(num);
                } else {
                    log.warn("port number {d} is out of range, using default port {d}", .{ num, config.port });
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

    site.initial_script = main_lua_compiled_writer.written();
    var watch_task = if (watcher) |*w| try io.concurrent(Watcher.run, .{ w, io, &site.revision }) else null;
    defer if (watch_task) |*task| task.cancel(io) catch {};
    if (watch) log.info("watching {s} for file changes", .{path});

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

    log.info("listening on http://{f}", .{address});

    var event_queue_buf: [100]Event = undefined;
    var event_queue: Io.Queue(Event) = .init(&event_queue_buf);

    var group: Io.Group = .init;
    defer group.cancel(io);

    for (0..n_workers) |id| {
        try group.concurrent(io, Worker, .{
            io,
            gpa,
            &work_queue,
            &event_queue,
            id,
            &site,
        });
    }

    log.debug("Launched {d} workers", .{n_workers});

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
        .worker_failed => |id| {
            log.err("worker({d}) failed, shutting down", .{id});
            std.debug.dumpCurrentStackTrace(.{});
            return error.WorkerFailed;
        },
    } else |err| switch (err) {
        inline else => |e| {
            std.debug.print("queue_error = {t}", .{e});
            return e;
        },
    }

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
    event_queue: *Io.Queue(Event),
    id: usize,
    site: *const Site,
) Io.Cancelable!void {
    defer log.debug("worker({d}) shutdown", .{id});
    workerInner(io, gpa, work_queue, site) catch |err| {
        switch (err) {
            Io.Cancelable.Canceled => {},
            else => {
                log.err("Worker failed with error {t}", .{err});
                event_queue.putOneUncancelable(io, .{ .worker_failed = id }) catch {
                    log.err("queue is closed", .{});
                };
            },
        }
        return Io.Cancelable.Canceled;
    };
}

fn workerInner(
    io: Io,
    gpa: Allocator,
    work_queue: *Io.Queue(Io.net.Stream),
    site: *const Site,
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

    var worker: WorkerSite = .{ .active = try LuaSite.create(io, gpa, site, site.initial_script) };
    defer worker.active.destroy();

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

        try handleConnection(io, arena, site, &worker, in, out);

        if (!arena_impl.reset(.{ .retain_with_limit = 1024 * 1024 })) {
            log.warn("arena failed to reset", .{});
        }
    }
}

const WorkerSite = struct {
    active: *LuaSite,
    revision: usize = 0,

    fn refresh(self: *WorkerSite, site: *const Site) Io.Cancelable!void {
        const revision = site.revision.load(.acquire);
        if (revision == self.revision) return;

        const replacement = LuaSite.create(self.active.ctx.io, self.active.ctx.gpa, site, null) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            self.revision = revision;
            log.warn("Keeping the previous Lua site after reload failed: {t}", .{err});
            return;
        };
        self.active.destroy();
        self.active = replacement;
        self.revision = revision;
    }
};

fn loadMain(io: Io, gpa: Allocator, lua: *const zlua.State, site: *const Site) !void {
    const source = Io.Dir.cwd().readFileAlloc(io, site.main_path, gpa, .limited(4 * 1024 * 1024)) catch |err| {
        if (err != error.Canceled) log.warn("Could not read {s}: {t}", .{ site.main_path, err });
        return err;
    };
    defer gpa.free(source);

    lua.loadBuffer(source, site.chunk_name) catch |err| {
        log.warn("Could not load {s}: {s}", .{ site.main_path, luaErrorMessage(lua) });
        return err;
    };
}

fn luaErrorMessage(lua: *const zlua.State) []const u8 {
    if (lua.getTop() == 0) return "no error message";
    return switch (lua.typeOf(-1)) {
        .string => lua.toLString(-1),
        else => |kind| @tagName(kind),
    };
}

const LuaSite = struct {
    lua: zlua.State,
    router: Router = .empty,
    ctx: LuaContext,

    fn create(io: Io, gpa: Allocator, site: *const Site, compiled: ?[]const u8) !*LuaSite {
        const self = try gpa.create(LuaSite);
        errdefer gpa.destroy(self);
        self.* = .{
            .lua = .{ .gpa = gpa },
            .ctx = .{ .gpa = gpa, .io = io, .site_path = site.path, .router = &self.router },
        };

        const lua = &self.lua;
        try lua.new(0);
        errdefer {
            lua.close();
            self.router.deinit(gpa);
        }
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

        lua.pushLightUserdata(&self.ctx);
        lua.pushCClosure(luaopen_twig, 1);
        lua.setField(preload, "twig");

        try lua.loadBuffer(etlua, "@etlua.lua");
        lua.setField(preload, "etlua");
        lua.pop(2);

        if (compiled) |script| {
            try lua.loadBuffer(script, site.chunk_name);
        } else {
            try loadMain(io, gpa, lua, site);
        }
        lua.pcall(0, 0, 0) catch |err| {
            log.warn("Could not execute {s}: {s}", .{ site.main_path, luaErrorMessage(lua) });
            return err;
        };

        return self;
    }

    fn destroy(self: *LuaSite) void {
        const gpa = self.ctx.gpa;
        self.lua.close();
        self.router.deinit(gpa);
        gpa.destroy(self);
    }
};

fn handleConnection(
    io: Io,
    arena: Allocator,
    site: *const Site,
    worker: *WorkerSite,
    in: *Io.Reader,
    out: *Io.Writer,
) !void {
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
        log.debug("received request", .{});

        try worker.refresh(site);
        const lua = worker.active.lua;
        const router = &worker.active.router;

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

            const content_type = lsx.detectContentType(req.head.target, content);
            try req.respond(content, .{
                .extra_headers = &.{.{ .name = "Content-Type", .value = content_type }},
            });

            lua.pop(1); // pop content

            assert(lua_stack_count == lua.getTop());
        } else {
            try req.respond(not_found, .{
                .status = .not_found,
                .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }},
            });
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

    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch |err| {
        lua.Lerror("%s", .{@errorName(err).ptr});
    };

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_register_route, 1);
    lua.setField(twig, "route");

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_render_lsx, 1);
    lua.setField(twig, "render");

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_static, 1);
    lua.setField(twig, "static");

    return 1;
}

fn twig_register_route(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch |err| {
        lua.Lerror("%s", .{@errorName(err).ptr});
    };

    const path = lua.checkString(1);
    const method_str = lua.checkString(2);
    lua.checkType(3, .function);
    lua.pushValue(3); // copy handler function onto stack

    twigRegisterRoute(&lua, ctx, path, method_str) catch |err| {
        lua.Lerror("Failed to register route: %s", .{@errorName(err).ptr});
    };

    return 0;
}

fn twigRegisterRoute(
    lua: *const zlua.State,
    ctx: *const LuaContext,
    path: [:0]const u8,
    method_str: [:0]const u8,
) !void {
    const handler = lua.ref(zlua.REGISTRYINDEX); // store handler into registry
    errdefer lua.unref(zlua.REGISTRYINDEX, handler);

    const method = std.meta.stringToEnum(std.http.Method, method_str) orelse {
        return error.UnknownMethod;
    };

    try ctx.router.addRoute(ctx.gpa, path, handler, method);
}

// Register a directory as a wildcard GET route. For example,
// twig.static("/", "static") serves site/static/style.css at /style.css.
fn twig_static(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch |err| {
        lua.Lerror("%s", .{@errorName(err).ptr});
    };
    const prefix = lua.checkLString(1);
    const directory = lua.checkLString(2);

    const route = std.fmt.allocPrint(ctx.gpa, "{s}{s}", .{
        if (std.mem.endsWith(u8, prefix, "/"))
            prefix[0 .. prefix.len - 1]
        else
            prefix,
        "/*path",
    }) catch |err| {
        lua.Lerror("failed to allocate static route: %s", .{@errorName(err).ptr});
    };
    lua.pushLightUserdata(ctx);
    _ = lua.pushLString(directory);
    lua.pushCClosure(twig_serve_static, 2);
    const handler = lua.ref(zlua.REGISTRYINDEX);
    const registered = ctx.router.addRoute(ctx.gpa, route, handler, .GET);
    ctx.gpa.free(route);
    registered catch |err| {
        lua.unref(zlua.REGISTRYINDEX, handler);
        lua.Lerror("failed to register static route: %s", .{@errorName(err).ptr});
    };
    return 0;
}

fn twig_serve_static(s: ?*zlua.LuaState) callconv(.c) c_int {
    log.debug("twig_serve_static called", .{});

    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch @panic("invalid twig context");
    const directory = lua.toLString(lua.upvalueIndex(2));

    _ = lua.getField(1, "params");
    _ = lua.getField(-1, "path");

    const relative = lua.toLString(-1);

    lua.pop(2);
    if (std.mem.indexOf(u8, relative, "..") != null or std.mem.indexOfScalar(u8, relative, '\\') != null) {
        _ = lua.pushString("invalid static path");
        return 1;
    }

    const file_path = std.fs.path.join(ctx.gpa, &.{ ctx.site_path, directory, relative }) catch {
        _ = lua.pushString("could not build static path");
        return 1;
    };
    defer ctx.gpa.free(file_path);

    const content = Io.Dir.cwd().readFileAlloc(ctx.io, file_path, ctx.gpa, .limited(16 * 1024 * 1024)) catch |err| {
        if (err == std.Io.Cancelable.Canceled) ctx.io.recancel();

        log.err("Failed to reead content with error {t}", .{err});
        const message = std.fmt.allocPrint(ctx.gpa, "static file not found: {s} ({t})", .{ relative, err }) catch {
            _ = lua.pushString("static file not found");
            return 1;
        };
        defer ctx.gpa.free(message);
        _ = lua.pushLString(message);
        return 1;
    };
    defer ctx.gpa.free(content);
    _ = lua.pushLString(content);
    return 1;
}

// Render one LSX file from the site's source directory. The file is compiled
// in the worker's existing Lua state so it can use normal Lua globals and the
// props table passed as its first argument.
fn twig_render_lsx(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch {
        _ = lua.pushString("invalid LSX render context");
        return 1;
    };

    var arena_impl: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const relative = lua.checkString(1);
    const props_index: zlua.Idx = 2;

    const file_path = std.fs.path.join(arena, &.{ ctx.site_path, relative }) catch {
        _ = lua.pushString("could not build LSX path");
        return 1;
    };

    const source = Io.Dir.cwd().readFileAlloc(ctx.io, file_path, arena, .limited(4 * 1024 * 1024)) catch |err| {
        if (err == std.Io.Cancelable.Canceled) {
            ctx.io.recancel();
        }
        _ = lua.pushfString("could not read LSX file '%s': %s", .{ relative.ptr, @errorName(err).ptr });
        return 1;
    };

    const filename = lsx.safeName(arena, file_path) catch {
        _ = lua.pushString("could not normalize LSX filename");
        return 1;
    };

    const generated = lsx.transpileLSX(arena, source, filename) catch |err| {
        const message = std.fmt.allocPrint(arena, "could not transpile LSX file '{s}': {t}", .{ relative, err }) catch {
            _ = lua.pushString("could not transpile LSX file");
            return 1;
        };
        _ = lua.pushLString(message);
        return 1;
    };

    _ = lua.getGlobal("bhp");
    _ = lua.getField(-1, "_sources");
    _ = lua.pushLString(filename);
    _ = lua.pushLString(source);
    lua.setTable(-3);
    lua.pop(2);

    const chunk_name = arena.dupeSentinel(u8, filename, 0) catch {
        _ = lua.pushString("could not allocate LSX chunk name");
        return 1;
    };

    lua.loadBuffer(generated, chunk_name) catch |err| {
        const message = std.fmt.allocPrint(
            arena,
            "could not load LSX file '{s}': {t}: {s}",
            .{ relative, err, lua.toLString(-1) },
        ) catch {
            _ = lua.pushString("could not load LSX file");
            return 1;
        };

        lua.pop(1);
        _ = lua.pushLString(message);
        return 1;
    };
    lua.pushValue(props_index);
    lua.pcall(1, 1, 0) catch |err| {
        const message = std.fmt.allocPrint(
            arena,
            "could not execute LSX file '{s}': {t}: {s}",
            .{ relative, err, lua.toLString(-1) },
        ) catch {
            _ = lua.pushString("could not execute LSX file");
            return 1;
        };
        lua.pop(1);
        _ = lua.pushLString(message);
        return 1;
    };

    _ = lua.getGlobal("bhp");
    _ = lua.getField(-1, "render");
    lua.pushValue(3);
    lua.pcall(1, 1, 0) catch |err| {
        const message = std.fmt.allocPrint(
            arena,
            "could not render LSX file '{s}': {t}: {s}",
            .{ relative, err, lua.toLString(-1) },
        ) catch {
            _ = lua.pushString("could not render LSX file");
            return 1;
        };
        lua.pop(1);
        _ = lua.pushLString(message);
        return 1;
    };
    return 1;
}

const not_found =
    \\<html>
    \\  <h1>404 not found!</h1>
    \\</html>
    \\
;
