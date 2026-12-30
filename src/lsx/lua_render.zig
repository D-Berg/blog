const std = @import("std");
const Allocator = std.mem.Allocator;
const zlua = @import("zlua");

extern fn lua_checkstack(state: *zlua.LuaState, count: c_int) c_int;
extern fn lua_getmetatable(state: *zlua.LuaState, objindex: c_int) c_int;
extern fn lua_next(state: *zlua.LuaState, index: c_int) c_int;
extern fn lua_rawequal(state: *zlua.LuaState, idx1: c_int, idx2: c_int) c_int;
extern fn lua_rawget(state: *zlua.LuaState, index: c_int) c_int;
extern fn lua_setmetatable(state: *zlua.LuaState, objindex: c_int) c_int;
extern fn luaL_traceback(state: *zlua.LuaState, state1: *zlua.LuaState, msg: ?[*:0]const u8, level: c_int) void;
extern fn luaL_tolstring(state: *zlua.LuaState, idx: c_int, len: ?*usize) [*:0]const u8;

const max_depth = 128;
const retain_buf_limit = 256 * 1024;

const void_tags = std.StaticStringMap(void).initComptime(.{
    .{ "area", {} },  .{ "base", {} }, .{ "br", {} },    .{ "col", {} },
    .{ "embed", {} }, .{ "hr", {} },   .{ "img", {} },   .{ "input", {} },
    .{ "link", {} },  .{ "meta", {} }, .{ "param", {} }, .{ "source", {} },
    .{ "track", {} }, .{ "wbr", {} },
});

const RenderError = error{
    OutOfMemory,
    LuaErrorOnStack,
};

// Upvalue slots shared by the `bhp.render` C closure. Pinning the interned Lua
// strings and metatables as upvalues avoids per-node C-string hashing and global
// lookups while rendering large LSX trees.
const Up = struct {
    const state: u32 = 1;
    const raw_html_mt: u32 = 2;
    const literal_attr_mt: u32 = 3;
    const sources: u32 = 4;
    const key_type: u32 = 5;
    const key_name: u32 = 6;
    const key_atts: u32 = 7;
    const key_children: u32 = 8;
    const key_len: u32 = 9;
    const key_file: u32 = 10;
    const key_func: u32 = 11;
    const count: usize = 11;
};

pub const RenderState = struct {
    gpa: Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator) RenderState {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *RenderState) void {
        self.buf.deinit(self.gpa);
    }
};

/// Installs the global `bhp` table (`_sources`, `raw`, `_literal_attr`,
/// `expand`, `render`) backed by the Zig LSX renderer and returns a Lua
/// registry reference to `bhp.render`.
pub fn install(lua: *const zlua.State, state: *RenderState) zlua.Idx {
    // Metatables used as identity sentinels for raw HTML and literal attributes.
    lua.createTable(0, 1);
    const raw_html_mt = lua.getTop();
    lua.pushCFunction(luaRawToString);
    lua.setField(raw_html_mt, "__tostring");
    lua.createTable(0, 0);
    const literal_attr_mt = lua.getTop();

    lua.createTable(0, 6);
    const bhp = lua.getTop();

    lua.createTable(0, 8);
    const sources = lua.getTop();
    lua.pushValue(sources);
    lua.setField(bhp, "_sources");

    // bhp.raw(value)
    lua.pushValue(raw_html_mt);
    lua.pushCClosure(luaRaw, 1);
    lua.setField(bhp, "raw");

    // bhp.escape(value)
    lua.pushLightUserdata(state);
    lua.pushCClosure(luaEscape, 1);
    lua.setField(bhp, "escape");

    // bhp._literal_attr(value)
    lua.pushValue(literal_attr_mt);
    lua.pushCClosure(luaLiteralAttr, 1);
    lua.setField(bhp, "_literal_attr");

    // bhp.expand(nodes)
    _ = lua.pushLString("type");
    _ = lua.pushLString("fragment");
    _ = lua.pushLString("children");
    lua.pushCClosure(luaExpand, 3);
    lua.setField(bhp, "expand");

    // bhp.render(node)
    lua.pushLightUserdata(state);
    lua.pushValue(raw_html_mt);
    lua.pushValue(literal_attr_mt);
    lua.pushValue(sources);
    _ = lua.pushLString("type");
    _ = lua.pushLString("name");
    _ = lua.pushLString("atts");
    _ = lua.pushLString("children");
    _ = lua.pushLString("len");
    _ = lua.pushLString("file");
    _ = lua.pushLString("func");
    lua.pushCClosure(luaRender, Up.count);

    lua.pushValue(-1);
    const render_ref = lua.ref(zlua.REGISTRYINDEX);
    lua.setField(bhp, "render");

    // Publish global `bhp` and clean temporary stack slots.
    lua.pushValue(bhp);
    lua.setGlobal("bhp");
    lua.pop(4); // sources, bhp, literal_attr_mt, raw_html_mt
    return render_ref;
}

fn luaRawToString(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    if (lua.getTop() >= 1 and lua.typeOf(1) == .table and lua.rawGetI(1, 1) == .string) {
        return 1;
    }
    _ = lua.pushString("");
    return 1;
}

fn luaRaw(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    if (lua.getTop() < 1 or lua.typeOf(1) != .string) {
        lua.Lerror("twig.raw requires an HTML string", .{});
    }
    lua.createTable(1, 0);
    lua.pushValue(1);
    lua.rawSetI(-2, 1);
    lua.pushValue(lua.upvalueIndex(1));
    _ = lua_setmetatable(lua.inner, -2);
    return 1;
}

fn luaEscape(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const state = lua.toUserdataT(RenderState, lua.upvalueIndex(1)) catch {
        lua.Lerror("invalid LSX escape state", .{});
    };
    const input = lua.checkLString(1);
    if (std.mem.indexOfAny(u8, input, "&<>\"'") == null) {
        lua.pushValue(1);
        return 1;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(state.gpa);
    appendEscapedHtml(state.gpa, &out, input) catch {
        lua.Lerror("out of memory while escaping HTML", .{});
    };
    _ = lua.pushLString(out.items);
    return 1;
}

fn luaLiteralAttr(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const has_arg = lua.getTop() >= 1;
    lua.createTable(1, 0);
    if (has_arg) {
        lua.pushValue(1);
        lua.rawSetI(-2, 1);
    }
    lua.pushValue(lua.upvalueIndex(1));
    _ = lua_setmetatable(lua.inner, -2);
    return 1;
}

fn luaExpand(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const has_arg = lua.getTop() >= 1;
    lua.createTable(0, 2);
    lua.pushValue(lua.upvalueIndex(1)); // "type"
    lua.pushValue(lua.upvalueIndex(2)); // "fragment"
    lua.setTable(-3);
    lua.pushValue(lua.upvalueIndex(3)); // "children"
    if (has_arg) lua.pushValue(1) else lua.pushNil();
    lua.setTable(-3);
    return 1;
}

fn luaRender(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    const state = lua.toUserdataT(RenderState, lua.upvalueIndex(Up.state)) catch {
        lua.Lerror("invalid LSX render state", .{});
    };
    if (lua.getTop() < 1) {
        _ = lua.pushLString("");
        return 1;
    }

    const start = state.buf.items.len;
    defer {
        if (start == 0 and state.buf.capacity > retain_buf_limit) {
            state.buf.clearAndFree(state.gpa);
        } else {
            state.buf.shrinkRetainingCapacity(start);
        }
    }

    renderRec(&lua, state, 1, false, 0) catch |err| switch (err) {
        error.OutOfMemory => {
            _ = lua.pushString("out of memory while rendering LSX");
            lua.@"error"();
        },
        error.LuaErrorOnStack => lua.@"error"(),
    };

    _ = lua.pushLString(state.buf.items[start..]);
    return 1;
}

fn hasMetatable(lua: *const zlua.State, idx: zlua.Idx, mt_upvalue: u32) bool {
    if (lua_getmetatable(lua.inner, idx) == 0) return false;
    const eq = lua_rawequal(lua.inner, -1, lua.upvalueIndex(mt_upvalue)) != 0;
    lua.pop(1);
    return eq;
}

fn rawGetUpKey(lua: *const zlua.State, table_idx: zlua.Idx, key_upvalue: u32) zlua.Type {
    lua.pushValue(lua.upvalueIndex(key_upvalue));
    return @fromBackingInt(@intCast(lua_rawget(lua.inner, table_idx)));
}

fn renderRec(
    lua: *const zlua.State,
    state: *RenderState,
    node_idx: zlua.Idx,
    raw_text: bool,
    depth: usize,
) RenderError!void {
    if (depth >= max_depth) {
        _ = lua.pushString("LSX nesting depth exceeded");
        return error.LuaErrorOnStack;
    }
    if (lua_checkstack(lua.inner, 16) == 0) {
        _ = lua.pushString("out of Lua stack space while rendering LSX");
        return error.LuaErrorOnStack;
    }

    const kind = lua.typeOf(node_idx);
    switch (kind) {
        .nil, .boolean => return,
        .string => {
            if (raw_text) {
                _ = lua.pushString("script and style interpolation requires twig.raw");
                return error.LuaErrorOnStack;
            }
            try appendEscapedHtml(state.gpa, &state.buf, lua.toLString(node_idx));
            return;
        },
        .number => {
            if (raw_text) {
                _ = lua.pushString("script and style interpolation requires twig.raw");
                return error.LuaErrorOnStack;
            }
            try appendLuaNumber(lua, state.gpa, &state.buf, node_idx);
            return;
        },
        .table => {},
        else => {
            if (raw_text) {
                _ = lua.pushString("script and style interpolation requires twig.raw");
                return error.LuaErrorOnStack;
            }
            try appendEscapedValue(lua, state.gpa, &state.buf, node_idx);
            return;
        },
    }

    if (hasMetatable(lua, node_idx, Up.raw_html_mt)) {
        if (lua.rawGetI(node_idx, 1) == .string) {
            try state.buf.appendSlice(state.gpa, lua.toLString(-1));
        }
        lua.pop(1);
        return;
    }

    const type_kind = rawGetUpKey(lua, node_idx, Up.key_type);
    if (type_kind == .nil) {
        lua.pop(1);
        // Plain array table (or a custom component's `children` table with `len`) renders as a fragment.
        const len: usize = blk: {
            if (rawGetUpKey(lua, node_idx, Up.key_len) == .number) {
                const n = lua.toInteger(-1);
                lua.pop(1);
                break :blk if (n > 0) @intCast(n) else 0;
            }
            lua.pop(1);
            break :blk lua.rawLen(node_idx);
        };
        for (1..len + 1) |i| {
            _ = lua.rawGetI(node_idx, @intCast(i));
            const child_idx = lua.getTop();
            try renderRec(lua, state, child_idx, raw_text, depth + 1);
            lua.pop(1);
        }
        return;
    }

    if (type_kind != .string) {
        const type_val_idx = lua.getTop();
        try pushPrefixedError(lua, "unknown lsx node type ", type_val_idx);
        return error.LuaErrorOnStack;
    }

    const node_type = lua.toLString(-1);
    if (std.mem.eql(u8, node_type, "html")) {
        lua.pop(1);
        try renderHtml(lua, state, node_idx, raw_text, depth);
    } else if (std.mem.eql(u8, node_type, "source")) {
        lua.pop(1);
        try renderSource(lua, state, node_idx);
    } else if (std.mem.eql(u8, node_type, "fragment")) {
        lua.pop(1);
        _ = try renderChildrenField(lua, state, node_idx, raw_text, depth);
    } else if (std.mem.eql(u8, node_type, "doctype")) {
        lua.pop(1);
        try state.buf.appendSlice(state.gpa, "<!DOCTYPE html>");
    } else if (std.mem.eql(u8, node_type, "custom")) {
        lua.pop(1);
        try renderCustom(lua, state, node_idx, raw_text, depth);
    } else {
        const type_val_idx = lua.getTop();
        try pushPrefixedError(lua, "unknown lsx node type ", type_val_idx);
        return error.LuaErrorOnStack;
    }
}

fn luaComponentMsgh(s: ?*zlua.LuaState) callconv(.c) c_int {
    const lua: zlua.State = .{ .inner = s.? };
    if (lua.typeOf(1) == .string) {
        const msg = lua.toLString(1);
        if (std.mem.indexOf(u8, msg, "\nstack traceback:") != null) {
            return 1;
        }
        const zmsg = lua.checkString(1);
        luaL_traceback(lua.inner, lua.inner, zmsg.ptr, 1);
        return 1;
    }
    luaL_traceback(lua.inner, lua.inner, "Lua error", 1);
    return 1;
}

fn renderCustom(
    lua: *const zlua.State,
    state: *RenderState,
    node_idx: zlua.Idx,
    raw_text: bool,
    depth: usize,
) RenderError!void {
    lua.pushCFunction(luaComponentMsgh);
    const msgh = lua.getTop();
    _ = rawGetUpKey(lua, node_idx, Up.key_func);
    _ = rawGetUpKey(lua, node_idx, Up.key_atts);
    _ = rawGetUpKey(lua, node_idx, Up.key_children);
    lua.pcall(2, 1, msgh) catch {
        lua.remove(msgh);
        return error.LuaErrorOnStack;
    };
    lua.remove(msgh);
    const result_idx = lua.getTop();
    try renderRec(lua, state, result_idx, raw_text, depth + 1);
    lua.pop(1);
}

fn renderHtml(
    lua: *const zlua.State,
    state: *RenderState,
    node_idx: zlua.Idx,
    raw_text: bool,
    depth: usize,
) RenderError!void {
    const gpa = state.gpa;
    const out = &state.buf;

    if (rawGetUpKey(lua, node_idx, Up.key_name) != .string) {
        lua.pop(1);
        _ = lua.pushString("invalid HTML tag name");
        return error.LuaErrorOnStack;
    }
    const name_idx = lua.getTop();
    const name = lua.toLString(name_idx);
    // Keep `name` pinned on the stack until the closing tag is written.
    try out.ensureUnusedCapacity(gpa, name.len + 2);
    out.appendAssumeCapacity('<');
    out.appendSliceAssumeCapacity(name);

    if (rawGetUpKey(lua, node_idx, Up.key_atts) == .table) {
        const atts_idx = lua.getTop();
        lua.pushNil();
        while (lua_next(lua.inner, atts_idx) != 0) {
            const val_idx = lua.getTop();
            const key_idx = val_idx - 1;
            const val_type = lua.typeOf(val_idx);
            if (val_type == .boolean and !lua.toBoolean(val_idx)) {
                lua.pop(1);
                continue;
            }

            // Copy key before converting if non-string so lua_next stays valid.
            const att: []const u8 = if (lua.typeOf(key_idx) == .string)
                lua.toLString(key_idx)
            else blk: {
                lua.pushValue(key_idx);
                var len: usize = 0;
                const ptr = luaL_tolstring(lua.inner, -1, &len);
                break :blk ptr[0..len];
            };
            const pushed_key_str = lua.typeOf(key_idx) != .string;

            try out.ensureUnusedCapacity(gpa, att.len + 1);
            out.appendAssumeCapacity(' ');
            out.appendSliceAssumeCapacity(att);

            if (!(val_type == .boolean and lua.toBoolean(val_idx))) {
                try out.appendSlice(gpa, "=\"");
                switch (val_type) {
                    .string => try appendEscapedHtml(gpa, out, lua.toLString(val_idx)),
                    .number => try appendLuaNumber(lua, gpa, out, val_idx),
                    .table => {
                        if (hasMetatable(lua, val_idx, Up.literal_attr_mt)) {
                            if (lua.rawGetI(val_idx, 1) == .string) {
                                try appendEscapedQuotes(gpa, out, lua.toLString(-1));
                            }
                            lua.pop(1);
                        } else if (std.mem.eql(u8, att, "class")) {
                            var i: zlua.LuaInteger = 1;
                            while (lua.rawGetI(val_idx, i) != .nil) : (i += 1) {
                                if (i > 1) try out.append(gpa, ' ');
                                try appendEscapedValue(lua, gpa, out, lua.getTop());
                                lua.pop(1);
                            }
                            lua.pop(1); // trailing nil
                        } else {
                            try pushAttrError(lua, att);
                            return error.LuaErrorOnStack;
                        }
                    },
                    else => {
                        try pushAttrError(lua, att);
                        return error.LuaErrorOnStack;
                    },
                }
                try out.append(gpa, '"');
            }

            if (pushed_key_str) lua.pop(2); // converted string + copied key
            lua.pop(1); // value
        }
    }
    lua.pop(1); // atts

    try out.append(gpa, '>');

    const raw_children = raw_text or std.ascii.eqlIgnoreCase(name, "script") or std.ascii.eqlIgnoreCase(name, "style");
    const child_count = try renderChildrenField(lua, state, node_idx, raw_children, depth);

    if (child_count > 0 or !void_tags.has(name)) {
        try out.ensureUnusedCapacity(gpa, name.len + 3);
        out.appendSliceAssumeCapacity("</");
        out.appendSliceAssumeCapacity(name);
        out.appendAssumeCapacity('>');
    }
    lua.pop(1); // name
}

fn renderChildrenField(
    lua: *const zlua.State,
    state: *RenderState,
    node_idx: zlua.Idx,
    raw_text: bool,
    depth: usize,
) RenderError!usize {
    if (rawGetUpKey(lua, node_idx, Up.key_children) != .table) {
        lua.pop(1);
        return 0;
    }
    const children_idx = lua.getTop();
    const len: usize = blk: {
        if (rawGetUpKey(lua, children_idx, Up.key_len) == .number) {
            const n = lua.toInteger(-1);
            lua.pop(1);
            break :blk if (n > 0) @intCast(n) else 0;
        }
        lua.pop(1);
        break :blk lua.rawLen(children_idx);
    };

    for (1..len + 1) |i| {
        _ = lua.rawGetI(children_idx, @intCast(i));
        const child_idx = lua.getTop();
        try renderRec(lua, state, child_idx, raw_text, depth + 1);
        lua.pop(1);
    }

    lua.pop(1); // children
    return len;
}

fn renderSource(lua: *const zlua.State, state: *RenderState, node_idx: zlua.Idx) RenderError!void {
    _ = rawGetUpKey(lua, node_idx, Up.key_file);
    const file_idx = lua.getTop();
    lua.pushValue(file_idx);
    if (@as(zlua.Type, @fromBackingInt(@intCast(lua_rawget(lua.inner, lua.upvalueIndex(Up.sources))))) != .string) {
        lua.pop(1);
        try pushPrefixedError(lua, "missing source file ", file_idx);
        return error.LuaErrorOnStack;
    }
    const raw = lua.toLString(-1);
    _ = lua.rawGetI(node_idx, 1);
    const start_i = lua.toInteger(-1);
    _ = lua.rawGetI(node_idx, 2);
    const end_i = lua.toInteger(-1);

    if (end_i > 0) {
        const start: usize = if (start_i > 0) @intCast(start_i) else 0;
        const end: usize = @min(@as(usize, @intCast(end_i)), raw.len);
        if (start < end) {
            try state.buf.appendSlice(state.gpa, raw[start..end]);
        }
    }
    lua.pop(4); // end, start, raw, file
}

fn appendLuaNumber(lua: *const zlua.State, gpa: Allocator, out: *std.ArrayList(u8), idx: zlua.Idx) !void {
    if (lua.isInteger(idx)) {
        var buf: [32]u8 = undefined;
        const formatted = std.fmt.bufPrint(&buf, "{d}", .{lua.toInteger(idx)}) catch unreachable;
        try out.appendSlice(gpa, formatted);
        return;
    }
    // Push a copy so lua_tolstring does not mutate the caller's stack slot.
    lua.pushValue(idx);
    const formatted = lua.toLString(-1);
    try out.appendSlice(gpa, formatted);
    lua.pop(1);
}

fn appendEscapedValue(lua: *const zlua.State, gpa: Allocator, out: *std.ArrayList(u8), idx: zlua.Idx) RenderError!void {
    switch (lua.typeOf(idx)) {
        .string => try appendEscapedHtml(gpa, out, lua.toLString(idx)),
        .number => try appendLuaNumber(lua, gpa, out, idx),
        else => {
            // Invoke Lua's `tostring` via pcall so __tostring metamethod errors
            // unwind cleanly through RenderError instead of longjmp-ing past defers.
            _ = lua.getGlobal("tostring");
            lua.pushValue(idx);
            lua.pcall(1, 1, 0) catch return error.LuaErrorOnStack;
            if (lua.typeOf(-1) == .string) {
                try appendEscapedHtml(gpa, out, lua.toLString(-1));
            }
            lua.pop(1);
        },
    }
}

fn appendEscapedHtml(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.ensureUnusedCapacity(gpa, s.len);
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const rep: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => continue,
        };
        if (i > start) try out.appendSlice(gpa, s[start..i]);
        try out.appendSlice(gpa, rep);
        start = i + 1;
    }
    if (start < s.len) try out.appendSlice(gpa, s[start..]);
}

fn appendEscapedQuotes(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.ensureUnusedCapacity(gpa, s.len);
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c != '"') continue;
        if (i > start) try out.appendSlice(gpa, s[start..i]);
        try out.appendSlice(gpa, "&quot;");
        start = i + 1;
    }
    if (start < s.len) try out.appendSlice(gpa, s[start..]);
}

fn pushAttrError(lua: *const zlua.State, att: []const u8) !void {
    const prefix = "invalid value for HTML attribute ";
    var buf: [256]u8 = undefined;
    if (prefix.len + att.len <= buf.len) {
        @memcpy(buf[0..prefix.len], prefix);
        @memcpy(buf[prefix.len .. prefix.len + att.len], att);
        _ = lua.pushLString(buf[0 .. prefix.len + att.len]);
    } else {
        _ = lua.pushLString("invalid value for HTML attribute");
    }
}

fn pushPrefixedError(lua: *const zlua.State, prefix: []const u8, val_idx: zlua.Idx) RenderError!void {
    const suffix: []const u8 = switch (lua.typeOf(val_idx)) {
        .string => lua.toLString(val_idx),
        .nil => "nil",
        .boolean => if (lua.toBoolean(val_idx)) "true" else "false",
        else => @tagName(lua.typeOf(val_idx)),
    };
    var buf: [256]u8 = undefined;
    const total = @min(prefix.len + suffix.len, buf.len);
    const p_len = @min(prefix.len, total);
    const s_len = total - p_len;
    @memcpy(buf[0..p_len], prefix[0..p_len]);
    @memcpy(buf[p_len..total], suffix[0..s_len]);
    _ = lua.pushLString(buf[0..total]);
}

test "Zig LSX renderer handles escaping, literal attrs, classes, custom components, void tags, and errors" {
    const transpile = @import("transpile.zig");
    var lua: zlua.State = .{ .gpa = std.testing.allocator };
    try lua.new(0);
    defer lua.close();
    lua.openLibs();

    var state = RenderState.init(std.testing.allocator);
    defer state.deinit();
    const render_ref = install(&lua, &state);

    const source =
        \\local function Card(atts, children)
        \\    return <section data-id={atts.id} hidden={atts.hidden} disabled={false} class={{"card", atts.extra}}>{children}</section>
        \\end
        \\local text = [["A & B" < C]]
        \\return <><!DOCTYPE html><Card id={42} hidden={true} extra="a&b"><p title={text}>{text} &amp;</p><img src="/a.png" /><p title="A &amp; B" />{bhp.raw("<em>ok</em>")}{nil}{false}{123}</Card></>
    ;
    const generated = try transpile.transpileLSX(std.testing.allocator, source, "test.lsx");
    defer std.testing.allocator.free(generated);

    _ = lua.getGlobal("bhp");
    _ = lua.getField(-1, "_sources");
    _ = lua.pushLString(source);
    lua.setField(-2, "test.lsx");
    lua.pop(2);

    _ = lua.rawGetI(zlua.REGISTRYINDEX, render_ref);
    try lua.loadBuffer(generated, "@test.lsx");
    try lua.pcall(0, 1, 0);
    try lua.pcall(1, 1, 0);

    const html = lua.toLString(-1);
    try std.testing.expect(std.mem.startsWith(u8, html, "<!DOCTYPE html><section "));
    try std.testing.expect(std.mem.indexOf(u8, html, "data-id=\"42\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, " hidden") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "disabled") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "class=\"card a&amp;b\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<p title=\"&quot;A &amp; B&quot; &lt; C\">&quot;A &amp; B&quot; &lt; C&amp;</p><img src=\"/a.png\"><p title=\"A &amp; B\"></p><em>ok</em>123</section>") != null);
    lua.pop(1);

    // Script interpolation without bhp.raw must fail with expected error.
    const bad_script = "local x = 'alert(1)'; return <script>{x}</script>";
    const bad_gen = try transpile.transpileLSX(std.testing.allocator, bad_script, "bad.lsx");
    defer std.testing.allocator.free(bad_gen);
    _ = lua.rawGetI(zlua.REGISTRYINDEX, render_ref);
    try lua.loadBuffer(bad_gen, "@bad.lsx");
    try lua.pcall(0, 1, 0);
    try std.testing.expectError(zlua.Error.Run, lua.pcall(1, 1, 0));
    try std.testing.expect(std.mem.indexOf(u8, lua.toLString(-1), "script and style interpolation requires twig.raw") != null);
    lua.pop(1);

    // Mixed-case <sCRIPT> / <sTYLE> interpolation must also require twig.raw.
    const mixed_script = "local x = 'alert(1)'; return <sCRIPT>{x}</sCRIPT>";
    const mixed_gen = try transpile.transpileLSX(std.testing.allocator, mixed_script, "mixed.lsx");
    defer std.testing.allocator.free(mixed_gen);
    _ = lua.rawGetI(zlua.REGISTRYINDEX, render_ref);
    try lua.loadBuffer(mixed_gen, "@mixed.lsx");
    try lua.pcall(0, 1, 0);
    try std.testing.expectError(zlua.Error.Run, lua.pcall(1, 1, 0));
    try std.testing.expect(std.mem.indexOf(u8, lua.toLString(-1), "script and style interpolation requires twig.raw") != null);
    lua.pop(1);

    // Re-entrant bhp.render inside a custom component must preserve outer output.
    const nested =
        \\local function Wrap(atts, children)
        \\    local inner = bhp.render(<span>{atts.label}</span>)
        \\    return <div>{bhp.raw(inner)}|{children}</div>
        \\end
        \\return <Wrap label="hi">there</Wrap>
    ;
    const nested_gen = try transpile.transpileLSX(std.testing.allocator, nested, "nested.lsx");
    defer std.testing.allocator.free(nested_gen);
    _ = lua.getGlobal("bhp");
    _ = lua.getField(-1, "_sources");
    _ = lua.pushLString(nested);
    lua.setField(-2, "nested.lsx");
    lua.pop(2);
    _ = lua.rawGetI(zlua.REGISTRYINDEX, render_ref);
    try lua.loadBuffer(nested_gen, "@nested.lsx");
    try lua.pcall(0, 1, 0);
    try lua.pcall(1, 1, 0);
    try std.testing.expectEqualStrings("<div><span>hi</span>|there</div>", lua.toLString(-1));
    lua.pop(1);
}
