const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const http = @import("http.zig");

const Method = std.http.Method;
const assert = std.debug.assert;
const log = std.log.scoped(.router);
const zlua = @import("zlua");

pub const Params = std.StringArrayHashMapUnmanaged([]const u8);

pub const Router = struct {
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

    pub const RouteHandler = zlua.Idx;

    pub fn deinit(self: *Self, gpa: Allocator) void {
        for (self.nodes.values()) |*node| {
            node.children.deinit(gpa);
            if (node.segment.len != 0) gpa.free(node.segment);
        }
        self.nodes.deinit(gpa);
    }

    pub fn get(self: *Self, gpa: Allocator, path: []const u8, handler: RouteHandler) !void {
        try self.addRoute(gpa, path, handler, .GET);
    }

    pub fn post(self: *Self, gpa: Allocator, path: []const u8, handler: RouteHandler) !void {
        try self.addRoute(gpa, path, handler, .POST);
    }

    pub fn addRoute(self: *Self, gpa: Allocator, path: []const u8, handler: RouteHandler, method: Method) !void {
        assert(path.len >= 1);
        assert(path[0] == '/');

        // create root node
        const gop = try self.nodes.getOrPut(gpa, .root);
        if (!gop.found_existing) {
            gop.value_ptr.* = Node{
                .kind = .static,
                .segment = "",
            };
        }
        var node: NodeId = .root;

        var it = std.mem.splitSequence(u8, path, "/");

        while (it.next()) |part| {
            if (part.len == 0) continue;

            const name, const kind: Node.Kind = blk: {
                break :blk switch (part[0]) {
                    ':' => .{ part[1..], .param },
                    '*' => .{ part[1..], .wildcard },
                    else => .{ part, .static },
                };
            };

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
                self.node_idx = self.node_idx.increase();
                try self.nodes.getPtr(node).?.children.ensureUnusedCapacity(gpa, 1);
                try self.nodes.ensureUnusedCapacity(gpa, 1);

                self.nodes.putAssumeCapacity(self.node_idx, Node{
                    .segment = try gpa.dupe(u8, name),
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
        self: *const Self,
        gpa: Allocator,
        path: []const u8,
        method: Method,
        params: *Params,
    ) !?RouteHandler {
        var node: NodeId = .root;
        var parts = std.mem.tokenizeSequence(u8, path, "/");

        log.debug("finding handler for '{s}'", .{path});
        outer: while (parts.next()) |segment| {
            log.debug("segment = '{s}'", .{segment});
            var matched = false;
            const children = self.nodes.get(node).?.children.items;
            log.debug("children_len = {d}", .{children.len});

            for (children) |child_idx| {
                const child = self.nodes.get(child_idx).?;
                log.debug("child segment = {s}", .{child.segment});
                log.debug("children kind = {t}", .{child.kind});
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
                        var rest: std.ArrayList(u8) = .empty;
                        errdefer rest.deinit(gpa);

                        try rest.appendSlice(gpa, segment);
                        while (parts.next()) |more| {
                            try rest.append(gpa, '/');
                            try rest.appendSlice(gpa, more);
                        }
                        const restStr = try rest.toOwnedSlice(gpa);
                        try params.put(gpa, child.segment, restStr);
                        node = child_idx;
                        matched = true;
                        break :outer;
                    },
                }
            }
            if (!matched) {
                log.debug("could not find match", .{});
                return null;
            }
        }

        if (self.nodes.get(node).?.handlers.get(method)) |route| {
            return route;
        }

        log.debug("found path but wrong method", .{});
        return null; // path exists but wrong method → 405 Method Not Allowed
    }
};

test "route segments outlive the route path" {
    var router: Router = .empty;
    defer router.deinit(std.testing.allocator);

    var route = [_]u8{ '/', '*', 'p', 'a', 't', 'h' };
    try router.addRoute(std.testing.allocator, &route, 1, .GET);
    @memset(&route, 'x');

    var params: Params = .empty;
    defer {
        for (params.values()) |value| std.testing.allocator.free(value);
        params.deinit(std.testing.allocator);
    }

    const handler = try router.findHandler(std.testing.allocator, "/style.css", .GET, &params);
    try std.testing.expectEqual(@as(?Router.RouteHandler, 1), handler);
    try std.testing.expectEqualStrings("style.css", params.get("path").?);
}
