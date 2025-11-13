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
const Request = http.Request;
const Response = http.Response;

pub var should_shutdown: bool = false;

const ConnOrShutdown = union(enum) {
    conn: Io.net.Stream,
    shutdown: void,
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

            const n_threads = 4 * (std.Thread.getCpuCount() catch 1);
            const threads = try gpa.alloc(std.Thread, n_threads);
            defer gpa.free(threads);

            const queue_size = 65_546;

            const buffer = try gpa.alloc(ConnOrShutdown, @max(threads.len, queue_size));
            defer gpa.free(buffer);

            log.debug("allocated {B}", .{buffer.len * @sizeOf(net.Stream)});
            var queue: Io.Queue(ConnOrShutdown) = .init(buffer);

            var tcp_server = try address.listen(io, .{
                .mode = .stream,
                .protocol = .tcp,
                .kernel_backlog = 1024,
                .reuse_address = true,
            });
            defer tcp_server.deinit(io);

            var spawned: usize = 0;
            errdefer {
                // send cancelation request
                for (0..spawned) |_| queue.putOneUncancelable(io, .shutdown);
                for (0..spawned) |i| {
                    threads[i].join();
                }
            }
            for (threads) |*thread| {
                thread.* = try std.Thread.spawn(.{ .allocator = gpa }, accept, .{ self, io, gpa, &queue });
                spawned += 1;
            }

            log.info("listening on {f} with {d} threads", .{ address, spawned });
            while (!should_shutdown) {
                var conn_fut = io.async(Io.net.Server.accept, .{ &tcp_server, io });
                defer _ = conn_fut.cancel(io) catch {};

                var timeout_fut = io.async(sleep, .{ io, 100 });
                defer timeout_fut.cancel(io) catch {};

                switch (try io.select(.{
                    .conn_fut = &conn_fut,
                    .timeout_fut = &timeout_fut,
                })) {
                    .conn_fut => |conn| {
                        queue.putOneUncancelable(io, .{ .conn = try conn });
                    },
                    .timeout_fut => {},
                }
            }

            for (0..threads.len) |_| queue.putOneUncancelable(io, .shutdown);

            for (threads) |*thread| {
                thread.join();
            }
            log.info("all threads joined", .{});
        }

        fn accept(self: *Self, io: Io, gpa: Allocator, queue: *Io.Queue(ConnOrShutdown)) void {
            defer log.debug("finished accepting", .{});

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

            while (!should_shutdown) {
                const maybe_stream = queue.getOne(io) catch |err| {
                    log.err("Failed to get stream: {t}", .{err});
                    continue;
                };

                const stream = switch (maybe_stream) {
                    .conn => |stream| stream,
                    .shutdown => {
                        log.debug("thread got shutdown req", .{});
                        return;
                    },
                };
                defer stream.close(io);

                var reader = stream.reader(io, read_buf);
                const in = &reader.interface;

                var writer = stream.writer(io, write_buf);
                const out = &writer.interface;

                handleConnection(self, arena, in, out) catch {
                    if (@errorReturnTrace()) |trace| {
                        std.debug.dumpStackTrace(trace);
                    }
                };

                if (!arena_impl.reset(.{ .retain_with_limit = 1024 * 1024 })) {
                    log.warn("arena failed to reset", .{});
                }
            }
        }

        fn handleConnection(self: *Self, arena: Allocator, in: *Io.Reader, out: *Io.Writer) !void {
            var s = std.http.Server.init(in, out);

            var keep_alive: bool = true;
            while (keep_alive and !should_shutdown) {
                var req = s.receiveHead() catch |err| switch (err) {
                    error.HttpConnectionClosing,
                    error.ReadFailed,
                    => return,
                    else => {
                        log.err("Failed to recieve head: {t}", .{err});
                        return;
                    },
                };
                keep_alive = req.head.keep_alive;

                const defaultRoute: Router(Context).RouteHandler = comptime if (has_ctx)
                    defaultRouteWithCtx
                else
                    defaultRouteWithoutCtx;

                var params: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
                const route_handler = if (try self.router.findHandler(
                    arena,
                    req.head.target,
                    req.head.method,
                    &params,
                )) |handler|
                    handler
                else
                    defaultRoute;

                if (comptime has_ctx) {
                    try route_handler(arena, &req, &self.ctx);
                } else {
                    try route_handler(arena, &req);
                }
            }
        }

        fn defaultRouteWithCtx(_: Allocator, req: *std.http.Server.Request, _: *Context) !void {
            try commonRoute(req);
        }

        fn defaultRouteWithoutCtx(_: Allocator, req: *std.http.Server.Request) !void {
            try commonRoute(req);
        }

        fn commonRoute(req: *std.http.Server.Request) !void {
            try req.respond(not_found, .{ .status = .not_found });
        }
    };
}

// TODO: remove when https://github.com/ziglang/zig/issues/25900 is resolved
fn sleep(io: Io, duration: i64) !void {
    try io.sleep(.fromMilliseconds(duration), .real);
}

const not_found =
    \\<html>
    \\  <h1>404 not found!</h1>
    \\</html>
    \\
;
