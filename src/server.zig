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

            var thread_pool: std.Thread.Pool = undefined;
            try thread_pool.init(.{
                .allocator = gpa,
                .n_jobs = 1024,
            });

            const buffer = try gpa.alloc(net.Stream, 160000);
            var queue: Io.Queue(net.Stream) = .init(buffer);

            var tcp_server = try address.listen(io, .{
                .mode = .stream,
                .protocol = .tcp,
                .kernel_backlog = 1024,
                .reuse_address = false,
            });
            defer tcp_server.deinit(io);

            for (0..128) |_| {
                try thread_pool.spawn(accept, .{ self, io, gpa, &queue });
            }

            var timer = try std.time.Timer.start();
            while (true) {
                const conn = try tcp_server.accept(io);
                try queue.putOne(io, conn);
                const elapsed = timer.lap();
                std.debug.print("accepting took {D}\n", .{elapsed});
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

                handleConnection(self, io, arena, in, out) catch {
                    if (@errorReturnTrace()) |trace| {
                        std.debug.dumpStackTrace(trace);
                    }
                };

                if (!arena_impl.reset(.{ .retain_with_limit = 1024 * 1024 })) {
                    log.warn("arena failed to reset", .{});
                }
            }
        }

        fn handleConnection(self: *Self, io: Io, arena: Allocator, in: *Io.Reader, out: *Io.Writer) !void {
            var timer = try std.time.Timer.start();

            const input = try arena.alloc(u8, 8096);
            var data = [_][]u8{input};

            const read = in.readVec(&data) catch |err| {
                switch (err) {
                    error.EndOfStream => return,
                    else => return err,
                }
            };

            const idx = std.mem.indexOf(u8, input[0..read], "\r\n\r\n") orelse return {};

            const headers = input[0..idx];

            var header_it = std.mem.splitSequence(u8, headers, "\r\n");

            const req_line = header_it.next() orelse return;
            var req_it = std.mem.splitSequence(u8, req_line, " ");
            const method = get_method: {
                if (req_it.next()) |m_str| {
                    if (std.meta.stringToEnum(Method, m_str)) |method| {
                        break :get_method method;
                    }
                    log.err("unknown req method: {s}", .{m_str});
                } else {
                    log.err("req is missing method", .{});
                }

                log.err("exiting", .{});
                return;
            };

            log.debug("method is {t}", .{method});
            const url_str = req_it.next() orelse {
                log.err("missing uri", .{});
                return;
            };

            log.debug("uri is '{s}'", .{url_str});

            const url = Url.parse(url_str);
            log.debug("uri is '{f}'", .{url});

            var header_map: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
            while (header_it.next()) |header| {
                var it = std.mem.splitSequence(u8, header, ": ");
                const key = it.next() orelse return error.MissingHeaderKey;
                const value = it.next() orelse return error.MissingHeaderValue;

                try header_map.put(arena, key, value);
            }

            const defaultRoute: Router(Context).RouteHandler = comptime if (has_ctx)
                defaultRouteWithCtx
            else
                defaultRouteWithoutCtx;

            var req: Request = .{
                .url = url,
                .method = method,
                .headers = header_map,
                .params = .empty,
            };
            var elapsed = timer.lap();
            std.debug.print("parsing header took {D}\n", .{elapsed});

            timer.reset();

            const route_handler = if (try self.router.findHandler(arena, url.path, method, &req.params)) |handler|
                handler
            else
                defaultRoute;

            elapsed = timer.lap();
            std.debug.print("finding route took {D}\n", .{elapsed});
            var res: Response = .{};

            timer.reset();
            if (comptime has_ctx) {
                try route_handler(io, arena, &req, &res, &self.ctx);
            } else {
                try route_handler(io, arena, &req, &res);
            }
            elapsed = timer.lap();
            std.debug.print("route_handler took {D}\n", .{elapsed});

            timer.reset();
            try out.print("{f}", .{res});
            try out.flush();
            elapsed = timer.lap();
            std.debug.print("printing respone took {D}\n", .{elapsed});
        }

        fn defaultRouteWithCtx(_: Io, _: Allocator, _: *Request, res: *Response, _: *Context) !void {
            try commonRoute(res);
        }

        fn defaultRouteWithoutCtx(_: Io, _: Allocator, _: *Request, res: *Response) !void {
            try commonRoute(res);
        }

        fn commonRoute(res: *Response) !void {
            res.status = .@"Not Found";
            res.content = not_found;
        }
    };
}

const not_found =
    \\<html>
    \\  <h1>404 not found!</h1>
    \\</html>
    \\
;
