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
            _ = self;
            _ = gpa;
            // TODO: deinit router
            // self.router.routes.deinit(gpa);
        }

        // blocks
        pub fn listen(self: *Self, io: Io, gpa: Allocator, addr: []const u8, port: u16) !void {
            defer std.debug.print("listen completed\n", .{});
            const address = try net.IpAddress.parseIp4(addr, port);

            const jobs = 64;
            var thread_pool: std.Thread.Pool = undefined;
            try thread_pool.init(.{
                .allocator = gpa,
                .n_jobs = jobs,
            });

            const buffer = try gpa.alloc(net.Stream, 65_536);
            log.debug("allocated {B}", .{buffer.len * @sizeOf(net.Stream)});
            var queue: Io.Queue(net.Stream) = .init(buffer);

            var tcp_server = try address.listen(io, .{
                .mode = .stream,
                .protocol = .tcp,
                .kernel_backlog = 1024,
                .reuse_address = true,
            });
            defer tcp_server.deinit(io);

            for (0..jobs) |_| {
                try thread_pool.spawn(accept, .{ self, io, gpa, &queue });
            }

            while (true) {
                // TODO: set timeout
                const conn = try tcp_server.accept(io);
                queue.putOneUncancelable(io, conn);
            }
        }

        fn accept(self: *Self, io: Io, gpa: Allocator, queue: *Io.Queue(net.Stream)) void {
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
                @memset(write_buf, 0); // undefined;
                @memset(read_buf, 0); // undefined;

                const stream = queue.getOne(io) catch |err| {
                    log.err("Failed to get stream: {t}", .{err});
                    continue;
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
            while (keep_alive) {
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

const not_found =
    \\<html>
    \\  <h1>404 not found!</h1>
    \\</html>
    \\
;
