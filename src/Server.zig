const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const net = Io.net;
const log = std.log;
const Router = @import("Router.zig");
const http = @import("http.zig");

const assert = std.debug.assert;
const Method = http.Method;
const Url = http.Url;
const Request = http.Request;
const Response = http.Response;

const Server = @This();

router: Router,

pub const init = Server{
    .router = .{
        .routes = .empty,
    },
};

pub fn deinit(self: *Server, gpa: Allocator) void {
    self.router.routes.deinit(gpa);
}

// blocks
pub fn listen(self: *Server, io: Io, gpa: Allocator, addr: []const u8, port: u16) !void {
    const address = try net.IpAddress.parseIp4(addr, port);

    var thread_pool: std.Thread.Pool = undefined;
    try thread_pool.init(.{
        .allocator = gpa,
        .n_jobs = 8,
    });
    defer thread_pool.deinit();

    var server = try address.listen(io, .{
        .mode = .stream,
        .protocol = .tcp,
        .kernel_backlog = 256,
    });
    defer server.deinit(io);

    while (true) {
        const stream = try server.accept(io);
        try thread_pool.spawn(handleConnection, .{ self, io, gpa, stream });
    }
}

fn handleConnection(self: *Server, io: Io, gpa: Allocator, stream: net.Stream) void {
    actualHandle(self, io, gpa, stream) catch {
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpStackTrace(trace);
        }
    };
}

fn actualHandle(self: *Server, io: Io, gpa: Allocator, stream: net.Stream) !void {
    defer {
        stream.close(io);
        log.info("connection {f} closed", .{stream.socket.address});
    }

    var arena_impl: std.heap.ArenaAllocator = .init(gpa);
    defer arena_impl.deinit();

    const arena = arena_impl.allocator();

    const read_buf: []u8 = try arena.alloc(u8, 8096);
    var reader = stream.reader(io, read_buf);
    const in = &reader.interface;

    const write_buf: []u8 = try arena.alloc(u8, 4096);
    var writer = stream.writer(io, write_buf);
    const out = &writer.interface;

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

    const route_handler: Router.RouteHandler = self.router.routes.get(.{
        .path = url.path,
        .method = method,
    }) orelse &defaultRoute;

    var req: Request = .{
        .url = url,
        .method = method,
        .headers = header_map,
    };
    var res: Response = .{};

    try route_handler(io, gpa, arena, &req, &res);

    try out.print("{f}", .{res});
    try out.flush();
}

const not_found =
    \\<html>
    \\  <h1>404 not found!</h1>
    \\</html>
    \\
;
fn defaultRoute(_: Io, _: Allocator, _: Allocator, req: *Request, res: *Response) !void {
    _ = req;

    res.status = .@"Not Found";
    res.content = not_found;
}
