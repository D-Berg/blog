const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const net = Io.net;
const log = std.log.scoped(.server);

const zlua = @import("zlua");

const http = @import("http.zig");
const db = @import("db.zig");
const router = @import("router.zig");
const Router = router.Router;
const lsx = @import("lsx.zig");
const Watcher = @import("watch.zig");
const error_page = @import("error_page.zig");

const etlua = @embedFile("etlua");
const lsx_runtime = @embedFile("lsx/render.lua");
const datastar_path = "/_twig/datastar-1.0.5.js";
const datastar_script_tag = "<script type=\"module\" src=\"" ++ datastar_path ++ "\"></script>";
const datastar_bundle = "/*!\n" ++ @embedFile("vendor/datastar/LICENSE.md") ++ "\n*/\n" ++
    @embedFile("vendor/datastar/datastar.js");

const Event = union(enum) {
    connection: Io.net.Stream,
    should_close,
    worker_failed: usize,
};

const Config = struct {
    addr: []const u8,
    port: u16,
    max_streams: ?usize = null,
};

const Site = struct {
    path: []const u8,
    main_path: []const u8,
    chunk_name: [:0]const u8,
    initial_script: []const u8,
    debug: bool,
    color: bool = false,
    revision: Watcher.Revision = .init(0),
    streams: StreamBudget = .{},
};

pub const ListenOptions = struct {
    watch: bool = false,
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
    const watch = options.watch or options.debug;
    var watcher = if (watch) try Watcher.init(io, gpa, path) else null;
    defer if (watcher) |*w| w.deinit();

    const main_lua_path = try std.fs.path.join(arena, &.{ path, "main.lua" });
    var site: Site = .{
        .path = path,
        .main_path = main_lua_path,
        .chunk_name = try std.fmt.allocPrintSentinel(arena, "@{s}", .{main_lua_path}, 0),
        .initial_script = &.{},
        .debug = options.debug,
        .color = options.debug and (Io.File.stderr().isTty(io) catch false),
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
        const config_path = try std.fs.path.join(arena, &.{ path, "config.lua" });
        lua.doFile(io, config_path) catch |err| {
            const msg = luaErrorMessage(&lua);
            if (err != error.File or std.mem.indexOf(u8, msg, "FileNotFound") == null) {
                log.warn("Could not load {s}: {s}", .{ config_path, msg });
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
    var watch_task = if (watcher) |*w| try io.concurrent(Watcher.run, .{ w, io, &site.revision }) else null;
    defer if (watch_task) |*task| task.cancel(io) catch {};
    if (options.debug) log.info("debug mode: on", .{});
    if (watch) log.info("watching {s} for file changes", .{path});

    const address = try net.IpAddress.parseIp4(config.addr, config.port);

    const n_workers = 4 * (std.Thread.getCpuCount() catch 1);
    site.streams.limit = @min(config.max_streams orelse n_workers / 4, n_workers - 1);

    const queue_size = 65_546;

    const work_queue_buf = try gpa.alloc(Io.net.Stream, @max(n_workers, queue_size));
    defer gpa.free(work_queue_buf);

    var work_queue: Io.Queue(Io.net.Stream) = .init(work_queue_buf);

    var tcp_server = try address.listen(io, .{
        .mode = .stream,
        .protocol = .tcp,
        .kernel_backlog = 1024,
        .reuse_address = true,
    });
    defer tcp_server.deinit(io);

    // Validate the site before serving and hand the initialized state to one worker.
    var prepared: ?*LuaSite = try LuaSite.create(io, gpa, &site, site.initial_script);
    defer if (prepared) |lua_site| lua_site.destroy();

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
            prepared,
        });
        prepared = null;
    }

    var accept_loop = try io.concurrent(acceptLoop, .{ io, &tcp_server, &event_queue });
    defer accept_loop.cancel(io) catch {};

    var signal_handler = try io.concurrent(signalHandler, .{ io, &event_queue });
    defer signal_handler.cancel(io) catch {};

    log.info("listening on http://{f}", .{address});

    while (event_queue.getOne(io)) |event| switch (event) {
        .connection => |stream| {
            errdefer stream.close(io);
            try work_queue.putOne(io, stream);
        },
        .should_close => {
            log.info("shutting down", .{});
            return;
        },
        .worker_failed => |id| {
            log.err("worker({d}) failed, shutting down", .{id});
            std.debug.dumpCurrentStackTrace(.{});
            return error.WorkerFailed;
        },
    } else |err| switch (err) {
        inline else => |e| {
            log.err("event queue failed: {t}", .{e});
            return e;
        },
    }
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
    site: *Site,
    prepared: ?*LuaSite,
) Io.Cancelable!void {
    workerInner(io, gpa, work_queue, site, prepared) catch |err| {
        switch (err) {
            Io.Cancelable.Canceled => {},
            else => {
                log.err("worker({d}) failed: {t}", .{ id, err });
                event_queue.putOneUncancelable(io, .{ .worker_failed = id }) catch {};
            },
        }
        return Io.Cancelable.Canceled;
    };
}

fn workerInner(
    io: Io,
    gpa: Allocator,
    work_queue: *Io.Queue(Io.net.Stream),
    site: *Site,
    prepared: ?*LuaSite,
) !void {
    var worker: ?WorkerSite = if (prepared) |lua_site| .{ .active = lua_site } else null;
    defer if (worker) |*state| state.active.destroy();

    var arena_impl: std.heap.ArenaAllocator = .init(gpa);
    defer arena_impl.deinit();

    var read_buf: [8192]u8 = undefined;
    var write_buf: [8192]u8 = undefined;

    while (true) {
        const stream = work_queue.getOne(io) catch |err| switch (err) {
            Io.Cancelable.Canceled => |e| return e, // propegate cancelation
            else => break,
        };
        defer stream.close(io);

        if (worker == null) worker = .{ .active = try LuaSite.create(io, gpa, site, site.initial_script) };

        var reader = stream.reader(io, &read_buf);
        const in = &reader.interface;

        var writer = stream.writer(io, &write_buf);
        const out = &writer.interface;

        handleConnection(io, &arena_impl, site, &worker.?, stream.socket.address, in, out) catch |err| switch (err) {
            error.WriteFailed => try io.checkCancel(),
            else => return err,
        };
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
            .ctx = .{
                .gpa = gpa,
                .io = io,
                .site_path = site.path,
                .router = &self.router,
                .debug = site.debug,
                .db_ctx = .{ .gpa = gpa, .io = io, .site_path = site.path },
            },
        };

        const lua = &self.lua;
        try lua.new(0);
        errdefer {
            lua.close();
            self.router.deinit(gpa);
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

const DispatchResult = struct {
    status: std.http.Status,
    close: bool = false,
};

fn handleConnection(
    io: Io,
    arena_impl: *std.heap.ArenaAllocator,
    site: *Site,
    worker: *WorkerSite,
    peer: net.IpAddress,
    in: *Io.Reader,
    out: *Io.Writer,
) !void {
    var server = std.http.Server.init(in, out);
    const arena = arena_impl.allocator();

    while (true) {
        try io.checkCancel();
        defer _ = arena_impl.reset(.{ .retain_with_limit = 1024 * 1024 });

        const Select = Io.Select(union(enum) {
            head: std.http.Server.ReceiveHeadError!std.http.Server.Request,
            timeout: Io.Cancelable!void,
        });
        var results: [2]Select.Union = undefined;
        var select = Select.init(io, &results);
        var req = receive: {
            defer select.cancelDiscard();
            try select.concurrent(.head, std.http.Server.receiveHead, .{&server});
            try select.concurrent(.timeout, Io.sleep, .{ io, .fromSeconds(5), .awake });
            switch (try select.await()) {
                .timeout => |result| {
                    try result;
                    return;
                },
                .head => |head| break :receive head catch return,
            }
        };

        const method = req.head.method;
        const version = req.head.version;
        const target = if (site.debug) try arena.dupe(u8, req.head.target) else "";

        const request = http.Request.read(io, arena, &req) catch |err| {
            try io.checkCancel();
            const status: std.http.Status = switch (err) {
                error.StreamTooLong => .payload_too_large,
                error.HttpExpectationFailed => .expectation_failed,
                error.BodyTimeout => .request_timeout,
                error.InvalidBody, error.ReadFailed => .bad_request,
                else => return err,
            };
            // The unread body belongs to this connection. Send a final response and close it.
            req.head.expect = null;
            try respondText(&req, status, false);
            if (site.debug) logRequest(io, site.color, peer, method, target, version, status);
            return;
        };

        const result = try dispatch(io, arena, site, worker, &req, request);
        if (site.debug) logRequest(io, site.color, peer, method, target, version, result.status);
        if (result.close) return;
        if (!req.head.keep_alive or server.reader.state != .ready) return;
    }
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

fn logRequest(
    io: Io,
    color: bool,
    peer: net.IpAddress,
    method: std.http.Method,
    target: []const u8,
    version: std.http.Version,
    status: std.http.Status,
) void {
    var peer_buf: [64]u8 = undefined;
    const host = formatHost(&peer_buf, peer);
    var time_buf: [32]u8 = undefined;
    const timestamp = formatTimestamp(&time_buf, Io.Timestamp.now(io, .real).toSeconds());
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
        log.info("{s} - - [{s}] \"{s}{t} {s} {t}\x1b[0m\" {s}{d}\x1b[0m -", .{
            host, timestamp, ansi, method, target, version, ansi, code,
        });
    } else {
        log.info("{s} - - [{s}] \"{t} {s} {t}\" {d} -", .{
            host, timestamp, method, target, version, code,
        });
    }
}

fn dispatch(
    io: Io,
    arena: Allocator,
    site: *Site,
    worker: *WorkerSite,
    req: *std.http.Server.Request,
    request: http.Request,
) !DispatchResult {
    if (std.mem.eql(u8, request.path, datastar_path)) {
        if (request.method == .GET or request.method == .HEAD) {
            try req.respond(datastar_bundle, .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/javascript; charset=utf-8" },
                    .{ .name = "Cache-Control", .value = "public, max-age=31536000, immutable" },
                },
            });
            return .{ .status = .ok };
        }
        try respondMethodNotAllowed(req, "GET, HEAD");
        return .{ .status = .method_not_allowed };
    }

    try worker.refresh(site);
    const lua = &worker.active.lua;
    var params: router.Params = .empty;
    const match = try worker.active.router.findHandler(arena, request.path, request.method, &params);
    const handler = switch (match) {
        .handler => |handler| handler,
        .not_found => {
            try req.respond(not_found, .{
                .status = .not_found,
                .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }},
            });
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

    const stack = lua.getTop();
    defer lua.pop(lua.getTop() - stack);
    const traceback = pushTraceback(lua, worker.active.ctx.traceback);
    _ = lua.rawGetI(zlua.REGISTRYINDEX, @intCast(handler));
    request.pushLua(arena, lua, params) catch |err| switch (err) {
        error.InvalidEncoding, error.InvalidSignals => {
            try respondText(req, .bad_request, true);
            return .{ .status = .bad_request };
        },
        else => return err,
    };

    lua.pcall(1, 1, traceback) catch {
        try io.checkCancel();
        try error_page.respond(req, request.path, worker.active.ctx.gpa, site.debug, luaErrorMessage(lua));
        return .{ .status = .internal_server_error };
    };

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
        try respondDatastarStream(io, req, lua);
        return .{ .status = .ok, .close = true };
    }

    const response = http.Response.fromLua(lua, arena, request.path) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            const message = try std.fmt.allocPrint(arena, "Invalid Twig handler response: {t}", .{err});
            try error_page.respond(req, request.path, worker.active.ctx.gpa, site.debug, message);
            return .{ .status = .internal_server_error };
        },
    };
    try response.send(req);
    return .{ .status = response.status };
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
    body: *std.http.BodyWriter,
    disconnected: bool = false,
    canceled: bool = false,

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

fn respondDatastarStream(io: Io, req: *std.http.Server.Request, lua: *const zlua.State) Io.Cancelable!void {
    var buffer: [4096]u8 = undefined;
    var body = req.respondStreaming(&buffer, .{ .respond_options = .{
        .keep_alive = false,
        .extra_headers = &stream_headers,
    } }) catch return;
    body.flush() catch return;

    var stream: DatastarStream = .{ .io = io, .body = &body };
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
        if (!stream.canceled and !stream.disconnected)
            log.warn("Datastar stream failed: {s}", .{luaErrorMessage(lua)});
    };
    if (stream.canceled) return error.Canceled;
    if (stream.disconnected) return;
    body.end() catch {};
}

fn datastarPatch(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const slot = lua.toUserdataT(?*DatastarStream, lua.upvalueIndex(1)) catch unreachable;
    const stream = slot.* orelse lua.Lerror("Datastar stream is closed", .{});
    if (stream.disconnected or stream.canceled) lua.Lerror("Datastar stream is closed", .{});
    const html = lua.checkLString(1);
    if (lua.getTop() >= 2) {
        const delay = lua.checkInteger(2);
        if (delay < 0) lua.Lerror("Datastar patch delay must be nonnegative", .{});
        stream.io.sleep(.fromMilliseconds(delay), .awake) catch {
            stream.canceled = true;
            lua.Lerror("Datastar stream canceled", .{});
        };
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
    traceback: ?zlua.Idx = null,
    db_ctx: db.Context,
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
        \\local M = table.create(0, 9)
        \\M.get = function(path, handler)
        \\  return M.route(path, "GET", handler)
        \\end
        \\
        \\M.post = function(path, handler)
        \\  return M.route(path, "POST", handler)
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
    lua.pushCClosure(twig_render_lsx, 1);
    lua.setField(twig, "render");

    lua.pushLightUserdata(ctx);
    lua.pushCClosure(twig_static, 1);
    lua.setField(twig, "static");

    _ = lua.getField(twig, "datastar");
    lua.pushCFunction(twig_datastar_script);
    lua.setField(-2, "script");
    lua.pop(1);

    db.pushModule(&lua, &ctx.db_ctx);
    lua.setField(twig, "db");

    http.pushJsonNull(&lua);
    lua.setField(twig, "json_null");

    _ = lua.getGlobal("bhp");
    _ = lua.getField(-1, "raw");
    lua.setField(twig, "raw");
    lua.pop(1);

    return 1;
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
    _ = lua.pushLString(datastar_script_tag);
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

    if (try ctx.router.addRoute(ctx.gpa, path, handler, method)) |previous| lua.unref(zlua.REGISTRYINDEX, previous);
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
    const previous = registered catch |err| {
        lua.unref(zlua.REGISTRYINDEX, handler);
        lua.Lerror("failed to register static route: %s", .{@errorName(err).ptr});
    };
    if (previous) |ref| lua.unref(zlua.REGISTRYINDEX, ref);
    return 0;
}

fn twig_serve_static(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(LuaContext, lua.upvalueIndex(1)) catch @panic("invalid twig context");
    const directory = lua.toLString(lua.upvalueIndex(2));

    _ = lua.getField(1, "params");
    _ = lua.getField(-1, "path");

    const relative = lua.toLString(-1);

    lua.pop(2);
    var parts = std.mem.tokenizeScalar(u8, relative, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or
            std.mem.indexOfAny(u8, part, "\\\x00") != null)
        {
            return pushStaticError(&lua, .not_found);
        }
    }

    const file_path = std.fs.path.join(ctx.gpa, &.{ ctx.site_path, directory, relative }) catch {
        return pushStaticError(&lua, .internal_server_error);
    };
    defer ctx.gpa.free(file_path);

    const content = Io.Dir.cwd().readFileAlloc(ctx.io, file_path, ctx.gpa, .limited(16 * 1024 * 1024)) catch |err| {
        switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => return pushStaticError(&lua, .not_found),
            error.Canceled => ctx.io.recancel(),
            else => log.err("Failed to read static file '{s}': {t}", .{ file_path, err }),
        }
        return pushStaticError(&lua, .internal_server_error);
    };
    defer ctx.gpa.free(content);
    _ = lua.pushLString(content);
    return 1;
}

fn pushStaticError(lua: *const zlua.State, status: std.http.Status) c_int {
    lua.createTable(0, 3);
    const response = lua.getTop();
    lua.pushInteger(@backingInt(status));
    lua.setField(response, "status");
    _ = lua.pushLString(status.phrase().?);
    lua.setField(response, "body");
    lua.createTable(0, 1);
    _ = lua.pushLString("text/plain; charset=utf-8");
    lua.setField(-2, "Content-Type");
    lua.setField(response, "headers");
    return 1;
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

fn renderLsx(lua: *const zlua.State, ctx: *const LuaContext, relative: [:0]const u8) error{RenderFailed}!void {
    var arena_impl: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const file_path = std.fs.path.join(arena, &.{ ctx.site_path, relative }) catch {
        _ = lua.pushString("could not build LSX path");
        return error.RenderFailed;
    };

    const source = Io.Dir.cwd().readFileAlloc(ctx.io, file_path, arena, .limited(4 * 1024 * 1024)) catch |err| {
        if (err == error.Canceled) ctx.io.recancel();
        _ = lua.pushfString("could not read LSX file '%s': %s", .{ relative.ptr, @errorName(err).ptr });
        return error.RenderFailed;
    };

    const filename = lsx.safeName(arena, file_path) catch {
        _ = lua.pushString("could not normalize LSX filename");
        return error.RenderFailed;
    };

    const generated = lsx.transpileLSX(arena, source, filename) catch |err| {
        _ = lua.pushfString("could not transpile LSX file '%s': %s", .{ relative.ptr, @errorName(err).ptr });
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

    const traceback = pushTraceback(lua, ctx.traceback);
    lua.loadBuffer(generated, chunk_name) catch return error.RenderFailed;

    lua.pushValue(2);
    lua.pcall(1, 1, traceback) catch return error.RenderFailed;
    const node = lua.getTop();

    _ = lua.getGlobal("bhp");
    _ = lua.getField(-1, "render");
    lua.pushValue(node);
    lua.pcall(1, 1, traceback) catch return error.RenderFailed;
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
    try lua.loadBuffer(lsx_runtime, "@lsx-runtime");
    try lua.pcall(0, 0, 0);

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
