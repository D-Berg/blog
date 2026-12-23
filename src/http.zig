const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const zlua = @import("zlua");
const lsx = @import("lsx.zig");
const router = @import("router.zig");
const json = @import("json.zig");

const ServerRequest = std.http.Server.Request;
const Header = std.http.Header;
const max_body_size = 1024 * 1024;
pub const min_gzip_size = 512;
var request_mt_key: u8 = 0;

extern fn lua_rawget(state: *zlua.LuaState, index: c_int) c_int;
extern fn lua_rawset(state: *zlua.LuaState, index: c_int) void;
extern fn lua_rawgetp(state: *zlua.LuaState, index: c_int, key: *const anyopaque) c_int;
extern fn lua_rawsetp(state: *zlua.LuaState, index: c_int, key: *const anyopaque) void;
extern fn lua_setmetatable(state: *zlua.LuaState, index: c_int) c_int;
extern fn lua_next(state: *zlua.LuaState, index: c_int) c_int;

pub const ActiveRequest = struct {
    arena: Allocator,
    request: Request,
    params: router.Params,
    fields: Request.DecodedFields,
};

pub const RequestState = struct {
    active: ?*const ActiveRequest = null,
};

pub fn installRequestMetatable(lua: *const zlua.State, state: *RequestState) void {
    lua.createTable(0, 1);
    lua.pushLightUserdata(state);
    lua.pushCClosure(requestIndex, 1);
    lua.setField(-2, "__index");
    lua_rawsetp(lua.inner, zlua.REGISTRYINDEX, &request_mt_key);
}

fn requestIndex(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const state = lua.toUserdataT(RequestState, lua.upvalueIndex(1)) catch return 0;
    const active = state.active orelse return 0;
    if (lua.typeOf(2) != .string) {
        lua.pushNil();
        return 1;
    }
    const key = lua.toLString(2);
    if (std.mem.eql(u8, key, "method")) {
        _ = lua.pushLString(@tagName(active.request.method));
    } else if (std.mem.eql(u8, key, "path")) {
        _ = lua.pushLString(active.request.path);
    } else if (std.mem.eql(u8, key, "body")) {
        _ = lua.pushLString(active.request.body);
    } else if (std.mem.eql(u8, key, "params")) {
        pushFields(&lua, active.params);
    } else if (std.mem.eql(u8, key, "query")) {
        pushFields(&lua, active.fields.query);
    } else if (std.mem.eql(u8, key, "form")) {
        pushFields(&lua, active.fields.form);
    } else if (std.mem.eql(u8, key, "headers")) {
        pushHeaders(&lua, active.request);
    } else if (std.mem.eql(u8, key, "cookies")) {
        pushCookies(&lua, active.arena, active.request) catch |err| {
            lua.Lerror("failed to read request cookies: %s", .{@errorName(err).ptr});
        };
    } else if (std.mem.eql(u8, key, "json")) {
        if (active.fields.json_body) |value| {
            json.checkStack(&lua) catch lua.Lerror("out of memory", .{});
            json.pushValue(&lua, value, 0) catch lua.Lerror("invalid JSON body", .{});
        } else {
            lua.pushNil();
            return 1;
        }
    } else if (std.mem.eql(u8, key, "multipart")) {
        if (isMediaType(active.request.content_type, "multipart/form-data") and active.request.body.len != 0) {
            pushMultipartToLua(&lua, active.arena, active.request.content_type, active.request.body) catch |err| {
                lua.Lerror("invalid multipart body: %s", .{@errorName(err).ptr});
            };
        } else {
            lua.pushNil();
            return 1;
        }
    } else if (std.mem.eql(u8, key, "signals")) {
        if (active.fields.signals) |value| {
            json.checkStack(&lua) catch lua.Lerror("out of memory", .{});
            json.pushValue(&lua, value, 0) catch lua.Lerror("invalid Datastar signals", .{});
        } else {
            lua.pushNil();
            return 1;
        }
    } else {
        lua.pushNil();
        return 1;
    }
    // Cache resolved field on the request table so repeated accesses bypass __index.
    lua.pushValue(2);
    lua.pushValue(-2);
    lua_rawset(lua.inner, 1);
    return 1;
}

pub const Request = struct {
    method: std.http.Method,
    path: []const u8,
    raw_query: []const u8,
    /// When `headers_owned` is false (no request body), headers are iterated
    /// lazily from `head_buffer` without eager allocation/lowercasing.
    headers: []const Header = &.{},
    head_buffer: []const u8 = "",
    headers_owned: bool = true,
    content_type: []const u8,
    body: []const u8,

    pub fn read(io: Io, arena: Allocator, req: *ServerRequest, comptime socket_deadline: bool) !Request {
        if (req.head.expect) |expect| {
            if (!std.mem.eql(u8, expect, "100-continue")) return error.HttpExpectationFailed;
        }

        const length = req.head.content_length orelse 0;
        if (length > max_body_size) return error.StreamTooLong;
        const has_body = length != 0 or req.head.transfer_encoding != .none;
        if (req.head.method == .HEAD and has_body) return error.InvalidBody;

        if (!has_body) {
            req.head.content_length = null;
            const target = req.head.target;
            const path, const query = std.mem.cutScalar(u8, target, '?') orelse .{ target, "" };
            return .{
                .method = req.head.method,
                .path = path,
                .raw_query = query,
                .headers = &.{},
                .head_buffer = req.head_buffer,
                .headers_owned = false,
                .content_type = req.head.content_type orelse "",
                .body = "",
            };
        }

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

        const body = if (socket_deadline)
            try collectBody(arena, req)
        else
            try readBody(io, arena, req);
        return .{
            .method = req.head.method,
            .path = path,
            .raw_query = query,
            .headers = headers.items,
            .head_buffer = "",
            .headers_owned = true,
            .content_type = content_type,
            .body = body,
        };
    }

    pub fn getHeader(self: Request, lower_name: []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        if (self.headers_owned) {
            for (self.headers) |header| {
                if (std.mem.eql(u8, header.name, lower_name)) found = header.value;
            }
            return found;
        }
        var iter = std.http.HeaderIterator.init(self.head_buffer);
        while (iter.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, lower_name)) found = header.value;
        }
        return found;
    }

    pub const DecodedFields = struct {
        query: Fields = .empty,
        form: Fields = .empty,
        json_body: ?std.json.Value = null,
        signals: ?std.json.Value = null,
    };

    pub fn decodeFields(self: Request, arena: Allocator) !DecodedFields {
        const query = if (self.raw_query.len != 0) try parseFields(arena, self.raw_query) else Fields.empty;
        const json_body: ?std.json.Value = if (self.body.len != 0 and isMediaType(self.content_type, "application/json"))
            json.parse(arena, self.body) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return error.InvalidJson,
            }
        else
            null;
        return .{
            .query = query,
            .form = if (self.body.len != 0 and isMediaType(self.content_type, "application/x-www-form-urlencoded"))
                try parseFields(arena, self.body)
            else
                Fields.empty,
            .json_body = json_body,
            .signals = try self.datastarSignals(arena, query, json_body),
        };
    }

    /// Pushes a lightweight lazy `request` table backed by `Twig.Request`'s
    /// `__index` metamethod so handlers that ignore headers/query/form pay zero
    /// Lua table and string allocation cost.
    pub fn pushLuaLazy(lua: *const zlua.State) void {
        lua.createTable(0, 0);
        _ = lua_rawgetp(lua.inner, zlua.REGISTRYINDEX, &request_mt_key);
        _ = lua_setmetatable(lua.inner, -2);
    }

    pub fn pushLua(self: Request, lua: *const zlua.State, params: router.Params, fields: DecodedFields) !void {
        try json.checkStack(lua);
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
        pushFields(lua, fields.query);
        lua.setField(request, "query");
        pushFields(lua, fields.form);
        lua.setField(request, "form");
        pushHeaders(lua, self);
        lua.setField(request, "headers");

        if (fields.signals) |value| {
            json.pushValue(lua, value, 0) catch return error.InvalidSignals;
            lua.setField(request, "signals");
        }
    }

    fn datastarSignals(self: Request, arena: Allocator, query: Fields, json_body: ?std.json.Value) !?std.json.Value {
        const ds = self.getHeader("datastar-request") orelse return null;
        if (!std.ascii.eqlIgnoreCase(ds, "true")) return null;

        switch (self.method) {
            .GET, .HEAD, .DELETE => {
                const encoded = query.get("datastar") orelse return .{ .object = .{} };
                const result = json.parse(arena, encoded) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return error.InvalidSignals,
                };
                if (result != .object) return error.InvalidSignals;
                return result;
            },
            else => {
                const result = json_body orelse return .{ .object = .{} };
                if (result != .object) return error.InvalidSignals;
                return result;
            },
        }
    }
};

fn pushHeaders(lua: *const zlua.State, req: Request) void {
    if (req.headers_owned) {
        lua.createTable(0, req.headers.len);
        const headers = lua.getTop();
        for (req.headers) |header| pushField(lua, headers, header.name, header.value);
        return;
    }
    lua.createTable(0, 8);
    const headers = lua.getTop();
    var iter = std.http.HeaderIterator.init(req.head_buffer);
    var lower_buf: [128]u8 = undefined;
    while (iter.next()) |header| {
        if (header.name.len <= lower_buf.len) {
            for (header.name, 0..) |b, i| lower_buf[i] = std.ascii.toLower(b);
            pushField(lua, headers, lower_buf[0..header.name.len], header.value);
        } else {
            // Very long header name fallback: push lowercase via Lua stack buffer.
            var stack_lower: [1024]u8 = undefined;
            const n = @min(header.name.len, stack_lower.len);
            for (header.name[0..n], 0..) |b, i| stack_lower[i] = std.ascii.toLower(b);
            pushField(lua, headers, stack_lower[0..n], header.value);
        }
    }
}

fn pushCookies(lua: *const zlua.State, arena: Allocator, req: Request) !void {
    var cookies: Fields = .empty;
    if (req.headers_owned) {
        for (req.headers) |header| {
            if (!std.mem.eql(u8, header.name, "cookie")) continue;
            try parseCookieHeaderInto(arena, &cookies, header.value);
        }
    } else {
        var iter = std.http.HeaderIterator.init(req.head_buffer);
        while (iter.next()) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "cookie")) continue;
            try parseCookieHeaderInto(arena, &cookies, header.value);
        }
    }
    pushFields(lua, cookies);
}

fn parseCookieHeaderInto(arena: Allocator, cookies: *Fields, value: []const u8) !void {
    var pairs = std.mem.splitScalar(u8, value, ';');
    while (pairs.next()) |raw_pair| {
        const pair = std.mem.trim(u8, raw_pair, " \t");
        if (pair.len == 0) continue;
        const raw_k, const raw_v = std.mem.cutScalar(u8, pair, '=') orelse continue;
        const name = std.mem.trim(u8, raw_k, " \t");
        if (name.len == 0) continue;
        var val = std.mem.trim(u8, raw_v, " \t");
        if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
            val = val[1 .. val.len - 1];
        }
        try cookies.put(arena, name, val);
    }
}

pub fn acceptsGzip(accept_encoding: ?[]const u8) bool {
    const hdr = accept_encoding orelse return false;
    var items = std.mem.splitScalar(u8, hdr, ',');
    while (items.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " \t");
        const name_part, const params = std.mem.cutScalar(u8, entry, ';') orelse .{ entry, "" };
        const name = std.mem.trim(u8, name_part, " \t");
        if (!std.ascii.eqlIgnoreCase(name, "gzip") and !std.mem.eql(u8, name, "*")) continue;

        var rejected = false;
        var param_it = std.mem.splitScalar(u8, params, ';');
        while (param_it.next()) |param| {
            const k, const v = std.mem.cutScalar(u8, param, '=') orelse continue;
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, k, " \t"), "q")) {
                const q = std.fmt.parseFloat(f32, std.mem.trim(u8, v, " \t")) catch continue;
                if (q <= 0.0) rejected = true;
            }
        }
        if (!rejected) return true;
    }
    return false;
}

pub fn isCompressibleContentType(content_type: []const u8) bool {
    const end = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
    const media = std.mem.trim(u8, content_type[0..end], " \t");
    if (media.len >= 5 and std.ascii.eqlIgnoreCase(media[0..5], "text/")) return true;
    return std.ascii.eqlIgnoreCase(media, "application/json") or
        std.ascii.eqlIgnoreCase(media, "application/javascript") or
        std.ascii.eqlIgnoreCase(media, "application/xml") or
        std.ascii.eqlIgnoreCase(media, "application/wasm") or
        std.ascii.eqlIgnoreCase(media, "image/svg+xml");
}

pub fn gzipCompress(
    gpa: Allocator,
    flate_buf: []u8,
    input: []const u8,
    opts: flate.Compress.Options,
) ![]u8 {
    std.debug.assert(flate_buf.len >= flate.max_window_len);
    var out: Io.Writer.Allocating = try .initCapacity(gpa, @max(input.len / 2 + 64, 128));
    errdefer out.deinit();

    var compressor = try flate.Compress.init(&out.writer, flate_buf, .gzip, opts);
    try compressor.writer.writeAll(input);
    try compressor.finish();
    return out.toOwnedSlice();
}

pub const CookieOptions = struct {
    path: ?[]const u8 = "/",
    domain: ?[]const u8 = null,
    max_age: ?i64 = null,
    http_only: bool = false,
    secure: bool = false,
    same_site: ?[]const u8 = null,
};

pub fn formatCookie(gpa: Allocator, name: []const u8, value: []const u8, opts: CookieOptions) ![]u8 {
    if (!validHeaderName(name)) return error.InvalidCookieName;
    if (!validCookieValue(value)) return error.InvalidCookieValue;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, name.len + value.len + 64);

    try out.appendSlice(gpa, name);
    try out.append(gpa, '=');
    try out.appendSlice(gpa, value);

    if (opts.path) |path| {
        if (!validCookieAttr(path)) return error.InvalidCookieOption;
        try out.appendSlice(gpa, "; Path=");
        try out.appendSlice(gpa, path);
    }
    if (opts.domain) |domain| {
        if (!validCookieAttr(domain)) return error.InvalidCookieOption;
        try out.appendSlice(gpa, "; Domain=");
        try out.appendSlice(gpa, domain);
    }
    if (opts.max_age) |max_age| {
        try out.print(gpa, "; Max-Age={d}", .{max_age});
    }
    if (opts.http_only) {
        try out.appendSlice(gpa, "; HttpOnly");
    }
    if (opts.secure) {
        try out.appendSlice(gpa, "; Secure");
    }
    if (opts.same_site) |same_site| {
        if (std.ascii.eqlIgnoreCase(same_site, "lax")) {
            try out.appendSlice(gpa, "; SameSite=Lax");
        } else if (std.ascii.eqlIgnoreCase(same_site, "strict")) {
            try out.appendSlice(gpa, "; SameSite=Strict");
        } else if (std.ascii.eqlIgnoreCase(same_site, "none")) {
            if (!opts.secure) return error.InvalidCookieOption;
            try out.appendSlice(gpa, "; SameSite=None");
        } else {
            return error.InvalidCookieOption;
        }
    }

    return out.toOwnedSlice(gpa);
}

fn validCookieValue(value: []const u8) bool {
    for (value) |b| {
        if (b <= 0x20 or b >= 0x7f or b == ';' or b == '\\' or b == '"' or b == ',') return false;
    }
    return true;
}

fn validCookieAttr(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |b| {
        if (b < 0x20 or b >= 0x7f or b == ';') return false;
    }
    return true;
}

pub fn pushMultipartToLua(lua: *const zlua.State, gpa: Allocator, content_type: []const u8, body: []const u8) !void {
    if (!isMediaType(content_type, "multipart/form-data")) return error.InvalidMultipart;
    const boundary = extractBoundary(content_type) orelse return error.InvalidMultipart;

    const delim = try std.fmt.allocPrint(gpa, "--{s}", .{boundary});
    defer gpa.free(delim);

    lua.createTable(0, 2);
    const result = lua.getTop();
    lua.createTable(0, 4);
    const fields_tbl = lua.getTop();
    lua.createTable(4, 0);
    const files_tbl = lua.getTop();

    var file_count: zlua.LuaInteger = 0;
    var pos = std.mem.indexOf(u8, body, delim) orelse return error.InvalidMultipart;

    while (pos < body.len) {
        pos += delim.len;
        if (pos + 2 <= body.len and std.mem.eql(u8, body[pos .. pos + 2], "--")) break;
        if (pos + 2 <= body.len and std.mem.eql(u8, body[pos .. pos + 2], "\r\n")) {
            pos += 2;
        } else if (pos < body.len and body[pos] == '\n') {
            pos += 1;
        } else {
            return error.InvalidMultipart;
        }

        const next_delim = std.mem.indexOfPos(u8, body, pos, delim) orelse return error.InvalidMultipart;
        var part = body[pos..next_delim];
        if (std.mem.endsWith(u8, part, "\r\n")) {
            part = part[0 .. part.len - 2];
        } else if (std.mem.endsWith(u8, part, "\n")) {
            part = part[0 .. part.len - 1];
        }

        const sep_crlf = std.mem.indexOf(u8, part, "\r\n\r\n");
        const sep_lf = std.mem.indexOf(u8, part, "\n\n");
        const header_block, const data = if (sep_crlf != null and (sep_lf == null or sep_crlf.? < sep_lf.?))
            .{ part[0..sep_crlf.?], part[sep_crlf.? + 4 ..] }
        else if (sep_lf) |idx|
            .{ part[0..idx], part[idx + 2 ..] }
        else
            return error.InvalidMultipart;

        var name: ?[]const u8 = null;
        var filename: ?[]const u8 = null;
        var part_ct: []const u8 = "application/octet-stream";

        var lines = std.mem.splitScalar(u8, header_block, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            const h_name, const h_val = std.mem.cutScalar(u8, line, ':') orelse continue;
            const trimmed_name = std.mem.trim(u8, h_name, " \t");
            const trimmed_val = std.mem.trim(u8, h_val, " \t");
            if (std.ascii.eqlIgnoreCase(trimmed_name, "content-disposition")) {
                name = extractDispositionParam(trimmed_val, "name");
                filename = extractDispositionParam(trimmed_val, "filename");
            } else if (std.ascii.eqlIgnoreCase(trimmed_name, "content-type")) {
                part_ct = trimmed_val;
            }
        }

        if (name) |field_name| {
            if (filename) |fname| {
                file_count += 1;
                lua.createTable(0, 4);
                const f_tbl = lua.getTop();
                pushField(lua, f_tbl, "name", field_name);
                pushField(lua, f_tbl, "filename", fname);
                pushField(lua, f_tbl, "content_type", part_ct);
                pushField(lua, f_tbl, "data", data);
                lua.rawSetI(files_tbl, file_count);
            } else {
                pushField(lua, fields_tbl, field_name, data);
            }
        }
        pos = next_delim;
    }

    lua.setField(result, "files");
    lua.setField(result, "fields");
}

fn extractBoundary(content_type: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, content_type, ';');
    _ = parts.next();
    while (parts.next()) |param| {
        const k, const v = std.mem.cutScalar(u8, param, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, k, " \t"), "boundary")) continue;
        var val = std.mem.trim(u8, v, " \t");
        if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
            val = val[1 .. val.len - 1];
        }
        if (val.len > 0) return val;
    }
    return null;
}

fn extractDispositionParam(header_val: []const u8, target: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, header_val, ';');
    _ = parts.next();
    while (parts.next()) |param| {
        const k, const v = std.mem.cutScalar(u8, param, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, k, " \t"), target)) continue;
        var val = std.mem.trim(u8, v, " \t");
        if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
            val = val[1 .. val.len - 1];
        }
        return val;
    }
    return null;
}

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
    lua_rawset(lua.inner, table);
}

fn pushFields(lua: *const zlua.State, fields: Fields) void {
    lua.createTable(0, fields.count());
    const table = lua.getTop();
    var iter = fields.iterator();
    while (iter.next()) |entry| pushField(lua, table, entry.key_ptr.*, entry.value_ptr.*);
}

const managed_headers = std.StaticStringMap(void).initComptime(.{
    .{ "connection", {} }, .{ "content-length", {} }, .{ "transfer-encoding", {} },
    .{ "trailer", {} },    .{ "upgrade", {} },        .{ "keep-alive", {} },
});

fn isManagedHeader(name: []const u8) bool {
    var lower_buf: [32]u8 = undefined;
    if (name.len > lower_buf.len) return false;
    for (name, 0..) |b, i| lower_buf[i] = std.ascii.toLower(b);
    return managed_headers.has(lower_buf[0..name.len]);
}

pub const Response = struct {
    status: std.http.Status = .ok,
    body: []const u8 = "",
    headers: []const Header,
    content_type: []const u8 = "",
    has_content_encoding: bool = false,

    /// Reads the Lua response at top of stack. Note: may leave the response
    /// `body` string pinned on the Lua stack to avoid copying it into `arena`;
    /// callers should restore the stack top after `Response.send`.
    pub fn fromLua(lua: *const zlua.State, arena: Allocator, path: []const u8, default_status: std.http.Status) !Response {
        var status = default_status;
        var body: []const u8 = "";
        var headers: std.ArrayList(Header) = .empty;
        var has_content_type = false;
        var has_content_encoding = false;
        var content_type: []const u8 = "";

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
                    .nil => lua.pop(1),
                    // Keep the body string pinned on the Lua stack until send() finishes!
                    .string, .number => body = lua.toLString(-1),
                    else => return error.InvalidResponseBody,
                }

                rawField(lua, response, "headers");
                if (lua.typeOf(-1) == .table) {
                    const table = lua.getTop();
                    lua.pushNil();
                    while (lua_next(lua.inner, table) != 0) {
                        if (lua.typeOf(-2) != .string) return error.InvalidResponseHeader;
                        const name = lua.toLString(-2);
                        if (!validHeaderName(name)) return error.InvalidResponseHeader;
                        if (isManagedHeader(name)) return error.InvalidResponseHeader;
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
                            content_type = headers.items[first].value;
                        }
                        if (std.ascii.eqlIgnoreCase(name, "content-encoding") and headers.items.len > first) {
                            has_content_encoding = true;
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

        _ = path;
        if (status == .no_content or status == .reset_content or status == .not_modified) body = "";
        if (!has_content_type and (body.len != 0 or status == .ok)) {
            content_type = lsx.detectContentType("", body);
            try headers.append(arena, .{ .name = "Content-Type", .value = content_type });
        }
        return .{
            .status = status,
            .body = body,
            .headers = headers.items,
            .content_type = content_type,
            .has_content_encoding = has_content_encoding,
        };
    }

    pub fn send(
        self: Response,
        req: *ServerRequest,
        arena: Allocator,
        flate_buf: ?[]u8,
        allow_gzip: bool,
    ) !void {
        const omit_length = self.status == .no_content or self.status == .not_modified;
        var body = self.body;
        var headers = self.headers;

        if (!omit_length and allow_gzip and !self.has_content_encoding and
            req.head.method != .HEAD and body.len >= min_gzip_size and
            isCompressibleContentType(self.content_type))
        {
            if (flate_buf) |buf| {
                if (gzipCompress(arena, buf, body, .fastest)) |compressed| {
                    if (compressed.len < body.len) {
                        var ext_headers = try arena.alloc(Header, self.headers.len + 2);
                        @memcpy(ext_headers[0..self.headers.len], self.headers);
                        ext_headers[self.headers.len] = .{ .name = "Content-Encoding", .value = "gzip" };
                        ext_headers[self.headers.len + 1] = .{ .name = "Vary", .value = "Accept-Encoding" };
                        body = compressed;
                        headers = ext_headers;
                    }
                } else |_| {}
            }
        }

        try req.respond(body, .{
            .status = self.status,
            .extra_headers = headers,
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

test "gzip negotiation, content-type filtering, and compression round-trip" {
    try std.testing.expect(acceptsGzip("gzip, deflate, br"));
    try std.testing.expect(acceptsGzip("br, gzip;q=0.5"));
    try std.testing.expect(acceptsGzip("*"));
    try std.testing.expect(!acceptsGzip("gzip;q=0"));
    try std.testing.expect(!acceptsGzip("deflate, br"));
    try std.testing.expect(!acceptsGzip(null));

    try std.testing.expect(isCompressibleContentType("text/html; charset=utf-8"));
    try std.testing.expect(isCompressibleContentType("application/json"));
    try std.testing.expect(isCompressibleContentType("image/svg+xml"));
    try std.testing.expect(!isCompressibleContentType("image/png"));
    try std.testing.expect(!isCompressibleContentType("application/octet-stream"));

    const gpa = std.testing.allocator;
    const flate_buf = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(flate_buf);
    const payload_chunk = "hello twig gzip! ";
    var payload_buf: [payload_chunk.len * 64]u8 = undefined;
    for (0..64) |i| @memcpy(payload_buf[i * payload_chunk.len ..][0..payload_chunk.len], payload_chunk);
    const payload = payload_buf[0..];
    const compressed = try gzipCompress(gpa, flate_buf, payload, .fastest);
    defer gpa.free(compressed);
    try std.testing.expect(compressed.len < payload.len);

    var input: Io.Reader = .fixed(compressed);
    var decomp_buf: [flate.max_window_len]u8 = undefined;
    var decomp = flate.Decompress.init(&input, .gzip, &decomp_buf);
    const restored = try decomp.reader.allocRemaining(gpa, .unlimited);
    defer gpa.free(restored);
    try std.testing.expectEqualStrings(payload, restored);
}

test "cookie formatting and parsing" {
    const gpa = std.testing.allocator;
    const formatted = try formatCookie(gpa, "session", "abc123", .{
        .path = "/",
        .domain = "example.com",
        .max_age = 3600,
        .http_only = true,
        .secure = true,
        .same_site = "strict",
    });
    defer gpa.free(formatted);
    try std.testing.expectEqualStrings(
        "session=abc123; Path=/; Domain=example.com; Max-Age=3600; HttpOnly; Secure; SameSite=Strict",
        formatted,
    );
    try std.testing.expectError(error.InvalidCookieName, formatCookie(gpa, "bad name", "ok", .{}));
    try std.testing.expectError(error.InvalidCookieValue, formatCookie(gpa, "ok", "bad;val", .{}));
    try std.testing.expectError(error.InvalidCookieOption, formatCookie(gpa, "ok", "val", .{ .same_site = "invalid" }));
    try std.testing.expectError(error.InvalidCookieOption, formatCookie(gpa, "ok", "val", .{ .same_site = "None", .secure = false }));
    const ss_none = try formatCookie(gpa, "ok", "val", .{ .same_site = "None", .secure = true });
    defer gpa.free(ss_none);
    try std.testing.expect(std.mem.indexOf(u8, ss_none, "Secure; SameSite=None") != null);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var cookies: Fields = .empty;
    try parseCookieHeaderInto(arena.allocator(), &cookies, "a=1; theme=\"dark\"; token=xyz=1");
    try std.testing.expectEqualStrings("1", cookies.get("a").?);
    try std.testing.expectEqualStrings("dark", cookies.get("theme").?);
    try std.testing.expectEqualStrings("xyz=1", cookies.get("token").?);
}

test "multipart form parser extracts fields and uploaded files" {
    const gpa = std.testing.allocator;
    var lua: zlua.State = .{ .gpa = gpa };
    try lua.new(0);
    defer lua.close();
    lua.openLibs();

    const body =
        "--BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"title\"\r\n\r\n" ++
        "Hello\r\n" ++
        "--BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"upload\"; filename=\"note.txt\"\r\n" ++
        "Content-Type: text/plain\r\n\r\n" ++
        "file-body\x00bin\r\n" ++
        "--BOUND--\r\n";

    try pushMultipartToLua(&lua, gpa, "multipart/form-data; boundary=BOUND", body);
    lua.setGlobal("mp");

    try lua.loadBuffer(
        \\assert(mp.fields.title == "Hello")
        \\assert(#mp.files == 1)
        \\assert(mp.files[1].name == "upload")
        \\assert(mp.files[1].filename == "note.txt")
        \\assert(mp.files[1].content_type == "text/plain")
        \\assert(mp.files[1].data == "file-body\0bin")
    , "@multipart-test");
    try lua.pcall(0, 0, 0);

    // LF-delimited part headers must not be bypassed by CRLFCRLF inside binary body.
    const lf_body =
        "--B\n" ++
        "Content-Disposition: form-data; name=\"f\"; filename=\"x.bin\"\n\n" ++
        "prefix\r\n\r\nsuffix\n" ++
        "--B--\n";
    try pushMultipartToLua(&lua, gpa, "multipart/form-data; boundary=B", lf_body);
    lua.setGlobal("mp_lf");
    try lua.loadBuffer(
        \\assert(#mp_lf.files == 1)
        \\assert(mp_lf.files[1].data == "prefix\r\n\r\nsuffix")
    , "@multipart-lf-test");
    try lua.pcall(0, 0, 0);
}
