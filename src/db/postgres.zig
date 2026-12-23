const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const db = @import("../db.zig");
const unix = @import("../connections.zig").unix;

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Md5 = std.crypto.hash.Md5;
const max_scram_iterations: u32 = 600_000;

pub const SslMode = enum {
    disable,
    allow,
    prefer,
    require,
    verify_ca,
    verify_full,
};

pub const Dsn = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 5432,
    user: []const u8 = "postgres",
    password: []const u8 = "",
    database: []const u8 = "postgres",
    sslmode: SslMode = .prefer,
};

const ColumnInfo = struct {
    name: []const u8,
    oid: u32,
};

pub const Conn = struct {
    io: Io,
    stream: ?net.Stream = null,

    pub fn open(io: Io, gpa: Allocator, url: []const u8, err_msg: *?[]u8) !Conn {
        var arena_impl: std.heap.ArenaAllocator = .init(gpa);
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();

        const dsn = parseDsn(arena, url) catch {
            err_msg.* = try gpa.dupe(u8, "invalid PostgreSQL connection URL");
            return error.DbError;
        };

        switch (dsn.sslmode) {
            .require, .verify_ca, .verify_full => {
                err_msg.* = try gpa.dupe(u8, "PostgreSQL TLS/SSL is not supported; cannot satisfy requested sslmode");
                return error.DbError;
            },
            .disable, .allow, .prefer => {},
        }

        const stream = connectTcp(io, dsn.host, dsn.port) catch |err| {
            err_msg.* = try std.fmt.allocPrint(gpa, "could not connect to PostgreSQL at {s}:{d}: {t}", .{
                dsn.host, dsn.port, err,
            });
            return error.DbError;
        };
        var conn: Conn = .{ .io = io, .stream = stream };
        errdefer conn.close();

        conn.handshake(arena, gpa, dsn, err_msg) catch |err| {
            if (err_msg.* == null) {
                err_msg.* = try std.fmt.allocPrint(gpa, "PostgreSQL handshake failed: {t}", .{err});
            }
            return error.DbError;
        };
        return conn;
    }

    pub fn close(self: *Conn) void {
        if (self.stream) |stream| {
            var write_buf: [16]u8 = undefined;
            var writer = stream.writer(self.io, &write_buf);
            const term = [5]u8{ 'X', 0, 0, 0, 4 };
            writer.interface.writeAll(&term) catch {};
            writer.interface.flush() catch {};
            stream.close(self.io);
            self.stream = null;
        }
    }

    pub fn exec(
        self: *Conn,
        arena: Allocator,
        sql: []const u8,
        params: []const db.Value,
        err_msg: *?[]u8,
    ) !db.ExecResult {
        if (self.stream == null) {
            err_msg.* = try arena.dupe(u8, "database connection is closed");
            return error.DbClosed;
        }

        if (params.len == 0) {
            return self.execSimple(arena, sql, err_msg);
        }

        const res = try self.execExtended(arena, sql, params, false, err_msg);
        return .{ .changes = res.changes, .last_insert_id = null };
    }

    pub fn query(
        self: *Conn,
        arena: Allocator,
        sql: []const u8,
        params: []const db.Value,
        err_msg: *?[]u8,
    ) !db.QueryResult {
        if (self.stream == null) {
            err_msg.* = try arena.dupe(u8, "database connection is closed");
            return error.DbClosed;
        }

        const res = try self.execExtended(arena, sql, params, true, err_msg);
        return .{ .columns = res.columns, .rows = res.rows };
    }

    fn handshake(self: *Conn, arena: Allocator, err_alloc: Allocator, dsn: Dsn, err_msg: *?[]u8) !void {
        const stream = self.stream.?;
        var read_buf: [4096]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);
        const in = &reader.interface;
        const out = &writer.interface;

        // StartupMessage: protocol 3.0 (0x00030000)
        var body: std.ArrayList(u8) = .empty;
        try appendI32(arena, &body, 196608);
        try appendKv(arena, &body, "user", dsn.user);
        try appendKv(arena, &body, "database", dsn.database);
        try appendKv(arena, &body, "client_encoding", "UTF8");
        try body.append(arena, 0);

        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(i32, &len_buf, @intCast(body.items.len + 4), .big);
        try out.writeAll(&len_buf);
        try out.writeAll(body.items);
        try out.flush();

        var scram: ?ScramState = null;
        var sasl_verified = false;
        const allow_cleartext = dsn.sslmode == .disable or isLoopbackHost(dsn.host);

        while (true) {
            const msg = try readMessage(arena, in);
            switch (msg.kind) {
                'R' => {
                    if (msg.payload.len < 4) return error.ProtocolError;
                    const auth_code = std.mem.readInt(i32, msg.payload[0..4], .big);
                    switch (auth_code) {
                        0 => { // AuthenticationOk
                            if (scram != null and !sasl_verified) return error.AuthenticationFailed;
                        },
                        3 => { // AuthenticationCleartextPassword
                            if (!allow_cleartext) {
                                err_msg.* = try err_alloc.dupe(
                                    u8,
                                    "refusing cleartext PostgreSQL password over unencrypted non-loopback connection (pass ?sslmode=disable to override)",
                                );
                                return error.UnsupportedAuth;
                            }
                            try writePasswordMessage(arena, out, dsn.password);
                        },
                        5 => { // AuthenticationMD5Password
                            if (msg.payload.len < 8) return error.ProtocolError;
                            const md5_pw = computeMd5Password(dsn.user, dsn.password, msg.payload[4..8].*);
                            try writePasswordMessage(arena, out, &md5_pw);
                        },
                        10 => { // AuthenticationSASL
                            if (!hasSaslMechanism(msg.payload[4..], "SCRAM-SHA-256")) {
                                err_msg.* = try err_alloc.dupe(u8, "PostgreSQL server does not offer SCRAM-SHA-256 authentication");
                                return error.UnsupportedAuth;
                            }
                            var nonce_raw: [18]u8 = undefined;
                            self.io.random(&nonce_raw);
                            var nonce_b64: [24]u8 = undefined;
                            const client_nonce = std.base64.standard.Encoder.encode(&nonce_b64, &nonce_raw);
                            const bare = try std.fmt.allocPrint(arena, "n=,r={s}", .{client_nonce});
                            const first = try std.fmt.allocPrint(arena, "n,,{s}", .{bare});
                            scram = .{
                                .client_nonce = try arena.dupe(u8, client_nonce),
                                .client_first_bare = bare,
                            };
                            sasl_verified = false;

                            var sasl_msg: std.ArrayList(u8) = .empty;
                            try sasl_msg.appendSlice(arena, "SCRAM-SHA-256");
                            try sasl_msg.append(arena, 0);
                            try appendI32(arena, &sasl_msg, @intCast(first.len));
                            try sasl_msg.appendSlice(arena, first);
                            try writeMessage(out, 'p', sasl_msg.items);
                            try out.flush();
                        },
                        11 => { // AuthenticationSASLContinue
                            const state = &(scram orelse return error.ProtocolError);
                            const server_first = msg.payload[4..];
                            const client_final = try state.step(arena, dsn.password, server_first);
                            try writeMessage(out, 'p', client_final);
                            try out.flush();
                        },
                        12 => { // AuthenticationSASLFinal
                            const state = &(scram orelse return error.ProtocolError);
                            try state.verifyFinal(msg.payload[4..]);
                            sasl_verified = true;
                        },
                        else => {
                            err_msg.* = try std.fmt.allocPrint(err_alloc, "unsupported PostgreSQL auth method {d}", .{auth_code});
                            return error.UnsupportedAuth;
                        },
                    }
                },
                'S', 'K', 'N' => {}, // ParameterStatus, BackendKeyData, NoticeResponse
                'Z' => { // ReadyForQuery
                    if (scram != null and !sasl_verified) return error.AuthenticationFailed;
                    return;
                },
                'E' => {
                    err_msg.* = try formatPgError(err_alloc, msg.payload);
                    return error.DbError;
                },
                else => return error.ProtocolError,
            }
        }
    }

    fn execSimple(self: *Conn, arena: Allocator, sql: []const u8, err_msg: *?[]u8) !db.ExecResult {
        if (std.mem.indexOfScalar(u8, sql, 0) != null) {
            err_msg.* = try arena.dupe(u8, "SQL query must not contain NUL bytes");
            return error.DbError;
        }
        const stream = self.stream.?;
        var read_buf: [4096]u8 = undefined;
        var write_buf: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);
        const in = &reader.interface;
        const out = &writer.interface;

        var payload: std.ArrayList(u8) = .empty;
        try payload.appendSlice(arena, sql);
        try payload.append(arena, 0);
        try writeMessage(out, 'Q', payload.items);
        try out.flush();

        var changes: usize = 0;
        var failed = false;
        while (true) {
            const msg = try readMessage(arena, in);
            switch (msg.kind) {
                'C' => changes = parseCommandTagChanges(msg.payload),
                'T', 'D', 'I', 'N', 'S', 'n' => {},
                'E' => {
                    if (!failed) {
                        err_msg.* = try formatPgError(arena, msg.payload);
                        failed = true;
                    }
                },
                'Z' => {
                    if (failed) return error.DbError;
                    return .{ .changes = changes, .last_insert_id = null };
                },
                else => return error.ProtocolError,
            }
        }
    }

    const ExtendedResult = struct {
        columns: [][]const u8,
        rows: [][]db.Value,
        changes: usize,
    };

    fn execExtended(
        self: *Conn,
        arena: Allocator,
        sql: []const u8,
        params: []const db.Value,
        want_rows: bool,
        err_msg: *?[]u8,
    ) !ExtendedResult {
        if (std.mem.indexOfScalar(u8, sql, 0) != null) {
            err_msg.* = try arena.dupe(u8, "SQL query must not contain NUL bytes");
            return error.DbError;
        }
        if (params.len > std.math.maxInt(i16)) {
            err_msg.* = try arena.dupe(u8, "too many PostgreSQL query parameters");
            return error.DbError;
        }
        const stream = self.stream.?;
        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);
        const in = &reader.interface;
        const out = &writer.interface;

        const pg_sql = try db.rewritePlaceholders(arena, sql, .postgres);

        // Parse ('P'): unnamed statement "", query, 0 param OIDs (let PG infer)
        var parse_buf: std.ArrayList(u8) = .empty;
        try parse_buf.append(arena, 0); // statement name ""
        try parse_buf.appendSlice(arena, pg_sql);
        try parse_buf.append(arena, 0);
        try appendI16(arena, &parse_buf, 0); // num param types = 0
        try writeMessage(out, 'P', parse_buf.items);

        // Bind ('B'): unnamed portal "", unnamed statement "", text params, text results
        var bind_buf: std.ArrayList(u8) = .empty;
        try bind_buf.append(arena, 0); // portal ""
        try bind_buf.append(arena, 0); // statement ""
        try appendI16(arena, &bind_buf, 0); // 0 param format codes => all text
        try appendI16(arena, &bind_buf, @intCast(params.len));
        for (params) |param| {
            switch (param) {
                .null => try appendI32(arena, &bind_buf, -1),
                .boolean => |v| {
                    const s = if (v) "true" else "false";
                    try appendI32(arena, &bind_buf, @intCast(s.len));
                    try bind_buf.appendSlice(arena, s);
                },
                .integer => |v| {
                    var num_buf: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&num_buf, "{d}", .{v}) catch unreachable;
                    try appendI32(arena, &bind_buf, @intCast(s.len));
                    try bind_buf.appendSlice(arena, s);
                },
                .float => |v| {
                    var num_buf: [64]u8 = undefined;
                    const s = std.fmt.bufPrint(&num_buf, "{d}", .{v}) catch unreachable;
                    try appendI32(arena, &bind_buf, @intCast(s.len));
                    try bind_buf.appendSlice(arena, s);
                },
                .text => |v| {
                    try appendI32(arena, &bind_buf, @intCast(v.len));
                    try bind_buf.appendSlice(arena, v);
                },
                .blob => |v| {
                    // Encode binary bytes as PostgreSQL hex escape `\x...` in text format.
                    const hex_len = 2 + v.len * 2;
                    try appendI32(arena, &bind_buf, @intCast(hex_len));
                    try bind_buf.appendSlice(arena, "\\x");
                    const digits = "0123456789abcdef";
                    for (v) |byte| {
                        try bind_buf.append(arena, digits[byte >> 4]);
                        try bind_buf.append(arena, digits[byte & 0x0f]);
                    }
                },
            }
        }
        try appendI16(arena, &bind_buf, 0); // 0 result format codes => all text
        try writeMessage(out, 'B', bind_buf.items);

        // Describe ('D'): portal ""
        if (want_rows) {
            const describe_payload = [2]u8{ 'P', 0 };
            try writeMessage(out, 'D', &describe_payload);
        }

        // Execute ('E'): portal "", max_rows = 0 (unlimited)
        const exec_payload = [5]u8{ 0, 0, 0, 0, 0 };
        try writeMessage(out, 'E', &exec_payload);

        // Sync ('S')
        try writeMessage(out, 'S', &.{});
        try out.flush();

        var col_infos: []ColumnInfo = &.{};
        var columns: [][]const u8 = &.{};
        var rows: std.ArrayList([]db.Value) = .empty;
        var changes: usize = 0;
        var failed = false;

        while (true) {
            const msg = try readMessage(arena, in);
            switch (msg.kind) {
                '1', '2', 'n', 'I', 'N', 'S' => {}, // ParseComplete, BindComplete, NoData, EmptyQuery, Notice, ParamStatus
                'T' => { // RowDescription
                    if (want_rows) {
                        col_infos = try parseRowDescription(arena, msg.payload);
                        columns = try arena.alloc([]const u8, col_infos.len);
                        for (col_infos, 0..) |ci, i| columns[i] = ci.name;
                    }
                },
                'D' => { // DataRow
                    if (want_rows) {
                        const row = try parseDataRow(arena, msg.payload, col_infos);
                        try rows.append(arena, row);
                    }
                },
                'C' => changes = parseCommandTagChanges(msg.payload),
                'E' => {
                    if (!failed) {
                        err_msg.* = try formatPgError(arena, msg.payload);
                        failed = true;
                    }
                },
                'Z' => {
                    if (failed) return error.DbError;
                    return .{
                        .columns = columns,
                        .rows = rows.items,
                        .changes = changes,
                    };
                },
                else => return error.ProtocolError,
            }
        }
    }
};

const Message = struct {
    kind: u8,
    payload: []u8,
};

fn readMessage(arena: Allocator, in: *Io.Reader) !Message {
    var header: [5]u8 = undefined;
    try in.readSliceAll(&header);
    const kind = header[0];
    const total_len = std.mem.readInt(i32, header[1..5], .big);
    if (total_len < 4) return error.ProtocolError;
    const payload_len: usize = @intCast(total_len - 4);
    if (payload_len > 64 * 1024 * 1024) return error.MessageTooLarge;
    const payload = try arena.alloc(u8, payload_len);
    if (payload_len > 0) try in.readSliceAll(payload);
    return .{ .kind = kind, .payload = payload };
}

fn writeMessage(out: *Io.Writer, kind: u8, payload: []const u8) !void {
    var header: [5]u8 = undefined;
    header[0] = kind;
    std.mem.writeInt(i32, header[1..5], @intCast(payload.len + 4), .big);
    try out.writeAll(&header);
    if (payload.len > 0) try out.writeAll(payload);
}

fn writePasswordMessage(arena: Allocator, out: *Io.Writer, password: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, password);
    try buf.append(arena, 0);
    try writeMessage(out, 'p', buf.items);
    try out.flush();
}

fn appendI16(arena: Allocator, list: *std.ArrayList(u8), val: i16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(i16, &b, val, .big);
    try list.appendSlice(arena, &b);
}

fn appendI32(arena: Allocator, list: *std.ArrayList(u8), val: i32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(i32, &b, val, .big);
    try list.appendSlice(arena, &b);
}

fn appendKv(arena: Allocator, list: *std.ArrayList(u8), k: []const u8, v: []const u8) !void {
    try list.appendSlice(arena, k);
    try list.append(arena, 0);
    try list.appendSlice(arena, v);
    try list.append(arena, 0);
}

fn connectTcp(io: Io, host: []const u8, port: u16) !net.Stream {
    const stream = if (net.IpAddress.parse(host, port)) |addr|
        try addr.connect(io, .{ .mode = .stream })
    else |_| blk: {
        const host_name = try net.HostName.init(host);
        break :blk try host_name.connect(io, port, .{ .mode = .stream });
    };
    if (unix) {
        const timeout: std.posix.timeval = .{ .sec = 30, .usec = 0 };
        std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch {};
        std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&timeout)) catch {};
    }
    return stream;
}

fn isLoopbackHost(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "::1");
}

pub fn parseDsn(arena: Allocator, url: []const u8) !Dsn {
    const rest = if (std.mem.startsWith(u8, url, "postgres://"))
        url["postgres://".len..]
    else if (std.mem.startsWith(u8, url, "postgresql://"))
        url["postgresql://".len..]
    else
        return error.InvalidDsn;

    // Split optional query string (?sslmode=...)
    const without_query, const query_str = std.mem.cutScalar(u8, rest, '?') orelse .{ rest, "" };

    // Split authority and /database
    const authority, const raw_db = std.mem.cutScalar(u8, without_query, '/') orelse .{ without_query, "" };

    // Split optional user[:password]@host[:port]
    const userinfo, const hostport = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at|
        .{ authority[0..at], authority[at + 1 ..] }
    else
        .{ "", authority };

    var dsn: Dsn = .{};

    if (userinfo.len > 0) {
        if (std.mem.indexOfScalar(u8, userinfo, ':')) |colon| {
            dsn.user = try percentDecode(arena, userinfo[0..colon]);
            dsn.password = try percentDecode(arena, userinfo[colon + 1 ..]);
        } else {
            dsn.user = try percentDecode(arena, userinfo);
        }
    }

    if (hostport.len > 0) {
        if (hostport[0] == '[') {
            // IPv6 literal [::1]:5432
            const close = std.mem.indexOfScalar(u8, hostport, ']') orelse return error.InvalidDsn;
            dsn.host = hostport[1..close];
            if (close + 1 < hostport.len) {
                if (hostport[close + 1] != ':') return error.InvalidDsn;
                dsn.port = try std.fmt.parseInt(u16, hostport[close + 2 ..], 10);
            }
        } else if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |colon| {
            if (colon > 0) dsn.host = hostport[0..colon];
            dsn.port = try std.fmt.parseInt(u16, hostport[colon + 1 ..], 10);
        } else {
            dsn.host = hostport;
        }
    }

    if (raw_db.len > 0) {
        dsn.database = try percentDecode(arena, raw_db);
    } else {
        dsn.database = dsn.user;
    }

    if (query_str.len > 0) {
        var params = std.mem.tokenizeScalar(u8, query_str, '&');
        while (params.next()) |pair| {
            const raw_k, const raw_v = std.mem.cutScalar(u8, pair, '=') orelse continue;
            const k = try percentDecode(arena, raw_k);
            if (std.ascii.eqlIgnoreCase(k, "sslmode")) {
                const v = try percentDecode(arena, raw_v);
                dsn.sslmode = if (std.ascii.eqlIgnoreCase(v, "disable"))
                    .disable
                else if (std.ascii.eqlIgnoreCase(v, "allow"))
                    .allow
                else if (std.ascii.eqlIgnoreCase(v, "prefer"))
                    .prefer
                else if (std.ascii.eqlIgnoreCase(v, "require"))
                    .require
                else if (std.ascii.eqlIgnoreCase(v, "verify-ca"))
                    .verify_ca
                else if (std.ascii.eqlIgnoreCase(v, "verify-full"))
                    .verify_full
                else
                    return error.InvalidDsn;
            }
        }
    }

    if (std.mem.indexOfScalar(u8, dsn.host, 0) != null or
        std.mem.indexOfScalar(u8, dsn.user, 0) != null or
        std.mem.indexOfScalar(u8, dsn.password, 0) != null or
        std.mem.indexOfScalar(u8, dsn.database, 0) != null)
    {
        return error.InvalidDsn;
    }

    return dsn;
}

fn percentDecode(arena: Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%') {
            if (i + 2 >= input.len) return error.InvalidEncoding;
            const hi = std.fmt.charToDigit(input[i + 1], 16) catch return error.InvalidEncoding;
            const lo = std.fmt.charToDigit(input[i + 2], 16) catch return error.InvalidEncoding;
            try out.append(arena, (hi << 4) | lo);
            i += 3;
        } else {
            try out.append(arena, input[i]);
            i += 1;
        }
    }
    return out.items;
}

fn computeMd5Password(user: []const u8, password: []const u8, salt: [4]u8) [35]u8 {
    var h1 = Md5.init(.{});
    h1.update(password);
    h1.update(user);
    var d1: [16]u8 = undefined;
    h1.final(&d1);
    const hex1 = std.fmt.bytesToHex(d1, .lower);

    var h2 = Md5.init(.{});
    h2.update(&hex1);
    h2.update(&salt);
    var d2: [16]u8 = undefined;
    h2.final(&d2);
    const hex2 = std.fmt.bytesToHex(d2, .lower);

    var result: [35]u8 = undefined;
    @memcpy(result[0..3], "md5");
    @memcpy(result[3..35], &hex2);
    return result;
}

fn hasSaslMechanism(payload: []const u8, wanted: []const u8) bool {
    var pos: usize = 0;
    while (pos < payload.len and payload[pos] != 0) {
        const end = std.mem.indexOfScalarPos(u8, payload, pos, 0) orelse payload.len;
        if (std.mem.eql(u8, payload[pos..end], wanted)) return true;
        pos = end + 1;
    }
    return false;
}

const ScramState = struct {
    client_nonce: []const u8,
    client_first_bare: []const u8,
    expected_server_sig: [32]u8 = undefined,

    fn step(self: *ScramState, arena: Allocator, password: []const u8, server_first: []const u8) ![]const u8 {
        var server_nonce: ?[]const u8 = null;
        var salt_b64: ?[]const u8 = null;
        var iterations: ?u32 = null;

        var parts = std.mem.splitScalar(u8, server_first, ',');
        while (parts.next()) |part| {
            if (part.len < 2 or part[1] != '=') continue;
            switch (part[0]) {
                'r' => server_nonce = part[2..],
                's' => salt_b64 = part[2..],
                'i' => iterations = try std.fmt.parseInt(u32, part[2..], 10),
                else => {},
            }
        }

        const r = server_nonce orelse return error.ProtocolError;
        const s_b64 = salt_b64 orelse return error.ProtocolError;
        const iters = iterations orelse return error.ProtocolError;
        if (r.len <= self.client_nonce.len or !std.mem.startsWith(u8, r, self.client_nonce) or iters == 0 or iters > max_scram_iterations)
            return error.ProtocolError;

        const salt_len = std.base64.standard.Decoder.calcSizeForSlice(s_b64) catch return error.ProtocolError;
        const salt = try arena.alloc(u8, salt_len);
        std.base64.standard.Decoder.decode(salt, s_b64) catch return error.ProtocolError;

        var salted_password: [32]u8 = undefined;
        try std.crypto.pwhash.pbkdf2(&salted_password, password, salt, iters, HmacSha256);

        var client_key: [32]u8 = undefined;
        HmacSha256.create(&client_key, "Client Key", &salted_password);

        var stored_key: [32]u8 = undefined;
        Sha256.hash(&client_key, &stored_key, .{});

        const client_final_no_proof = try std.fmt.allocPrint(arena, "c=biws,r={s}", .{r});
        const auth_msg = try std.fmt.allocPrint(arena, "{s},{s},{s}", .{
            self.client_first_bare, server_first, client_final_no_proof,
        });

        var client_sig: [32]u8 = undefined;
        HmacSha256.create(&client_sig, auth_msg, &stored_key);

        var proof: [32]u8 = undefined;
        for (&proof, client_key, client_sig) |*p, ck, cs| p.* = ck ^ cs;

        var server_key: [32]u8 = undefined;
        HmacSha256.create(&server_key, "Server Key", &salted_password);
        HmacSha256.create(&self.expected_server_sig, auth_msg, &server_key);

        var proof_b64_buf: [44]u8 = undefined;
        const proof_b64 = std.base64.standard.Encoder.encode(&proof_b64_buf, &proof);
        return std.fmt.allocPrint(arena, "{s},p={s}", .{ client_final_no_proof, proof_b64 });
    }

    fn verifyFinal(self: *const ScramState, server_final: []const u8) !void {
        var parts = std.mem.splitScalar(u8, server_final, ',');
        while (parts.next()) |part| {
            if (part.len >= 2 and part[0] == 'v' and part[1] == '=') {
                var got: [32]u8 = undefined;
                const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(part[2..]) catch return error.AuthenticationFailed;
                if (decoded_len != 32) return error.AuthenticationFailed;
                std.base64.standard.Decoder.decode(&got, part[2..]) catch return error.AuthenticationFailed;
                if (!std.crypto.timing_safe.eql([32]u8, got, self.expected_server_sig)) {
                    return error.AuthenticationFailed;
                }
                return;
            }
        }
        return error.AuthenticationFailed;
    }
};

fn formatPgError(alloc: Allocator, payload: []const u8) ![]u8 {
    var message: []const u8 = "PostgreSQL error";
    var detail: ?[]const u8 = null;
    var pos: usize = 0;
    while (pos < payload.len and payload[pos] != 0) {
        const field_type = payload[pos];
        pos += 1;
        const end = std.mem.indexOfScalarPos(u8, payload, pos, 0) orelse payload.len;
        const val = payload[pos..end];
        switch (field_type) {
            'M' => message = val,
            'D' => detail = val,
            else => {},
        }
        pos = if (end < payload.len) end + 1 else payload.len;
    }
    if (detail) |d| {
        return std.fmt.allocPrint(alloc, "{s} ({s})", .{ message, d });
    }
    return alloc.dupe(u8, message);
}

fn parseCommandTagChanges(payload: []const u8) usize {
    const tag = std.mem.sliceTo(payload, 0);
    const space = std.mem.lastIndexOfScalar(u8, tag, ' ') orelse return 0;
    return std.fmt.parseInt(usize, tag[space + 1 ..], 10) catch 0;
}

fn parseRowDescription(arena: Allocator, payload: []const u8) ![]ColumnInfo {
    if (payload.len < 2) return error.ProtocolError;
    const raw_count = std.mem.readInt(i16, payload[0..2], .big);
    if (raw_count < 0) return error.ProtocolError;
    const count: usize = @intCast(raw_count);
    const cols = try arena.alloc(ColumnInfo, count);
    var pos: usize = 2;
    for (0..count) |i| {
        const end = std.mem.indexOfScalarPos(u8, payload, pos, 0) orelse return error.ProtocolError;
        const name = try arena.dupe(u8, payload[pos..end]);
        pos = end + 1;
        if (pos + 18 > payload.len) return error.ProtocolError;
        // 4 bytes table OID, 2 bytes attr num, 4 bytes type OID, 2 bytes type len, 4 bytes typemod, 2 bytes format
        const oid = std.mem.readInt(u32, payload[pos + 6 ..][0..4], .big);
        pos += 18;
        cols[i] = .{ .name = name, .oid = oid };
    }
    return cols;
}

fn parseDataRow(arena: Allocator, payload: []const u8, cols: []const ColumnInfo) ![]db.Value {
    if (payload.len < 2) return error.ProtocolError;
    const raw_count = std.mem.readInt(i16, payload[0..2], .big);
    if (raw_count < 0) return error.ProtocolError;
    const count: usize = @intCast(raw_count);
    const row = try arena.alloc(db.Value, count);
    var pos: usize = 2;
    for (0..count) |i| {
        if (pos + 4 > payload.len) return error.ProtocolError;
        const len = std.mem.readInt(i32, payload[pos..][0..4], .big);
        pos += 4;
        if (len < 0) {
            row[i] = .null;
            continue;
        }
        const n: usize = @intCast(len);
        if (pos + n > payload.len) return error.ProtocolError;
        const raw = payload[pos .. pos + n];
        pos += n;
        const oid: u32 = if (i < cols.len) cols[i].oid else 25;
        row[i] = try decodePgValue(arena, oid, raw);
    }
    return row;
}

fn decodePgValue(arena: Allocator, oid: u32, raw: []const u8) !db.Value {
    return switch (oid) {
        16 => .{ .boolean = raw.len > 0 and (raw[0] == 't' or raw[0] == 'T' or raw[0] == '1') },
        20, 21, 23 => .{ .integer = std.fmt.parseInt(i64, raw, 10) catch return .{ .text = try arena.dupe(u8, raw) } },
        700, 701 => .{ .float = std.fmt.parseFloat(f64, raw) catch return .{ .text = try arena.dupe(u8, raw) } },
        17 => blk: {
            if (std.mem.startsWith(u8, raw, "\\x") and (raw.len - 2) % 2 == 0) {
                const hex = raw[2..];
                const out = try arena.alloc(u8, hex.len / 2);
                for (out, 0..) |*byte, idx| {
                    const hi = std.fmt.charToDigit(hex[idx * 2], 16) catch return .{ .blob = try arena.dupe(u8, raw) };
                    const lo = std.fmt.charToDigit(hex[idx * 2 + 1], 16) catch return .{ .blob = try arena.dupe(u8, raw) };
                    byte.* = (hi << 4) | lo;
                }
                break :blk .{ .blob = out };
            }
            break :blk .{ .blob = try arena.dupe(u8, raw) };
        },
        else => .{ .text = try arena.dupe(u8, raw) },
    };
}

test "parseDsn handles full, minimal, and percent-encoded PostgreSQL URLs" {
    var arena_impl: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const full = try parseDsn(arena, "postgres://alice:p%40ss%3A1@db.example.com:5433/blog?sslmode=disable");
    try std.testing.expectEqualStrings("alice", full.user);
    try std.testing.expectEqualStrings("p@ss:1", full.password);
    try std.testing.expectEqualStrings("db.example.com", full.host);
    try std.testing.expectEqual(@as(u16, 5433), full.port);
    try std.testing.expectEqualStrings("blog", full.database);

    const minimal = try parseDsn(arena, "postgresql://localhost/app");
    try std.testing.expectEqualStrings("postgres", minimal.user);
    try std.testing.expectEqualStrings("", minimal.password);
    try std.testing.expectEqualStrings("localhost", minimal.host);
    try std.testing.expectEqual(@as(u16, 5432), minimal.port);
    try std.testing.expectEqualStrings("app", minimal.database);
    try std.testing.expectEqual(SslMode.prefer, minimal.sslmode);

    try std.testing.expectEqual(SslMode.disable, full.sslmode);
    const req_ssl = try parseDsn(arena, "postgres://localhost/app?sslmode=require");
    try std.testing.expectEqual(SslMode.require, req_ssl.sslmode);
    try std.testing.expectError(error.InvalidDsn, parseDsn(arena, "postgres://localhost/app?sslmode=bogus"));
    try std.testing.expectError(error.InvalidDsn, parseDsn(arena, "postgres://u%00ser@localhost/app"));

    // Conn.open must fail closed when TLS is requested via sslmode.
    var ssl_err: ?[]u8 = null;
    defer if (ssl_err) |m| std.testing.allocator.free(m);
    try std.testing.expectError(error.DbError, Conn.open(std.testing.io, std.testing.allocator, "postgres://localhost/app?sslmode=require", &ssl_err));
    try std.testing.expect(ssl_err != null and std.mem.indexOf(u8, ssl_err.?, "TLS/SSL") != null);

    // SCRAM rejects unbounded iteration counts and missing server nonce suffix.
    var scram: ScramState = .{ .client_nonce = "abc123", .client_first_bare = "n=,r=abc123" };
    try std.testing.expectError(error.ProtocolError, scram.step(arena, "pw", "r=abc123xyz,s=AAAA,i=999999999"));
    try std.testing.expectError(error.ProtocolError, scram.step(arena, "pw", "r=abc123,s=AAAA,i=4096"));

    // Malformed negative column counts return ProtocolError instead of panicking.
    const neg_count = [_]u8{ 0xff, 0xff };
    try std.testing.expectError(error.ProtocolError, parseRowDescription(arena, &neg_count));
    try std.testing.expectError(error.ProtocolError, parseDataRow(arena, &neg_count, &.{}));
}

test "PostgreSQL wire protocol v3 handshake, extended query, and exec against mock server" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const listen_addr = try net.IpAddress.parseIp4("127.0.0.1", 0);
    var tcp_server = try listen_addr.listen(io, .{ .mode = .stream, .protocol = .tcp, .reuse_address = true });
    defer tcp_server.deinit(io);
    const port = tcp_server.socket.address.getPort();

    const MockServer = struct {
        fn run(s_io: Io, srv: *net.Server) !void {
            const client = try srv.accept(s_io);
            defer client.close(s_io);
            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var r = client.reader(s_io, &rbuf);
            var w = client.writer(s_io, &wbuf);
            const in = &r.interface;
            const out = &w.interface;

            // Read StartupMessage
            var len_bytes: [4]u8 = undefined;
            try in.readSliceAll(&len_bytes);
            const startup_len: usize = @intCast(std.mem.readInt(i32, &len_bytes, .big) - 4);
            const startup_body = try std.testing.allocator.alloc(u8, startup_len);
            defer std.testing.allocator.free(startup_body);
            try in.readSliceAll(startup_body);

            // Request cleartext password, verify it, then send AuthOk + ReadyForQuery
            try writeMessage(out, 'R', &.{ 0, 0, 0, 3 });
            try out.flush();

            var arena_impl: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena_impl.deinit();
            const arena = arena_impl.allocator();

            const pw_msg = try readMessage(arena, in);
            try std.testing.expectEqual(@as(u8, 'p'), pw_msg.kind);
            try std.testing.expectEqualStrings("secret", std.mem.sliceTo(pw_msg.payload, 0));

            try writeMessage(out, 'R', &.{ 0, 0, 0, 0 });
            try writeMessage(out, 'Z', &.{'I'});
            try out.flush();

            // Expect Extended Query sequence: P, B, D, E, S
            const p_msg = try readMessage(arena, in);
            try std.testing.expectEqual(@as(u8, 'P'), p_msg.kind);
            // Verify `?` was rewritten to `$1`
            const query_str = std.mem.sliceTo(p_msg.payload[1..], 0);
            try std.testing.expectEqualStrings("SELECT id, title, active FROM posts WHERE id = $1", query_str);

            _ = try readMessage(arena, in); // B
            _ = try readMessage(arena, in); // D
            _ = try readMessage(arena, in); // E
            _ = try readMessage(arena, in); // S

            try writeMessage(out, '1', &.{});
            try writeMessage(out, '2', &.{});

            // RowDescription: id (int4=23), title (text=25), active (bool=16)
            var rd: std.ArrayList(u8) = .empty;
            try appendI16(arena, &rd, 3);
            const cols = [_]struct { name: []const u8, oid: u32 }{
                .{ .name = "id", .oid = 23 },
                .{ .name = "title", .oid = 25 },
                .{ .name = "active", .oid = 16 },
            };
            for (cols) |col| {
                try rd.appendSlice(arena, col.name);
                try rd.append(arena, 0);
                try rd.appendSlice(arena, &.{ 0, 0, 0, 0, 0, 0 }); // table oid + attr num
                var oid_b: [4]u8 = undefined;
                std.mem.writeInt(u32, &oid_b, col.oid, .big);
                try rd.appendSlice(arena, &oid_b);
                try rd.appendSlice(arena, &.{ 0, 0, 0, 0, 0, 0, 0, 0 }); // len, typemod, fmt
            }
            try writeMessage(out, 'T', rd.items);

            // DataRow: 7, "Hello", "t"
            var dr: std.ArrayList(u8) = .empty;
            try appendI16(arena, &dr, 3);
            try appendI32(arena, &dr, 1);
            try dr.appendSlice(arena, "7");
            try appendI32(arena, &dr, 5);
            try dr.appendSlice(arena, "Hello");
            try appendI32(arena, &dr, 1);
            try dr.appendSlice(arena, "t");
            try writeMessage(out, 'D', dr.items);

            try writeMessage(out, 'C', "SELECT 1\x00");
            try writeMessage(out, 'Z', &.{'I'});
            try out.flush();

            // Expect Terminate ('X')
            const term = try readMessage(arena, in);
            try std.testing.expectEqual(@as(u8, 'X'), term.kind);
        }
    };

    var srv_task = try io.concurrent(MockServer.run, .{ io, &tcp_server });
    defer srv_task.cancel(io) catch {};

    const url = try std.fmt.allocPrint(gpa, "postgres://dev:secret@127.0.0.1:{d}/twig", .{port});
    defer gpa.free(url);

    var err_msg: ?[]u8 = null;
    defer if (err_msg) |m| gpa.free(m);

    var conn = try Conn.open(io, gpa, url, &err_msg);
    var q_arena_impl: std.heap.ArenaAllocator = .init(gpa);
    defer q_arena_impl.deinit();
    const q_arena = q_arena_impl.allocator();

    var q_err: ?[]u8 = null;
    const res = try conn.query(q_arena, "SELECT id, title, active FROM posts WHERE id = ?", &.{.{ .integer = 7 }}, &q_err);
    try std.testing.expectEqual(@as(usize, 1), res.rows.len);
    try std.testing.expectEqualStrings("id", res.columns[0]);
    try std.testing.expectEqual(@as(i64, 7), res.rows[0][0].integer);
    try std.testing.expectEqualStrings("Hello", res.rows[0][1].text);
    try std.testing.expectEqual(true, res.rows[0][2].boolean);

    conn.close();
    try srv_task.await(io);
}
