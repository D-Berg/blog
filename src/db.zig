const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const zlua = @import("zlua");

const json = @import("json.zig");
const sqlite = @import("db/sqlite.zig");
const postgres = @import("db/postgres.zig");

extern fn lua_tonumberx(state: *zlua.LuaState, idx: c_int, isnum: ?*c_int) f64;
extern fn lua_setmetatable(state: *zlua.LuaState, objindex: c_int) c_int;
extern fn luaL_newmetatable(state: *zlua.LuaState, tname: [*:0]const u8) c_int;
extern fn luaL_checkudata(state: *zlua.LuaState, ud: c_int, tname: [*:0]const u8) ?*anyopaque;
extern fn lua_checkstack(state: *zlua.LuaState, count: c_int) c_int;

const db_metatable = "Twig.Db";
var db_null_sentinel: u8 = 0;

pub const Driver = enum {
    sqlite,
    postgres,
};

pub const Value = union(enum) {
    null,
    boolean: bool,
    integer: i64,
    float: f64,
    text: []const u8,
    blob: []const u8,
};

pub const ExecResult = struct {
    changes: usize,
    last_insert_id: ?i64 = null,
};

pub const QueryResult = struct {
    columns: [][]const u8,
    rows: [][]Value,
};

pub const Conn = union(Driver) {
    sqlite: sqlite.Conn,
    postgres: postgres.Conn,

    pub fn open(io: Io, gpa: Allocator, site_path: []const u8, dsn: []const u8, err_msg: *?[]u8) !Conn {
        if (std.mem.startsWith(u8, dsn, "postgres://") or std.mem.startsWith(u8, dsn, "postgresql://")) {
            return .{ .postgres = try postgres.Conn.open(io, gpa, dsn, err_msg) };
        }

        const raw_path = if (std.mem.startsWith(u8, dsn, "sqlite://"))
            dsn["sqlite://".len..]
        else if (std.mem.startsWith(u8, dsn, "sqlite:"))
            dsn["sqlite:".len..]
        else
            dsn;

        const is_direct = std.mem.eql(u8, raw_path, ":memory:") or
            std.mem.startsWith(u8, raw_path, "file:") or
            std.mem.startsWith(u8, raw_path, "/");

        if (is_direct) {
            return .{ .sqlite = try sqlite.Conn.open(gpa, raw_path, err_msg) };
        }

        const resolved = try std.fs.path.join(gpa, &.{ site_path, raw_path });
        defer gpa.free(resolved);
        return .{ .sqlite = try sqlite.Conn.open(gpa, resolved, err_msg) };
    }

    pub fn close(self: *Conn) void {
        switch (self.*) {
            .sqlite => |*s| s.close(),
            .postgres => |*p| p.close(),
        }
    }

    pub fn driverName(self: *const Conn) []const u8 {
        return switch (self.*) {
            .sqlite => "sqlite",
            .postgres => "postgres",
        };
    }

    pub fn exec(self: *Conn, arena: Allocator, sql: []const u8, params: []const Value, err_msg: *?[]u8) !ExecResult {
        return switch (self.*) {
            .sqlite => |*s| s.exec(arena, sql, params, err_msg),
            .postgres => |*p| p.exec(arena, sql, params, err_msg),
        };
    }

    pub fn query(self: *Conn, arena: Allocator, sql: []const u8, params: []const Value, err_msg: *?[]u8) !QueryResult {
        return switch (self.*) {
            .sqlite => |*s| s.query(arena, sql, params, err_msg),
            .postgres => |*p| p.query(arena, sql, params, err_msg),
        };
    }
};

pub const Context = struct {
    gpa: Allocator,
    io: Io,
    site_path: []const u8,
};

const LuaDb = struct {
    gpa: Allocator,
    conn: Conn,
    closed: bool = false,
};

pub fn pushModule(lua: *const zlua.State, ctx: *const Context) void {
    ensureMetatable(lua);

    lua.createTable(0, 2);
    const mod = lua.getTop();

    lua.pushLightUserdata(@constCast(ctx));
    lua.pushCClosure(luaDbOpen, 1);
    lua.setField(mod, "open");

    lua.pushLightUserdata(&db_null_sentinel);
    lua.setField(mod, "null");
}

fn ensureMetatable(lua: *const zlua.State) void {
    if (luaL_newmetatable(lua.inner, db_metatable) != 0) {
        const mt = lua.getTop();

        lua.pushCFunction(luaDbClose);
        lua.setField(mt, "__gc");

        lua.pushCFunction(luaDbClose);
        lua.setField(mt, "__close");

        lua.createTable(0, 6);
        const methods = lua.getTop();

        lua.pushCFunction(luaDbQuery);
        lua.setField(methods, "query");

        lua.pushCFunction(luaDbOne);
        lua.setField(methods, "one");

        lua.pushCFunction(luaDbExec);
        lua.setField(methods, "exec");

        lua.pushCFunction(luaDbTransaction);
        lua.setField(methods, "transaction");

        lua.pushCFunction(luaDbDriver);
        lua.setField(methods, "driver");

        lua.pushCFunction(luaDbClose);
        lua.setField(methods, "close");

        lua.setField(mt, "__index");
    }
    lua.pop(1);
}

fn checkDb(lua: *const zlua.State) *LuaDb {
    const ptr = luaL_checkudata(lua.inner, 1, db_metatable) orelse unreachable;
    return @ptrCast(@alignCast(ptr));
}

fn luaDbOpen(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ctx = lua.toUserdataT(Context, lua.upvalueIndex(1)) catch @panic("invalid twig.db context");
    const dsn = lua.checkLString(1);

    var err_msg: ?[]u8 = null;
    const conn = Conn.open(ctx.io, ctx.gpa, ctx.site_path, dsn, &err_msg) catch |err| {
        if (err_msg) |msg| {
            _ = lua.pushLString(msg);
            ctx.gpa.free(msg);
        } else {
            _ = lua.pushfString("could not open database: %s", .{@errorName(err).ptr});
        }
        lua.@"error"();
    };

    const ud = lua.newUserdata(LuaDb);
    ud.* = .{
        .gpa = ctx.gpa,
        .conn = conn,
        .closed = false,
    };
    _ = luaL_newmetatable(lua.inner, db_metatable);
    _ = lua_setmetatable(lua.inner, -2);
    return 1;
}

fn luaDbClose(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ud = checkDb(&lua);
    if (!ud.closed) {
        ud.conn.close();
        ud.closed = true;
    }
    return 0;
}

fn luaDbDriver(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ud = checkDb(&lua);
    _ = lua.pushLString(ud.conn.driverName());
    return 1;
}

fn luaDbExec(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ud = checkDb(&lua);
    const sql = lua.checkLString(2);

    var arena_impl: std.heap.ArenaAllocator = .init(ud.gpa);
    const result = blk: {
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();
        var stack_params: [16]Value = undefined;
        const params = readParams(&lua, arena, &stack_params, 3) catch |err| {
            _ = lua.pushfString("invalid database parameter: %s", .{@errorName(err).ptr});
            break :blk null;
        };
        var err_msg: ?[]u8 = null;
        const res = ud.conn.exec(arena, sql, params, &err_msg) catch |err| {
            if (err_msg) |msg| {
                _ = lua.pushLString(msg);
            } else {
                _ = lua.pushfString("database exec failed: %s", .{@errorName(err).ptr});
            }
            break :blk null;
        };
        break :blk res;
    };

    const exec_res = result orelse lua.@"error"();
    lua.createTable(0, 2);
    const tbl = lua.getTop();
    lua.pushInteger(@intCast(exec_res.changes));
    lua.setField(tbl, "changes");
    if (exec_res.last_insert_id) |id| {
        lua.pushInteger(id);
        lua.setField(tbl, "last_insert_id");
    }
    return 1;
}

fn luaDbQuery(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    return runQuery(&lua, false);
}

fn luaDbOne(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    return runQuery(&lua, true);
}

fn runQuery(lua: *const zlua.State, single: bool) c_int {
    const ud = checkDb(lua);
    const sql = lua.checkLString(2);

    var arena_impl: std.heap.ArenaAllocator = .init(ud.gpa);
    const ok = blk: {
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();
        var stack_params: [16]Value = undefined;
        const params = readParams(lua, arena, &stack_params, 3) catch |err| {
            _ = lua.pushfString("invalid database parameter: %s", .{@errorName(err).ptr});
            break :blk false;
        };
        var err_msg: ?[]u8 = null;
        switch (ud.conn) {
            .sqlite => |*s| {
                s.queryToLua(lua, arena, sql, params, single, &err_msg) catch |err| {
                    if (err_msg) |msg| {
                        _ = lua.pushLString(msg);
                    } else {
                        _ = lua.pushfString("database query failed: %s", .{@errorName(err).ptr});
                    }
                    break :blk false;
                };
                break :blk true;
            },
            .postgres => |*p| {
                const res = p.query(arena, sql, params, &err_msg) catch |err| {
                    if (err_msg) |msg| {
                        _ = lua.pushLString(msg);
                    } else {
                        _ = lua.pushfString("database query failed: %s", .{@errorName(err).ptr});
                    }
                    break :blk false;
                };

                if (lua_checkstack(lua.inner, 8) == 0) {
                    _ = lua.pushString("out of Lua stack space");
                    break :blk false;
                }

                if (single) {
                    if (res.rows.len == 0) {
                        lua.pushNil();
                    } else {
                        pushRow(lua, res.columns, res.rows[0]);
                    }
                } else {
                    lua.createTable(res.rows.len, 0);
                    const arr = lua.getTop();
                    for (res.rows, 1..) |row, idx| {
                        pushRow(lua, res.columns, row);
                        lua.rawSetI(arr, @intCast(idx));
                    }
                }
                break :blk true;
            },
        }
    };

    if (!ok) lua.@"error"();
    return 1;
}

fn luaDbTransaction(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const ud = checkDb(&lua);
    lua.checkType(2, .function);

    execControl(&lua, ud, "BEGIN") catch lua.@"error"();

    const base = lua.getTop();
    lua.pushValue(2); // callback
    lua.pushValue(1); // db
    lua.pcall(1, -1, 0) catch {
        // Best-effort rollback, preserving the original callback error on the stack.
        execControl(&lua, ud, "ROLLBACK") catch {
            lua.pop(1);
        };
        lua.@"error"();
    };
    const nresults = lua.getTop() - base;

    execControl(&lua, ud, "COMMIT") catch {
        execControl(&lua, ud, "ROLLBACK") catch {
            lua.pop(1);
        };
        lua.@"error"();
    };
    return nresults;
}

fn execControl(lua: *const zlua.State, ud: *LuaDb, sql: []const u8) error{ControlFailed}!void {
    var arena_impl: std.heap.ArenaAllocator = .init(ud.gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();
    var err_msg: ?[]u8 = null;
    _ = ud.conn.exec(arena, sql, &.{}, &err_msg) catch |err| {
        if (err_msg) |msg| {
            _ = lua.pushLString(msg);
        } else {
            _ = lua.pushfString("transaction %s failed: %s", .{ sql.ptr, @errorName(err).ptr });
        }
        return error.ControlFailed;
    };
}

fn readParams(lua: *const zlua.State, arena: Allocator, stack_buf: []Value, first_idx: i32) ![]Value {
    const top = lua.getTop();
    if (top < first_idx) return &.{};

    // Single table argument: unpack array elements 1..#table.
    // All string values remain rooted in the table on the Lua stack for the call.
    if (top == first_idx and lua.typeOf(first_idx) == .table) {
        const len = lua.rawLen(first_idx);
        const params = if (len <= stack_buf.len) stack_buf[0..len] else try arena.alloc(Value, len);
        for (0..len) |i| {
            _ = lua.rawGetI(first_idx, @intCast(i + 1));
            defer lua.pop(1);
            params[i] = try readLuaValue(lua, -1);
        }
        return params;
    }

    const count: usize = @intCast(top - first_idx + 1);
    const params = if (count <= stack_buf.len) stack_buf[0..count] else try arena.alloc(Value, count);
    for (0..count) |i| {
        params[i] = try readLuaValue(lua, first_idx + @as(i32, @intCast(i)));
    }
    return params;
}

fn readLuaValue(lua: *const zlua.State, idx: i32) !Value {
    return switch (lua.typeOf(idx)) {
        .nil => .null,
        .boolean => .{ .boolean = lua.toBoolean(idx) },
        .number => if (lua.isInteger(idx))
            .{ .integer = lua.toInteger(idx) }
        else
            .{ .float = lua_tonumberx(lua.inner, idx, null) },
        .string => .{ .text = lua.toLString(idx) },
        .light_userdata => blk: {
            const ptr = lua.toUserdata(idx);
            if (ptr == @as(?*anyopaque, @ptrCast(&db_null_sentinel)) or ptr == json.nullPtr()) {
                break :blk .null;
            }
            return error.UnsupportedParamType;
        },
        else => error.UnsupportedParamType,
    };
}

fn pushRow(lua: *const zlua.State, columns: []const []const u8, values: []const Value) void {
    lua.createTable(0, columns.len);
    const row_tbl = lua.getTop();
    for (columns, 0..) |col, i| {
        const val = if (i < values.len) values[i] else .null;
        if (val == .null) continue;
        _ = lua.pushLString(col);
        pushValue(lua, val);
        lua.setTable(row_tbl);
    }
}

fn pushValue(lua: *const zlua.State, val: Value) void {
    switch (val) {
        .null => lua.pushNil(),
        .boolean => |v| lua.pushBoolean(v),
        .integer => |v| lua.pushInteger(v),
        .float => |v| lua.pushNumber(v),
        .text => |v| _ = lua.pushLString(v),
        .blob => |v| _ = lua.pushLString(v),
    }
}

/// Rewrites SQL parameter placeholders outside string literals, identifiers,
/// comments, and PostgreSQL dollar-quoted strings:
/// - `.postgres`: `?` -> `$1`, `$2`, ...
/// - `.sqlite`: `$1`, `$2`, ... -> `?1`, `?2`, ...
pub fn rewritePlaceholders(arena: Allocator, sql: []const u8, driver: Driver) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var next_idx: usize = 1;
    var changed = false;

    while (i < sql.len) {
        const ch = sql[i];

        // Single-quoted string literal ('...''...')
        if (ch == '\'') {
            const start = i;
            i += 1;
            while (i < sql.len) {
                if (sql[i] == '\'') {
                    i += 1;
                    if (i < sql.len and sql[i] == '\'') {
                        i += 1;
                    } else break;
                } else i += 1;
            }
            try out.appendSlice(arena, sql[start..i]);
            continue;
        }

        // Double-quoted identifier ("...""...")
        if (ch == '"') {
            const start = i;
            i += 1;
            while (i < sql.len) {
                if (sql[i] == '"') {
                    i += 1;
                    if (i < sql.len and sql[i] == '"') {
                        i += 1;
                    } else break;
                } else i += 1;
            }
            try out.appendSlice(arena, sql[start..i]);
            continue;
        }

        // Line comment (-- ...\n)
        if (ch == '-' and i + 1 < sql.len and sql[i + 1] == '-') {
            const start = i;
            i += 2;
            while (i < sql.len and sql[i] != '\n') i += 1;
            try out.appendSlice(arena, sql[start..i]);
            continue;
        }

        // Block comment (/* ... */)
        if (ch == '/' and i + 1 < sql.len and sql[i + 1] == '*') {
            const start = i;
            i += 2;
            while (i + 1 < sql.len and !(sql[i] == '*' and sql[i + 1] == '/')) i += 1;
            if (i + 1 < sql.len) i += 2 else i = sql.len;
            try out.appendSlice(arena, sql[start..i]);
            continue;
        }

        // PostgreSQL dollar-quoted string ($$...$$ or $tag$...$tag$)
        if (ch == '$') {
            if (matchDollarTag(sql, i)) |tag_end| {
                const tag = sql[i..tag_end];
                const start = i;
                i = tag_end;
                if (std.mem.indexOfPos(u8, sql, i, tag)) |close_pos| {
                    i = close_pos + tag.len;
                } else {
                    i = sql.len;
                }
                try out.appendSlice(arena, sql[start..i]);
                continue;
            }

            if (driver == .sqlite and i + 1 < sql.len and sql[i + 1] >= '1' and sql[i + 1] <= '9') {
                var end = i + 2;
                while (end < sql.len and std.ascii.isDigit(sql[end])) end += 1;
                if (end == sql.len or (!std.ascii.isAlphanumeric(sql[end]) and sql[end] != '_')) {
                    changed = true;
                    try out.append(arena, '?');
                    try out.appendSlice(arena, sql[i + 1 .. end]);
                    i = end;
                    continue;
                }
            }
        }

        if (driver == .postgres and ch == '?') {
            changed = true;
            var num_buf: [24]u8 = undefined;
            const rep = std.fmt.bufPrint(&num_buf, "${d}", .{next_idx}) catch unreachable;
            next_idx += 1;
            try out.appendSlice(arena, rep);
            i += 1;
            continue;
        }

        try out.append(arena, ch);
        i += 1;
    }

    if (!changed) return sql;
    return out.items;
}

fn matchDollarTag(sql: []const u8, start: usize) ?usize {
    if (start + 1 >= sql.len or sql[start] != '$') return null;
    if (sql[start + 1] == '$') return start + 2;
    if (!std.ascii.isAlphabetic(sql[start + 1]) and sql[start + 1] != '_') return null;
    var i = start + 2;
    while (i < sql.len) : (i += 1) {
        if (sql[i] == '$') return i + 1;
        if (!std.ascii.isAlphanumeric(sql[i]) and sql[i] != '_') return null;
    }
    return null;
}

test "rewritePlaceholders converts between ? and $N while skipping literals and comments" {
    var arena_impl: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const pg = try rewritePlaceholders(
        arena,
        "SELECT '?' AS q, $$still ?$$ FROM t -- ?\nWHERE a = ? AND b = ? /* ? */",
        .postgres,
    );
    try std.testing.expectEqualStrings(
        "SELECT '?' AS q, $$still ?$$ FROM t -- ?\nWHERE a = $1 AND b = $2 /* ? */",
        pg,
    );

    const sq = try rewritePlaceholders(
        arena,
        "SELECT '$1' FROM t WHERE a = $1 AND b = $2",
        .sqlite,
    );
    try std.testing.expectEqualStrings(
        "SELECT '$1' FROM t WHERE a = ?1 AND b = ?2",
        sq,
    );
}

test "twig.db Lua API supports SQLite CRUD, params, null, transactions, and $1 syntax" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var lua: zlua.State = .{ .gpa = gpa };
    try lua.new(0);
    defer lua.close();
    lua.openLibs();

    const ctx: Context = .{ .gpa = gpa, .io = io, .site_path = "." };
    pushModule(&lua, &ctx);
    lua.setGlobal("db_mod");

    try lua.loadBuffer(
        \\local db = db_mod.open(":memory:")
        \\assert(db:driver() == "sqlite")
        \\
        \\db:exec([[
        \\  CREATE TABLE notes (
        \\    id INTEGER PRIMARY KEY,
        \\    title TEXT NOT NULL,
        \\    body TEXT,
        \\    score REAL NOT NULL
        \\  );
        \\]])
        \\
        \\local r1 = db:exec("INSERT INTO notes (title, body, score) VALUES (?, ?, ?)", "First", "Hello", 9.5)
        \\assert(r1.changes == 1 and r1.last_insert_id == 1)
        \\
        \\local r2 = db:exec("INSERT INTO notes (title, body, score) VALUES ($1, $2, $3)", { "Second", db_mod.null, 4.25 })
        \\assert(r2.changes == 1 and r2.last_insert_id == 2)
        \\
        \\local rows = db:query("SELECT id, title, body, score FROM notes ORDER BY id")
        \\assert(#rows == 2)
        \\assert(rows[1].id == 1 and rows[1].title == "First" and rows[1].body == "Hello" and rows[1].score == 9.5)
        \\assert(rows[2].id == 2 and rows[2].title == "Second" and rows[2].body == nil and rows[2].score == 4.25)
        \\
        \\local one = db:one("SELECT title FROM notes WHERE id = $1", 2)
        \\assert(one and one.title == "Second")
        \\assert(db:one("SELECT title FROM notes WHERE id = ?", 999) == nil)
        \\
        \\local committed = db:transaction(function(tx)
        \\  tx:exec("INSERT INTO notes (title, body, score) VALUES (?, ?, ?)", "Third", nil, 7.0)
        \\  return "ok"
        \\end)
        \\assert(committed == "ok")
        \\assert(#db:query("SELECT id FROM notes") == 3)
        \\
        \\local ok, err = pcall(function()
        \\  db:transaction(function(tx)
        \\    tx:exec("INSERT INTO notes (title, body, score) VALUES (?, ?, ?)", "RolledBack", nil, 1.0)
        \\    error("abort tx")
        \\  end)
        \\end)
        \\assert(not ok and err:find("abort tx", 1, true))
        \\assert(#db:query("SELECT id FROM notes") == 3)
        \\
        \\db:close()
    , "@db_test.lua");

    lua.pcall(0, 0, 0) catch |err| {
        std.debug.print("Lua db test error: {s}\n", .{lua.toLString(-1)});
        return err;
    };
}

test {
    _ = postgres;
    _ = sqlite;
}
