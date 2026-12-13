const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("sqlite3");
const db = @import("../db.zig");

pub const Conn = struct {
    handle: ?*c.sqlite3 = null,

    pub fn open(gpa: Allocator, path: []const u8, err_msg: *?[]u8) !Conn {
        const path_z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(path_z);

        var handle: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_URI;
        const rc = c.sqlite3_open_v2(path_z.ptr, &handle, flags, null);
        if (rc != c.SQLITE_OK) {
            if (handle) |h| {
                setError(gpa, err_msg, h);
                _ = c.sqlite3_close_v2(h);
            } else {
                err_msg.* = try gpa.dupe(u8, "failed to allocate sqlite3 handle");
            }
            return error.DbError;
        }

        const h = handle.?;
        errdefer _ = c.sqlite3_close_v2(h);

        _ = c.sqlite3_busy_timeout(h, 5000);
        execSimple(h, "PRAGMA foreign_keys = ON;");
        if (!isMemoryPath(path)) {
            execSimple(h, "PRAGMA journal_mode = WAL;");
        }
        return .{ .handle = h };
    }

    pub fn close(self: *Conn) void {
        if (self.handle) |h| {
            _ = c.sqlite3_close_v2(h);
            self.handle = null;
        }
    }

    pub fn exec(
        self: *Conn,
        arena: Allocator,
        sql: []const u8,
        params: []const db.Value,
        err_msg: *?[]u8,
    ) !db.ExecResult {
        const h = self.handle orelse {
            err_msg.* = try arena.dupe(u8, "database connection is closed");
            return error.DbClosed;
        };

        if (params.len == 0) {
            const sql_z = try arena.dupeSentinel(u8, sql, 0);
            var raw_err: [*c]u8 = null;
            const rc = c.sqlite3_exec(h, sql_z.ptr, null, null, &raw_err);
            if (rc != c.SQLITE_OK) {
                if (raw_err) |msg| {
                    err_msg.* = try arena.dupe(u8, std.mem.span(msg));
                    c.sqlite3_free(msg);
                } else {
                    setError(arena, err_msg, h);
                }
                return error.DbError;
            }
            return .{
                .changes = @intCast(c.sqlite3_changes64(h)),
                .last_insert_id = c.sqlite3_last_insert_rowid(h),
            };
        }

        const rewritten = try db.rewritePlaceholders(arena, sql, .sqlite);
        var stmt: ?*c.sqlite3_stmt = null;
        const prep_rc = c.sqlite3_prepare_v2(h, rewritten.ptr, @intCast(rewritten.len), &stmt, null);
        if (prep_rc != c.SQLITE_OK) {
            setError(arena, err_msg, h);
            return error.DbError;
        }
        const s = stmt orelse return .{ .changes = 0, .last_insert_id = null };
        defer _ = c.sqlite3_finalize(s);

        try bindParams(arena, h, s, params, err_msg);

        while (true) {
            const step_rc = c.sqlite3_step(s);
            switch (step_rc) {
                c.SQLITE_DONE => break,
                c.SQLITE_ROW => continue,
                else => {
                    setError(arena, err_msg, h);
                    return error.DbError;
                },
            }
        }

        return .{
            .changes = @intCast(c.sqlite3_changes64(h)),
            .last_insert_id = c.sqlite3_last_insert_rowid(h),
        };
    }

    pub fn query(
        self: *Conn,
        arena: Allocator,
        sql: []const u8,
        params: []const db.Value,
        err_msg: *?[]u8,
    ) !db.QueryResult {
        const h = self.handle orelse {
            err_msg.* = try arena.dupe(u8, "database connection is closed");
            return error.DbClosed;
        };

        const rewritten = try db.rewritePlaceholders(arena, sql, .sqlite);
        var stmt: ?*c.sqlite3_stmt = null;
        const prep_rc = c.sqlite3_prepare_v2(h, rewritten.ptr, @intCast(rewritten.len), &stmt, null);
        if (prep_rc != c.SQLITE_OK) {
            setError(arena, err_msg, h);
            return error.DbError;
        }
        const s = stmt orelse return .{ .columns = &.{}, .rows = &.{} };
        defer _ = c.sqlite3_finalize(s);

        try bindParams(arena, h, s, params, err_msg);

        const col_count: usize = @intCast(c.sqlite3_column_count(s));
        const columns = try arena.alloc([]const u8, col_count);
        for (0..col_count) |i| {
            const name_ptr = c.sqlite3_column_name(s, @intCast(i));
            columns[i] = if (name_ptr) |p| try arena.dupe(u8, std.mem.span(p)) else "";
        }

        var rows: std.ArrayList([]db.Value) = .empty;
        while (true) {
            const step_rc = c.sqlite3_step(s);
            switch (step_rc) {
                c.SQLITE_ROW => {
                    const row = try arena.alloc(db.Value, col_count);
                    for (0..col_count) |i| {
                        const col_i: c_int = @intCast(i);
                        row[i] = switch (c.sqlite3_column_type(s, col_i)) {
                            c.SQLITE_INTEGER => .{ .integer = c.sqlite3_column_int64(s, col_i) },
                            c.SQLITE_FLOAT => .{ .float = c.sqlite3_column_double(s, col_i) },
                            c.SQLITE_TEXT => blk: {
                                const ptr = c.sqlite3_column_text(s, col_i);
                                const n: usize = @intCast(c.sqlite3_column_bytes(s, col_i));
                                if (ptr == null or n == 0) break :blk .{ .text = "" };
                                break :blk .{ .text = try arena.dupe(u8, ptr[0..n]) };
                            },
                            c.SQLITE_BLOB => blk: {
                                const ptr: ?[*]const u8 = @ptrCast(c.sqlite3_column_blob(s, col_i));
                                const n: usize = @intCast(c.sqlite3_column_bytes(s, col_i));
                                if (ptr == null or n == 0) break :blk .{ .blob = "" };
                                break :blk .{ .blob = try arena.dupe(u8, ptr.?[0..n]) };
                            },
                            else => .null,
                        };
                    }
                    try rows.append(arena, row);
                },
                c.SQLITE_DONE => break,
                else => {
                    setError(arena, err_msg, h);
                    return error.DbError;
                },
            }
        }

        return .{
            .columns = columns,
            .rows = rows.items,
        };
    }
};

fn isMemoryPath(path: []const u8) bool {
    return std.mem.eql(u8, path, ":memory:") or std.mem.indexOf(u8, path, "mode=memory") != null;
}

fn execSimple(h: *c.sqlite3, sql: [*:0]const u8) void {
    var err_ptr: [*c]u8 = null;
    _ = c.sqlite3_exec(h, sql, null, null, &err_ptr);
    if (err_ptr) |p| c.sqlite3_free(p);
}

fn setError(gpa: Allocator, err_msg: *?[]u8, h: *c.sqlite3) void {
    const raw = c.sqlite3_errmsg(h);
    const slice = if (raw) |p| std.mem.span(p) else "sqlite3 error";
    err_msg.* = gpa.dupe(u8, slice) catch null;
}

fn bindParams(
    arena: Allocator,
    h: *c.sqlite3,
    stmt: *c.sqlite3_stmt,
    params: []const db.Value,
    err_msg: *?[]u8,
) !void {
    const transient: c.sqlite3_destructor_type = @ptrFromInt(std.math.maxInt(usize));
    for (params, 1..) |param, idx| {
        const i: c_int = @intCast(idx);
        const rc = switch (param) {
            .null => c.sqlite3_bind_null(stmt, i),
            .boolean => |v| c.sqlite3_bind_int64(stmt, i, if (v) 1 else 0),
            .integer => |v| c.sqlite3_bind_int64(stmt, i, v),
            .float => |v| c.sqlite3_bind_double(stmt, i, v),
            .text => |v| c.sqlite3_bind_text(stmt, i, if (v.len == 0) "" else v.ptr, @intCast(v.len), transient),
            .blob => |v| c.sqlite3_bind_blob(stmt, i, if (v.len == 0) "" else v.ptr, @intCast(v.len), transient),
        };
        if (rc != c.SQLITE_OK) {
            setError(arena, err_msg, h);
            return error.DbError;
        }
    }
}
