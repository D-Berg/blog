const std = @import("std");
const zlua = @import("zlua");
const Allocator = std.mem.Allocator;

const max_depth = 32;
const retain_buf_limit = 256 * 1024;
const EncodeError = std.json.Stringify.Error || error{
    InvalidTable,
    InvalidUtf8,
    InvalidNumber,
    InvalidType,
    Cycle,
    TooDeep,
};
var null_sentinel: u8 = 0;
var arrays_key: u8 = 0;

extern fn lua_checkstack(state: *zlua.LuaState, count: c_int) c_int;
extern fn lua_next(state: *zlua.LuaState, index: c_int) c_int;
extern fn lua_rawget(state: *zlua.LuaState, index: c_int) c_int;
extern fn lua_rawset(state: *zlua.LuaState, index: c_int) void;
extern fn lua_rawgetp(state: *zlua.LuaState, index: c_int, key: *const anyopaque) c_int;
extern fn lua_rawsetp(state: *zlua.LuaState, index: c_int, key: *const anyopaque) void;
extern fn lua_setmetatable(state: *zlua.LuaState, index: c_int) c_int;
extern fn lua_topointer(state: *zlua.LuaState, index: c_int) ?*const anyopaque;
extern fn lua_tonumberx(state: *zlua.LuaState, index: c_int, valid: ?*c_int) zlua.LuaNumber;

pub const JsonState = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator) JsonState {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *JsonState) void {
        self.buf.deinit(self.gpa);
    }
};

pub fn pushNull(lua: *const zlua.State) void {
    lua.pushLightUserdata(&null_sentinel);
}

pub fn nullPtr() ?*anyopaque {
    return &null_sentinel;
}

pub fn checkStack(lua: *const zlua.State) !void {
    // At most a key and a value per nested object, plus space for table operations.
    if (lua_checkstack(lua.inner, 2 * max_depth + 16) == 0) return error.OutOfMemory;
}

pub fn pushModule(lua: *const zlua.State, state: *JsonState) void {
    // Weak keys preserve array identity without changing a table's metatable.
    if (lua_rawgetp(lua.inner, zlua.REGISTRYINDEX, &arrays_key) == @backingInt(zlua.Type.nil)) {
        lua.pop(1);
        lua.createTable(0, 0);
        lua.createTable(0, 1);
        _ = lua.pushLString("k");
        lua.setField(-2, "__mode");
        _ = lua_setmetatable(lua.inner, -2);
        lua_rawsetp(lua.inner, zlua.REGISTRYINDEX, &arrays_key);
    } else {
        lua.pop(1);
    }

    lua.createTable(0, 4);
    lua.pushLightUserdata(state);
    lua.pushCClosure(encode, 1);
    lua.setField(-2, "encode");
    lua.pushLightUserdata(state);
    lua.pushCClosure(decode, 1);
    lua.setField(-2, "decode");
    lua.pushCFunction(array);
    lua.setField(-2, "array");
    pushNull(lua);
    lua.setField(-2, "null");

    lua.createTable(0, 1);
    lua.pushLightUserdata(state);
    lua.pushCClosure(response, 1);
    lua.setField(-2, "__call");
    _ = lua_setmetatable(lua.inner, -2);
}

fn jsonState(lua: *const zlua.State) *JsonState {
    return lua.toUserdataT(JsonState, lua.upvalueIndex(1)) catch unreachable;
}

fn array(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    if (lua.getTop() == 0 or lua.typeOf(1) == .nil) {
        lua.createTable(0, 0);
    } else {
        if (lua.typeOf(1) != .table) lua.Lerror("twig.json.array expects a table", .{});
        lua.pushValue(1);
    }
    markArray(&lua, lua.getTop());
    return 1;
}

fn markArray(lua: *const zlua.State, index: zlua.Idx) void {
    _ = lua_rawgetp(lua.inner, zlua.REGISTRYINDEX, &arrays_key);
    lua.pushValue(index);
    lua.pushBoolean(true);
    lua_rawset(lua.inner, -3);
    lua.pop(1);
}

fn isMarkedArray(lua: *const zlua.State, index: zlua.Idx) bool {
    _ = lua_rawgetp(lua.inner, zlua.REGISTRYINDEX, &arrays_key);
    lua.pushValue(index);
    _ = lua_rawget(lua.inner, -2);
    const marked = lua.toBoolean(-1);
    lua.pop(2);
    return marked;
}

fn encode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    if (lua.getTop() == 0) lua.Lerror("twig.json.encode expects a value", .{});
    pushEncoded(&lua, jsonState(&lua), 1) catch |err| raiseEncodeError(&lua, err);
    return 1;
}

fn response(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const nargs = lua.getTop();
    if (nargs < 2) lua.Lerror("twig.json expects a value", .{});
    const status = if (nargs < 3 or lua.typeOf(3) == .nil) 200 else lua.checkInteger(3);
    if (status < 200 or status > 599) lua.Lerror("twig.json status must be between 200 and 599", .{});

    lua.createTable(0, 3);
    const result = lua.getTop();
    pushEncoded(&lua, jsonState(&lua), 2) catch |err| raiseEncodeError(&lua, err);
    lua.setField(result, "body");
    lua.pushInteger(status);
    lua.setField(result, "status");
    lua.createTable(0, 1);
    _ = lua.pushLString("application/json");
    lua.setField(-2, "Content-Type");
    lua.setField(result, "headers");
    return 1;
}

fn pushEncoded(lua: *const zlua.State, state: *JsonState, index: zlua.Idx) !void {
    try checkStack(lua);
    const start = state.buf.items.len;
    var output: std.Io.Writer.Allocating = .fromArrayList(state.gpa, &state.buf);
    defer {
        state.buf = output.toArrayList();
        if (start == 0 and state.buf.capacity > retain_buf_limit) {
            state.buf.clearAndFree(state.gpa);
        } else {
            state.buf.shrinkRetainingCapacity(start);
        }
    }
    var stringify: std.json.Stringify = .{ .writer = &output.writer };
    var ancestors: [max_depth]*const anyopaque = undefined;
    const top = lua.getTop();
    errdefer lua.pop(lua.getTop() - top);
    try writeValue(lua, &stringify, index, &ancestors, 0);
    _ = lua.pushLString(output.written()[start..]);
}

fn raiseEncodeError(lua: *const zlua.State, err: anyerror) noreturn {
    const message: [:0]const u8 = switch (err) {
        error.InvalidTable => "expected a table with string keys or a dense array starting at 1",
        error.InvalidUtf8 => "expected valid UTF-8",
        error.InvalidNumber => "expected a finite number",
        error.InvalidType => "unsupported Lua value",
        error.Cycle => "cyclic table",
        error.TooDeep => "JSON nesting exceeds 32 levels",
        else => "could not allocate JSON output",
    };
    lua.Lerror("twig.json: %s", .{message.ptr});
}

fn writeValue(
    lua: *const zlua.State,
    stringify: *std.json.Stringify,
    index: zlua.Idx,
    ancestors: *[max_depth]*const anyopaque,
    depth: usize,
) EncodeError!void {
    if (depth >= max_depth) return error.TooDeep;
    switch (lua.typeOf(index)) {
        .nil => try stringify.write(null),
        .boolean => try stringify.write(lua.toBoolean(index)),
        .number => if (lua.isInteger(index))
            try stringify.write(lua.toInteger(index))
        else {
            const number = lua_tonumberx(lua.inner, index, null);
            if (!std.math.isFinite(number)) return error.InvalidNumber;
            try stringify.write(number);
        },
        .string => {
            const string = lua.toLString(index);
            if (!std.unicode.utf8ValidateSlice(string)) return error.InvalidUtf8;
            try stringify.write(string);
        },
        .light_userdata => {
            const pointer = lua.toUserdataT(u8, index) catch return error.InvalidType;
            if (pointer != &null_sentinel) return error.InvalidType;
            try stringify.write(null);
        },
        .table => {
            const pointer = lua_topointer(lua.inner, index).?;
            if (std.mem.indexOfScalar(*const anyopaque, ancestors[0..depth], pointer) != null)
                return error.Cycle;
            ancestors[depth] = pointer;
            try writeTable(lua, stringify, index, ancestors, depth);
        },
        else => return error.InvalidType,
    }
}

fn tableLength(lua: *const zlua.State, index: zlua.Idx) !?usize {
    var count: usize = 0;
    var last: usize = 0;
    var object = false;
    lua.pushNil();
    while (lua_next(lua.inner, index) != 0) {
        switch (lua.typeOf(-2)) {
            .string => object = true,
            .number => {
                if (!lua.isInteger(-2)) return error.InvalidTable;
                const key = std.math.cast(usize, lua.toInteger(-2)) orelse return error.InvalidTable;
                if (key == 0) return error.InvalidTable;
                last = @max(last, key);
                count += 1;
            },
            else => return error.InvalidTable,
        }
        lua.pop(1);
    }

    const marked = isMarkedArray(lua, index);
    if ((object and (marked or count > 0)) or last != count) return error.InvalidTable;
    return if (marked or count > 0) count else null;
}

fn writeTable(
    lua: *const zlua.State,
    stringify: *std.json.Stringify,
    index: zlua.Idx,
    ancestors: *[max_depth]*const anyopaque,
    depth: usize,
) !void {
    if (try tableLength(lua, index)) |len| {
        try stringify.beginArray();
        for (0..len) |i| {
            _ = lua.rawGetI(index, @intCast(i + 1));
            try writeValue(lua, stringify, lua.getTop(), ancestors, depth + 1);
            lua.pop(1);
        }
        try stringify.endArray();
        return;
    }

    try stringify.beginObject();
    lua.pushNil();
    while (lua_next(lua.inner, index) != 0) {
        const key = lua.toLString(-2);
        if (!std.unicode.utf8ValidateSlice(key)) return error.InvalidUtf8;
        try stringify.objectField(key);
        try writeValue(lua, stringify, lua.getTop(), ancestors, depth + 1);
        lua.pop(1);
    }
    try stringify.endObject();
}

fn decode(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const source = lua.checkLString(1);
    decodeToLua(&lua, jsonState(&lua).gpa, source) catch |err| {
        lua.pushNil();
        _ = lua.pushLString(switch (err) {
            error.OutOfMemory => "could not allocate decoded JSON",
            error.InvalidNumber => "expected a finite JSON number",
            error.TooDeep => "JSON nesting exceeds 32 levels",
            else => "invalid JSON",
        });
        return 2;
    };
    return 1;
}

fn decodeToLua(lua: *const zlua.State, gpa: Allocator, source: []const u8) !void {
    try checkStack(lua);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const value = try parse(arena.allocator(), source);
    const top = lua.getTop();
    errdefer lua.pop(lua.getTop() - top);
    try pushValue(lua, value, 0);
}

pub fn parse(arena: Allocator, source: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, source, .{ .duplicate_field_behavior = .use_last });
}

pub fn pushValue(lua: *const zlua.State, value: std.json.Value, depth: usize) error{ TooDeep, InvalidNumber }!void {
    if (depth >= max_depth) return error.TooDeep;
    switch (value) {
        .null => pushNull(lua),
        .bool => |boolean| lua.pushBoolean(boolean),
        .integer => |number| lua.pushInteger(number),
        .float => |number| {
            if (!std.math.isFinite(number)) return error.InvalidNumber;
            lua.pushNumber(number);
        },
        .string => |string| _ = lua.pushLString(string),
        .number_string => return error.InvalidNumber,
        .array => |items| {
            lua.createTable(items.items.len, 0);
            const table = lua.getTop();
            markArray(lua, table);
            for (items.items, 1..) |item, i| {
                try pushValue(lua, item, depth + 1);
                lua.rawSetI(table, @intCast(i));
            }
        },
        .object => |object| {
            lua.createTable(0, object.count());
            const table = lua.getTop();
            var iter = object.iterator();
            while (iter.next()) |entry| {
                _ = lua.pushLString(entry.key_ptr.*);
                try pushValue(lua, entry.value_ptr.*, depth + 1);
                lua.setTable(table);
            }
        },
    }
}

test "Lua JSON API preserves null, arrays, integers, and binary-safe strings" {
    const gpa = std.testing.allocator;
    var lua: zlua.State = .{ .gpa = gpa };
    try lua.new(0);
    defer lua.close();
    lua.openLibs();
    var state = JsonState.init(gpa);
    defer state.deinit();
    pushModule(&lua, &state);
    lua.setGlobal("json");

    try lua.loadBuffer(
        \\local value, err = json.decode('{"object":{},"array":[],"items":[null,false,9223372036854775807]}')
        \\assert(not err and value.items[1] == json.null and value.items[2] == false)
        \\assert(math.type(value.items[3]) == "integer")
        \\assert(json.encode(value.object) == "{}")
        \\assert(json.encode(value.array) == "[]")
        \\assert(json.encode(value.items) == '[null,false,9223372036854775807]')
        \\assert(json.encode(json.array()) == "[]")
        \\assert(json.decode(json.encode("a" .. string.char(0) .. "b")) == "a" .. string.char(0) .. "b")
        \\local reply = json({ "é", "ok" }, 201)
        \\assert(reply.status == 201 and reply.headers["Content-Type"] == "application/json")
        \\assert(json.decode(reply.body)[1] == "é")
        \\assert(json(nil).body == "null")
    , "@json-test");
    try lua.pcall(0, 0, 0);
}

test "Lua JSON API rejects cycles, sparse arrays, invalid text, and non-finite numbers" {
    const gpa = std.testing.allocator;
    var lua: zlua.State = .{ .gpa = gpa };
    try lua.new(0);
    defer lua.close();
    lua.openLibs();
    var state = JsonState.init(gpa);
    defer state.deinit();
    pushModule(&lua, &state);
    lua.setGlobal("json");

    try lua.loadBuffer(
        \\local cyclic = {}
        \\cyclic.self = cyclic
        \\assert(not pcall(json.encode, cyclic))
        \\assert(not pcall(json.encode, { [2] = "hole" }))
        \\assert(not pcall(json.encode, { 1, name = "mixed" }))
        \\assert(not pcall(json.encode, string.char(255)))
        \\assert(not pcall(json.encode, math.huge))
        \\local malformed, err = json.decode("{")
        \\assert(malformed == nil and type(err) == "string")
        \\assert(json.decode("false") == false)
        \\assert(json.decode("1e9999") == nil)
        \\assert(json.decode(string.rep("[", 32) .. "0" .. string.rep("]", 32)) == nil)
        \\assert(json.encode({ true, false }) == "[true,false]")
    , "@json-error-test");
    try lua.pcall(0, 0, 0);
}
