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

    const NodeId = u32;
    const root: NodeId = 0;
    pub const max_depth = 128;

    pub const empty = Self{};

    nodes: std.ArrayListUnmanaged(Node) = .empty,
    named: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub const StaticFile = struct {
        dir: []const u8,
        relative: []const u8,
    };

    pub const RouteHandler = union(enum) {
        lua: zlua.Idx,
        static_dir: []const u8,
        static_file: StaticFile,

        pub fn deinit(handler: RouteHandler, gpa: Allocator) void {
            switch (handler) {
                .lua => {},
                .static_dir => |dir| gpa.free(dir),
                .static_file => |file| {
                    gpa.free(file.dir);
                    gpa.free(file.relative);
                },
            }
        }
    };

    const Route = struct {
        pattern: []const u8,
        name: ?[]const u8,
        handler: RouteHandler,
    };

    pub const Match = union(enum) {
        not_found,
        method_not_allowed: MethodSet,
        handler: RouteHandler,
    };

    pub fn deinit(self: *Self, gpa: Allocator) void {
        self.named.deinit(gpa);
        {
            self.nodes.lockPointers();
            defer self.nodes.unlockPointers();
            for (self.nodes.items) |*node| {
                node.children.deinit(gpa);
                for (node.routes.values) |slot| {
                    if (slot) |route| {
                        gpa.free(route.pattern);
                        if (route.name) |name| gpa.free(name);
                        route.handler.deinit(gpa);
                    }
                }
                if (node.segment.len != 0) gpa.free(node.segment);
            }
        }
        self.nodes.deinit(gpa);
    }

    pub fn addRoute(self: *Self, gpa: Allocator, path: []const u8, handler: RouteHandler, method: Method) !?RouteHandler {
        return self.addNamedRoute(gpa, path, handler, method, null);
    }

    pub fn addNamedRoute(self: *Self, gpa: Allocator, path: []const u8, handler: RouteHandler, method: Method, name: ?[]const u8) !?RouteHandler {
        if (path.len == 0 or path[0] != '/') return error.InvalidRoutePath;
        if (name) |key| {
            if (key.len == 0) return error.InvalidRouteName;
            if (std.mem.indexOfAny(u8, path, "?#\\") != null) return error.InvalidRoutePath;
        }

        // Validate the pattern before creating any nodes.
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        var depth: usize = 0;
        while (parts.next()) |part| {
            depth += 1;
            if (depth > max_depth) return error.InvalidRoutePath;
            switch (part[0]) {
                ':' => if (part.len == 1) return error.InvalidRoutePath,
                '*' => if (part.len == 1 or parts.next() != null) return error.InvalidRoutePath,
                else => if (name != null) {
                    if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidRoutePath;
                    for (part) |byte| if (byte <= ' ' or byte >= 0x7f) return error.InvalidRoutePath;
                },
            }
        }

        if (self.nodes.items.len == 0) try self.nodes.append(gpa, .{ .kind = .static, .segment = "" });

        var node = root;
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

            const child = std.math.cast(NodeId, self.nodes.items.len) orelse return error.TooManyRouteNodes;
            try self.nodes.items[node].children.ensureUnusedCapacity(gpa, 1);
            try self.nodes.ensureUnusedCapacity(gpa, 1);
            const child_segment = if (segment.len == 0) "" else try gpa.dupe(u8, segment);
            self.nodes.appendAssumeCapacity(.{ .segment = child_segment, .kind = kind });
            self.nodes.items[node].children.appendAssumeCapacity(child);
            node = child;
        }

        self.nodes.lockPointers();
        defer self.nodes.unlockPointers();
        const slot = self.nodes.items[node].routes.getPtr(method);
        const previous = slot.*;
        const pattern = try gpa.dupe(u8, path);
        errdefer gpa.free(pattern);
        const owned_name = if (name) |key| blk: {
            const previous_name = if (previous) |old| old.name else null;
            if (self.named.contains(key) and
                (previous_name == null or !std.mem.eql(u8, previous_name.?, key)))
                return error.DuplicateRouteName;
            try self.named.ensureUnusedCapacity(gpa, 1);
            break :blk try gpa.dupe(u8, key);
        } else null;

        slot.* = .{ .pattern = pattern, .name = owned_name, .handler = handler };
        if (previous) |route| {
            if (route.name) |key| {
                _ = self.named.remove(key);
                gpa.free(key);
            }
            gpa.free(route.pattern);
        }
        if (owned_name) |key| self.named.putAssumeCapacity(key, pattern);
        return if (previous) |route| route.handler else null;
    }

    pub fn addStaticFile(self: *Self, gpa: Allocator, path: []const u8, dir: []const u8, relative: []const u8) !?RouteHandler {
        if (path.len == 0 or path[0] != '/') return error.InvalidRoutePath;

        var parts = std.mem.tokenizeScalar(u8, path, '/');
        var depth: usize = 0;
        while (parts.next()) |_| {
            depth += 1;
            if (depth > max_depth) return error.InvalidRoutePath;
        }
        if (depth == 0) return error.InvalidRoutePath;

        if (self.nodes.items.len == 0) try self.nodes.append(gpa, .{ .kind = .static, .segment = "" });

        var node = root;
        parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (self.findChild(node, .static, part)) |child| {
                node = child;
                continue;
            }

            const child = std.math.cast(NodeId, self.nodes.items.len) orelse return error.TooManyRouteNodes;
            try self.nodes.items[node].children.ensureUnusedCapacity(gpa, 1);
            try self.nodes.ensureUnusedCapacity(gpa, 1);
            const child_segment = try gpa.dupe(u8, part);
            self.nodes.appendAssumeCapacity(.{ .segment = child_segment, .kind = .static });
            self.nodes.items[node].children.appendAssumeCapacity(child);
            node = child;
        }

        const owned_dir = try gpa.dupe(u8, dir);
        errdefer gpa.free(owned_dir);
        const owned_rel = try gpa.dupe(u8, relative);
        errdefer gpa.free(owned_rel);
        const pattern = try gpa.dupe(u8, path);
        errdefer gpa.free(pattern);

        self.nodes.lockPointers();
        defer self.nodes.unlockPointers();
        const slot = self.nodes.items[node].routes.getPtr(.GET);
        const previous = slot.*;
        slot.* = .{
            .pattern = pattern,
            .name = null,
            .handler = .{ .static_file = .{ .dir = owned_dir, .relative = owned_rel } },
        };
        if (previous) |route| {
            if (route.name) |key| {
                _ = self.named.remove(key);
                gpa.free(key);
            }
            gpa.free(route.pattern);
        }
        return if (previous) |route| route.handler else null;
    }

    fn findChild(self: *const Self, node: NodeId, kind: Node.Kind, segment: []const u8) ?NodeId {
        for (self.nodes.items[node].children.items) |child_id| {
            const child = &self.nodes.items[child_id];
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
        for (self.nodes.items[node].routes.values) |slot| {
            if (slot != null) return node;
        }
        return null;
    }

    pub fn findHandler(self: *const Self, allocator: Allocator, path: []const u8, method: Method, params: *Params) !Match {
        if (self.nodes.items.len == 0) return .not_found;
        const node_id = self.matchPath(root, path) orelse return .not_found;
        const routes = &self.nodes.items[node_id].routes;
        const selected = routes.get(method) orelse if (method == .HEAD) routes.get(.GET) else null;
        if (selected) |route| {
            if (route.handler == .static_file) return .{ .handler = route.handler };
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

    pub const RouteInfo = struct {
        method: Method,
        pattern: []const u8,
        name: ?[]const u8,
        static_dir: ?[]const u8,
        static_file: ?StaticFile,
    };

    pub fn collectRoutes(self: *const Self, allocator: Allocator, out: *std.ArrayList(RouteInfo)) !void {
        for (self.nodes.items) |node| {
            for (std.enums.values(Method)) |method| {
                if (node.routes.get(method)) |route| {
                    try out.append(allocator, .{
                        .method = method,
                        .pattern = route.pattern,
                        .name = route.name,
                        .static_dir = switch (route.handler) {
                            .static_dir => |d| d,
                            else => null,
                        },
                        .static_file = switch (route.handler) {
                            .static_file => |f| f,
                            else => null,
                        },
                    });
                }
            }
        }
    }

    pub fn hasStaticRoutes(self: *const Self) bool {
        for (self.nodes.items) |node| {
            for (node.routes.values) |slot| {
                if (slot) |route| {
                    if (route.handler == .static_dir or route.handler == .static_file) return true;
                }
            }
        }
        return false;
    }

    /// Clones the route trie for lock-free static route matching without a Lua VM.
    pub fn cloneWithoutLua(self: *const Self, gpa: Allocator) !Self {
        var copy: Self = .empty;
        errdefer copy.deinit(gpa);
        for (self.nodes.items) |node| {
            for (std.enums.values(Method)) |method| {
                if (node.routes.get(method)) |route| {
                    switch (route.handler) {
                        .lua => {
                            _ = try copy.addNamedRoute(gpa, route.pattern, .{ .lua = 0 }, method, route.name);
                        },
                        .static_dir => |dir| {
                            const handler: RouteHandler = .{ .static_dir = try gpa.dupe(u8, dir) };
                            errdefer handler.deinit(gpa);
                            _ = try copy.addNamedRoute(gpa, route.pattern, handler, method, route.name);
                        },
                        .static_file => |file| {
                            _ = try copy.addStaticFile(gpa, route.pattern, file.dir, file.relative);
                        },
                    }
                }
            }
        }
        return copy;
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

test "route names follow route replacement and reject duplicates" {
    const gpa = std.testing.allocator;
    var routes: Router = .empty;
    defer routes.deinit(gpa);
    _ = try routes.addNamedRoute(gpa, "/pages/:id", .{ .lua = 1 }, .GET, "page");
    try std.testing.expectError(error.DuplicateRouteName, routes.addNamedRoute(gpa, "/other", .{ .lua = 2 }, .GET, "page"));
    try std.testing.expectEqualStrings("/pages/:id", routes.named.get("page").?);

    _ = try routes.addNamedRoute(gpa, "/pages/:slug", .{ .lua = 3 }, .GET, "page");
    try std.testing.expectEqualStrings("/pages/:slug", routes.named.get("page").?);
    _ = try routes.addRoute(gpa, "/pages/:slug", .{ .lua = 4 }, .GET);
    try std.testing.expect(!routes.named.contains("page"));
    _ = try routes.addNamedRoute(gpa, "/other", .{ .lua = 5 }, .GET, "page");
    try std.testing.expectEqualStrings("/other", routes.named.get("page").?);
}

test "route segments outlive the route path" {
    var router: Router = .empty;
    defer router.deinit(std.testing.allocator);

    var route = [_]u8{ '/', '*', 'p', 'a', 't', 'h' };
    _ = try router.addRoute(std.testing.allocator, &route, .{ .lua = 1 }, .GET);
    @memset(&route, 'x');

    var params: Params = .empty;
    defer params.deinit(std.testing.allocator);

    const handler = try router.findHandler(std.testing.allocator, "/style.css", .GET, &params);
    try std.testing.expectEqual(@as(zlua.Idx, 1), handler.handler.lua);
    try std.testing.expectEqualStrings("style.css", params.get("path").?);
}

test "route specificity, method fallback, and selected parameter names" {
    const allocator = std.testing.allocator;
    var router: Router = .empty;
    defer router.deinit(allocator);
    _ = try router.addRoute(allocator, "/*rest", .{ .lua = 1 }, .GET);
    _ = try router.addRoute(allocator, "/items/:name", .{ .lua = 2 }, .GET);
    _ = try router.addRoute(allocator, "/items/fixed", .{ .lua = 3 }, .GET);
    _ = try router.addRoute(allocator, "/items/:id/info", .{ .lua = 4 }, .GET);
    _ = try router.addRoute(allocator, "/items/:slug", .{ .lua = 5 }, .POST);

    var params: Params = .empty;
    defer params.deinit(allocator);
    const literal = try router.findHandler(allocator, "/items/fixed", .HEAD, &params);
    try std.testing.expectEqual(@as(zlua.Idx, 3), literal.handler.lua);
    try std.testing.expectEqual(@as(usize, 0), params.count());

    const mismatch = try router.findHandler(allocator, "/items/fixed", .POST, &params);
    try std.testing.expect(mismatch.method_not_allowed.contains(.GET));
    try std.testing.expect(mismatch.method_not_allowed.contains(.HEAD));
    try std.testing.expect(!mismatch.method_not_allowed.contains(.POST));

    const nested = try router.findHandler(allocator, "/items/fixed/info", .GET, &params);
    try std.testing.expectEqual(@as(zlua.Idx, 4), nested.handler.lua);
    try std.testing.expectEqualStrings("fixed", params.get("id").?);
    params.clearRetainingCapacity();

    const post = try router.findHandler(allocator, "/items/stone", .POST, &params);
    try std.testing.expectEqual(@as(zlua.Idx, 5), post.handler.lua);
    try std.testing.expectEqualStrings("stone", params.get("slug").?);
    try std.testing.expect(params.get("name") == null);
}

test "static file routes match literally, beat params, yield to explicit overrides, and clone cleanly" {
    const allocator = std.testing.allocator;
    var router: Router = .empty;
    defer router.deinit(allocator);

    _ = try router.addStaticFile(allocator, "/style.css", "static", "style.css");
    _ = try router.addStaticFile(allocator, "/images/chess-board.jpg", "static", "images/chess-board.jpg");
    _ = try router.addStaticFile(allocator, "/:literal/*star", "static", ":literal/*star");
    _ = try router.addStaticFile(allocator, "/override.txt", "static", "override.txt");
    if (try router.addRoute(allocator, "/override.txt", .{ .lua = 9 }, .GET)) |prev| prev.deinit(allocator);
    _ = try router.addRoute(allocator, "/:slug", .{ .lua = 10 }, .GET);

    try std.testing.expect(router.hasStaticRoutes());

    var cloned = try router.cloneWithoutLua(allocator);
    defer cloned.deinit(allocator);

    var params: Params = .empty;
    defer params.deinit(allocator);

    const img = try cloned.findHandler(allocator, "/images/chess-board.jpg", .GET, &params);
    try std.testing.expectEqualStrings("static", img.handler.static_file.dir);
    try std.testing.expectEqualStrings("images/chess-board.jpg", img.handler.static_file.relative);

    const literal_special = try cloned.findHandler(allocator, "/:literal/*star", .HEAD, &params);
    try std.testing.expectEqualStrings(":literal/*star", literal_special.handler.static_file.relative);

    const overridden = try router.findHandler(allocator, "/override.txt", .GET, &params);
    try std.testing.expectEqual(@as(zlua.Idx, 9), overridden.handler.lua);

    const param_match = try router.findHandler(allocator, "/about", .GET, &params);
    try std.testing.expectEqual(@as(zlua.Idx, 10), param_match.handler.lua);
    try std.testing.expectEqualStrings("about", params.get("slug").?);
}
