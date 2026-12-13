const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const zlua = @import("zlua");
const lsx = @import("lsx.zig");
const router = @import("router.zig");

const ServerRequest = std.http.Server.Request;
const Header = std.http.Header;
const max_body_size = 1024 * 1024;
const max_signal_depth = 32;
var json_null: u8 = 0;

extern fn lua_checkstack(state: *zlua.LuaState, count: c_int) c_int;
extern fn lua_rawget(state: *zlua.LuaState, index: c_int) c_int;
extern fn lua_next(state: *zlua.LuaState, index: c_int) c_int;

pub fn pushJsonNull(lua: *const zlua.State) void {
    lua.pushLightUserdata(&json_null);
}

pub fn jsonNullPtr() ?*anyopaque {
    return @ptrCast(&json_null);
}

pub const Request = struct {
    method: std.http.Method,
    path: []const u8,
    raw_query: []const u8,
    headers: []const Header,
    content_type: []const u8,
    body: []const u8,

    pub fn read(io: Io, arena: Allocator, req: *ServerRequest) !Request {
        if (req.head.expect) |expect| {
            if (!std.mem.eql(u8, expect, "100-continue")) return error.HttpExpectationFailed;
        }

        const length = req.head.content_length orelse 0;
        if (length > max_body_size) return error.StreamTooLong;
        const has_body = length != 0 or req.head.transfer_encoding != .none;
        if (req.head.method == .HEAD and has_body) return error.InvalidBody;

        // Zig's body reader invalidates the request head's string slices.
        const target = try arena.dupe(u8, req.head.target);
        const path, const query = std.mem.cutScalar(u8, target, '?') orelse .{ target, "" };
        const content_type = try arena.dupe(u8, req.head.content_type orelse "");
        var headers: std.ArrayList(Header) = .empty;
        var iter = req.iterateHeaders();
        while (iter.next()) |header| {
            try headers.append(arena, .{
                .name = try std.ascii.allocLowerString(arena, header.name),
                .value = try arena.dupe(u8, header.value),
            });
        }

        const body = if (has_body) try readBody(io, arena, req) else "";
        if (!has_body) req.head.content_length = null;
        return .{
            .method = req.head.method,
            .path = path,
            .raw_query = query,
            .headers = headers.items,
            .content_type = content_type,
            .body = body,
        };
    }

    pub fn pushLua(self: Request, arena: Allocator, lua: *const zlua.State, params: router.Params) !void {
        // Nested signals can use a key and a value per level.
        if (lua_checkstack(lua.inner, 2 * max_signal_depth + 16) == 0) return error.OutOfMemory;
        const query = try parseFields(arena, self.raw_query);
        const form = if (isMediaType(self.content_type, "application/x-www-form-urlencoded"))
            try parseFields(arena, self.body)
        else
            Fields.empty;
        const signals = try self.datastarSignals(arena, query);

        lua.createTable(0, 8);
        const request = lua.getTop();
        _ = lua.pushLString(@tagName(self.method));
        lua.setField(request, "method");
        _ = lua.pushLString(self.path);
        lua.setField(request, "path");
        _ = lua.pushLString(self.body);
        lua.setField(request, "body");
        pushFields(lua, params);
        lua.setField(request, "params");
        pushFields(lua, query);
        lua.setField(request, "query");
        pushFields(lua, form);
        lua.setField(request, "form");

        lua.createTable(0, self.headers.len);
        const headers = lua.getTop();
        for (self.headers) |header| pushField(lua, headers, header.name, header.value);
        lua.setField(request, "headers");

        if (signals) |value| {
            try pushJson(lua, value, 0);
            lua.setField(request, "signals");
        }
    }

    fn datastarSignals(self: Request, arena: Allocator, query: Fields) !?std.json.Value {
        var is_datastar = false;
        for (self.headers) |header| {
            if (std.mem.eql(u8, header.name, "datastar-request")) {
                is_datastar = std.ascii.eqlIgnoreCase(header.value, "true");
            }
        }
        if (!is_datastar) return null;

        const encoded = switch (self.method) {
            .GET, .HEAD, .DELETE => query.get("datastar") orelse return .{ .object = .{} },
            else => if (isMediaType(self.content_type, "application/json") and self.body.len != 0)
                self.body
            else
                return .{ .object = .{} },
        };
        const result = std.json.parseFromSliceLeaky(std.json.Value, arena, encoded, .{
            .duplicate_field_behavior = .use_last,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidSignals,
        };
        if (result != .object) return error.InvalidSignals;
        return result;
    }
};

const ReadBodyError = ServerRequest.ExpectContinueError || Io.Reader.LimitedAllocError;

fn collectBody(arena: Allocator, req: *ServerRequest) ReadBodyError![]const u8 {
    var buffer: [4096]u8 = undefined;
    const reader = try req.readerExpectContinue(&buffer);
    return reader.allocRemaining(arena, .limited(max_body_size));
}

fn readBody(io: Io, arena: Allocator, req: *ServerRequest) ![]const u8 {
    const Select = Io.Select(union(enum) {
        body: ReadBodyError![]const u8,
        timeout: Io.Cancelable!void,
    });
    var results: [2]Select.Union = undefined;
    var select = Select.init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.body, collectBody, .{ arena, req });
    try select.concurrent(.timeout, Io.sleep, .{ io, .fromSeconds(10), .awake });
    switch (try select.await()) {
        .body => |body| return body,
        .timeout => |result| {
            try result;
            return error.BodyTimeout;
        },
    }
}

fn isMediaType(content_type: []const u8, expected: []const u8) bool {
    const end = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
    const media_type = content_type[0..end];
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, media_type, " \t"), expected);
}

const Fields = router.Params;

fn parseFields(arena: Allocator, encoded: []const u8) !Fields {
    var fields: Fields = .empty;
    var iter = std.mem.tokenizeScalar(u8, encoded, '&');
    while (iter.next()) |pair| {
        const key, const value = std.mem.cutScalar(u8, pair, '=') orelse .{ pair, "" };
        try fields.put(arena, try decodeField(arena, key), try decodeField(arena, value));
    }
    return fields;
}

fn decodeField(arena: Allocator, encoded: []const u8) ![]const u8 {
    if (std.mem.indexOfAny(u8, encoded, "+%") == null) return encoded;
    const output = try arena.alloc(u8, encoded.len);
    var i: usize = 0;
    var len: usize = 0;
    while (i < encoded.len) : (i += 1) {
        output[len] = switch (encoded[i]) {
            '+' => ' ',
            '%' => blk: {
                if (encoded.len - i < 3) return error.InvalidEncoding;
                const high = std.fmt.charToDigit(encoded[i + 1], 16) catch return error.InvalidEncoding;
                const low = std.fmt.charToDigit(encoded[i + 2], 16) catch return error.InvalidEncoding;
                i += 2;
                break :blk (high << 4) | low;
            },
            else => encoded[i],
        };
        len += 1;
    }
    return output[0..len];
}

fn pushField(lua: *const zlua.State, table: zlua.Idx, key: []const u8, value: []const u8) void {
    _ = lua.pushLString(key);
    _ = lua.pushLString(value);
    lua.setTable(table);
}

fn pushFields(lua: *const zlua.State, fields: Fields) void {
    lua.createTable(0, fields.count());
    const table = lua.getTop();
    var iter = fields.iterator();
    while (iter.next()) |entry| pushField(lua, table, entry.key_ptr.*, entry.value_ptr.*);
}

fn pushJson(lua: *const zlua.State, value: std.json.Value, depth: usize) error{InvalidSignals}!void {
    if (depth >= max_signal_depth) return error.InvalidSignals;
    switch (value) {
        .null => pushJsonNull(lua),
        .bool => |boolean| lua.pushBoolean(boolean),
        .integer => |number| lua.pushInteger(number),
        .float => |number| {
            if (!std.math.isFinite(number)) return error.InvalidSignals;
            lua.pushNumber(number);
        },
        .string => |string| _ = lua.pushLString(string),
        .number_string => return error.InvalidSignals,
        .array => |array| {
            lua.createTable(array.items.len, 0);
            const table = lua.getTop();
            for (array.items, 1..) |item, i| {
                try pushJson(lua, item, depth + 1);
                lua.rawSetI(table, @intCast(i));
            }
        },
        .object => |object| {
            lua.createTable(0, object.count());
            const table = lua.getTop();
            var iter = object.iterator();
            while (iter.next()) |entry| {
                _ = lua.pushLString(entry.key_ptr.*);
                try pushJson(lua, entry.value_ptr.*, depth + 1);
                lua.setTable(table);
            }
        },
    }
}

const managed_headers = std.StaticStringMap(void).initComptime(.{
    .{ "connection", {} }, .{ "content-length", {} }, .{ "transfer-encoding", {} },
    .{ "trailer", {} },    .{ "upgrade", {} },        .{ "keep-alive", {} },
});

pub const Response = struct {
    status: std.http.Status = .ok,
    body: []const u8 = "",
    headers: []const Header,

    pub fn fromLua(lua: *const zlua.State, arena: Allocator, path: []const u8) !Response {
        var status: std.http.Status = .ok;
        var body: []const u8 = "";
        var headers: std.ArrayList(Header) = .empty;
        var has_content_type = false;

        switch (lua.typeOf(-1)) {
            .string, .number => body = lua.toLString(-1),
            .table => {
                const response = lua.getTop();
                // Read plain fields without invoking a handler's metamethods.
                rawField(lua, response, "status");
                if (lua.typeOf(-1) != .nil) {
                    if (!lua.isInteger(-1)) return error.InvalidStatus;
                    const code = lua.toInteger(-1);
                    if (code < 200 or code > 599) return error.InvalidStatus;
                    status = @fromBackingInt(@intCast(code));
                }
                lua.pop(1);

                rawField(lua, response, "body");
                switch (lua.typeOf(-1)) {
                    .nil => {},
                    .string, .number => body = try arena.dupe(u8, lua.toLString(-1)),
                    else => return error.InvalidResponseBody,
                }
                lua.pop(1);

                rawField(lua, response, "headers");
                if (lua.typeOf(-1) == .table) {
                    const table = lua.getTop();
                    lua.pushNil();
                    while (lua_next(lua.inner, table) != 0) {
                        if (lua.typeOf(-2) != .string) return error.InvalidResponseHeader;
                        const name = lua.toLString(-2);
                        if (!validHeaderName(name)) return error.InvalidResponseHeader;
                        if (managed_headers.has(try std.ascii.allocLowerString(arena, name))) return error.InvalidResponseHeader;
                        const first = headers.items.len;
                        switch (lua.typeOf(-1)) {
                            .string => try appendHeader(arena, &headers, name, lua.toLString(-1)),
                            .table => {
                                const values = lua.getTop();
                                for (1..lua.rawLen(values) + 1) |i| {
                                    if (lua.rawGetI(values, @intCast(i)) != .string) return error.InvalidResponseHeader;
                                    try appendHeader(arena, &headers, name, lua.toLString(-1));
                                    lua.pop(1);
                                }
                            },
                            else => return error.InvalidResponseHeader,
                        }
                        if (std.ascii.eqlIgnoreCase(name, "content-type") and headers.items.len > first) {
                            if (has_content_type or headers.items.len - first != 1) return error.InvalidResponseHeader;
                            has_content_type = true;
                        }
                        lua.pop(1);
                    }
                } else if (lua.typeOf(-1) != .nil) {
                    return error.InvalidResponseHeader;
                }
                lua.pop(1);
            },
            else => return error.InvalidResponse,
        }

        if (status == .no_content or status == .reset_content or status == .not_modified) body = "";
        if (!has_content_type and (body.len != 0 or status == .ok))
            try headers.append(arena, .{ .name = "Content-Type", .value = lsx.detectContentType(path, body) });
        return .{ .status = status, .body = body, .headers = headers.items };
    }

    pub fn send(self: Response, req: *ServerRequest) ServerRequest.ExpectContinueError!void {
        const omit_length = self.status == .no_content or self.status == .not_modified;
        try req.respond(self.body, .{
            .status = self.status,
            .extra_headers = self.headers,
            .transfer_encoding = if (omit_length) .none else null,
        });
        if (omit_length) req.head.keep_alive = false;
    }
};

fn rawField(lua: *const zlua.State, table: zlua.Idx, key: []const u8) void {
    _ = lua.pushLString(key);
    _ = lua_rawget(lua.inner, table);
}

fn validHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return false;
    }
    return true;
}

fn appendHeader(arena: Allocator, headers: *std.ArrayList(Header), name: []const u8, value: []const u8) !void {
    for (value) |byte| {
        if ((byte < 0x20 and byte != '\t') or byte == 0x7f) return error.InvalidResponseHeader;
    }
    try headers.append(arena, .{ .name = name, .value = value });
}

test "query and form fields decode once and keep the last value" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fields = try parseFields(arena.allocator(), "name=old&n%61me=Ada+%2b+Liv&literal=%2520&empty&note=a=b");
    try std.testing.expectEqualStrings("Ada + Liv", fields.get("name").?);
    try std.testing.expectEqualStrings("%20", fields.get("literal").?);
    try std.testing.expectEqualStrings("", fields.get("empty").?);
    try std.testing.expectEqualStrings("a=b", fields.get("note").?);
    try std.testing.expectError(error.InvalidEncoding, parseFields(arena.allocator(), "name=%q2"));
}
