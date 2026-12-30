const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const net = Io.net;
const log = std.log.scoped(.server);

const zlua = @import("zlua");

const http = @import("http.zig");
const json = @import("json.zig");
const stdlib = @import("stdlib.zig");
const connections = @import("connections.zig");
const db = @import("db.zig");
const router = @import("router.zig");
const Router = router.Router;
const lsx = @import("lsx.zig");
const static_files = @import("static_files.zig");
const Watcher = @import("watch.zig");
const error_page = @import("error_page.zig");
const diagnostic = @import("diagnostic.zig");

extern fn lua_next(state: *zlua.LuaState, index: c_int) c_int;

const etlua = @embedFile("etlua");
const web_runtime = @embedFile("web.lua");
const datastar_path = "/_twig/datastar-1.0.5.js";
const datastar_script_tag = "<script type=\"module\" src=\"" ++ datastar_path ++ "\"></script>";
const datastar_bundle = "/*!\n" ++ @embedFile("vendor/datastar/LICENSE.md") ++ "\n*/\n" ++
    @embedFile("vendor/datastar/datastar.js");
const datastar_inspector_filename = "datastar-inspector.js";
const datastar_inspector_path = "/_twig/" ++ datastar_inspector_filename;
const builtin_datastar_inspector = @embedFile("datastar_inspector.js");
const live_reload_path = "/_twig/reload";
const datastar_debug_script_tags = datastar_script_tag ++
    "\n<script type=\"module\" src=\"" ++ datastar_inspector_path ++ "\"></script>";
const datastar_inspector_mount =
    \\
    \\;
    \\if (!document.querySelector("datastar-inspector")) {
    \\    document.body.append(document.createElement("datastar-inspector"));
    \\}
;

const Config = struct {
    addr: []const u8,
    port: u16,
    max_streams: ?usize = null,
};

const Site = struct {
    gpa: Allocator,
    path: []const u8,
    main_path: []const u8,
    chunk_name: [:0]const u8,
    initial_script: ?[]const u8 = null,
    debug: bool,
    datastar_gzip: []const u8 = &.{},
    datastar_inspector: ?[]const u8 = null,
    color: bool = false,
    revision: Watcher.Revision = .init(0),
    shutdown: Io.Event = .unset,
    streams: StreamBudget = .{},
    reload_streams: StreamBudget = .{},

    // Reload error surfaced directly in the browser in `--debug` mode.
    reload_err_mutex: Io.Mutex = .init,
    reload_err_rev: usize = 0,
    reload_err_msg: ?[]u8 = null,

    // Read-only route snapshot for serving static files without leasing a Lua VM.
    static_lock: Io.RwLock = .init,
    static_router: Router = .empty,
    static_rev: usize = 0,
    has_static: std.atomic.Value(bool) = .init(false),
    static_custom_not_found: bool = false,
    static_custom_failure: bool = false,

    fn deinit(self: *Site) void {
        if (self.reload_err_msg) |msg| self.gpa.free(msg);
        self.static_router.deinit(self.gpa);
    }

    fn syncStaticSnapshot(self: *Site, io: Io, active: *const LuaSite, rev: usize) void {
        self.static_lock.lockUncancelable(io);
        defer self.static_lock.unlock(io);
        if (rev < self.static_rev) return;
        const has = active.router.hasStaticRoutes();
        self.static_router.deinit(self.gpa);
        self.static_router = .empty;
        if (has) {
            self.static_router = active.router.cloneWithoutLua(self.gpa) catch .empty;
        }
        self.static_rev = rev;
        self.static_custom_not_found = active.ctx.on_not_found != null;
        self.static_custom_failure = !self.debug and active.ctx.on_internal_server_error != null;
        self.has_static.store(has and self.static_router.nodes.items.len > 0, .release);
    }

    fn setReloadError(self: *Site, io: Io, rev: usize, msg: []const u8) void {
        self.reload_err_mutex.lockUncancelable(io);
        defer self.reload_err_mutex.unlock(io);
        if (rev < self.reload_err_rev) return;
        if (self.reload_err_msg) |old| self.gpa.free(old);
        self.reload_err_msg = self.gpa.dupe(u8, msg) catch null;
        self.reload_err_rev = rev;
    }

    fn clearReloadError(self: *Site, io: Io, rev: usize) void {
        self.reload_err_mutex.lockUncancelable(io);
        defer self.reload_err_mutex.unlock(io);
        if (rev < self.reload_err_rev) return;
        if (self.reload_err_msg) |old| {
            self.gpa.free(old);
            self.reload_err_msg = null;
        }
        self.reload_err_rev = rev;
    }

    fn copyReloadError(self: *Site, io: Io, arena: Allocator) ?[]const u8 {
        if (!self.debug) return null;
        const rev = self.revision.load(.acquire);
        self.reload_err_mutex.lockUncancelable(io);
        defer self.reload_err_mutex.unlock(io);
        if (self.reload_err_rev == rev) {
            if (self.reload_err_msg) |msg| return arena.dupe(u8, msg) catch msg;
        }
        return null;
    }
};

pub const ListenOptions = struct {
    debug: bool = false,
};

// blocks
pub fn listen(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    path: []const u8,
    options: ListenOptions,
) !void {
    var watcher = try Watcher.init(io, gpa, path);
    defer watcher.deinit();

    const main_lua_path = try std.fs.path.join(arena, &.{ path, "main.lua" });
    var site: Site = .{
        .gpa = gpa,
        .path = path,
        .main_path = main_lua_path,
        .chunk_name = try std.fmt.allocPrintSentinel(arena, "@{s}", .{main_lua_path}, 0),
        .debug = options.debug,
        .color = options.debug and (Io.File.stderr().isTty(io) catch false),
    };
    defer site.deinit();
    if (gpa.alloc(u8, flate.max_window_len)) |startup_flate| {
        defer gpa.free(startup_flate);
        if (http.gzipCompress(arena, startup_flate, datastar_bundle, .best)) |gz| {
            if (gz.len < datastar_bundle.len) site.datastar_gzip = gz;
        } else |_| {}
    } else |_| {}
    if (site.debug) site.datastar_inspector = try loadDatastarInspector(io, gpa, arena, path);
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
        const config_path = try std.fs.path.join(arena, &.{ path, "config.lua" });
        lua.doFile(io, config_path) catch |err| {
            const msg = luaErrorMessage(&lua);
            if (err != error.File or std.mem.indexOf(u8, msg, "FileNotFound") == null) {
                diagnostic.report(gpa, msg, .{
                    .level = .warn,
                    .note = "while loading `config.lua`, using defaults",
                    .source = .{ .io = io, .site_path = path },
                });
            }
            break :load_main_and_config;
        };

        const lua_config = lua.getTop();
        if (lua_config == 0 or lua.typeOf(lua_config) != .table) {
            log.warn("config.lua must return a table, using defaults", .{});
            break :load_main_and_config;
        }
        switch (lua.getField(lua_config, "address")) {
            .nil => {},
            .string => {
                config.addr = try arena.dupe(u8, lua.toLString(-1));
            },
            else => |kind| {
                log.warn("Invalid address type of {t}, expected string", .{kind});
            },
        }
        lua.pop(1);

        switch (lua.getField(lua_config, "port")) {
            .nil => {},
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

        switch (lua.getField(lua_config, "max_streams")) {
            .nil => {},
            .number => {
                const limit = lua.toInteger(-1);
                if (lua.isInteger(-1) and limit >= 0 and limit <= std.math.maxInt(u32)) {
                    config.max_streams = @intCast(limit);
                } else {
                    log.warn("max_streams must be a nonnegative integer, using default", .{});
                }
            },
            else => log.warn("max_streams must be a nonnegative integer, using default", .{}),
        }
        lua.pop(1);
    }

    site.initial_script = main_lua_compiled_writer.written();
    var watch_task = try io.concurrent(Watcher.run, .{ &watcher, io, &site.revision });
    defer watch_task.cancel(io) catch {};
    if (options.debug) log.info("debug mode: on", .{});
    log.info("watching {s} for file changes", .{path});

    const address = try net.IpAddress.parseIp4(config.addr, config.port);

    const n_workers = 4 * (std.Thread.getCpuCount() catch 1);
    site.streams.limit = @min(config.max_streams orelse n_workers / 4, n_workers - 1);
    site.reload_streams.limit = @max(1, n_workers / 4);

    var lua_sites = try LuaPool.init(io, gpa, &site, n_workers);
    defer lua_sites.deinit();
    if (lua_sites.workers[0]) |*first_worker| {
        site.syncStaticSnapshot(io, first_worker.active, 0);
        if (site.debug) logRoutes(arena, &first_worker.active.router);
    }

    var tcp_server = try address.listen(io, .{
        .mode = .stream,
        .protocol = .tcp,
        .kernel_backlog = connections.max_connections,
        .reuse_address = true,
    });
    var listener_open = true;
    defer if (listener_open) tcp_server.deinit(io);

    var work_buf: [512]*connections.Connection = undefined;
    var parked_buf: [connections.max_connections]*connections.Connection = undefined;
    var events_buf: [4]connections.Event = undefined;
    var pool = try connections.Pool.init(io, gpa, &work_buf, &parked_buf, &events_buf);
    defer pool.deinit();

    const signals = try connections.Signals.install(&pool);
    defer signals.restore();

    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..n_workers + n_workers / 2) |_| try group.concurrent(io, workerLoop, .{ &pool, &site, &lua_sites });

    var monitor = try io.concurrent(
        if (connections.unix) connections.Pool.watch else connections.Signals.watch,
        .{&pool},
    );
    defer {
        pool.stop();
        if (connections.unix) monitor.await(io) else monitor.cancel(io);
    }

    var accept_loop = try io.concurrent(connections.Pool.accept, .{ &pool, &tcp_server });
    defer accept_loop.cancel(io);

    log.info("listening on http://{f}", .{address});
    const event = try pool.events.getOne(io);
    log.info("shutting down", .{});
    site.shutdown.set(io);
    accept_loop.cancel(io);
    tcp_server.deinit(io);
    listener_open = false;
    pool.stop();
    if (connections.unix) monitor.await(io) else monitor.cancel(io);
    pool.discardQueued();
    var grace_timer = try io.concurrent(shutdownDeadline, .{io});
    defer grace_timer.cancel(io);
    try group.await(io);
    switch (event) {
        .shutdown => {},
        .failed => |err| return err,
    }
}

fn shutdownDeadline(io: Io) void {
    io.sleep(.fromSeconds(10), .awake) catch return;
    log.warn("shutdown grace period expired", .{});
    std.process.exit(1);
}

fn workerLoop(pool: *connections.Pool, site: *Site, lua_sites: *LuaPool) Io.Cancelable!void {
    var arena: std.heap.ArenaAllocator = .init(pool.gpa);
    defer arena.deinit();
    const flate_buf: ?[]u8 = pool.gpa.alloc(u8, flate.max_window_len) catch null;
    defer if (flate_buf) |buf| pool.gpa.free(buf);
    while (true) {
        const conn = pool.takeWork() catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };
        var owned = true;
        defer if (owned) pool.close(conn);
        if (pool.stopping.load(.acquire)) return;
        const keep_alive = serveConnection(pool, site, lua_sites, &arena, flate_buf, conn) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.ReadFailed, error.WriteFailed => continue,
            else => {
                log.warn("Connection failed: {t}", .{err});
                continue;
            },
        };
        if (connections.unix and keep_alive and !pool.stopping.load(.acquire)) {
            pool.park(conn) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            owned = false;
        }
    }
}

fn serveConnection(
    pool: *connections.Pool,
    site: *Site,
    lua_sites: *LuaPool,
    arena: *std.heap.ArenaAllocator,
    flate_buf: ?[]u8,
    conn: *connections.Connection,
) !bool {
    const io = pool.io;
    var write_buf: [8192]u8 = undefined;
    if (connections.unix) {
        var reader = connections.Reader.init(io, conn);
        var writer = connections.Writer.init(io, conn, &write_buf);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        for (0..8) |_| {
            if (pool.stopping.load(.acquire)) return false;
            reader.begin(5000);
            const req = server.receiveHead() catch return false;
            if (!try handleRequest(io, arena, flate_buf, site, lua_sites, conn.stream.socket.address, req, &reader))
                return false;
            if (!reader.prefetch()) break;
        }
        conn.seek = reader.interface.seek;
        conn.end = reader.interface.end;
        conn.read_timeout_ms = reader.timeout_set;
        return true;
    }

    var reader = conn.stream.reader(io, &conn.input);
    var writer = connections.WindowsWriter.init(io, conn, &write_buf);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var idle_ms: i64 = 5000;
    while (!pool.stopping.load(.acquire)) {
        const Select = Io.Select(union(enum) {
            head: std.http.Server.ReceiveHeadError!std.http.Server.Request,
            timeout: Io.Cancelable!void,
        });
        var results: [2]Select.Union = undefined;
        var select = Select.init(io, &results);
        const req = receive: {
            defer select.cancelDiscard();
            try select.concurrent(.head, std.http.Server.receiveHead, .{&server});
            try select.concurrent(.timeout, Io.sleep, .{ io, .fromMilliseconds(idle_ms), .awake });
            switch (try select.await()) {
                .timeout => |result| {
                    try result;
                    return false;
                },
                .head => |head| break :receive head catch return false,
            }
        };
        if (!try handleRequest(io, arena, flate_buf, site, lua_sites, conn.stream.socket.address, req, null))
            return false;
        idle_ms = 1000;
    }
    return false;
}

// LIFO pool backed by std.Io.Mutex + std.Io.Condition so worker threads keep
// reusing the same CPU-cache-hot LuaSite.
const LuaPool = struct {
    gpa: Allocator,
    workers: []?WorkerSite,
    ready_stack: []*WorkerSite,
    ready_len: usize = 0,
    vacant_stack: []*?WorkerSite,
    vacant_len: usize = 0,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    retry_at: std.atomic.Value(i64) = .init(0),

    fn init(io: Io, gpa: Allocator, site: *const Site, count: usize) !LuaPool {
        const workers = try gpa.alloc(?WorkerSite, count);
        errdefer gpa.free(workers);
        @memset(workers, null);
        const ready_stack = try gpa.alloc(*WorkerSite, count);
        errdefer gpa.free(ready_stack);
        const vacant_stack = try gpa.alloc(*?WorkerSite, count - 1);
        errdefer gpa.free(vacant_stack);
        var pool: LuaPool = .{
            .gpa = gpa,
            .workers = workers,
            .ready_stack = ready_stack,
            .vacant_stack = vacant_stack,
        };

        // Execute the entry point once before binding so startup errors still fail fast.
        workers[0] = .{ .active = try LuaSite.create(io, gpa, site, site.initial_script, null) };
        pool.ready_stack[0] = &workers[0].?;
        pool.ready_len = 1;
        for (workers[1..], 0..) |*slot, i| pool.vacant_stack[i] = slot;
        pool.vacant_len = count - 1;
        return pool;
    }

    fn deinit(self: *LuaPool) void {
        for (self.workers) |slot| if (slot) |worker| worker.active.destroy();
        self.gpa.free(self.vacant_stack);
        self.gpa.free(self.ready_stack);
        self.gpa.free(self.workers);
    }

    fn lease(self: *LuaPool, io: Io, site: *const Site) Io.Cancelable!*WorkerSite {
        var slot_to_init: ?*?WorkerSite = null;
        {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);

            if (self.ready_len > 0) {
                self.ready_len -= 1;
                return self.ready_stack[self.ready_len];
            }

            if (self.vacant_len > 0 and Io.Clock.awake.now(io).toMilliseconds() >= self.retry_at.load(.acquire)) {
                self.vacant_len -= 1;
                slot_to_init = self.vacant_stack[self.vacant_len];
            } else {
                while (self.ready_len == 0) try self.cond.wait(io, &self.mutex);
                self.ready_len -= 1;
                return self.ready_stack[self.ready_len];
            }
        }

        if (slot_to_init) |slot| {
            if (try self.initializeSlot(io, site, slot)) |worker| return worker;
        }

        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        while (self.ready_len == 0) try self.cond.wait(io, &self.mutex);
        self.ready_len -= 1;
        return self.ready_stack[self.ready_len];
    }

    fn initializeSlot(self: *LuaPool, io: Io, site: *const Site, slot: *?WorkerSite) Io.Cancelable!?*WorkerSite {
        const revision = site.revision.load(.acquire);
        const active = LuaSite.create(io, self.gpa, site, if (revision == 0) site.initial_script else null, null) catch |err| {
            self.mutex.lockUncancelable(io);
            self.vacant_stack[self.vacant_len] = slot;
            self.vacant_len += 1;
            self.mutex.unlock(io);
            if (err == error.Canceled) return error.Canceled;
            const now = Io.Clock.awake.now(io).toMilliseconds();
            if (self.retry_at.swap(now + 1000, .acq_rel) <= now)
                log.warn("Could not expand the Lua pool, using existing states: {t}", .{err});
            return null;
        };
        slot.* = .{ .active = active, .revision = revision };
        return &slot.*.?;
    }

    fn release(self: *LuaPool, io: Io, worker: *WorkerSite) void {
        self.mutex.lockUncancelable(io);
        self.ready_stack[self.ready_len] = worker;
        self.ready_len += 1;
        self.cond.signal(io);
        self.mutex.unlock(io);
    }
};

const WorkerSite = struct {
    active: *LuaSite,
    revision: usize = 0,

    fn refresh(self: *WorkerSite, site: *Site) Io.Cancelable!void {
        const revision = site.revision.load(.acquire);
        if (revision == self.revision) return;

        const io = self.active.ctx.io;
        const gpa = self.active.ctx.gpa;
        var err_msg: ?[]u8 = null;
        defer if (err_msg) |m| gpa.free(m);

        const replacement = LuaSite.create(io, gpa, site, null, &err_msg) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            self.revision = revision;
            if (err_msg) |m| {
                site.setReloadError(io, revision, m);
            } else {
                site.setReloadError(io, revision, @errorName(err));
            }
            log.warn("Keeping the previous Lua site after reload failed: {t}", .{err});
            return;
        };
        site.clearReloadError(io, revision);
        site.syncStaticSnapshot(io, replacement, revision);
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
        diagnostic.report(gpa, luaErrorMessage(lua), .{
            .level = .err,
            .source = .{ .io = io, .site_path = site.path },
        });
        return err;
    };
}

pub fn runTests(io: Io, gpa: Allocator, arena: Allocator, path: []const u8) !void {
    const main_path = try std.fs.path.join(arena, &.{ path, "main.lua" });
    var site: Site = .{
        .gpa = gpa,
        .path = path,
        .main_path = main_path,
        .chunk_name = try std.fmt.allocPrintSentinel(arena, "@{s}", .{main_path}, 0),
        .debug = false,
        .streams = .{ .limit = 1 },
    };
    defer site.deinit();
    var pool = try LuaPool.init(io, gpa, &site, 1);
    defer pool.deinit();
    if (pool.workers[0]) |*first_worker| {
        site.syncStaticSnapshot(io, first_worker.active, 0);
    }

    var lua: zlua.State = .{ .gpa = gpa };
    try lua.new(0);
    defer lua.close();
    lua.openLibs();
    const test_path = try std.fs.path.join(arena, &.{ path, "test.lua" });
    lua.loadFile(io, test_path) catch |err| {
        diagnostic.report(gpa, luaErrorMessage(&lua), .{
            .level = .err,
            .source = .{ .io = io, .site_path = path },
        });
        return err;
    };

    try lua.loadBuffer(web_runtime, "@twig/web.lua");
    try lua.pcall(0, 1, 0);
    _ = lua.getField(-1, "test_client");
    lua.remove(-2);
    var transport: TestTransport = .{ .io = io, .gpa = gpa, .site = &site, .pool = &pool };
    lua.pushLightUserdata(&transport);
    lua.pushCClosure(TestTransport.send, 1);
    try lua.pcall(1, 1, 0);
    lua.pcall(1, 0, 0) catch |err| {
        diagnostic.report(gpa, luaErrorMessage(&lua), .{
            .level = .err,
            .source = .{ .io = io, .site_path = path },
        });
        return err;
    };
}

const TestTransport = struct {
    io: Io,
    gpa: Allocator,
    site: *Site,
    pool: *LuaPool,

    fn send(s: ?*zlua.LuaState) callconv(.c) c_int {
        const lua: zlua.State = .{ .inner = s.? };
        const self = lua.toUserdataT(TestTransport, lua.upvalueIndex(1)) catch unreachable;
        const wire = lua.checkLString(1);
        self.exchange(&lua, wire) catch |err| lua.Lerror("test request failed: %s", .{@errorName(err).ptr});
        return 1;
    }

    fn exchange(self: *TestTransport, lua: *const zlua.State, wire: []const u8) !void {
        var arena_impl: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();

        var input: Io.Reader = .fixed(wire);
        var output: Io.Writer.Allocating = .init(arena);
        var server = std.http.Server.init(&input, &output.writer);
        const request = try server.receiveHead();
        const method = request.head.method;
        var request_arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer request_arena.deinit();
        const flate_buf = try arena.alloc(u8, flate.max_window_len);
        _ = try handleRequest(self.io, &request_arena, flate_buf, self.site, self.pool, .{ .ip4 = .loopback(0) }, request, null);

        var response_input: Io.Reader = .fixed(output.written());
        var response_reader: std.http.Reader = .{
            .in = &response_input,
            .interface = undefined,
            .state = .ready,
            .max_head_len = output.written().len,
            .side = .response,
        };
        const head = try std.http.Client.Response.Head.parse(try response_reader.receiveHead());

        lua.createTable(0, 3);
        lua.pushInteger(@backingInt(head.status));
        lua.setField(-2, "status");
        lua.createTable(0, 8);
        const headers = lua.getTop();
        var iter = head.iterateHeaders();
        while (iter.next()) |header| {
            const name = try arena.dupeSentinel(u8, header.name, 0);
            for (name) |*byte| byte.* = std.ascii.toLower(byte.*);
            switch (lua.getField(headers, name)) {
                .nil => {
                    lua.pop(1);
                    _ = lua.pushLString(header.value);
                },
                .string => {
                    lua.createTable(2, 0);
                    lua.pushValue(-2);
                    lua.rawSetI(-2, 1);
                    lua.remove(-2);
                    _ = lua.pushLString(header.value);
                    lua.rawSetI(-2, 2);
                },
                .table => {
                    _ = lua.pushLString(header.value);
                    lua.rawSetI(-2, @intCast(lua.rawLen(-2) + 1));
                },
                else => unreachable,
            }
            lua.setField(headers, name);
        }
        lua.setField(-2, "headers");

        var transfer_buffer: [4096]u8 = undefined;
        const body = if (method == .HEAD or head.status == .no_content or head.status == .not_modified)
            ""
        else
            try response_reader.bodyReader(&transfer_buffer, head.transfer_encoding, head.content_length)
                .allocRemaining(arena, .unlimited);
        _ = lua.pushLString(body);
        lua.setField(-2, "body");
    }
};

fn luaErrorMessage(lua: *const zlua.State) []const u8 {
    if (lua.getTop() == 0) return "no error message";
    return switch (lua.typeOf(-1)) {
        .string => lua.toLString(-1),
        else => |kind| @tagName(kind),
    };
}

const LuaSite = struct {
    // Each VM is used by one lease at a time. Pool its small allocations
    // locally so the backing GPA only tracks the VM's larger allocations.
    // Keep bucket pages at 32 KiB (well below glibc's 128 KiB mmap threshold)
    // so releasing an empty bucket does not trigger kernel mmap/munmap churn.
    const VmAllocator = std.heap.DebugAllocator(.{
        .stack_trace_frames = 0,
        .thread_safe = false,
        .backing_allocator_zeroes = false,
        .page_size = 32 * 1024,
    });

    extern fn lua_gc(state: *zlua.LuaState, what: c_int, ...) c_int;
    const LUA_GCGEN: c_int = 7;

    vm_gpa: VmAllocator,
    lua: zlua.State,
    router: Router = .empty,
    ctx: LuaContext,

    fn create(io: Io, gpa: Allocator, site: *const Site, compiled: ?[]const u8, err_out: ?*?[]u8) !*LuaSite {
        const self = try gpa.create(LuaSite);
        errdefer gpa.destroy(self);
        self.* = .{
            .vm_gpa = .init,
            .lua = .{},
            .ctx = .{
                .gpa = gpa,
                .io = io,
                .site_path = site.path,
                .router = &self.router,
                .debug = site.debug,
                .datastar_script = if (site.datastar_inspector != null) datastar_debug_script_tags else datastar_script_tag,
                .db_ctx = .{ .gpa = gpa, .io = io, .site_path = site.path },
                .stdlib_ctx = .{ .gpa = gpa, .io = io, .site_path = site.path },
                .render_state = .init(gpa),
                .json_state = .init(gpa),
            },
        };

        self.vm_gpa.backing_allocator = gpa;
        errdefer _ = self.vm_gpa.deinit();
        const lua = &self.lua;
        lua.gpa = self.vm_gpa.allocator();
        try lua.new(0);
        errdefer {
            lua.close();
            self.router.deinit(gpa);
            self.ctx.deinit();
        }
        lua.openLibs();

        if (site.debug) {
            try lua.loadBuffer(
                \\local traceback, kind, find = debug.traceback, type, string.find
                \\return function(message)
                \\    if kind(message) ~= "string" then
                \\        message = "Lua error (" .. kind(message) .. ")"
                \\    end
                \\    if find(message, "\nstack traceback:", 1, true) then return message end
                \\    return traceback(message, 2)
                \\end
            , "@twig/traceback.lua");
            try lua.pcall(0, 1, 0);
            self.ctx.traceback = lua.ref(zlua.REGISTRYINDEX);
        }

        self.ctx.bhp_render_ref = lsx.lua_render.install(lua, &self.ctx.render_state);
        http.installRequestMetatable(lua, &self.ctx.request_state);

        _ = lua.getGlobal("package");
        _ = lua.getField(-1, "preload");
        const preload = lua.getTop();

        lua.pushLightUserdata(&self.ctx);
        lua.pushCClosure(luaopen_twig, 1);
        lua.setField(preload, "twig");

        lua.pushLightUserdata(&self.ctx.json_state);
        lua.pushCClosure(luaopen_twig_json, 1);
        lua.setField(preload, "twig.json");

        stdlib.registerPreloads(lua, preload, &self.ctx.stdlib_ctx);

        try lua.loadBuffer(etlua, "@etlua.lua");
        lua.setField(preload, "etlua");
        lua.pop(1); // pop preload, leaving package on stack

        if (lua.getField(-1, "searchers") == .table) {
            const len: zlua.LuaInteger = @intCast(lua.rawLen(-1));
            lua.pushLightUserdata(&self.ctx);
            lua.pushCClosure(lsxModuleSearcher, 1);
            lua.rawSetI(-2, len + 1);
        }
        lua.pop(2); // pop searchers + package

        try registerDefaultStatic(io, gpa, site.path, &self.router);

        if (compiled) |script| {
            try lua.loadBuffer(script, site.chunk_name);
        } else {
            loadMain(io, gpa, lua, site) catch |err| {
                if (err_out) |out| out.* = gpa.dupe(u8, luaErrorMessage(lua)) catch null;
                return err;
            };
        }
        lua.pcall(0, 0, 0) catch |err| {
            const msg = luaErrorMessage(lua);
            if (err_out) |out| out.* = gpa.dupe(u8, msg) catch null;
            diagnostic.report(gpa, msg, .{
                .level = .err,
                .source = .{ .io = io, .site_path = site.path },
            });
            return err;
        };

        // Generational GC collects short-lived per-request tables and strings
        // in fast minor cycles instead of traversing long-lived site state.
        _ = lua_gc(lua.inner, LUA_GCGEN);

        return self;
    }

    fn destroy(self: *LuaSite) void {
        const gpa = self.ctx.gpa;
        self.lua.close();
        _ = self.vm_gpa.deinit();
        self.router.deinit(gpa);
        self.ctx.deinit();
        gpa.destroy(self);
    }
};

const DispatchResult = struct {
    status: std.http.Status,
    close: bool = false,
};

fn handleRequest(
    io: Io,
    arena_impl: *std.heap.ArenaAllocator,
    flate_buf: ?[]u8,
    site: *Site,
    lua_sites: *LuaPool,
    peer: net.IpAddress,
    received: std.http.Server.Request,
    reader: ?*connections.Reader,
) !bool {
    defer _ = arena_impl.reset(.{ .retain_with_limit = 1024 * 1024 });
    const arena = arena_impl.allocator();
    var req = received;
    const start_ns: i96 = if (site.debug) Io.Clock.awake.now(io).nanoseconds else 0;
    const method = req.head.method;
    const version = req.head.version;
    const target = if (site.debug) try arena.dupe(u8, req.head.target) else "";

    if (connections.unix) if (reader) |r| {
        if ((req.head.content_length orelse 0) != 0 or req.head.transfer_encoding != .none) r.begin(10000);
    };
    const request = http.Request.read(io, arena, &req, connections.unix) catch |err| {
        try io.checkCancel();
        const timed_out = if (reader) |r| r.timed_out else false;
        const status: std.http.Status = switch (@as(anyerror, err)) {
            error.StreamTooLong => .payload_too_large,
            error.HttpExpectationFailed => .expectation_failed,
            error.BodyTimeout => .request_timeout,
            error.ReadFailed => if (timed_out) .request_timeout else .bad_request,
            error.InvalidBody => .bad_request,
            else => return err,
        };
        req.head.expect = null;
        try respondText(&req, status, false);
        if (site.debug) logRequest(io, site.color, peer, method, target, version, status, Io.Clock.awake.now(io).nanoseconds - start_ns);
        return false;
    };

    const result = try dispatch(io, arena, flate_buf, site, lua_sites, &req, request);
    if (site.debug) logRequest(io, site.color, peer, method, target, version, result.status, Io.Clock.awake.now(io).nanoseconds - start_ns);
    return !result.close and req.head.keep_alive and req.server.reader.state == .ready;
}

fn formatHost(buf: []u8, peer: net.IpAddress) []const u8 {
    return switch (peer) {
        .ip4 => |ip4| std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{
            ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3],
        }) catch "-",
        .ip6 => std.fmt.bufPrint(buf, "{f}", .{peer}) catch "-",
    };
}

fn formatTimestamp(buf: []u8, unix_seconds: i64) []const u8 {
    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = if (unix_seconds > 0) @intCast(unix_seconds) else 0 };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    const month_names = [_][]const u8{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };
    const month = month_names[month_day.month.numeric() - 1];
    return std.fmt.bufPrint(buf, "{d:0>2}/{s}/{d:0>4} {d:0>2}:{d:0>2}:{d:0>2}", .{
        month_day.day_index + 1,
        month,
        year_day.year,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch "-";
}

fn formatDuration(buf: []u8, elapsed_ns: i96) []const u8 {
    const ns: u64 = if (elapsed_ns > 0) @intCast(@min(elapsed_ns, std.math.maxInt(u64))) else 0;
    if (ns < 1_000) return std.fmt.bufPrint(buf, "{d}ns", .{ns}) catch "-";
    if (ns < 1_000_000) return std.fmt.bufPrint(buf, "{d}us", .{ns / 1_000}) catch "-";
    if (ns < 1_000_000_000) {
        const ms = @as(f64, @floatFromInt(ns)) / 1_000_000.0;
        return std.fmt.bufPrint(buf, "{d:.2}ms", .{ms}) catch "-";
    }
    const s = @as(f64, @floatFromInt(ns)) / 1_000_000_000.0;
    return std.fmt.bufPrint(buf, "{d:.2}s", .{s}) catch "-";
}

fn logRoutes(arena: Allocator, r: *const Router) void {
    var list: std.ArrayList(Router.RouteInfo) = .empty;
    defer list.deinit(arena);
    r.collectRoutes(arena, &list) catch return;
    if (list.items.len == 0) return;
    log.info("registered routes ({d}):", .{list.items.len});
    for (list.items) |route| {
        if (route.static_dir) |dir| {
            log.info("  {s:<6} {s:<28} -> static({s})", .{ @tagName(route.method), route.pattern, dir });
        } else if (route.static_file) |file| {
            log.info("  {s:<6} {s:<28} -> {s}/{s}", .{ @tagName(route.method), route.pattern, file.dir, file.relative });
        } else if (route.name) |name| {
            log.info("  {s:<6} {s:<28} [{s}]", .{ @tagName(route.method), route.pattern, name });
        } else {
            log.info("  {s:<6} {s}", .{ @tagName(route.method), route.pattern });
        }
    }
}

fn logRequest(
    io: Io,
    color: bool,
    peer: net.IpAddress,
    method: std.http.Method,
    target: []const u8,
    version: std.http.Version,
    status: std.http.Status,
    elapsed_ns: i96,
) void {
    var peer_buf: [64]u8 = undefined;
    const host = formatHost(&peer_buf, peer);
    var time_buf: [32]u8 = undefined;
    const timestamp = formatTimestamp(&time_buf, Io.Timestamp.now(io, .real).toSeconds());
    var dur_buf: [32]u8 = undefined;
    const dur = formatDuration(&dur_buf, elapsed_ns);
    var target_buf: [512]u8 = undefined;
    const safe_target = error_page.sanitizeLogText(&target_buf, target);
    const code = @backingInt(status);

    if (color) {
        const ansi = if (code >= 500)
            "\x1b[1;31m"
        else if (code >= 400)
            "\x1b[33m"
        else if (code >= 300)
            "\x1b[36m"
        else
            "\x1b[32m";
        log.info("{s} - - [{s}] \"{s}{t} {s} {t}\x1b[0m\" {s}{d}\x1b[0m {s}", .{
            host, timestamp, ansi, method, safe_target, version, ansi, code, dur,
        });
    } else {
        log.info("{s} - - [{s}] \"{t} {s} {t}\" {d} {s}", .{
            host, timestamp, method, safe_target, version, code, dur,
        });
    }
}

fn loadDatastarInspector(io: Io, gpa: Allocator, arena: Allocator, site_path: []const u8) !?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ site_path, datastar_inspector_filename });
    const source = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return builtin_datastar_inspector,
        error.Canceled, error.OutOfMemory => return err,
        else => {
            log.warn("Could not load {s}: {t}, using built-in inspector", .{ path, err });
            return builtin_datastar_inspector;
        },
    };
    defer gpa.free(source);
    return try std.mem.concat(arena, u8, &.{ source, datastar_inspector_mount });
}

fn dispatch(
    io: Io,
    arena: Allocator,
    flate_buf: ?[]u8,
    site: *Site,
    lua_sites: *LuaPool,
    req: *std.http.Server.Request,
    request: http.Request,
) !DispatchResult {
    if (site.debug and std.mem.eql(u8, request.path, live_reload_path)) {
        if (request.method == .GET) {
            if (!site.reload_streams.acquire()) {
                try req.respond("Live reload stream capacity reached", .{
                    .status = .service_unavailable,
                    .extra_headers = &.{.{ .name = "Retry-After", .value = "1" }},
                });
                return .{ .status = .service_unavailable };
            }
            defer _ = site.reload_streams.active.fetchSub(1, .monotonic);
            try respondLiveReload(io, req, site);
            return .{ .status = .ok, .close = true };
        }
        try respondMethodNotAllowed(req, "GET");
        return .{ .status = .method_not_allowed };
    }

    const is_datastar = std.mem.eql(u8, request.path, datastar_path);
    const datastar_asset = if (is_datastar)
        datastar_bundle
    else if (std.mem.eql(u8, request.path, datastar_inspector_path))
        site.datastar_inspector
    else
        null;
    if (datastar_asset) |asset| {
        if (request.method == .GET or request.method == .HEAD) {
            if (is_datastar and site.datastar_gzip.len > 0 and http.acceptsGzip(request.getHeader("accept-encoding"))) {
                try req.respond(site.datastar_gzip, .{
                    .extra_headers = &.{
                        .{ .name = "Content-Type", .value = "text/javascript; charset=utf-8" },
                        .{ .name = "Content-Encoding", .value = "gzip" },
                        .{ .name = "Vary", .value = "Accept-Encoding" },
                        .{ .name = "Cache-Control", .value = "public, max-age=31536000, immutable" },
                    },
                });
                return .{ .status = .ok };
            }
            try req.respond(asset, .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/javascript; charset=utf-8" },
                    .{ .name = "Vary", .value = "Accept-Encoding" },
                    .{ .name = "Cache-Control", .value = if (is_datastar) "public, max-age=31536000, immutable" else "no-store" },
                },
            });
            return .{ .status = .ok };
        }
        try respondMethodNotAllowed(req, "GET, HEAD");
        return .{ .status = .method_not_allowed };
    }

    // Fast path for static files: match against the read-only route snapshot
    // without leasing a Lua VM or decoding query/form fields.
    if (site.has_static.load(.acquire) and (request.method == .GET or request.method == .HEAD)) {
        var static_dir: ?[]const u8 = null;
        var relative: ?[]const u8 = null;
        var custom_not_found = false;
        var custom_failure = false;
        {
            try site.static_lock.lockShared(io);
            defer site.static_lock.unlockShared(io);
            if (site.static_rev == site.revision.load(.acquire)) {
                var static_params: router.Params = .empty;
                const match = try site.static_router.findHandler(arena, request.path, request.method, &static_params);
                if (match == .handler) switch (match.handler) {
                    .static_dir => |dir| {
                        static_dir = try arena.dupe(u8, dir);
                        relative = static_params.get("path");
                        custom_not_found = site.static_custom_not_found;
                        custom_failure = site.static_custom_failure;
                    },
                    .static_file => |file| {
                        static_dir = try arena.dupe(u8, file.dir);
                        relative = try arena.dupe(u8, file.relative);
                        custom_not_found = site.static_custom_not_found;
                        custom_failure = site.static_custom_failure;
                    },
                    .lua => {},
                };
            }
        }
        if (static_dir) |directory| {
            return serveStatic(io, arena, flate_buf, site, lua_sites, req, request, directory, relative.?, custom_not_found, custom_failure);
        }
    }

    const worker = try lua_sites.lease(io, site);
    var leased = true;
    defer if (leased) lua_sites.release(io, worker);
    try worker.refresh(site);

    if (site.copyReloadError(io, arena)) |reload_err| {
        try error_page.respond(io, req, request.path, site.path, worker.active.ctx.gpa, true, reload_err);
        return .{ .status = .internal_server_error };
    }

    const lua = &worker.active.lua;
    var params: router.Params = .empty;
    const match = try worker.active.router.findHandler(arena, request.path, request.method, &params);
    const handler = switch (match) {
        .handler => |handler| handler,
        .not_found => {
            if (!try respondCustomError(arena, flate_buf, worker.active, req, request, params, null, .not_found)) {
                try req.respond(not_found, .{
                    .status = .not_found,
                    .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }},
                });
            }
            return .{ .status = .not_found };
        },
        .method_not_allowed => |methods| {
            var allow: std.ArrayList(u8) = .empty;
            var iter = methods.iterator();
            while (iter.next()) |method| {
                if (allow.items.len != 0) try allow.appendSlice(arena, ", ");
                try allow.appendSlice(arena, @tagName(method));
            }
            try respondMethodNotAllowed(req, allow.items);
            return .{ .status = .method_not_allowed };
        },
    };

    switch (handler) {
        .static_dir => |dir| {
            const directory = try arena.dupe(u8, dir);
            const custom_not_found = worker.active.ctx.on_not_found != null;
            const custom_failure = !site.debug and worker.active.ctx.on_internal_server_error != null;
            const relative = params.get("path").?;
            lua_sites.release(io, worker);
            leased = false;
            return serveStatic(io, arena, flate_buf, site, lua_sites, req, request, directory, relative, custom_not_found, custom_failure);
        },
        .static_file => |file| {
            const directory = try arena.dupe(u8, file.dir);
            const relative = try arena.dupe(u8, file.relative);
            const custom_not_found = worker.active.ctx.on_not_found != null;
            const custom_failure = !site.debug and worker.active.ctx.on_internal_server_error != null;
            lua_sites.release(io, worker);
            leased = false;
            return serveStatic(io, arena, flate_buf, site, lua_sites, req, request, directory, relative, custom_not_found, custom_failure);
        },
        .lua => {},
    }

    const fields = request.decodeFields(arena) catch |err| switch (err) {
        error.InvalidEncoding, error.InvalidSignals, error.InvalidJson => {
            try respondText(req, .bad_request, true);
            return .{ .status = .bad_request };
        },
        else => return err,
    };

    var active_req: http.ActiveRequest = .{
        .arena = arena,
        .request = request,
        .params = params,
        .fields = fields,
    };
    worker.active.ctx.request_state.active = &active_req;
    defer worker.active.ctx.request_state.active = null;

    const stack = lua.getTop();
    defer lua.pop(lua.getTop() - stack);
    const traceback = pushTraceback(lua, worker.active.ctx.traceback);
    http.Request.pushLuaLazy(lua);
    const req_idx = lua.getTop();

    var short_circuited = false;
    for (worker.active.ctx.before_hooks.items) |hook| {
        _ = lua.rawGetI(zlua.REGISTRYINDEX, @intCast(hook));
        lua.pushValue(req_idx);
        lua.pcall(1, 1, traceback) catch {
            try io.checkCancel();
            try respondHandlerError(arena, flate_buf, worker.active, req, request, params, fields, luaErrorMessage(lua));
            return .{ .status = .internal_server_error };
        };
        if (lua.typeOf(-1) != .nil) {
            short_circuited = true;
            break;
        }
        lua.pop(1);
    }

    if (!short_circuited) {
        _ = lua.rawGetI(zlua.REGISTRYINDEX, @intCast(handler.lua));
        lua.pushValue(req_idx);
        lua.pcall(1, 1, traceback) catch {
            try io.checkCancel();
            try respondHandlerError(arena, flate_buf, worker.active, req, request, params, fields, luaErrorMessage(lua));
            return .{ .status = .internal_server_error };
        };
    }

    if (lua.typeOf(-1) == .function) {
        if (request.method == .HEAD) {
            try req.respond("", .{
                .extra_headers = &stream_headers,
                .keep_alive = false,
                .transfer_encoding = .chunked,
            });
            return .{ .status = .ok, .close = true };
        }

        if (!site.streams.acquire()) {
            try req.respond("Datastar stream capacity reached", .{
                .status = .service_unavailable,
                .extra_headers = &.{.{ .name = "Retry-After", .value = "1" }},
            });
            return .{ .status = .service_unavailable };
        }
        defer _ = site.streams.active.fetchSub(1, .monotonic);
        try respondDatastarStream(io, worker.active.ctx.gpa, site.path, &site.shutdown, req, lua);
        return .{ .status = .ok, .close = true };
    }

    if (worker.active.ctx.after_hooks.items.len > 0) {
        normalizeResponseTableForHooks(lua, .ok);
        for (worker.active.ctx.after_hooks.items) |hook| {
            const resp_idx = lua.getTop();
            _ = lua.rawGetI(zlua.REGISTRYINDEX, @intCast(hook));
            lua.pushValue(req_idx);
            lua.pushValue(resp_idx);
            lua.pcall(2, 1, traceback) catch {
                try io.checkCancel();
                try respondHandlerError(arena, flate_buf, worker.active, req, request, params, fields, luaErrorMessage(lua));
                return .{ .status = .internal_server_error };
            };
            if (lua.typeOf(-1) != .nil) {
                lua.remove(resp_idx);
            } else {
                lua.pop(1);
            }
        }
    }

    var response = http.Response.fromLua(lua, arena, request.path, .ok) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            const message = try std.fmt.allocPrint(arena, "Invalid Twig handler response: {t}", .{err});
            try respondHandlerError(arena, flate_buf, worker.active, req, request, params, fields, message);
            return .{ .status = .internal_server_error };
        },
    };
    if (site.debug and request.method == .GET and request.getHeader("datastar-request") == null) {
        response.body = try injectLiveReload(arena, response);
    }
    const allow_gzip = http.acceptsGzip(request.getHeader("accept-encoding"));
    try response.send(req, arena, flate_buf, allow_gzip);
    return .{ .status = response.status };
}

fn normalizeResponseTableForHooks(lua: *const zlua.State, default_status: std.http.Status) void {
    switch (lua.typeOf(-1)) {
        .string, .number => {
            lua.createTable(0, 3);
            const tbl = lua.getTop();
            lua.pushInteger(@backingInt(default_status));
            lua.setField(tbl, "status");
            lua.pushValue(tbl - 1);
            lua.setField(tbl, "body");
            lua.createTable(0, 2);
            lua.setField(tbl, "headers");
            lua.remove(tbl - 1);
        },
        .table => {
            const tbl = lua.getTop();
            if (lua.getField(tbl, "status") == .nil) {
                lua.pop(1);
                lua.pushInteger(@backingInt(default_status));
                lua.setField(tbl, "status");
            } else {
                lua.pop(1);
            }
            if (lua.getField(tbl, "headers") == .nil) {
                lua.pop(1);
                lua.createTable(0, 2);
                lua.setField(tbl, "headers");
            } else {
                lua.pop(1);
            }
        },
        else => {},
    }
}

fn serveStatic(
    io: Io,
    arena: Allocator,
    flate_buf: ?[]u8,
    site: *Site,
    lua_sites: *LuaPool,
    req: *std.http.Server.Request,
    request: http.Request,
    directory: []const u8,
    relative: []const u8,
    custom_not_found: bool,
    custom_failure: bool,
) !DispatchResult {
    const status = try static_files.respond(io, arena, flate_buf, site.path, directory, relative, req, request);
    if (status == .not_found or status == .internal_server_error) {
        if (if (status == .not_found) custom_not_found else custom_failure) {
            const error_worker = try lua_sites.lease(io, site);
            defer lua_sites.release(io, error_worker);
            try error_worker.refresh(site);
            var static_params: router.Params = .empty;
            try static_params.put(arena, "path", relative);
            if (try respondCustomError(arena, flate_buf, error_worker.active, req, request, static_params, null, status))
                return .{ .status = status };
        }
        try respondText(req, status, true);
    }
    return .{ .status = status };
}

fn injectLiveReload(arena: Allocator, response: http.Response) ![]const u8 {
    var is_html = false;
    for (response.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "content-type")) {
            is_html = std.ascii.startsWithIgnoreCase(header.value, "text/html");
            break;
        }
    }
    if (!is_html) return response.body;
    if (std.mem.lastIndexOf(u8, response.body, "</body>")) |pos| {
        return try std.mem.concat(arena, u8, &.{
            response.body[0..pos],
            error_page.live_reload_script,
            response.body[pos..],
        });
    }
    return response.body;
}

fn respondLiveReload(io: Io, req: *std.http.Server.Request, site: *Site) Io.Cancelable!void {
    if (site.shutdown.isSet()) return;
    var buffer: [512]u8 = undefined;
    var body = req.respondStreaming(&buffer, .{ .respond_options = .{
        .keep_alive = false,
        .extra_headers = &stream_headers,
    } }) catch return;

    var current = site.revision.load(.acquire);
    var msg_buf: [64]u8 = undefined;
    const init_msg = std.fmt.bufPrint(&msg_buf, "retry: 500\ndata: {d}\n\n", .{current}) catch return;
    body.writer.writeAll(init_msg) catch return;
    body.writer.flush() catch return;
    body.flush() catch return;

    while (!site.shutdown.isSet()) {
        site.shutdown.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(150), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
        };
        if (site.shutdown.isSet()) break;
        const next = site.revision.load(.acquire);
        if (next != current) {
            current = next;
            const ev = std.fmt.bufPrint(&msg_buf, "event: reload\ndata: {d}\n\n", .{current}) catch return;
            body.writer.writeAll(ev) catch return;
            body.writer.flush() catch return;
            body.flush() catch return;
        }
    }
}

fn respondHandlerError(
    arena: Allocator,
    flate_buf: ?[]u8,
    active: *LuaSite,
    req: *std.http.Server.Request,
    request: http.Request,
    params: router.Params,
    fields: http.Request.DecodedFields,
    message: []const u8,
) !void {
    if (try respondCustomError(arena, flate_buf, active, req, request, params, fields, .internal_server_error)) {
        error_page.logRequestError(active.ctx.io, active.ctx.gpa, active.ctx.site_path, request.method, request.path, message);
    } else {
        try error_page.respond(active.ctx.io, req, request.path, active.ctx.site_path, active.ctx.gpa, active.ctx.debug, message);
    }
}

fn respondCustomError(
    arena: Allocator,
    flate_buf: ?[]u8,
    active: *LuaSite,
    req: *std.http.Server.Request,
    request: http.Request,
    params: router.Params,
    decoded: ?http.Request.DecodedFields,
    status: std.http.Status,
) !bool {
    const ctx = &active.ctx;
    const reference = switch (status) {
        .not_found => ctx.on_not_found,
        .internal_server_error => if (ctx.debug) null else ctx.on_internal_server_error,
        else => unreachable,
    } orelse return false;
    const fields = decoded orelse request.decodeFields(arena) catch |err| switch (err) {
        error.InvalidEncoding, error.InvalidSignals, error.InvalidJson => return false,
        else => return err,
    };

    const lua = &active.lua;
    const prev_active = ctx.request_state.active;
    var active_req: http.ActiveRequest = .{
        .arena = arena,
        .request = request,
        .params = params,
        .fields = fields,
    };
    ctx.request_state.active = &active_req;
    defer ctx.request_state.active = prev_active;

    const stack = lua.getTop();
    defer lua.pop(lua.getTop() - stack);
    const traceback = pushTraceback(lua, ctx.traceback);
    _ = lua.rawGetI(zlua.REGISTRYINDEX, reference);
    http.Request.pushLuaLazy(lua);
    lua.pcall(1, 1, traceback) catch {
        try ctx.io.checkCancel();
        var note_buf: [64]u8 = undefined;
        const note = std.fmt.bufPrint(&note_buf, "while running custom {d} error handler", .{@backingInt(status)}) catch null;
        diagnostic.report(ctx.gpa, luaErrorMessage(lua), .{
            .level = .warn,
            .note = note,
            .source = .{ .io = ctx.io, .site_path = ctx.site_path },
        });
        return false;
    };
    var response = http.Response.fromLua(lua, arena, "", status) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            log.warn("Invalid custom {d} response: {t}", .{ @backingInt(status), err });
            return false;
        },
    };
    if (response.status != status) {
        log.warn("Custom {d} handler returned status {d}", .{ @backingInt(status), @backingInt(response.status) });
        return false;
    }
    if (status == .internal_server_error) {
        for (response.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "cache-control")) break;
        } else {
            response.headers = try std.mem.concat(arena, std.http.Header, &.{
                response.headers,
                &.{.{ .name = "Cache-Control", .value = "no-store" }},
            });
        }
    }
    const allow_gzip = http.acceptsGzip(request.getHeader("accept-encoding"));
    try response.send(req, arena, flate_buf, allow_gzip);
    return true;
}

fn respondText(req: *std.http.Server.Request, status: std.http.Status, keep_alive: bool) !void {
    try req.respond(status.phrase().?, .{
        .status = status,
        .keep_alive = keep_alive,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "text/plain; charset=utf-8" }},
    });
}

fn respondMethodNotAllowed(req: *std.http.Server.Request, allow: []const u8) !void {
    try req.respond("Method Not Allowed", .{
        .status = .method_not_allowed,
        .extra_headers = &.{
            .{ .name = "Allow", .value = allow },
            .{ .name = "Content-Type", .value = "text/plain; charset=utf-8" },
        },
    });
}

const StreamBudget = struct {
    limit: usize = 0,
    active: std.atomic.Value(usize) = .init(0),

    fn acquire(self: *StreamBudget) bool {
        var active = self.active.load(.monotonic);
        while (active < self.limit) {
            active = self.active.cmpxchgWeak(active, active + 1, .monotonic, .monotonic) orelse return true;
        }
        return false;
    }
};

const stream_headers = [_]std.http.Header{
    .{ .name = "Content-Type", .value = "text/event-stream; charset=utf-8" },
    .{ .name = "Cache-Control", .value = "no-cache, no-transform" },
};

const DatastarStream = struct {
    io: Io,
    shutdown: *Io.Event,
    body: *std.http.BodyWriter,
    disconnected: bool = false,
    canceled: bool = false,
    shutting_down: bool = false,

    fn patch(self: *DatastarStream, html: []const u8) Io.Writer.Error!void {
        try writeDatastarPatch(&self.body.writer, html);
        try self.body.writer.flush();
        try self.body.flush();
    }
};

fn writeDatastarPatch(out: *Io.Writer, html: []const u8) Io.Writer.Error!void {
    try out.writeAll("event: datastar-patch-elements\n");
    var lines = std.mem.splitScalar(u8, html, '\n');
    while (lines.next()) |line| {
        const content = if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
        var segments = std.mem.splitScalar(u8, content, '\r');
        while (segments.next()) |segment| {
            var parts: [3][]const u8 = .{ "data: elements ", segment, "\n" };
            try out.writeVecAll(&parts);
        }
    }
    try out.writeAll("\n");
}

test "Datastar patches frame every line as event data" {
    var buffer: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buffer);
    try writeDatastarPatch(&out, "<div id=\"test\">\r\n\revent: content\n</div>");
    try std.testing.expectEqualStrings(
        "event: datastar-patch-elements\ndata: elements <div id=\"test\">\ndata: elements \ndata: elements event: content\ndata: elements </div>\n\n",
        out.buffered(),
    );
}

fn respondDatastarStream(
    io: Io,
    gpa: Allocator,
    site_path: []const u8,
    shutdown: *Io.Event,
    req: *std.http.Server.Request,
    lua: *const zlua.State,
) Io.Cancelable!void {
    if (shutdown.isSet()) return;
    var buffer: [4096]u8 = undefined;
    var body = req.respondStreaming(&buffer, .{ .respond_options = .{
        .keep_alive = false,
        .extra_headers = &stream_headers,
    } }) catch return;
    body.flush() catch return;

    var stream: DatastarStream = .{ .io = io, .shutdown = shutdown, .body = &body };
    const callback = lua.getTop();
    const slot = lua.newUserdata(?*DatastarStream);
    slot.* = &stream;
    const slot_index = lua.getTop();
    defer {
        // A Lua script can retain the patch closure after the response ends.
        slot.* = null;
        lua.pop(lua.getTop() - callback);
    }
    lua.pushValue(callback);
    lua.pushValue(slot_index);
    lua.pushCClosure(datastarPatch, 1);
    lua.pcall(1, 0, 0) catch {
        if (!stream.canceled and !stream.disconnected and !stream.shutting_down)
            diagnostic.report(gpa, luaErrorMessage(lua), .{
                .level = .warn,
                .note = "in Datastar stream",
                .source = .{ .io = io, .site_path = site_path },
            });
    };
    if (stream.canceled) return error.Canceled;
    if (stream.disconnected or stream.shutting_down) return;
    body.end() catch {};
}

fn datastarPatch(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const slot = lua.toUserdataT(?*DatastarStream, lua.upvalueIndex(1)) catch unreachable;
    const stream = slot.* orelse lua.Lerror("Datastar stream is closed", .{});
    if (stream.disconnected or stream.canceled or stream.shutting_down or stream.shutdown.isSet()) {
        if (stream.shutdown.isSet()) stream.shutting_down = true;
        lua.Lerror("Datastar stream is closed", .{});
    }
    const html = lua.checkLString(1);
    if (lua.getTop() >= 2) {
        const delay = lua.checkInteger(2);
        if (delay < 0) lua.Lerror("Datastar patch delay must be nonnegative", .{});
        if (delay > 0) {
            stream.shutdown.waitTimeout(stream.io, .{ .duration = .{ .raw = .fromMilliseconds(delay), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    stream.canceled = true;
                    lua.Lerror("Datastar stream canceled", .{});
                },
            };
            if (stream.shutdown.isSet()) {
                stream.shutting_down = true;
                lua.Lerror("Datastar stream is closed", .{});
            }
        }
    }
    stream.patch(html) catch {
        stream.disconnected = true;
        lua.Lerror("Datastar client disconnected", .{});
    };
    return 0;
}

const LuaContext = struct {
    gpa: std.mem.Allocator,
    io: Io,
    site_path: []const u8,
    router: *Router,
    debug: bool = false,
    datastar_script: []const u8 = datastar_script_tag,
    traceback: ?zlua.Idx = null,
    on_not_found: ?zlua.Idx = null,
    on_internal_server_error: ?zlua.Idx = null,
    db_ctx: db.Context,
    stdlib_ctx: stdlib.StdlibCtx,
    render_state: lsx.lua_render.RenderState,
    json_state: json.JsonState,
    request_state: http.RequestState = .{},
    bhp_render_ref: zlua.Idx = 0,
    before_hooks: std.ArrayListUnmanaged(zlua.Idx) = .empty,
    after_hooks: std.ArrayListUnmanaged(zlua.Idx) = .empty,
    templates: std.StringHashMapUnmanaged(zlua.Idx) = .empty,
    embeds: std.StringHashMapUnmanaged(zlua.Idx) = .empty,

    fn deinit(self: *LuaContext) void {
        {
            self.templates.lockPointers();
            defer self.templates.unlockPointers();
            var templates = self.templates.iterator();
            while (templates.next()) |entry| {
                self.gpa.free(entry.key_ptr.*);
            }
        }
        self.templates.deinit(self.gpa);
        {
            self.embeds.lockPointers();
            defer self.embeds.unlockPointers();
            var embeds = self.embeds.iterator();
            while (embeds.next()) |entry| {
                self.gpa.free(entry.key_ptr.*);
            }
        }
        self.embeds.deinit(self.gpa);
        self.before_hooks.deinit(self.gpa);
        self.after_hooks.deinit(self.gpa);
        self.render_state.deinit();
        self.json_state.deinit();
    }
};

fn pushTraceback(lua: *const zlua.State, reference: ?zlua.Idx) zlua.Idx {
    _ = lua.rawGetI(zlua.REGISTRYINDEX, reference orelse return 0);
    return lua.getTop();
}

// TODO: better error handling instead of panicking
fn luaopen_twig(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch |err| {
        lua.Lerror("%s", .{@errorName(err).ptr});
    };

    lua.loadBuffer(
        \\local emit_log = ...
        \\local function format_log(...)
        \\  local count = select("#", ...)
        \\  if count == 0 then return "" end
        \\  if count == 1 then return tostring(...) end
        \\  local parts = table.create(count, 0)
        \\  for i = 1, count do
        \\    parts[i] = tostring(select(i, ...))
        \\  end
        \\  return table.concat(parts, " ")
        \\end
        \\
        \\local M = table.create(0, 24)
        \\M.get = function(path, handler, name)
        \\  return M.route(path, "GET", handler, name)
        \\end
        \\
        \\M.post = function(path, handler, name)
        \\  return M.route(path, "POST", handler, name)
        \\end
        \\
        \\M.put = function(path, handler, name)
        \\  return M.route(path, "PUT", handler, name)
        \\end
        \\
        \\M.patch = function(path, handler, name)
        \\  return M.route(path, "PATCH", handler, name)
        \\end
        \\
        \\M.delete = function(path, handler, name)
        \\  return M.route(path, "DELETE", handler, name)
        \\end
        \\
        \\M.head = function(path, handler, name)
        \\  return M.route(path, "HEAD", handler, name)
        \\end
        \\
        \\M.options = function(path, handler, name)
        \\  return M.route(path, "OPTIONS", handler, name)
        \\end
        \\
        \\M.datastar = {
        \\  stream = function(callback)
        \\    assert(type(callback) == "function", "expected a Datastar stream callback")
        \\    return callback
        \\  end,
        \\  signals = function(request)
        \\    return request.signals
        \\  end,
        \\}
        \\
        \\local logger = {
        \\  error = function(...) emit_log(0, format_log(...)) end,
        \\  warn = function(...) emit_log(1, format_log(...)) end,
        \\  info = function(...) emit_log(2, format_log(...)) end,
        \\  debug = function(...) emit_log(3, format_log(...)) end,
        \\}
        \\logger.err = logger.error
        \\M.log = setmetatable(logger, {
        \\  __call = function(_, ...)
        \\    emit_log(2, format_log(...))
        \\  end,
        \\})
        \\
        \\return M
    , "@twig.lua") catch |err| @panic(@errorName(err));

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_log, 1);
    lua.pcall(1, 1, 0) catch |err| @panic(@errorName(err));

    const twig = lua.getTop();

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_register_route, 1);
    lua.setField(twig, "route");

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_error_handler, 1);
    lua.setField(twig, "error_handler");

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_before, 1);
    lua.setField(twig, "before");

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_after, 1);
    lua.setField(twig, "after");

    lua.pushCFunction(twig_html);
    lua.setField(twig, "html");

    lua.pushCFunction(twig_text);
    lua.setField(twig, "text");

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_cookie, 1);
    lua.setField(twig, "cookie");

    lua.loadBuffer(web_runtime, "@twig/web.lua") catch |err| @panic(@errorName(err));
    lua.pcall(0, 1, 0) catch |err| @panic(@errorName(err));
    _ = lua.getField(-1, "redirect");
    lua.setField(twig, "redirect");
    _ = lua.getField(-1, "url_builder");
    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_route_pattern, 1);
    lua.pcall(1, 1, 0) catch |err| @panic(@errorName(err));
    lua.setField(twig, "url_for");
    lua.pop(1);

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_render_lsx, 1);
    lua.setField(twig, "render");

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_component, 1);
    lua.setField(twig, "component");

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_static, 1);
    lua.setField(twig, "static");

    _ = lua.getField(twig, "datastar");
    _ = lua.pushLString(ctx.datastar_script);
    lua.pushCClosure(twig_datastar_script, 1);
    lua.setField(-2, "script");
    lua.pop(1);

    db.pushModule(&lua, &ctx.db_ctx);
    lua.setField(twig, "db");

    json.pushModule(&lua, &ctx.json_state);
    lua.setField(twig, "json");

    json.pushNull(&lua);
    lua.setField(twig, "json_null");

    _ = lua.getGlobal("bhp");
    _ = lua.getField(-1, "raw");
    lua.pushLightUserdata(ctx);
    lua.pushValue(-2); // upvalue 2: bhp.raw
    _ = lua.getGlobal("debug");
    _ = lua.getField(-1, "getinfo");
    lua.remove(-2); // upvalue 3: debug.getinfo
    lua.pushCClosure(twig_embed, 3);
    lua.setField(twig, "embed");
    lua.setField(twig, "raw");
    _ = lua.getField(-1, "escape");
    lua.setField(twig, "escape");
    lua.pop(1);

    stdlib.registerOnTwig(&lua, twig, &ctx.stdlib_ctx);

    return 1;
}

fn luaopen_twig_json(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const state = lua.toUserdataT(json.JsonState, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid json state", .{});
    };
    json.pushModule(&lua, state);
    return 1;
}

fn twig_before(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch unreachable;
    lua.checkType(1, .function);
    lua.pushValue(1);
    const ref = lua.ref(zlua.REGISTRYINDEX);
    ctx.before_hooks.append(ctx.gpa, ref) catch {
        lua.unref(zlua.REGISTRYINDEX, ref);
        lua.Lerror("failed to register before hook", .{});
    };
    return 0;
}

fn twig_after(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch unreachable;
    lua.checkType(1, .function);
    lua.pushValue(1);
    const ref = lua.ref(zlua.REGISTRYINDEX);
    ctx.after_hooks.append(ctx.gpa, ref) catch {
        lua.unref(zlua.REGISTRYINDEX, ref);
        lua.Lerror("failed to register after hook", .{});
    };
    return 0;
}

fn pushTypedResponse(
    lua: *const zlua.State,
    nargs: zlua.Idx,
    body_idx: zlua.Idx,
    status_idx: zlua.Idx,
    headers_idx: zlua.Idx,
    content_type: []const u8,
) c_int {
    const status: zlua.LuaInteger = if (nargs >= status_idx and lua.typeOf(status_idx) != .nil)
        lua.checkInteger(status_idx)
    else
        200;
    if (status < 200 or status > 599) lua.Lerror("response status must be between 200 and 599", .{});

    lua.createTable(0, 3);
    const resp = lua.getTop();
    lua.pushInteger(status);
    lua.setField(resp, "status");
    lua.pushValue(body_idx);
    lua.setField(resp, "body");

    lua.createTable(0, 2);
    const hdrs = lua.getTop();
    if (nargs >= headers_idx and lua.typeOf(headers_idx) != .nil) {
        lua.checkType(headers_idx, .table);
        lua.pushNil();
        while (lua_next(lua.inner, headers_idx) != 0) {
            lua.pushValue(-2);
            lua.pushValue(-2);
            lua.setTable(hdrs);
            lua.pop(1);
        }
    }
    _ = lua.pushLString(content_type);
    lua.setField(hdrs, "Content-Type");
    lua.setField(resp, "headers");
    return 1;
}

fn twig_html(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const nargs = lua.getTop();
    _ = lua.checkLString(1);
    return pushTypedResponse(&lua, nargs, 1, 2, 3, "text/html; charset=utf-8");
}

fn twig_text(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const nargs = lua.getTop();
    _ = lua.checkLString(1);
    return pushTypedResponse(&lua, nargs, 1, 2, 3, "text/plain; charset=utf-8");
}

fn twig_cookie(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch unreachable;
    const name = lua.checkLString(1);
    const value = lua.checkLString(2);

    var opts: http.CookieOptions = .{};
    if (lua.getTop() >= 3 and lua.typeOf(3) != .nil) {
        lua.checkType(3, .table);
        switch (lua.getField(3, "path")) {
            .nil => {},
            .boolean => if (!lua.toBoolean(-1)) {
                opts.path = null;
            } else {
                lua.pop(1);
                lua.Lerror("cookie option 'path' must be a string or false", .{});
            },
            .string => opts.path = lua.toLString(-1),
            else => {
                lua.pop(1);
                lua.Lerror("cookie option 'path' must be a string or false", .{});
            },
        }
        lua.pop(1);

        switch (lua.getField(3, "domain")) {
            .nil => {},
            .string => opts.domain = lua.toLString(-1),
            else => {
                lua.pop(1);
                lua.Lerror("cookie option 'domain' must be a string", .{});
            },
        }
        lua.pop(1);

        switch (lua.getField(3, "max_age")) {
            .nil => {},
            .number => {
                if (!lua.isInteger(-1)) {
                    lua.pop(1);
                    lua.Lerror("cookie option 'max_age' must be an integer", .{});
                }
                opts.max_age = lua.toInteger(-1);
            },
            else => {
                lua.pop(1);
                lua.Lerror("cookie option 'max_age' must be an integer", .{});
            },
        }
        lua.pop(1);

        _ = lua.getField(3, "http_only");
        opts.http_only = lua.toBoolean(-1);
        lua.pop(1);

        _ = lua.getField(3, "secure");
        opts.secure = lua.toBoolean(-1);
        lua.pop(1);

        switch (lua.getField(3, "same_site")) {
            .nil => {},
            .string => opts.same_site = lua.toLString(-1),
            else => {
                lua.pop(1);
                lua.Lerror("cookie option 'same_site' must be a string", .{});
            },
        }
        lua.pop(1);
    }

    twigCookie(&lua, ctx, name, value, opts) catch |err| {
        lua.Lerror("invalid cookie: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn twigCookie(
    lua: *const zlua.State,
    ctx: *const LuaContext,
    name: []const u8,
    value: []const u8,
    opts: http.CookieOptions,
) !void {
    const formatted = try http.formatCookie(ctx.gpa, name, value, opts);
    defer ctx.gpa.free(formatted);
    _ = lua.pushLString(formatted);
}

fn twig_log(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch @panic("invalid twig context");
    const level = lua.checkInteger(1);
    const message = lua.checkLString(2);
    switch (level) {
        0 => std.log.defaultLog(.err, .site, "{s}", .{message}),
        1 => std.log.defaultLog(.warn, .site, "{s}", .{message}),
        2 => std.log.defaultLog(.info, .site, "{s}", .{message}),
        3 => if (ctx.debug) std.log.defaultLog(.debug, .site, "{s}", .{message}),
        else => lua.Lerror("invalid log level", .{}),
    }
    return 0;
}

fn twig_datastar_script(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    lua.pushValue(lua.upvalueIndex(1));
    return 1;
}

fn twig_register_route(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch |err| {
        lua.Lerror("%s", .{@errorName(err).ptr});
    };

    const path = lua.checkLString(1);
    const method_str = lua.checkString(2);
    lua.checkType(3, .function);
    const name = if (lua.getTop() < 4 or lua.typeOf(4) == .nil) null else name: {
        lua.checkType(4, .string);
        break :name lua.toLString(4);
    };
    lua.pushValue(3); // copy handler function onto stack

    twigRegisterRoute(&lua, ctx, path, method_str, name) catch |err| {
        lua.Lerror("Failed to register route: %s", .{@errorName(err).ptr});
    };

    return 0;
}

fn twigRegisterRoute(
    lua: *const zlua.State,
    ctx: *const LuaContext,
    path: []const u8,
    method_str: [:0]const u8,
    name: ?[]const u8,
) !void {
    const handler = lua.ref(zlua.REGISTRYINDEX); // store handler into registry
    errdefer lua.unref(zlua.REGISTRYINDEX, handler);

    const method = std.meta.stringToEnum(std.http.Method, method_str) orelse {
        return error.UnknownMethod;
    };

    if (try ctx.router.addNamedRoute(ctx.gpa, path, .{ .lua = handler }, method, name)) |previous|
        releaseRoute(ctx.gpa, lua, previous);
}

fn twig_route_pattern(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch unreachable;
    lua.checkType(1, .string);
    const name = lua.toLString(1);
    if (ctx.router.named.get(name)) |pattern| {
        _ = lua.pushLString(pattern);
        return 1;
    }

    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const display_name = if (name.len > 64) name[0..64] else name;
    w.print("unknown route name `{s}{s}`\nhelp: ", .{ display_name, if (name.len > 64) "..." else "" }) catch {};
    if (ctx.router.named.count() == 0) {
        w.writeAll("no named routes are registered; pass a name as the 3rd argument, e.g. `twig.get(\"/\", handler, \"home\")`") catch {};
    } else {
        w.writeAll("registered route names: ") catch {};
        var names: [32][]const u8 = undefined;
        var n: usize = 0;
        var it = ctx.router.named.keyIterator();
        while (it.next()) |key| {
            if (n < names.len) {
                names[n] = key.*;
                n += 1;
            }
        }
        std.mem.sort([]const u8, names[0..n], {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        for (names[0..n], 0..) |route_name, i| {
            if (i > 0) w.writeAll(", ") catch break;
            w.print("`{s}`", .{route_name}) catch break;
        }
        if (ctx.router.named.count() > n) {
            w.print(" (+{d} more)", .{ctx.router.named.count() - n}) catch {};
        }
    }

    lua.pushNil();
    _ = lua.pushLString(w.buffered());
    return 2;
}

fn twig_error_handler(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch unreachable;
    const slot = switch (lua.checkInteger(1)) {
        404 => &ctx.on_not_found,
        500 => &ctx.on_internal_server_error,
        else => lua.Lerror("twig.error_handler supports status 404 or 500", .{}),
    };
    lua.checkType(2, .function);
    lua.pushValue(2);
    if (slot.*) |previous| lua.unref(zlua.REGISTRYINDEX, previous);
    slot.* = lua.ref(zlua.REGISTRYINDEX);
    return 0;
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
    const registered = registerStatic(ctx, &lua, route, directory);
    ctx.gpa.free(route);
    registered catch |err| lua.Lerror("failed to register static route: %s", .{@errorName(err).ptr});
    return 0;
}

fn registerDefaultStatic(io: Io, gpa: Allocator, site_path: []const u8, routes: *Router) !void {
    const static_root = try std.fs.path.join(gpa, &.{ site_path, "static" });
    defer gpa.free(static_root);

    const dir = Io.Dir.cwd().openDir(io, static_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return,
        else => return err,
    };
    defer dir.close(io);

    var relative: std.ArrayList(u8) = .empty;
    defer relative.deinit(gpa);
    try registerStaticDirEntries(io, gpa, dir, &relative, routes, 0);
}

fn registerStaticDirEntries(
    io: Io,
    gpa: Allocator,
    dir: Io.Dir,
    relative: *std.ArrayList(u8),
    routes: *Router,
    depth: usize,
) !void {
    if (depth >= Router.max_depth) return;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".")) continue;
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied => continue,
            else => return err,
        };

        const parent_len = relative.items.len;
        defer relative.shrinkRetainingCapacity(parent_len);
        if (parent_len > 0) try relative.append(gpa, '/');
        try relative.appendSlice(gpa, entry.name);

        switch (stat.kind) {
            .file => {
                const route_path = try std.fmt.allocPrint(gpa, "/{s}", .{relative.items});
                defer gpa.free(route_path);
                if (try routes.addStaticFile(gpa, route_path, "static", relative.items)) |previous| {
                    previous.deinit(gpa);
                }
            },
            .directory => {
                const child = dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir, error.SymLinkLoop, error.AccessDenied => continue,
                    else => return err,
                };
                defer child.close(io);
                try registerStaticDirEntries(io, gpa, child, relative, routes, depth + 1);
            },
            else => {},
        }
    }
}

fn registerStatic(ctx: *LuaContext, lua: *const zlua.State, route: []const u8, directory: []const u8) !void {
    const owned = try ctx.gpa.dupe(u8, directory);
    errdefer ctx.gpa.free(owned);
    if (try ctx.router.addRoute(ctx.gpa, route, .{ .static_dir = owned }, .GET)) |previous|
        releaseRoute(ctx.gpa, lua, previous);
}

fn releaseRoute(gpa: Allocator, lua: *const zlua.State, handler: Router.RouteHandler) void {
    switch (handler) {
        .lua => |ref| lua.unref(zlua.REGISTRYINDEX, ref),
        .static_dir, .static_file => handler.deinit(gpa),
    }
}

// Render one LSX file from the site's source directory. The file is compiled
// in the worker's existing Lua state so it can use normal Lua globals and the
// props table passed as its first argument.
fn twig_render_lsx(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid LSX render context", .{});
    };
    const relative = lua.checkString(1);
    if (lua.getTop() < 2) lua.pushNil();

    // Raise the Lua error after renderLsx has released its temporary allocations.
    renderLsx(&lua, ctx, relative) catch lua.@"error"();
    return 1;
}

fn twig_embed(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid embed context", .{});
    };
    const raw_path = lua.checkString(1);
    embedFile(&lua, ctx, raw_path) catch {
        const msg = lua.checkString(-1);
        lua.Lerror("%s", .{msg.ptr});
    };
    return 1;
}

fn getCallerRelativePath(lua: *const zlua.State, ctx: *const LuaContext, out_buf: []u8) []const u8 {
    lua.pushValue(lua.upvalueIndex(3)); // debug.getinfo
    lua.pushInteger(2); // caller of twig.embed
    _ = lua.pushString("S");
    lua.pcall(2, 1, 0) catch {
        lua.pop(1);
        return "";
    };
    defer lua.pop(1);
    if (lua.typeOf(-1) != .table) return "";
    if (lua.getField(-1, "source") != .string) {
        lua.pop(1);
        return "";
    }
    defer lua.pop(1);
    const raw = lua.toLString(-1);
    if (raw.len == 0 or raw[0] != '@') return "";
    var file = raw[1..];

    var site = ctx.site_path;
    while (site.len > 1 and site[site.len - 1] == '/') site = site[0 .. site.len - 1];

    if (std.mem.eql(u8, site, ".")) {
        if (std.mem.startsWith(u8, file, "./")) file = file[2..];
    } else if (std.mem.startsWith(u8, file, site) and file.len > site.len and file[site.len] == '/') {
        file = file[site.len + 1 ..];
    } else if (std.mem.startsWith(u8, site, "./")) {
        const trimmed = site[2..];
        if (std.mem.startsWith(u8, file, trimmed) and file.len > trimmed.len and file[trimmed.len] == '/') {
            file = file[trimmed.len + 1 ..];
        }
    }

    if (file.len == 0 or file.len > out_buf.len) return "";
    for (file, 0..) |b, i| out_buf[i] = if (b == '\\') '/' else b;
    return out_buf[0..file.len];
}

fn normalizeSiteRelativePath(out_buf: []u8, base_dir: []const u8, rel_path: []const u8) error{InvalidPath}![:0]const u8 {
    if (rel_path.len == 0 or std.mem.indexOfAny(u8, rel_path, "\\\x00") != null) return error.InvalidPath;

    var segs: [128][]const u8 = undefined;
    var depth: usize = 0;

    if (rel_path[0] != '/' and base_dir.len > 0) {
        var base_it = std.mem.tokenizeScalar(u8, base_dir, '/');
        while (base_it.next()) |seg| {
            if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return error.InvalidPath;
            if (depth >= segs.len) return error.InvalidPath;
            segs[depth] = seg;
            depth += 1;
        }
    }

    var it = std.mem.splitScalar(u8, rel_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (depth == 0) return error.InvalidPath;
            depth -= 1;
            continue;
        }
        if (depth >= segs.len) return error.InvalidPath;
        segs[depth] = seg;
        depth += 1;
    }
    if (depth == 0) return error.InvalidPath;

    var len: usize = 0;
    for (segs[0..depth], 0..) |seg, i| {
        if (i > 0) {
            if (len + 1 >= out_buf.len) return error.InvalidPath;
            out_buf[len] = '/';
            len += 1;
        }
        if (len + seg.len >= out_buf.len) return error.InvalidPath;
        @memcpy(out_buf[len .. len + seg.len], seg);
        len += seg.len;
    }
    out_buf[len] = 0;
    const result: [:0]const u8 = out_buf[0..len :0];
    if (!stdlib.isSafeRelativePath(result)) return error.InvalidPath;
    return result;
}

fn embedFile(lua: *const zlua.State, ctx: *LuaContext, raw_path: [:0]const u8) error{EmbedFailed}!void {
    var caller_buf: [512]u8 = undefined;
    const caller_file = getCallerRelativePath(lua, ctx, &caller_buf);
    const caller_dir: []const u8 = if (std.mem.lastIndexOfScalar(u8, caller_file, '/')) |slash|
        caller_file[0..slash]
    else
        "";

    var primary_buf: [512]u8 = undefined;
    const primary = normalizeSiteRelativePath(&primary_buf, caller_dir, raw_path) catch {
        _ = lua.pushfString("invalid embed path `%s` (must stay inside the site directory)", .{raw_path.ptr});
        return error.EmbedFailed;
    };

    var fallback_buf: [512]u8 = undefined;
    const fallback: ?[:0]const u8 = if (caller_dir.len > 0 and raw_path[0] != '/' and raw_path[0] != '.')
        normalizeSiteRelativePath(&fallback_buf, "", raw_path) catch null
    else
        null;

    if (ctx.embeds.get(primary)) |raw_ref| {
        _ = lua.rawGetI(zlua.REGISTRYINDEX, raw_ref);
        return;
    }
    if (fallback) |fb| {
        if (!std.mem.eql(u8, fb, primary)) {
            if (ctx.embeds.get(fb)) |raw_ref| {
                _ = lua.rawGetI(zlua.REGISTRYINDEX, raw_ref);
                return;
            }
        }
    }

    var resolved: [:0]const u8 = primary;
    const file = stdlib.openSafeSiteFile(ctx.io, ctx.site_path, primary) catch |err| blk: {
        if (err == error.Canceled) ctx.io.recancel();
        if (err == error.FileNotFound) {
            if (fallback) |fb| {
                if (!std.mem.eql(u8, fb, primary)) {
                    if (stdlib.openSafeSiteFile(ctx.io, ctx.site_path, fb)) |fb_file| {
                        resolved = fb;
                        break :blk fb_file;
                    } else |fb_err| {
                        if (fb_err == error.Canceled) ctx.io.recancel();
                    }
                }
            }
        }
        var msg_buf: [512]u8 = undefined;
        var w: Io.Writer = .fixed(&msg_buf);
        w.print("could not read embedded file `{s}`: {t}", .{ primary, err }) catch {};
        if (fallback) |fb| {
            if (!std.mem.eql(u8, fb, primary) and caller_file.len > 0) {
                w.print("\nhelp: looked for `{s}` (relative to `{s}`) and `{s}` (from site root)", .{ primary, caller_file, fb }) catch {};
            }
        } else if (caller_file.len > 0) {
            w.print("\nhelp: resolved relative to `{s}`", .{caller_file}) catch {};
        }
        _ = lua.pushLString(w.buffered());
        return error.EmbedFailed;
    };
    defer file.close(ctx.io);

    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(ctx.io, &read_buf);
    const data = reader.interface.allocRemaining(ctx.gpa, .limited(4 * 1024 * 1024)) catch |err| {
        if (err == error.Canceled) ctx.io.recancel();
        _ = lua.pushfString("could not read embedded file `%s`: %s", .{ resolved.ptr, @errorName(err).ptr });
        return error.EmbedFailed;
    };
    defer ctx.gpa.free(data);

    lua.pushValue(lua.upvalueIndex(2)); // bhp.raw
    _ = lua.pushLString(data);
    lua.pcall(1, 1, 0) catch return error.EmbedFailed;

    if (ctx.embeds.count() < 256) cacheEmbed(lua, ctx, resolved) catch {};
}

fn cacheEmbed(lua: *const zlua.State, ctx: *LuaContext, path: []const u8) !void {
    const owned = try ctx.gpa.dupe(u8, path);
    errdefer ctx.gpa.free(owned);
    try ctx.embeds.ensureUnusedCapacity(ctx.gpa, 1);
    lua.pushValue(-1);
    const raw_ref = lua.ref(zlua.REGISTRYINDEX);
    ctx.embeds.putAssumeCapacityNoClobber(owned, raw_ref);
}

fn twig_component(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid LSX component context", .{});
    };
    const relative = lua.checkString(1);
    getOrLoadTemplate(&lua, ctx, relative) catch lua.@"error"();
    return 1;
}

fn lsxModuleSearcher(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid LSX module context", .{});
    };
    const modname = lua.checkLString(1);
    const base = if (std.mem.endsWith(u8, modname, ".lsx"))
        modname[0 .. modname.len - ".lsx".len]
    else
        modname;

    var rel_buf: [512]u8 = undefined;
    if (base.len == 0 or base.len + ".lsx".len >= rel_buf.len) {
        _ = lua.pushString("\n\tno lsx file (invalid module name)");
        return 1;
    }
    for (base, 0..) |b, i| {
        rel_buf[i] = if (b == '.') '/' else b;
    }
    @memcpy(rel_buf[base.len .. base.len + ".lsx".len], ".lsx");
    const rel_len = base.len + ".lsx".len;
    rel_buf[rel_len] = 0;
    const relative: [:0]const u8 = rel_buf[0..rel_len :0];

    const file_found: ?[:0]const u8 = blk: {
        if (stdlib.isSafeRelativePath(relative)) {
            if (stdlib.openSafeSiteFile(ctx.io, ctx.site_path, relative)) |file| {
                file.close(ctx.io);
                break :blk relative;
            } else |err| {
                if (err == error.Canceled) ctx.io.recancel();
            }
        }
        if (!std.mem.startsWith(u8, relative, "templates/")) {
            var tpl_buf: [544]u8 = undefined;
            const prefix = "templates/";
            if (prefix.len + rel_len < tpl_buf.len) {
                @memcpy(tpl_buf[0..prefix.len], prefix);
                @memcpy(tpl_buf[prefix.len .. prefix.len + rel_len], relative);
                const tpl_len = prefix.len + rel_len;
                tpl_buf[tpl_len] = 0;
                const tpl_rel: [:0]const u8 = tpl_buf[0..tpl_len :0];
                if (stdlib.isSafeRelativePath(tpl_rel)) {
                    if (stdlib.openSafeSiteFile(ctx.io, ctx.site_path, tpl_rel)) |file| {
                        file.close(ctx.io);
                        _ = lua.pushLightUserdata(ctx);
                        lua.pushCClosure(lsxModuleLoader, 1);
                        _ = lua.pushLString(tpl_rel);
                        return 2;
                    } else |err| {
                        if (err == error.Canceled) ctx.io.recancel();
                    }
                }
            }
        }
        break :blk null;
    };

    const resolved = file_found orelse {
        _ = lua.pushfString("\n\tno lsx file '%s'", .{relative.ptr});
        return 1;
    };

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(lsxModuleLoader, 1);
    _ = lua.pushLString(resolved);
    return 2;
}

fn lsxModuleLoader(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid LSX component context", .{});
    };
    const relative = lua.checkString(2);
    getOrLoadTemplate(&lua, ctx, relative) catch lua.@"error"();
    return 1;
}

fn getOrLoadTemplate(lua: *const zlua.State, ctx: *LuaContext, relative: [:0]const u8) error{RenderFailed}!void {
    if (ctx.templates.get(relative)) |func_ref| {
        _ = lua.rawGetI(zlua.REGISTRYINDEX, func_ref);
    } else {
        try loadTemplate(lua, ctx, relative);
        if (ctx.templates.count() < 256) cacheTemplate(lua, ctx, relative) catch {};
    }
}

fn renderLsx(lua: *const zlua.State, ctx: *LuaContext, relative: [:0]const u8) error{RenderFailed}!void {
    const traceback = pushTraceback(lua, ctx.traceback);
    try getOrLoadTemplate(lua, ctx, relative);
    lua.pushValue(2);
    lua.pcall(1, 1, traceback) catch return error.RenderFailed;
    const node = lua.getTop();

    _ = lua.rawGetI(zlua.REGISTRYINDEX, ctx.bhp_render_ref);
    lua.pushValue(node);
    lua.pcall(1, 1, traceback) catch return error.RenderFailed;
}

fn cacheTemplate(lua: *const zlua.State, ctx: *LuaContext, path: []const u8) !void {
    const owned = try ctx.gpa.dupe(u8, path);
    errdefer ctx.gpa.free(owned);
    try ctx.templates.ensureUnusedCapacity(ctx.gpa, 1);
    lua.pushValue(-1);
    const func_ref = lua.ref(zlua.REGISTRYINDEX);
    ctx.templates.putAssumeCapacityNoClobber(owned, func_ref);
}

fn loadTemplate(lua: *const zlua.State, ctx: *const LuaContext, relative: [:0]const u8) error{RenderFailed}!void {
    if (relative.len == 0 or !stdlib.isSafeRelativePath(relative)) {
        _ = lua.pushfString("invalid LSX path '%s'", .{relative.ptr});
        return error.RenderFailed;
    }

    var arena_impl: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const file_path = std.fs.path.join(arena, &.{ ctx.site_path, relative }) catch {
        _ = lua.pushString("could not build LSX path");
        return error.RenderFailed;
    };

    const file = stdlib.openSafeSiteFile(ctx.io, ctx.site_path, relative) catch |err| {
        if (err == error.Canceled) ctx.io.recancel();
        _ = lua.pushfString("could not read LSX file '%s': %s", .{ relative.ptr, @errorName(err).ptr });
        return error.RenderFailed;
    };
    defer file.close(ctx.io);

    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(ctx.io, &read_buf);
    const source = reader.interface.allocRemaining(arena, .limited(4 * 1024 * 1024)) catch |err| {
        if (err == error.Canceled) ctx.io.recancel();
        _ = lua.pushfString("could not read LSX file '%s': %s", .{ relative.ptr, @errorName(err).ptr });
        return error.RenderFailed;
    };

    const filename = lsx.safeName(arena, file_path) catch {
        _ = lua.pushString("could not normalize LSX filename");
        return error.RenderFailed;
    };

    var diag: lsx.Diagnostics = .{};
    const generated = lsx.transpileLSXWithOptions(arena, source, filename, .{
        .diagnostics = &diag,
        .fold_static = true,
    }) catch |err| {
        if (err == error.BadSyntax) {
            const formatted = std.fmt.allocPrint(arena, "{f}", .{diag}) catch "LSX syntax error";
            _ = lua.pushLString(formatted);
        } else {
            _ = lua.pushfString("could not transpile LSX file '%s': %s", .{ relative.ptr, @errorName(err).ptr });
        }
        return error.RenderFailed;
    };

    _ = lua.getGlobal("bhp");
    _ = lua.getField(-1, "_sources");
    _ = lua.pushLString(filename);
    _ = lua.pushLString(source);
    lua.setTable(-3);
    lua.pop(2);

    const chunk_name = std.fmt.allocPrintSentinel(arena, "@{s}", .{filename}, 0) catch {
        _ = lua.pushString("could not allocate LSX chunk name");
        return error.RenderFailed;
    };

    lua.loadBuffer(generated, chunk_name) catch return error.RenderFailed;
    // Evaluate the folded factory once to bind static `bhp.raw` chunks as
    // upvalues and push the reusable template function onto the stack.
    lua.pcall(0, 1, 0) catch return error.RenderFailed;
}

const not_found =
    \\<html>
    \\  <h1>404 not found!</h1>
    \\</html>
    \\
;

test "LSX escapes interpolated text and attributes while preserving trusted markup" {
    var lua: zlua.State = .{ .gpa = std.testing.allocator };
    try lua.new(0);
    defer lua.close();
    lua.openLibs();
    var render_state = lsx.lua_render.RenderState.init(std.testing.allocator);
    defer render_state.deinit();
    _ = lsx.lua_render.install(&lua, &render_state);

    const source =
        \\local text = [["A & B" < C]]
        \\return <><p title={text}>{text} &amp;</p><p title="A &amp; B" /><p class={{text}} />{bhp.raw("<em>trusted</em>")}</>
    ;
    const generated = try lsx.transpileLSX(std.testing.allocator, source, "test.lsx");
    defer std.testing.allocator.free(generated);

    _ = lua.getGlobal("bhp");
    _ = lua.getField(-1, "_sources");
    _ = lua.pushLString(source);
    lua.setField(-2, "test.lsx");
    lua.pop(1);
    _ = lua.getField(-1, "render");
    try lua.loadBuffer(generated, "@test.lsx");
    try lua.pcall(0, 1, 0);
    try lua.pcall(1, 1, 0);

    try std.testing.expectEqualStrings(
        "<p title=\"&quot;A &amp; B&quot; &lt; C\">&quot;A &amp; B&quot; &lt; C&amp;</p>" ++
            "<p title=\"A &amp; B\"></p><p class=\"&quot;A &amp; B&quot; &lt; C\"></p><em>trusted</em>",
        lua.toLString(-1),
    );
}

test "debug access log formats IPv4 host and timestamp" {
    var host_buf: [64]u8 = undefined;
    const addr = try net.IpAddress.parseIp4("127.0.0.1", 54321);
    try std.testing.expectEqualStrings("127.0.0.1", formatHost(&host_buf, addr));

    var time_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("01/Jan/1970 00:00:00", formatTimestamp(&time_buf, 0));
    try std.testing.expectEqualStrings("13/Dec/2026 09:15:42", formatTimestamp(&time_buf, 1797153342));
}

test "loadDatastarInspector falls back to built-in inspector" {
    var arena_impl: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const loaded = (try loadDatastarInspector(std.testing.io, std.testing.allocator, arena, "examples/drive")) orelse
        return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, loaded, "twig-datastar-inspector") != null);
}

test "HTTP helpers, hooks, cookies, multipart, gzip, and namespaced stdlib end-to-end" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var site_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const site_len = try tmp.dir.realPath(io, &site_path_buf);
    const site_dir = site_path_buf[0..site_len];

    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "site-file-data" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.lua",
        .data =
        \\local twig = require("twig")
        \\local crypto = require("twig.crypto")
        \\local json_mod = require("twig.json")
        \\
        \\twig.before(function(req)
        \\  if req.path == "/blocked" then
        \\    return twig.text("denied", 403, { ["X-Blocked"] = "yes" })
        \\  end
        \\end)
        \\
        \\twig.after(function(req, resp)
        \\  resp.headers["X-After"] = req.method
        \\end)
        \\
        \\twig.get("/blocked", function() return "unreachable" end)
        \\
        \\twig.put("/items/:id", function(req)
        \\  return twig.json({
        \\    id = req.params.id,
        \\    name = req.json and req.json.name or nil,
        \\    cookie = req.cookies.sid,
        \\    url = twig.url_for("item_put", { id = req.params.id }),
        \\  })
        \\end, "item_put")
        \\
        \\twig.patch("/patch", function() return twig.text("patched", 200) end)
        \\twig.delete("/del", function() return { status = 204 } end)
        \\twig.options("/opt", function() return twig.text("ok", 200) end)
        \\
        \\twig.get("/html", function()
        \\  local set_cookie = twig.cookie("sid", crypto.sign_cookie("u1", "sec"), {
        \\    http_only = true,
        \\    same_site = "Lax",
        \\  })
        \\  return twig.html("<p>" .. twig.escape("<script>") .. "</p>", 201, {
        \\    ["Set-Cookie"] = set_cookie,
        \\  })
        \\end)
        \\
        \\twig.post("/upload", function(req)
        \\  local mp = req.multipart
        \\  return twig.json({
        \\    title = mp.fields.title,
        \\    filename = mp.files[1].filename,
        \\    size = #mp.files[1].data,
        \\  })
        \\end)
        \\
        \\twig.get("/big", function()
        \\  return twig.text(string.rep("twig-gzip-compressible-", 60))
        \\end)
        \\
        \\twig.get("/stdlib", function()
        \\  local data = twig.fs.read_file("note.txt")
        \\  local ok_trav, err_trav = pcall(twig.render, "../outside.lsx")
        \\  assert(not ok_trav and err_trav:find("invalid LSX path", 1, true))
        \\  return json_mod({
        \\    slug = twig.url.slugify("Hello, Twig!"),
        \\    sha = twig.crypto.sha256("abc"),
        \\    iso = twig.time.iso_date(0),
        \\    data = data,
        \\  })
        \\end)
        \\
        \\twig.get("/plain/:name", function(req)
        \\  return req.params.name
        \\end)
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "test.lua",
        .data =
        \\local client = ...
        \\local blocked = client:get("/blocked")
        \\assert(blocked.status == 403 and blocked.body == "denied")
        \\assert(blocked.headers["x-blocked"] == "yes" and blocked.headers["x-after"] == "GET")
        \\
        \\local put_res = client:request("PUT", "/items/42", {
        \\  headers = {
        \\    ["Content-Type"] = "application/json",
        \\    ["Cookie"] = "sid=tok99",
        \\  },
        \\  body = '{"name":"widget"}',
        \\})
        \\assert(put_res.status == 200 and put_res.headers["x-after"] == "PUT")
        \\assert(put_res.body:find('"id":"42"', 1, true))
        \\assert(put_res.body:find('"name":"widget"', 1, true))
        \\assert(put_res.body:find('"cookie":"tok99"', 1, true))
        \\assert(put_res.body:find('"url":"/items/42"', 1, true))
        \\
        \\local bad_json = client:request("PUT", "/items/42", {
        \\  headers = { ["Content-Type"] = "application/json" },
        \\  body = "{bad",
        \\})
        \\assert(bad_json.status == 400)
        \\
        \\assert(client:request("PATCH", "/patch").body == "patched")
        \\assert(client:request("DELETE", "/del").status == 204)
        \\assert(client:request("OPTIONS", "/opt").status == 200)
        \\
        \\local html = client:get("/html")
        \\assert(html.status == 201 and html.body == "<p>&lt;script&gt;</p>")
        \\assert(html.headers["content-type"] == "text/html; charset=utf-8")
        \\assert(html.headers["set-cookie"]:find("sid=", 1, true) and html.headers["set-cookie"]:find("HttpOnly", 1, true))
        \\
        \\local mp_body = table.concat({
        \\  "--XYZ",
        \\  'Content-Disposition: form-data; name="title"',
        \\  "",
        \\  "Doc",
        \\  "--XYZ",
        \\  'Content-Disposition: form-data; name="file"; filename="a.txt"',
        \\  "Content-Type: text/plain",
        \\  "",
        \\  "hello",
        \\  "--XYZ--",
        \\  "",
        \\}, "\r\n")
        \\local up = client:post("/upload", {
        \\  headers = { ["Content-Type"] = "multipart/form-data; boundary=XYZ" },
        \\  body = mp_body,
        \\})
        \\assert(up.status == 200 and up.body:find('"title":"Doc"', 1, true) and up.body:find('"filename":"a.txt"', 1, true) and up.body:find('"size":5', 1, true))
        \\
        \\local gz = client:get("/big", { headers = { ["Accept-Encoding"] = "gzip" } })
        \\assert(gz.status == 200 and gz.headers["content-encoding"] == "gzip" and gz.headers["vary"] == "Accept-Encoding")
        \\assert(#gz.body < 200)
        \\
        \\local plain = client:get("/big")
        \\assert(plain.status == 200 and plain.headers["content-encoding"] == nil and #plain.body == 60 * #"twig-gzip-compressible-")
        \\
        \\local sl = client:get("/stdlib")
        \\assert(sl.status == 200)
        \\assert(sl.body:find('"slug":"hello-twig"', 1, true))
        \\assert(sl.body:find('"iso":"1970-01-01T00:00:00Z"', 1, true))
        \\assert(sl.body:find('"data":"site-file-data"', 1, true))
        \\
        \\local ext = client:get("/plain/hello.html")
        \\assert(ext.status == 200 and ext.headers["content-type"] ~= "text/html" and ext.headers["content-type"] ~= "text/html; charset=utf-8")
        ,
    });

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try runTests(io, gpa, arena.allocator(), site_dir);
}

test "static directory files and nested paths are routed automatically" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var site_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const site_len = try tmp.dir.realPath(io, &site_path_buf);
    const site_dir = site_path_buf[0..site_len];

    try tmp.dir.createDirPath(io, "static/images");
    try tmp.dir.createDirPath(io, "static/.secret");
    try tmp.dir.writeFile(io, .{ .sub_path = "static/style.css", .data = "body { color: black; }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "static/images/chess-board.jpg", .data = "jpeg-bytes" });
    try tmp.dir.writeFile(io, .{ .sub_path = "static/override.txt", .data = "from-static" });
    try tmp.dir.writeFile(io, .{ .sub_path = "static/.DS_Store", .data = "hidden" });
    try tmp.dir.writeFile(io, .{ .sub_path = "static/.secret/key.txt", .data = "hidden-dir" });
    try tmp.dir.writeFile(io, .{ .sub_path = "static/images/.hidden.jpg", .data = "hidden-img" });

    try tmp.dir.writeFile(io, .{
        .sub_path = "main.lua",
        .data =
        \\local twig = require("twig")
        \\
        \\twig.get("/", function()
        \\  return "home"
        \\end)
        \\
        \\twig.get("/override.txt", function()
        \\  return twig.text("from-lua")
        \\end)
        \\
        \\twig.get("/:slug", function(req)
        \\  return twig.text("slug:" .. req.params.slug)
        \\end)
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "test.lua",
        .data =
        \\local client = ...
        \\
        \\local css = client:get("/style.css")
        \\assert(css.status == 200 and css.body == "body { color: black; }")
        \\assert(css.headers["content-type"] == "text/css; charset=utf-8")
        \\
        \\local img = client:get("/images/chess-board.jpg")
        \\assert(img.status == 200 and img.body == "jpeg-bytes")
        \\assert(img.headers["content-type"] == "image/jpeg")
        \\
        \\local head_img = client:request("HEAD", "/images/chess-board.jpg")
        \\assert(head_img.status == 200 and head_img.body == "")
        \\assert(head_img.headers["content-length"] == "10")
        \\
        \\-- Explicit Lua route overrides static file on the same path.
        \\local ov = client:get("/override.txt")
        \\assert(ov.status == 200 and ov.body == "from-lua")
        \\
        \\-- Parameterized route still handles non-static paths.
        \\local slug = client:get("/about")
        \\assert(slug.status == 200 and slug.body == "slug:about")
        \\
        \\-- Hidden files and folders in static/ are not routed.
        \\assert(client:get("/.secret/key.txt").status == 404)
        \\assert(client:get("/images/.hidden.jpg").status == 404)
        \\-- Missing nested path returns 404 on GET and POST (not 405).
        \\assert(client:get("/images/missing.jpg").status == 404)
        \\assert(client:request("POST", "/images/missing.jpg").status == 404)
        ,
    });

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try runTests(io, gpa, arena.allocator(), site_dir);
}

test "LSX components can be imported via require or twig.component and used as custom tags" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var site_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const site_len = try tmp.dir.realPath(io, &site_path_buf);
    const site_dir = site_path_buf[0..site_len];

    try tmp.dir.createDirPath(io, "templates");
    try tmp.dir.writeFile(io, .{
        .sub_path = "templates/Fonts.lsx",
        .data =
        \\return <link rel="stylesheet" href="/styles/fonts.css">
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "templates/Card.lsx",
        .data =
        \\local props, children = ...
        \\return <section class="card"><h2>{props.title}</h2>{children}</section>
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "templates/Skeleton.lsx",
        .data =
        \\local props, children = ...
        \\return <><!DOCTYPE html><html><head><title>{props.title}</title></head><body>{children}</body></html></>
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "templates/page.lsx",
        .data =
        \\local twig = require("twig")
        \\local Skeleton = require("Skeleton")
        \\local Fonts = require("templates.Fonts")
        \\local Card = twig.component("templates/Card.lsx")
        \\
        \\return <Skeleton title="Board"><Fonts /><Card title="Chess"><p>Learn</p></Card></Skeleton>
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.lua",
        .data =
        \\local twig = require("twig")
        \\twig.get("/", function()
        \\  return twig.render("templates/page.lsx")
        \\end)
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "test.lua",
        .data =
        \\local client = ...
        \\local res = client:get("/")
        \\assert(res.status == 200)
        \\assert(res.body:find('<title>Board</title>', 1, true))
        \\assert(res.body:find('<link rel="stylesheet" href="/styles/fonts.css">', 1, true))
        \\assert(res.body:find('<section class="card"><h2>Chess</h2><p>Learn</p></section>', 1, true))
        ,
    });

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try runTests(io, gpa, arena.allocator(), site_dir);
}

test "twig.embed inlines site files as cached RawHtml for style, script, and markup" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var site_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const site_len = try tmp.dir.realPath(io, &site_path_buf);
    const site_dir = site_path_buf[0..site_len];

    try tmp.dir.createDirPath(io, "static/styles");
    try tmp.dir.createDirPath(io, "templates");
    try tmp.dir.writeFile(io, .{
        .sub_path = "templates/fonts.css",
        .data = "@font-face { font-family: \"Open Sans\"; font-weight: 400; }",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "static/icon.svg",
        .data = "<svg viewBox=\"0 0 10 10\"><circle r=\"5\"/></svg>",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "templates/Fonts.lsx",
        .data =
        \\local twig = require("twig")
        \\local css = twig.embed("fonts.css")
        \\assert(tostring(css):find("Open Sans", 1, true))
        \\return <style>{css}</style>
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "templates/Broken.lsx",
        .data =
        \\local twig = require("twig")
        \\local nope = twig.embed("missing.css")
        \\return <style>{nope}</style>
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "templates/index.lsx",
        .data =
        \\local twig = require("twig")
        \\local Fonts = require("Fonts")
        \\local ok_bad, err_bad = pcall(twig.embed, "../../secret.txt")
        \\assert(not ok_bad and err_bad:find("invalid embed path", 1, true))
        \\return <><!DOCTYPE html>
        \\<html>
        \\<head><Fonts /></head>
        \\<body><span class="icon">{twig.embed("../static/icon.svg")}</span><span class="root">{twig.embed("static/icon.svg")}</span></body>
        \\</html></>
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "templates/broken_page.lsx",
        .data =
        \\local Broken = require("Broken")
        \\return <><!DOCTYPE html><html><head><Broken /></head></html></>
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.lua",
        .data =
        \\local twig = require("twig")
        \\twig.get("/", function()
        \\  return twig.render("templates/index.lsx")
        \\end)
        \\twig.get("/broken", function()
        \\  local ok, err = pcall(twig.render, "templates/broken_page.lsx")
        \\  assert(not ok)
        \\  assert(err:find("templates/Broken.lsx:2:", 1, true), "expected Broken.lsx:2 in error, got: " .. tostring(err))
        \\  assert(err:find("templates/missing.css", 1, true), "expected templates/missing.css in error, got: " .. tostring(err))
        \\  return twig.text("checked")
        \\end)
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "test.lua",
        .data =
        \\local client = ...
        \\local res = client:get("/")
        \\assert(res.status == 200)
        \\assert(res.headers["content-type"] == "text/html; charset=utf-8")
        \\assert(res.body:find('<style>@font-face { font-family: "Open Sans"; font-weight: 400; }</style>', 1, true))
        \\assert(res.body:find('<span class="icon"><svg viewBox="0 0 10 10"><circle r="5"/></svg></span>', 1, true))
        \\assert(res.body:find('<span class="root"><svg viewBox="0 0 10 10"><circle r="5"/></svg></span>', 1, true))
        \\-- Second request exercises the embed cache.
        \\local res2 = client:get("/")
        \\assert(res2.status == 200 and res2.body == res.body)
        \\-- Error inside nested component reports the component file and line.
        \\local brk = client:get("/broken")
        \\assert(brk.status == 200 and brk.body == "checked")
        ,
    });

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try runTests(io, gpa, arena.allocator(), site_dir);
}
