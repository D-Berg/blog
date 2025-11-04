const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http = @import("http.zig");

const Request = http.Request;
const Response = http.Response;
const Method = http.Method;
const assert = std.debug.assert;

pub fn Router(comptime Context: type) type {
    return struct {
        const Self = @This();

        const Node = struct {
            const Kind = enum {
                static,
                wildcard,
                param,
            };
            segment: []const u8,
            kind: Kind,
            handlers: std.EnumArray(Method, ?RouteHandler) = .initFill(null),
            children: std.ArrayListUnmanaged(NodeId) = .empty,
        };

        const NodeId = enum(u32) {
            root = 0,
            _,
            fn increase(self: NodeId) NodeId {
                var n: u32 = @intFromEnum(self);
                n += 1;
                return @enumFromInt(n);
            }
        };

        pub const empty = Self{};

        nodes: std.AutoArrayHashMapUnmanaged(NodeId, Node) = .empty,
        node_idx: NodeId = .root,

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

        pub fn get(self: *Self, gpa: Allocator, path: []const u8, handler: RouteHandler) !void {
            try self.addRoute(gpa, path, handler, .GET);
        }

        pub fn post(self: *Self, gpa: Allocator, path: []const u8, handler: RouteHandler) !void {
            try self.addRoute(gpa, path, handler, .POST);
        }

        fn addRoute(self: *Self, gpa: Allocator, path: []const u8, handler: RouteHandler, method: Method) !void {
            assert(path.len >= 1);
            assert(path[0] == '/');

            // create root node
            var gop = try self.nodes.getOrPut(gpa, .root);
            if (!gop.found_existing) {
                gop.value_ptr.* = Node{
                    .kind = .static,
                    .segment = "",
                };
            }
            var node: NodeId = .root;

            var it = std.mem.splitSequence(u8, path, "/");

            while (it.next()) |part| {
                std.debug.print("part = '{s}'\n", .{part});
                if (part.len == 0) continue;

                const name, const kind: Node.Kind = blk: {
                    break :blk switch (part[0]) {
                        ':' => .{ part[1..], .param },
                        '*' => .{ part[1..], .wildcard },
                        else => .{ part, .static },
                    };
                };

                std.debug.print("kind = {t}\n", .{kind});

                var child: ?NodeId = null;
                for (self.nodes.get(node).?.children.items) |child_idx| {
                    if (self.nodes.get(child_idx)) |c| {
                        if (std.mem.eql(u8, c.segment, name) and c.kind == kind) {
                            child = child_idx;
                            break;
                        }
                    }
                }

                if (child == null) {
                    std.debug.print("couldnt find any child\n", .{});
                    self.node_idx = self.node_idx.increase();
                    try self.nodes.getPtr(node).?.children.ensureUnusedCapacity(gpa, 1);
                    try self.nodes.ensureUnusedCapacity(gpa, 1);

                    self.nodes.putAssumeCapacity(self.node_idx, Node{
                        .segment = name,
                        .kind = kind,
                    });
                    self.nodes.getPtr(node).?.children.appendAssumeCapacity(self.node_idx);
                    child = self.node_idx;
                }

                node = child.?;
                if (kind == .wildcard) break;
            }

            self.nodes.getPtr(node).?.handlers.set(method, handler);
        }

        pub fn findHandler(
            self: *Self,
            gpa: Allocator,
            path: []const u8,
            method: Method,
            params: *std.StringArrayHashMapUnmanaged([]const u8),
        ) !?RouteHandler {
            var node: NodeId = .root;
            var parts = std.mem.splitSequence(u8, path, "/");

            std.debug.print("trying to find route for '{s}'\n", .{path});

            outer: while (parts.next()) |segment| {
                std.debug.print("segment = '{s}'\n", .{segment});

                var matched = false;
                for (self.nodes.get(node).?.children.items) |child_idx| {
                    const child = self.nodes.get(child_idx).?;
                    std.debug.print("node_idx = {d}\n", .{@intFromEnum(child_idx)});
                    std.debug.print("child.kind = {t}\n", .{child.kind});
                    switch (child.kind) {
                        .static => if (std.mem.eql(u8, child.segment, segment)) {
                            node = child_idx;
                            matched = true;
                        },
                        .param => {
                            try params.put(gpa, child.segment, segment);
                            node = child_idx;
                            matched = true;
                        },
                        .wildcard => {
                            // join rest of path
                            // var rest = std.ArrayList(u8).init(allocator);
                            // try rest.appendSlice(segment);
                            // while (parts.next()) |more| {
                            //     try rest.append('/');
                            //     try rest.appendSlice(more);
                            // }
                            // const restStr = try rest.toOwnedSlice();
                            // try params.put(child.name, restStr);
                            node = child_idx;
                            matched = true;
                            break :outer;
                        },
                    }
                }
                if (!matched) {
                    std.debug.print("couldnt find a match\n", .{});
                    return null;
                }
            }

            std.debug.print("found match!!!\n", .{});
            if (self.nodes.get(node).?.handlers.get(method)) |route| {
                std.debug.print("found route for method {t}\n", .{method});
                return route;
            }

            return null; // path exists but wrong method → 405 Method Not Allowed
        }
    };
}
