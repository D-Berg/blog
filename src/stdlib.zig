const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const epoch = std.time.epoch;
const zlua = @import("zlua");
const unix = @import("connections.zig").unix;

extern fn lua_next(state: *zlua.LuaState, index: c_int) c_int;

pub const StdlibCtx = struct {
    gpa: Allocator,
    io: Io,
    site_path: []const u8,
};

pub fn registerOnTwig(lua: *const zlua.State, twig_idx: zlua.Idx, ctx: *StdlibCtx) void {
    pushCrypto(lua, ctx);
    lua.setField(twig_idx, "crypto");
    pushUrl(lua, ctx);
    lua.setField(twig_idx, "url");
    pushTime(lua, ctx);
    lua.setField(twig_idx, "time");
    pushFs(lua, ctx);
    lua.setField(twig_idx, "fs");
}

pub fn registerPreloads(lua: *const zlua.State, preload_idx: zlua.Idx, ctx: *StdlibCtx) void {
    inline for (.{
        .{ "twig.crypto", luaopen_twig_crypto },
        .{ "twig.url", luaopen_twig_url },
        .{ "twig.time", luaopen_twig_time },
        .{ "twig.fs", luaopen_twig_fs },
    }) |entry| {
        lua.pushLightUserdata(ctx);
        lua.pushCClosure(entry[1], 1);
        lua.setField(preload_idx, entry[0]);
    }
}

pub fn pushCrypto(lua: *const zlua.State, ctx: *StdlibCtx) void {
    lua.createTable(0, 8);
    const mod = lua.getTop();
    inline for (.{
        .{ "sha256", twig_sha256 },
        .{ "hmac_sha256", twig_hmac_sha256 },
        .{ "constant_time_eq", twig_constant_time_eq },
    }) |entry| {
        lua.pushCFunction(entry[1]);
        lua.setField(mod, entry[0]);
    }
    inline for (.{
        .{ "random_bytes", twig_random_bytes },
        .{ "random_hex", twig_random_hex },
        .{ "uuid", twig_uuid },
        .{ "sign_cookie", twig_sign_cookie },
        .{ "verify_cookie", twig_verify_cookie },
    }) |entry| {
        lua.pushLightUserdata(ctx);
        lua.pushCClosure(entry[1], 1);
        lua.setField(mod, entry[0]);
    }
}

pub fn pushUrl(lua: *const zlua.State, ctx: *StdlibCtx) void {
    lua.createTable(0, 11);
    const mod = lua.getTop();
    inline for (.{
        .{ "encode", twig_url_encode },
        .{ "decode", twig_url_decode },
        .{ "query_encode", twig_query_encode },
        .{ "query_decode", twig_query_decode },
        .{ "slugify", twig_slugify },
        .{ "base64_encode", twig_base64_encode },
        .{ "base64_decode", twig_base64_decode },
        .{ "base64url_encode", twig_base64url_encode },
        .{ "base64url_decode", twig_base64url_decode },
        .{ "hex_encode", twig_hex_encode },
        .{ "hex_decode", twig_hex_decode },
    }) |entry| {
        lua.pushLightUserdata(ctx);
        lua.pushCClosure(entry[1], 1);
        lua.setField(mod, entry[0]);
    }
}

pub fn pushTime(lua: *const zlua.State, ctx: *StdlibCtx) void {
    lua.createTable(0, 3);
    const mod = lua.getTop();
    inline for (.{
        .{ "now_ms", twig_now_ms },
        .{ "iso_date", twig_iso_date },
        .{ "http_date", twig_http_date },
    }) |entry| {
        lua.pushLightUserdata(ctx);
        lua.pushCClosure(entry[1], 1);
        lua.setField(mod, entry[0]);
    }
}

pub fn pushFs(lua: *const zlua.State, ctx: *StdlibCtx) void {
    lua.createTable(0, 2);
    const mod = lua.getTop();
    inline for (.{
        .{ "read_file", twig_read_file },
        .{ "list_dir", twig_list_dir },
    }) |entry| {
        lua.pushLightUserdata(ctx);
        lua.pushCClosure(entry[1], 1);
        lua.setField(mod, entry[0]);
    }
}

fn luaopen_twig_crypto(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    pushCrypto(&lua, ctx);
    return 1;
}

fn luaopen_twig_url(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    pushUrl(&lua, ctx);
    return 1;
}

fn luaopen_twig_time(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    pushTime(&lua, ctx);
    return 1;
}

fn luaopen_twig_fs(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    pushFs(&lua, ctx);
    return 1;
}

// ------------------------------------------------------------------
// URL & query helpers
// ------------------------------------------------------------------

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
}

const hex_upper = "0123456789ABCDEF";
const hex_lower = "0123456789abcdef";

fn twig_url_encode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const input = lua.checkLString(1);
    urlEncodeToLua(&lua, ctx.gpa, input, false) catch |err| {
        lua.Lerror("url_encode failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn urlEncodeToLua(lua: *const zlua.State, gpa: Allocator, input: []const u8, space_as_plus: bool) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, input.len);
    try appendUrlEncoded(gpa, &out, input, space_as_plus);
    _ = lua.pushLString(out.items);
}

fn appendUrlEncoded(gpa: Allocator, out: *std.ArrayList(u8), input: []const u8, space_as_plus: bool) !void {
    for (input) |c| {
        if (isUnreserved(c)) {
            try out.append(gpa, c);
        } else if (space_as_plus and c == ' ') {
            try out.append(gpa, '+');
        } else {
            try out.appendSlice(gpa, &.{ '%', hex_upper[c >> 4], hex_upper[c & 0x0f] });
        }
    }
}

fn twig_url_decode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const input = lua.checkLString(1);
    urlDecodeToLua(&lua, ctx.gpa, input, false) catch |err| {
        lua.Lerror("url_decode failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn urlDecodeToLua(lua: *const zlua.State, gpa: Allocator, input: []const u8, plus_as_space: bool) !void {
    const decoded = try decodePercent(gpa, input, plus_as_space);
    defer gpa.free(decoded);
    _ = lua.pushLString(decoded);
}

fn decodePercent(gpa: Allocator, input: []const u8, plus_as_space: bool) ![]u8 {
    var out = try gpa.alloc(u8, input.len);
    errdefer gpa.free(out);
    var i: usize = 0;
    var len: usize = 0;
    while (i < input.len) : (i += 1) {
        if (plus_as_space and input[i] == '+') {
            out[len] = ' ';
        } else if (input[i] == '%') {
            if (input.len - i < 3) return error.InvalidEncoding;
            const hi = std.fmt.charToDigit(input[i + 1], 16) catch return error.InvalidEncoding;
            const lo = std.fmt.charToDigit(input[i + 2], 16) catch return error.InvalidEncoding;
            out[len] = (hi << 4) | lo;
            i += 2;
        } else {
            out[len] = input[i];
        }
        len += 1;
    }
    return gpa.realloc(out, len);
}

fn twig_query_encode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    lua.checkType(1, .table);
    queryEncodeToLua(&lua, ctx.gpa, 1) catch |err| {
        lua.Lerror("query_encode failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn queryEncodeToLua(lua: *const zlua.State, gpa: Allocator, table_idx: zlua.Idx) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    var first = true;
    lua.pushNil();
    while (lua_next(lua.inner, table_idx) != 0) {
        if (lua.typeOf(-2) != .string) {
            lua.pop(2);
            return error.InvalidQueryKey;
        }
        const key = lua.toLString(-2);
        switch (lua.typeOf(-1)) {
            .string => {
                if (!first) try out.append(gpa, '&');
                first = false;
                try appendUrlEncoded(gpa, &out, key, true);
                try out.append(gpa, '=');
                try appendUrlEncoded(gpa, &out, lua.toLString(-1), true);
            },
            .number => {
                if (!first) try out.append(gpa, '&');
                first = false;
                try appendUrlEncoded(gpa, &out, key, true);
                try out.append(gpa, '=');
                var buf: [64]u8 = undefined;
                const val = if (lua.isInteger(-1))
                    std.fmt.bufPrint(&buf, "{d}", .{lua.toInteger(-1)}) catch ""
                else
                    lua.toLString(-1);
                try appendUrlEncoded(gpa, &out, val, true);
            },
            .boolean => {
                if (!first) try out.append(gpa, '&');
                first = false;
                try appendUrlEncoded(gpa, &out, key, true);
                try out.appendSlice(gpa, if (lua.toBoolean(-1)) "=true" else "=false");
            },
            else => {
                lua.pop(2);
                return error.InvalidQueryValue;
            },
        }
        lua.pop(1);
    }
    _ = lua.pushLString(out.items);
}

fn twig_query_decode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const raw = lua.checkLString(1);
    queryDecodeToLua(&lua, ctx.gpa, raw) catch |err| {
        lua.Lerror("query_decode failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn queryDecodeToLua(lua: *const zlua.State, gpa: Allocator, raw: []const u8) !void {
    const input = if (std.mem.startsWith(u8, raw, "?")) raw[1..] else raw;
    lua.createTable(0, 8);
    const tbl = lua.getTop();
    var iter = std.mem.tokenizeScalar(u8, input, '&');
    while (iter.next()) |pair| {
        const k_raw, const v_raw = std.mem.cutScalar(u8, pair, '=') orelse .{ pair, "" };
        const k = try decodePercent(gpa, k_raw, true);
        defer gpa.free(k);
        const v = try decodePercent(gpa, v_raw, true);
        defer gpa.free(v);
        _ = lua.pushLString(k);
        _ = lua.pushLString(v);
        lua.setTable(tbl);
    }
}

fn twig_slugify(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const input = lua.checkLString(1);
    slugifyToLua(&lua, ctx.gpa, input) catch |err| {
        lua.Lerror("slugify failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn slugifyToLua(lua: *const zlua.State, gpa: Allocator, input: []const u8) !void {
    var out = try gpa.alloc(u8, input.len);
    defer gpa.free(out);
    var len: usize = 0;
    var pending_dash = false;
    for (input) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            if (pending_dash and len > 0) {
                out[len] = '-';
                len += 1;
            }
            out[len] = std.ascii.toLower(c);
            len += 1;
            pending_dash = false;
        } else if (c == '\'' or c == '`') {
            // Drop apostrophes cleanly ("don't" -> "dont").
        } else {
            pending_dash = true;
        }
    }
    _ = lua.pushLString(out[0..len]);
}

// ------------------------------------------------------------------
// Base64 & Hex
// ------------------------------------------------------------------

fn twig_base64_encode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const input = lua.checkLString(1);
    base64EncodeToLua(&lua, ctx.gpa, input, std.base64.standard.Encoder) catch |err| {
        lua.Lerror("base64_encode failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn twig_base64url_encode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const input = lua.checkLString(1);
    base64EncodeToLua(&lua, ctx.gpa, input, std.base64.url_safe_no_pad.Encoder) catch |err| {
        lua.Lerror("base64url_encode failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn base64EncodeToLua(
    lua: *const zlua.State,
    gpa: Allocator,
    input: []const u8,
    encoder: std.base64.Base64Encoder,
) !void {
    const size = encoder.calcSize(input.len);
    const buf = try gpa.alloc(u8, size);
    defer gpa.free(buf);
    _ = lua.pushLString(encoder.encode(buf, input));
}

fn twig_base64_decode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const input = lua.checkLString(1);
    base64DecodeToLua(&lua, ctx.gpa, input, std.base64.standard.Decoder) catch |err| {
        lua.Lerror("base64_decode failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn twig_base64url_decode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const input = lua.checkLString(1);
    base64DecodeToLua(&lua, ctx.gpa, input, std.base64.url_safe_no_pad.Decoder) catch |err| {
        lua.Lerror("base64url_decode failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn base64DecodeToLua(
    lua: *const zlua.State,
    gpa: Allocator,
    input: []const u8,
    decoder: std.base64.Base64Decoder,
) !void {
    const size = try decoder.calcSizeForSlice(input);
    const buf = try gpa.alloc(u8, size);
    defer gpa.free(buf);
    try decoder.decode(buf, input);
    _ = lua.pushLString(buf);
}

fn twig_hex_encode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const input = lua.checkLString(1);
    hexEncodeToLua(&lua, ctx.gpa, input) catch |err| {
        lua.Lerror("hex_encode failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn hexEncodeToLua(lua: *const zlua.State, gpa: Allocator, input: []const u8) !void {
    const buf = try gpa.alloc(u8, input.len * 2);
    defer gpa.free(buf);
    for (input, 0..) |b, i| {
        buf[i * 2] = hex_lower[b >> 4];
        buf[i * 2 + 1] = hex_lower[b & 0x0f];
    }
    _ = lua.pushLString(buf);
}

fn twig_hex_decode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const input = lua.checkLString(1);
    hexDecodeToLua(&lua, ctx.gpa, input) catch |err| {
        lua.Lerror("hex_decode failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn hexDecodeToLua(lua: *const zlua.State, gpa: Allocator, input: []const u8) !void {
    if (input.len % 2 != 0) return error.InvalidHexLength;
    const buf = try gpa.alloc(u8, input.len / 2);
    defer gpa.free(buf);
    for (0..buf.len) |i| {
        const hi = std.fmt.charToDigit(input[i * 2], 16) catch return error.InvalidHex;
        const lo = std.fmt.charToDigit(input[i * 2 + 1], 16) catch return error.InvalidHex;
        buf[i] = (hi << 4) | lo;
    }
    _ = lua.pushLString(buf);
}

// ------------------------------------------------------------------
// Crypto, Random, UUID & Signed Cookies
// ------------------------------------------------------------------

fn bytesToHex(comptime n: usize, bytes: [n]u8) [n * 2]u8 {
    var out: [n * 2]u8 = undefined;
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex_lower[b >> 4];
        out[i * 2 + 1] = hex_lower[b & 0x0f];
    }
    return out;
}

fn twig_sha256(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const input = lua.checkLString(1);
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(input, &digest, .{});
    const hex = bytesToHex(Sha256.digest_length, digest);
    _ = lua.pushLString(&hex);
    return 1;
}

fn twig_hmac_sha256(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const key = lua.checkLString(1);
    const msg = lua.checkLString(2);
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, msg, key);
    const hex = bytesToHex(HmacSha256.mac_length, mac);
    _ = lua.pushLString(&hex);
    return 1;
}

fn twig_constant_time_eq(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const a = lua.checkLString(1);
    const b = lua.checkLString(2);
    if (a.len != b.len) {
        lua.pushBoolean(false);
        return 1;
    }
    var diff: u8 = 0;
    const acc: *volatile u8 = &diff;
    for (a, b) |x, y| acc.* |= x ^ y;
    const equal = @as(bool, @bitCast(@as(u1, @truncate((@as(u9, acc.*) -% 1) >> 8))));
    lua.pushBoolean(equal);
    return 1;
}

fn twig_random_bytes(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const count = lua.checkInteger(1);
    if (count < 0 or count > 65536) lua.Lerror("random_bytes count must be between 0 and 65536", .{});
    randomBytesToLua(&lua, ctx, @intCast(count), false) catch |err| {
        lua.Lerror("random_bytes failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn twig_random_hex(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const count = lua.checkInteger(1);
    if (count < 0 or count > 32768) lua.Lerror("random_hex count must be between 0 and 32768", .{});
    randomBytesToLua(&lua, ctx, @intCast(count), true) catch |err| {
        lua.Lerror("random_hex failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn randomBytesToLua(lua: *const zlua.State, ctx: *const StdlibCtx, count: usize, as_hex: bool) !void {
    if (count == 0) {
        _ = lua.pushLString("");
        return;
    }
    const raw = try ctx.gpa.alloc(u8, count);
    defer ctx.gpa.free(raw);
    ctx.io.random(raw);
    if (!as_hex) {
        _ = lua.pushLString(raw);
        return;
    }
    const hex = try ctx.gpa.alloc(u8, count * 2);
    defer ctx.gpa.free(hex);
    for (raw, 0..) |b, i| {
        hex[i * 2] = hex_lower[b >> 4];
        hex[i * 2 + 1] = hex_lower[b & 0x0f];
    }
    _ = lua.pushLString(hex);
}

fn twig_uuid(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    var bytes: [16]u8 = undefined;
    ctx.io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // RFC 4122 variant

    const hex = bytesToHex(16, bytes);
    var out: [36]u8 = undefined;
    @memcpy(out[0..8], hex[0..8]);
    out[8] = '-';
    @memcpy(out[9..13], hex[8..12]);
    out[13] = '-';
    @memcpy(out[14..18], hex[12..16]);
    out[18] = '-';
    @memcpy(out[19..23], hex[16..20]);
    out[23] = '-';
    @memcpy(out[24..36], hex[20..32]);
    _ = lua.pushLString(&out);
    return 1;
}

fn twig_sign_cookie(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const value = lua.checkLString(1);
    const secret = lua.checkLString(2);
    if (secret.len == 0) lua.Lerror("sign_cookie secret must not be empty", .{});

    signCookieToLua(&lua, ctx.gpa, value, secret) catch |err| {
        lua.Lerror("sign_cookie failed: %s", .{@errorName(err).ptr});
    };
    return 1;
}

fn signCookieToLua(lua: *const zlua.State, gpa: Allocator, value: []const u8, secret: []const u8) !void {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const payload_len = enc.calcSize(value.len);
    const sig_len = enc.calcSize(HmacSha256.mac_length);

    const out = try gpa.alloc(u8, payload_len + 1 + sig_len);
    defer gpa.free(out);

    const payload = enc.encode(out[0..payload_len], value);
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, payload, secret);
    out[payload_len] = '.';
    _ = enc.encode(out[payload_len + 1 ..], &mac);
    _ = lua.pushLString(out);
}

fn twig_verify_cookie(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    if (lua.typeOf(1) != .string) {
        lua.pushNil();
        return 1;
    }
    const signed = lua.toLString(1);
    const secret = lua.checkLString(2);
    if (secret.len == 0) {
        lua.pushNil();
        return 1;
    }

    verifyCookieToLua(&lua, ctx.gpa, signed, secret) catch {
        lua.pushNil();
    };
    return 1;
}

fn verifyCookieToLua(lua: *const zlua.State, gpa: Allocator, signed: []const u8, secret: []const u8) !void {
    const dot = std.mem.lastIndexOfScalar(u8, signed, '.') orelse {
        lua.pushNil();
        return;
    };
    const payload = signed[0..dot];
    const provided_sig = signed[dot + 1 ..];

    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, payload, secret);

    const enc = std.base64.url_safe_no_pad.Encoder;
    var expected_buf: [enc.calcSize(HmacSha256.mac_length)]u8 = undefined;
    const expected_sig = enc.encode(&expected_buf, &mac);

    if (provided_sig.len != expected_sig.len or
        !std.crypto.timing_safe.eql([expected_buf.len]u8, provided_sig[0..expected_buf.len].*, expected_buf))
    {
        lua.pushNil();
        return;
    }

    const dec = std.base64.url_safe_no_pad.Decoder;
    const decoded_len = try dec.calcSizeForSlice(payload);
    const decoded = try gpa.alloc(u8, decoded_len);
    defer gpa.free(decoded);
    try dec.decode(decoded, payload);
    _ = lua.pushLString(decoded);
}

// ------------------------------------------------------------------
// Time & HTTP / ISO Dates
// ------------------------------------------------------------------

fn twig_now_ms(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const ms = Io.Timestamp.now(ctx.io, .real).toMilliseconds();
    lua.pushInteger(ms);
    return 1;
}

fn getUnixSecondsArg(lua: *const zlua.State, io: Io) u64 {
    if (lua.getTop() >= 1 and lua.typeOf(1) != .nil) {
        const secs = lua.checkInteger(1);
        if (secs < 0) lua.Lerror("timestamp must be nonnegative", .{});
        return @intCast(secs);
    }
    const ms = Io.Timestamp.now(io, .real).toMilliseconds();
    return if (ms > 0) @intCast(@divTrunc(ms, 1000)) else 0;
}

fn twig_iso_date(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const secs = getUnixSecondsArg(&lua, ctx.io);
    var buf: [32]u8 = undefined;
    _ = lua.pushLString(formatIsoDate(&buf, secs));
    return 1;
}

fn twig_http_date(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const secs = getUnixSecondsArg(&lua, ctx.io);
    var buf: [40]u8 = undefined;
    _ = lua.pushLString(formatHttpDate(&buf, secs));
    return 1;
}

fn formatIsoDate(buf: *[32]u8, unix_secs: u64) []const u8 {
    const es = epoch.EpochSeconds{ .secs = unix_secs };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch "";
}

const day_names = [_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

fn formatHttpDate(buf: *[40]u8, unix_secs: u64) []const u8 {
    const es = epoch.EpochSeconds{ .secs = unix_secs };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const dow = day_names[ed.day % 7];
    const mon = month_names[md.month.numeric() - 1];
    return std.fmt.bufPrint(buf, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        dow,
        md.day_index + 1,
        mon,
        yd.year,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch "";
}

// ------------------------------------------------------------------
// Safe Site-Relative Filesystem Helpers
// ------------------------------------------------------------------

pub fn isSafeRelativePath(relative: []const u8) bool {
    if (std.mem.startsWith(u8, relative, "/")) return false;
    var parts = std.mem.tokenizeScalar(u8, relative, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or
            std.mem.indexOfAny(u8, part, if (unix) "\\\x00" else "\\\x00:") != null)
        {
            return false;
        }
    }
    return true;
}

fn openSafeSiteDir(io: Io, site_path: []const u8, relative: []const u8, iterate: bool) !Io.Dir {
    var parts = std.mem.tokenizeScalar(u8, relative, '/');
    var first = parts.next();
    var dir = try Io.Dir.cwd().openDir(io, site_path, .{ .iterate = iterate and first == null });
    errdefer dir.close(io);
    while (first) |part| {
        const next = parts.next();
        const child = try dir.openDir(io, part, .{
            .follow_symlinks = false,
            .iterate = iterate and next == null,
        });
        if (!unix) {
            errdefer child.close(io);
            if ((try child.stat(io)).kind != .directory) return error.InvalidPath;
        }
        dir.close(io);
        dir = child;
        first = next;
    }
    return dir;
}

pub fn openSafeSiteFile(io: Io, site_path: []const u8, relative: []const u8) !Io.File {
    var parts = std.mem.tokenizeScalar(u8, relative, '/');
    var part = parts.next() orelse return error.InvalidPath;
    var dir = try Io.Dir.cwd().openDir(io, site_path, .{});
    defer dir.close(io);
    while (true) {
        if (parts.next()) |next| {
            const child = try dir.openDir(io, part, .{ .follow_symlinks = false });
            if (!unix) {
                errdefer child.close(io);
                if ((try child.stat(io)).kind != .directory) return error.InvalidPath;
            }
            dir.close(io);
            dir = child;
            part = next;
        } else {
            if (!unix) {
                const file = try dir.openFile(io, part, .{ .follow_symlinks = false, .allow_directory = false });
                errdefer file.close(io);
                if ((try file.stat(io)).kind != .file) return error.InvalidPath;
                return file;
            }
            if (part.len > std.fs.max_name_bytes) return error.NameTooLong;
            var name_buf: [std.fs.max_name_bytes + 1]u8 = undefined;
            @memcpy(name_buf[0..part.len], part);
            name_buf[part.len] = 0;
            const flags: std.posix.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true };
            while (true) {
                try io.checkCancel();
                const fd = std.c.openat(dir.handle, @ptrCast(&name_buf), flags);
                switch (std.posix.errno(fd)) {
                    .SUCCESS => {
                        const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
                        errdefer file.close(io);
                        if ((try file.stat(io)).kind != .file) return error.InvalidPath;
                        return file;
                    },
                    .INTR => continue,
                    .NOENT => return error.FileNotFound,
                    .NOTDIR => return error.NotDir,
                    .LOOP => return error.SymLinkLoop,
                    .ACCES, .PERM => return error.AccessDenied,
                    else => return error.OpenFailed,
                }
            }
        }
    }
}

fn twig_read_file(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const relative = lua.checkLString(1);
    return readFileToLua(&lua, ctx, relative);
}

fn readFileToLua(lua: *const zlua.State, ctx: *const StdlibCtx, relative: []const u8) c_int {
    if (relative.len == 0 or !isSafeRelativePath(relative)) {
        lua.pushNil();
        _ = lua.pushString("invalid path");
        return 2;
    }

    const file = openSafeSiteFile(ctx.io, ctx.site_path, relative) catch |err| {
        if (err == error.Canceled) ctx.io.recancel();
        lua.pushNil();
        _ = lua.pushLString(@errorName(err));
        return 2;
    };
    defer file.close(ctx.io);

    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(ctx.io, &read_buf);
    const data = reader.interface.allocRemaining(ctx.gpa, .limited(8 * 1024 * 1024)) catch |err| {
        if (err == error.Canceled) ctx.io.recancel();
        lua.pushNil();
        _ = lua.pushLString(@errorName(err));
        return 2;
    };
    defer ctx.gpa.free(data);

    _ = lua.pushLString(data);
    return 1;
}

fn twig_list_dir(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(StdlibCtx, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid stdlib context", .{});
    };
    const relative = if (lua.getTop() >= 1 and lua.typeOf(1) != .nil) lua.checkLString(1) else "";
    return listDirToLua(&lua, ctx, relative);
}

const DirEntry = struct {
    name: []u8,
    kind: []const u8,
};

fn dirEntryLessThan(_: void, a: DirEntry, b: DirEntry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn listDirToLua(lua: *const zlua.State, ctx: *const StdlibCtx, relative: []const u8) c_int {
    if (!isSafeRelativePath(relative)) {
        lua.pushNil();
        _ = lua.pushString("invalid path");
        return 2;
    }

    const dir = openSafeSiteDir(ctx.io, ctx.site_path, relative, true) catch |err| {
        if (err == error.Canceled) ctx.io.recancel();
        lua.pushNil();
        _ = lua.pushLString(@errorName(err));
        return 2;
    };
    defer dir.close(ctx.io);

    var entries: std.ArrayList(DirEntry) = .empty;
    defer {
        for (entries.items) |e| ctx.gpa.free(e.name);
        entries.deinit(ctx.gpa);
    }

    var it = dir.iterate();
    while (it.next(ctx.io) catch |err| {
        if (err == error.Canceled) ctx.io.recancel();
        lua.pushNil();
        _ = lua.pushLString(@errorName(err));
        return 2;
    }) |entry| {
        if (std.mem.eql(u8, entry.name, ".git") or std.mem.eql(u8, entry.name, ".jj")) continue;
        const owned_name = ctx.gpa.dupe(u8, entry.name) catch {
            lua.pushNil();
            _ = lua.pushString("out of memory");
            return 2;
        };
        entries.append(ctx.gpa, .{
            .name = owned_name,
            .kind = @tagName(entry.kind),
        }) catch {
            ctx.gpa.free(owned_name);
            lua.pushNil();
            _ = lua.pushString("out of memory");
            return 2;
        };
    }

    std.mem.sort(DirEntry, entries.items, {}, dirEntryLessThan);

    lua.createTable(entries.items.len, 0);
    const list_tbl = lua.getTop();
    for (entries.items, 1..) |entry, i| {
        lua.createTable(0, 2);
        const item = lua.getTop();
        _ = lua.pushLString(entry.name);
        lua.setField(item, "name");
        _ = lua.pushLString(entry.kind);
        lua.setField(item, "kind");
        lua.rawSetI(list_tbl, @intCast(i));
    }
    return 1;
}

test "stdlib URL, encoding, crypto, signed cookies, dates, and site fs helpers" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var site_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const site_len = try tmp.dir.realPath(io, &site_path_buf);
    const site_dir = site_path_buf[0..site_len];

    try tmp.dir.createDirPath(io, "posts");
    try tmp.dir.writeFile(io, .{ .sub_path = "posts/b.md", .data = "second" });
    try tmp.dir.writeFile(io, .{ .sub_path = "posts/a.md", .data = "first" });

    var lua: zlua.State = .{ .gpa = gpa };
    try lua.new(0);
    defer lua.close();
    lua.openLibs();

    var ctx: StdlibCtx = .{ .gpa = gpa, .io = io, .site_path = site_dir };
    lua.createTable(0, 8);
    registerOnTwig(&lua, lua.getTop(), &ctx);
    lua.setGlobal("twig");

    _ = lua.getGlobal("package");
    _ = lua.getField(-1, "preload");
    registerPreloads(&lua, lua.getTop(), &ctx);
    lua.pop(2);

    try lua.loadBuffer(
        \\local url = require("twig.url")
        \\local crypto = require("twig.crypto")
        \\local time = require("twig.time")
        \\local fs = require("twig.fs")
        \\
        \\assert(twig.url.encode("hello world/a?b=1") == "hello%20world%2Fa%3Fb%3D1")
        \\assert(url.decode("hello%20world%2Fa") == "hello world/a")
        \\local qs = url.query_encode({ a = "hello world", b = 42, c = true })
        \\local parsed = url.query_decode("?" .. qs)
        \\assert(parsed.a == "hello world" and parsed.b == "42" and parsed.c == "true")
        \\assert(url.slugify("Don't Stop! Hello, World 2026") == "dont-stop-hello-world-2026")
        \\
        \\assert(url.base64_decode(url.base64_encode("twig\0bin")) == "twig\0bin")
        \\assert(url.base64url_decode(url.base64url_encode("a?b/c+d")) == "a?b/c+d")
        \\assert(url.hex_encode("\xde\xad\xbe\xef") == "deadbeef")
        \\assert(url.hex_decode("DEADBEEF") == "\xde\xad\xbe\xef")
        \\
        \\assert(twig.crypto.sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        \\assert(#crypto.hmac_sha256("key", "msg") == 64)
        \\assert(crypto.constant_time_eq("secret", "secret"))
        \\assert(not crypto.constant_time_eq("secret", "secreX"))
        \\assert(#crypto.random_bytes(16) == 16)
        \\assert(#crypto.random_hex(16) == 32)
        \\local id = crypto.uuid()
        \\assert(#id == 36 and id:sub(15, 15) == "4")
        \\
        \\local signed = crypto.sign_cookie("user:42", "top-secret")
        \\assert(crypto.verify_cookie(signed, "top-secret") == "user:42")
        \\assert(crypto.verify_cookie(signed, "wrong-secret") == nil)
        \\assert(crypto.verify_cookie("tampered." .. signed:match("%.(.+)$"), "top-secret") == nil)
        \\
        \\assert(twig.time.now_ms() > 0)
        \\assert(time.iso_date(0) == "1970-01-01T00:00:00Z")
        \\assert(time.http_date(0) == "Thu, 01 Jan 1970 00:00:00 GMT")
        \\
        \\local content, err = twig.fs.read_file("posts/a.md")
        \\assert(content == "first" and err == nil)
        \\local bad, bad_err = fs.read_file("../secret")
        \\assert(bad == nil and bad_err == "invalid path")
        \\local list = fs.list_dir("posts")
        \\assert(#list == 2 and list[1].name == "a.md" and list[1].kind == "file" and list[2].name == "b.md")
    , "@stdlib-test");
    try lua.pcall(0, 0, 0);
}
