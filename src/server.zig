const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const net = Io.net;
const log = std.log;
const http = @import("http.zig");
const Router = http.Router;

const assert = std.debug.assert;
const Method = http.Method;
const Url = http.Url;

const Event = union(enum) {
    connection: Io.net.Stream,
    should_close,
};

pub fn Server(comptime Context: type) type {
    const has_ctx = comptime (Context != void);
    return struct {
        const Self = @This();

        router: Router(Context),
        ctx: Context,

        pub fn init(ctx: Context) Self {
            return .{
                .router = .empty,
                .ctx = ctx,
            };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.router.deinit(gpa);
        }

        // blocks
        pub fn listen(self: *Self, io: Io, gpa: Allocator, addr: []const u8, port: u16) !void {
            const address = try net.IpAddress.parseIp4(addr, port);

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

            var group: Io.Group = .init;
            defer group.cancel(io);

            for (0..n_workers) |_| {
                try group.concurrent(io, Worker, .{ self, io, gpa, &work_queue });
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

        fn Worker(self: *Self, io: Io, gpa: Allocator, work_queue: *Io.Queue(Io.net.Stream)) Io.Cancelable!void {
            defer log.debug("worker shutdown", .{});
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

            while (true) {
                const stream = work_queue.getOne(io) catch |err| switch (err) {
                    Io.Cancelable.Canceled => |e| return e,
                    else => break,
                };
                defer stream.close(io);

                var reader = stream.reader(io, read_buf);
                const in = &reader.interface;

                var writer = stream.writer(io, write_buf);
                const out = &writer.interface;

                handleConnection(self, io, arena, in, out) catch |err| switch (err) {
                    Io.Cancelable.Canceled => |e| return e,
                    else => if (@errorReturnTrace()) |trace| {
                        // FIX: uncomment when @errorReturnTrace returns std.debug.StackTrace
                        _ = trace;
                        // std.debug.dumpStackTrace(trace);
                    },
                };

                if (!arena_impl.reset(.{ .retain_with_limit = 1024 * 1024 })) {
                    log.warn("arena failed to reset", .{});
                }
            }
        }

        fn handleConnection(self: *Self, io: Io, arena: Allocator, in: *Io.Reader, out: *Io.Writer) !void {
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
                const req = req_or_err catch |err| switch (err) {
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

                const defaultRoute: Router(Context).RouteHandler = comptime if (has_ctx)
                    defaultRouteWithCtx
                else
                    defaultRouteWithoutCtx;

                var params: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
                var request: http.Request = .{ .http_req = req, .arena = arena, .params = &params };
                if (try self.router.findHandler(
                    arena,
                    req.head.target,
                    req.head.method,
                    &params,
                )) |handler| {
                    log.debug("found handler for {s}", .{req.head.target});
                    var params_it = params.iterator();
                    while (params_it.next()) |entry| {
                        log.debug("key = {s}, value = {s}", .{ entry.key_ptr.*, entry.value_ptr.* });
                    }
                    if (comptime has_ctx) {
                        try handler(&request, &self.ctx);
                    } else {
                        try handler(&request);
                    }
                } else {
                    log.debug("using defaultroute for {s}", .{req.head.target});
                    if (comptime has_ctx) {
                        try defaultRoute(&request, &self.ctx);
                    } else {
                        try defaultRoute(&request);
                    }
                }
            }
        }

        fn defaultRouteWithCtx(req: *http.Request, _: *Context) !void {
            try commonRoute(req);
        }

        fn defaultRouteWithoutCtx(req: *http.Request) !void {
            try commonRoute(req);
        }

        fn commonRoute(req: *http.Request) !void {
            try req.http_req.respond(not_found, .{ .status = .not_found });
        }
    };
}

const not_found =
    \\<html>
    \\  <h1>404 not found!</h1>
    \\</html>
    \\
;
