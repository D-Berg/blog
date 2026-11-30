const std = @import("std");
const Allocator = std.mem.Allocator;
const Method = std.http.Method;
const zlua = @import("zlua");

pub const Params = std.StringArrayHashMapUnmanaged([]const u8);

pub const Router = struct {
    const Self = @This();

    const MethodSet = std.EnumSet(Method);

    const Node = struct {
        const Kind = enum {
            static,
            wildcard,
            param,
        };
        segment: []const u8,
        kind: Kind,
        routes: std.EnumArray(Method, ?Route) = .initFill(null),
        children: std.ArrayListUnmanaged(NodeId) = .empty,
    };

    const NodeId = enum(u32) {
        root = 0,
        _,
        fn increase(self: NodeId) NodeId {
            var n: u32 = @backingInt(self);
            n += 1;
            return @fromBackingInt(@intCast(n));
        }
    };

    pub const empty = Self{};

    nodes: std.AutoArrayHashMapUnmanaged(NodeId, Node) = .empty,
    node_idx: NodeId = .root,

    pub const RouteHandler = zlua.Idx;

    const Route = struct {
        pattern: []const u8,
        handler: RouteHandler,
    };

    pub const Match = union(enum) {
        not_found,
        method_not_allowed: MethodSet,
        handler: RouteHandler,
    };

    pub fn deinit(self: *Self, gpa: Allocator) void {
        for (self.nodes.values()) |*node| {
            node.children.deinit(gpa);
            for (node.routes.values) |slot| {
                if (slot) |route| gpa.free(route.pattern);
            }
            if (node.segment.len != 0) gpa.free(node.segment);
        }
        self.nodes.deinit(gpa);
    }

    pub fn addRoute(self: *Self, gpa: Allocator, path: []const u8, handler: RouteHandler, method: Method) !?RouteHandler {
        if (path.len == 0 or path[0] != '/') return error.InvalidRoutePath;

        // Validate the pattern before creating any nodes.
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| switch (part[0]) {
            ':' => if (part.len == 1) return error.InvalidRoutePath,
            '*' => if (part.len == 1 or parts.next() != null) return error.InvalidRoutePath,
            else => {},
        };

        const root = try self.nodes.getOrPut(gpa, .root);
        if (!root.found_existing) root.value_ptr.* = .{ .kind = .static, .segment = "" };

        var node: NodeId = .root;
        parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            const kind: Node.Kind = switch (part[0]) {
                ':' => .param,
                '*' => .wildcard,
                else => .static,
            };
            // Parameter names belong to a route, while the trie stores its shape.
            const segment = if (kind == .static) part else "";
            if (self.findChild(node, kind, segment)) |child| {
                node = child;
                continue;
            }

            self.node_idx = self.node_idx.increase();
            try self.nodes.getPtr(node).?.children.ensureUnusedCapacity(gpa, 1);
            try self.nodes.ensureUnusedCapacity(gpa, 1);
            const child_segment = if (segment.len == 0) "" else try gpa.dupe(u8, segment);
            self.nodes.putAssumeCapacity(self.node_idx, .{ .segment = child_segment, .kind = kind });
            self.nodes.getPtr(node).?.children.appendAssumeCapacity(self.node_idx);
            node = self.node_idx;
        }

        const slot = self.nodes.getPtr(node).?.routes.getPtr(method);
        const previous = slot.*;
        slot.* = .{ .pattern = try gpa.dupe(u8, path), .handler = handler };
        if (previous) |route| {
            gpa.free(route.pattern);
            return route.handler;
        }
        return null;
    }

    fn findChild(self: *const Self, node: NodeId, kind: Node.Kind, segment: []const u8) ?NodeId {
        for (self.nodes.get(node).?.children.items) |child_id| {
            const child = self.nodes.get(child_id).?;
            if (child.kind == kind and std.mem.eql(u8, child.segment, segment)) return child_id;
        }
        return null;
    }

    fn matchPath(self: *const Self, node: NodeId, remaining: []const u8) ?NodeId {
        var parts = std.mem.tokenizeScalar(u8, remaining, '/');
        if (parts.next()) |segment| {
            if (self.findChild(node, .static, segment)) |child| {
                if (self.matchPath(child, parts.rest())) |match| return match;
            }
            if (self.findChild(node, .param, "")) |child| {
                if (self.matchPath(child, parts.rest())) |match| return match;
            }
            if (self.findChild(node, .wildcard, "")) |child| return self.matchPath(child, "");
            return null;
        }
        for (self.nodes.get(node).?.routes.values) |slot| {
            if (slot != null) return node;
        }
        return null;
    }

    pub fn findHandler(self: *const Self, allocator: Allocator, path: []const u8, method: Method, params: *Params) !Match {
        if (self.nodes.count() == 0) return .not_found;
        const node_id = self.matchPath(.root, path) orelse return .not_found;
        const routes = &self.nodes.getPtr(node_id).?.routes;
        const selected = routes.get(method) orelse if (method == .HEAD) routes.get(.GET) else null;
        if (selected) |route| {
            var pattern = std.mem.tokenizeScalar(u8, route.pattern, '/');
            var segments = std.mem.tokenizeScalar(u8, path, '/');
            while (pattern.next()) |part| {
                if (part[0] == '*') {
                    try params.put(allocator, part[1..], try wildcardValue(allocator, segments.rest()));
                    break;
                }
                const segment = segments.next().?;
                if (part[0] == ':') try params.put(allocator, part[1..], segment);
            }
            return .{ .handler = route.handler };
        }

        var allowed: MethodSet = .{};
        for (std.enums.values(Method)) |candidate| {
            if (routes.get(candidate) != null) allowed.insert(candidate);
        }
        if (allowed.contains(.GET)) allowed.insert(.HEAD);
        return .{ .method_not_allowed = allowed };
    }
};

fn wildcardValue(allocator: Allocator, path: []const u8) ![]const u8 {
    if (!std.mem.endsWith(u8, path, "/") and std.mem.indexOf(u8, path, "//") == null) return path;

    var segments = std.mem.tokenizeScalar(u8, path, '/');
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    while (segments.next()) |segment| {
        if (result.items.len != 0) try result.append(allocator, '/');
        try result.appendSlice(allocator, segment);
    }
    return result.toOwnedSlice(allocator);
}

test "route segments outlive the route path" {
    var router: Router = .empty;
    defer router.deinit(std.testing.allocator);

    var route = [_]u8{ '/', '*', 'p', 'a', 't', 'h' };
    _ = try router.addRoute(std.testing.allocator, &route, 1, .GET);
    @memset(&route, 'x');

    var params: Params = .empty;
    defer params.deinit(std.testing.allocator);

    const handler = try router.findHandler(std.testing.allocator, "/style.css", .GET, &params);
    try std.testing.expectEqual(@as(Router.RouteHandler, 1), handler.handler);
    try std.testing.expectEqualStrings("style.css", params.get("path").?);
}

test "route specificity, method fallback, and selected parameter names" {
    const allocator = std.testing.allocator;
    var router: Router = .empty;
    defer router.deinit(allocator);
    _ = try router.addRoute(allocator, "/*rest", 1, .GET);
    _ = try router.addRoute(allocator, "/items/:name", 2, .GET);
    _ = try router.addRoute(allocator, "/items/fixed", 3, .GET);
    _ = try router.addRoute(allocator, "/items/:id/info", 4, .GET);
    _ = try router.addRoute(allocator, "/items/:slug", 5, .POST);

    var params: Params = .empty;
    defer params.deinit(allocator);
    const literal = try router.findHandler(allocator, "/items/fixed", .HEAD, &params);
    try std.testing.expectEqual(@as(Router.RouteHandler, 3), literal.handler);
    try std.testing.expectEqual(@as(usize, 0), params.count());

    const mismatch = try router.findHandler(allocator, "/items/fixed", .POST, &params);
    try std.testing.expect(mismatch.method_not_allowed.contains(.GET));
    try std.testing.expect(mismatch.method_not_allowed.contains(.HEAD));
    try std.testing.expect(!mismatch.method_not_allowed.contains(.POST));

    const nested = try router.findHandler(allocator, "/items/fixed/info", .GET, &params);
    try std.testing.expectEqual(@as(Router.RouteHandler, 4), nested.handler);
    try std.testing.expectEqualStrings("fixed", params.get("id").?);
    params.clearRetainingCapacity();

    const post = try router.findHandler(allocator, "/items/stone", .POST, &params);
    try std.testing.expectEqual(@as(Router.RouteHandler, 5), post.handler);
    try std.testing.expectEqualStrings("stone", params.get("slug").?);
    try std.testing.expect(params.get("name") == null);
}
