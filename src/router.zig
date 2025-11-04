const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http = @import("http.zig");

const Request = http.Request;
const Response = http.Response;
const Method = http.Method;

pub fn Router(comptime Context: type) type {
    return struct {
        const Self = @This();

        routes: std.ArrayHashMapUnmanaged(Route, RouteHandler, struct {
            const HashCtx = @This();
            pub fn hash(_: HashCtx, key: Route) u32 {
                return @truncate(std.hash.Wyhash.hash(0, key.path) | @as(u64, @intFromEnum(key.method)));
            }

            pub fn eql(_: HashCtx, k1: Route, k2: Route, idx: usize) bool {
                _ = idx;
                // TODO: find a way to parse /index/<parameter>
                return std.mem.eql(u8, k1.path, k2.path) and (k1.method == k2.method);
            }
        }, false),

        pub const Route = struct {
            method: Method,
            path: []const u8,
        };

        pub const RouteHandler = if (Context == void) *const fn (
            Io,
            arena: Allocator,
            *Request,
            *Response,
        ) anyerror!void else *const fn (
            Io,
            arena: Allocator,
            *Request,
            *Response,
            ctx: *Context,
        ) anyerror!void;

        pub fn register(self: *Self, gpa: Allocator, method: Method, path: []const u8, handler: RouteHandler) !void {
            const route = Route{ .path = path, .method = method };
            try self.routes.put(gpa, route, handler);
        }

        pub fn get(self: *Self, gpa: Allocator, path: []const u8, handler: RouteHandler) !void {
            try self.register(gpa, .GET, path, handler);
        }

        pub fn post(self: *Self, gpa: Allocator, path: []const u8, handler: RouteHandler) !void {
            try self.register(gpa, .POST, path, handler);
        }
    };
}
