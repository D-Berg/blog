const std = @import("std");
const Allocator = std.mem.Allocator;
const zlua = @import("zlua");
const c = @import("sqlite3");
const db = @import("../db.zig");

extern fn lua_checkstack(state: *zlua.LuaState, count: c_int) c_int;
extern fn lua_copy(state: *zlua.LuaState, fromidx: c_int, toidx: c_int) void;
extern fn lua_rawset(state: *zlua.LuaState, index: c_int) void;

const max_cached_stmts = 128;

pub const Conn = struct {
    gpa: Allocator,
    handle: ?*c.sqlite3 = null,
    stmts: std.StringHashMapUnmanaged(*c.sqlite3_stmt) = .empty,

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
            execSimple(h, "PRAGMA synchronous = NORMAL;");
        }
        execSimple(h, "PRAGMA temp_store = MEMORY;");
        return .{ .gpa = gpa, .handle = h };
    }

    pub fn close(self: *Conn) void {
        {
            self.stmts.lockPointers();
            defer self.stmts.unlockPointers();
            var it = self.stmts.iterator();
            while (it.next()) |entry| {
                _ = c.sqlite3_finalize(entry.value_ptr.*);
                self.gpa.free(entry.key_ptr.*);
            }
        }
        self.stmts.deinit(self.gpa);
        if (self.handle) |h| {
            _ = c.sqlite3_close_v2(h);
            self.handle = null;
        }
    }

    const Prepared = struct {
        stmt: ?*c.sqlite3_stmt,
        cached: bool,

        fn release(self: Prepared) void {
            const s = self.stmt orelse return;
            if (self.cached) {
                _ = c.sqlite3_reset(s);
                _ = c.sqlite3_clear_bindings(s);
            } else {
                _ = c.sqlite3_finalize(s);
            }
        }
    };

    fn prepare(
        self: *Conn,
        arena: Allocator,
        sql: []const u8,
        allow_multi: bool,
        err_msg: *?[]u8,
    ) !?Prepared {
        if (self.stmts.get(sql)) |cached_stmt| {
            return .{ .stmt = cached_stmt, .cached = true };
        }

        const h = self.handle.?;
        const rewritten = try db.rewritePlaceholders(arena, sql, .sqlite);
        var stmt: ?*c.sqlite3_stmt = null;
        var tail: [*c]const u8 = null;
        const prep_rc = c.sqlite3_prepare_v2(h, rewritten.ptr, @intCast(rewritten.len), &stmt, &tail);
        if (prep_rc != c.SQLITE_OK) {
            setError(arena, err_msg, h);
            return error.DbError;
        }

        const has_tail = blk: {
            if (tail == null) break :blk false;
            const consumed = @intFromPtr(tail) - @intFromPtr(rewritten.ptr);
            if (consumed >= rewritten.len) break :blk false;
            const rest = std.mem.trim(u8, rewritten[consumed..], " \t\r\n;");
            break :blk rest.len != 0;
        };

        if (has_tail and allow_multi) {
            if (stmt) |s| _ = c.sqlite3_finalize(s);
            return null;
        }

        const s = stmt orelse return .{ .stmt = null, .cached = false };
        if (!has_tail and self.stmts.count() < max_cached_stmts) {
            if (self.gpa.dupe(u8, sql)) |owned| {
                if (self.stmts.put(self.gpa, owned, s)) |_| {
                    return .{ .stmt = s, .cached = true };
                } else |_| {
                    self.gpa.free(owned);
                }
            } else |_| {}
        }
        return .{ .stmt = s, .cached = false };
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

        const maybe_prep = try self.prepare(arena, sql, params.len == 0, err_msg);
        if (maybe_prep == null) {
            // Multi-statement SQL with no bound parameters: run via sqlite3_exec.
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

        const prep = maybe_prep.?;
        defer prep.release();
        const s = prep.stmt orelse return .{ .changes = 0, .last_insert_id = null };

        if (params.len != 0) try bindParams(arena, h, s, params, err_msg);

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

        const prep = (try self.prepare(arena, sql, false, err_msg)).?;
        defer prep.release();
        const s = prep.stmt orelse return .{ .columns = &.{}, .rows = &.{} };

        if (params.len != 0) try bindParams(arena, h, s, params, err_msg);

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

    /// Streams SQLite result rows straight into Lua tables without intermediate
    /// Zig column/row allocations or double-copying string values.
    pub fn queryToLua(
        self: *Conn,
        lua: *const zlua.State,
        arena: Allocator,
        sql: []const u8,
        params: []const db.Value,
        single: bool,
        err_msg: *?[]u8,
    ) !void {
        const h = self.handle orelse {
            err_msg.* = try arena.dupe(u8, "database connection is closed");
            return error.DbClosed;
        };

        const prep = (try self.prepare(arena, sql, false, err_msg)).?;
        defer prep.release();
        const s = prep.stmt orelse {
            if (single) lua.pushNil() else lua.createTable(0, 0);
            return;
        };

        if (params.len != 0) try bindParams(arena, h, s, params, err_msg);

        const col_count: usize = @intCast(c.sqlite3_column_count(s));
        const base = lua.getTop();
        errdefer lua.pop(lua.getTop() - base);

        if (lua_checkstack(lua.inner, @intCast(col_count + 8)) == 0) {
            err_msg.* = try arena.dupe(u8, "out of Lua stack space");
            return error.DbError;
        }

        // Push interned column name strings once on the Lua stack so every row
        // reuses the same TString* pointers via pushValue + rawset.
        const col_base = base + 1;
        for (0..col_count) |i| {
            const name_ptr = c.sqlite3_column_name(s, @intCast(i));
            const name = if (name_ptr) |p| std.mem.span(p) else "";
            _ = lua.pushLString(name);
        }

        if (single) {
            const step_rc = c.sqlite3_step(s);
            switch (step_rc) {
                c.SQLITE_ROW => pushSqliteRow(lua, s, col_base, col_count),
                c.SQLITE_DONE => lua.pushNil(),
                else => {
                    setError(arena, err_msg, h);
                    return error.DbError;
                },
            }
        } else {
            lua.createTable(0, 0);
            const arr = lua.getTop();
            var row_idx: zlua.LuaInteger = 1;
            while (true) {
                const step_rc = c.sqlite3_step(s);
                switch (step_rc) {
                    c.SQLITE_ROW => {
                        pushSqliteRow(lua, s, col_base, col_count);
                        lua.rawSetI(arr, row_idx);
                        row_idx += 1;
                    },
                    c.SQLITE_DONE => break,
                    else => {
                        setError(arena, err_msg, h);
                        return error.DbError;
                    },
                }
            }
        }

        // Move result down to `col_base` and drop the temporary column names in O(1).
        if (col_count > 0) {
            lua_copy(lua.inner, -1, col_base);
            lua.pop(@intCast(col_count));
        }
    }
};

fn pushSqliteRow(lua: *const zlua.State, s: *c.sqlite3_stmt, col_base: zlua.Idx, col_count: usize) void {
    lua.createTable(0, col_count);
    const row_tbl = lua.getTop();
    for (0..col_count) |i| {
        const col_i: c_int = @intCast(i);
        const col_type = c.sqlite3_column_type(s, col_i);
        if (col_type == c.SQLITE_NULL) continue;

        lua.pushValue(col_base + @as(zlua.Idx, @intCast(i)));
        switch (col_type) {
            c.SQLITE_INTEGER => lua.pushInteger(c.sqlite3_column_int64(s, col_i)),
            c.SQLITE_FLOAT => lua.pushNumber(c.sqlite3_column_double(s, col_i)),
            c.SQLITE_TEXT => {
                const ptr = c.sqlite3_column_text(s, col_i);
                const n: usize = @intCast(c.sqlite3_column_bytes(s, col_i));
                _ = lua.pushLString(if (ptr == null or n == 0) "" else ptr[0..n]);
            },
            c.SQLITE_BLOB => {
                const ptr: ?[*]const u8 = @ptrCast(c.sqlite3_column_blob(s, col_i));
                const n: usize = @intCast(c.sqlite3_column_bytes(s, col_i));
                _ = lua.pushLString(if (ptr == null or n == 0) "" else ptr.?[0..n]);
            },
            else => unreachable,
        }
        lua_rawset(lua.inner, row_tbl);
    }
}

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
    // Callers reset/clear bindings before releasing parameter slices.
    for (params, 1..) |param, idx| {
        const i: c_int = @intCast(idx);
        const rc = switch (param) {
            .null => c.sqlite3_bind_null(stmt, i),
            .boolean => |v| c.sqlite3_bind_int64(stmt, i, if (v) 1 else 0),
            .integer => |v| c.sqlite3_bind_int64(stmt, i, v),
            .float => |v| c.sqlite3_bind_double(stmt, i, v),
            .text => |v| c.sqlite3_bind_text(stmt, i, if (v.len == 0) "" else v.ptr, @intCast(v.len), null),
            .blob => |v| c.sqlite3_bind_blob(stmt, i, if (v.len == 0) "" else v.ptr, @intCast(v.len), null),
        };
        if (rc != c.SQLITE_OK) {
            setError(arena, err_msg, h);
            return error.DbError;
        }
    }
}
