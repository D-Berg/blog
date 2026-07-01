const std = @import("std");

// Port of the runtime renderer in ../bhp/lua/bhp.lua. The Go package creates
// these node tables after transpiling LSX; this Zig version models them as a
// tagged union instead.

pub const Attribute = struct {
    // Attribute name as it should appear in HTML, e.g. "href" or "data-kind".
    name: []const u8,

    // Attribute values mirror the cases supported by bhp.lua.
    value: Value,

    pub const Value = union(enum) {
        // Quoted string attribute: href="/".
        string: []const u8,
        // Boolean true renders as a bare attribute; false renders nothing.
        boolean: bool,
        // Stored as text because callers may already have formatted the number.
        number: []const u8,
        // Special `class` convenience: { "a", "b" } -> class="a b".
        classes: []const []const u8,
    };
};

// Runtime representation of values produced by LSX. This mirrors the table
// shapes emitted by the transpiler and rendered by bhp.lua in the Go version.
pub const Node = union(enum) {
    // Render nothing. Useful for conditional output.
    nil,
    // Render nothing, matching Lua renderer behavior for booleans.
    boolean: bool,
    // Render text directly. This pure Zig renderer does not HTML-escape text.
    string: []const u8,
    // Render a normal HTML element with attributes and children.
    html: Html,
    // Render children without a wrapper node.
    fragment: []const Node,
    // Render a byte range from the original LSX source.
    source: Source,
    // Render <!DOCTYPE html>.
    doctype,

    pub const Html = struct {
        // Tag name, e.g. "main", "p", or "img".
        name: []const u8,
        // Attributes are rendered in the order provided by this slice.
        attrs: []const Attribute = &.{},
        // Child nodes render recursively.
        children: []const Node = &.{},
    };

    pub const Source = struct {
        file: []const u8,
    // Byte range into `raw`. LSX text nodes use ranges to avoid duplicating
        // large literal HTML/text blocks during transpilation.
        start: usize,
        end: usize,
        raw: []const u8,
    };
};

const void_tags = std.StaticStringMap(void).initComptime(.{
    .{ "area", {} },  .{ "base", {} }, .{ "br", {} },    .{ "col", {} },
    .{ "embed", {} }, .{ "hr", {} },   .{ "img", {} },   .{ "input", {} },
    .{ "link", {} },  .{ "meta", {} }, .{ "param", {} }, .{ "source", {} },
    .{ "track", {} }, .{ "wbr", {} },
});

// Render a node tree to an owned HTML string. The caller owns the returned slice.
pub fn renderNode(allocator: std.mem.Allocator, node: Node) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try renderRec(allocator, node, &out);
    return out.toOwnedSlice(allocator);
}

// Booleans and nil intentionally render to nothing, matching bhp.lua. Convert
// them to strings before building a Node if visible output is desired.
fn renderRec(allocator: std.mem.Allocator, node: Node, out: *std.ArrayList(u8)) !void {
    switch (node) {
        .nil => {},
        .boolean => {},
        .string => |s| try out.appendSlice(allocator, s),
        .doctype => try out.appendSlice(allocator, "<!DOCTYPE html>"),
        .source => |s| {
            // Validate the source slice before indexing. Bad source ranges would
            // indicate a transpiler bug or a manually constructed invalid node.
            if (s.end < s.start or s.end > s.raw.len) return error.BadSourceRange;
            try out.appendSlice(allocator, s.raw[s.start..s.end]);
        },
        .fragment => |children| for (children) |child| try renderRec(allocator, child, out),
        .html => |html| {
            // Opening tag and attributes.
            try out.append(allocator, '<');
            try out.appendSlice(allocator, html.name);
            for (html.attrs) |attr| {
                try out.append(allocator, ' ');
                switch (attr.value) {
                    .string => |value| {
                        try out.appendSlice(allocator, attr.name);
                        try out.appendSlice(allocator, "=\"");
                        try appendEscapedAttr(allocator, out, value);
                        try out.append(allocator, '"');
                    },
                    .boolean => |enabled| if (enabled) try out.appendSlice(allocator, attr.name),
                    .number => |value| {
                        try out.appendSlice(allocator, attr.name);
                        try out.appendSlice(allocator, "=\"");
                        try out.appendSlice(allocator, value);
                        try out.append(allocator, '"');
                    },
                    .classes => |classes| {
                        try out.appendSlice(allocator, attr.name);
                        try out.appendSlice(allocator, "=\"");
                        for (classes, 0..) |class, i| {
                            if (i > 0) try out.append(allocator, ' ');
                            try out.appendSlice(allocator, class);
                        }
                        try out.append(allocator, '"');
                    },
                }
            }
            try out.append(allocator, '>');

            // Render children after the opening tag.
            for (html.children) |child| try renderRec(allocator, child, out);
            // Void elements only get a closing tag when explicit children were
            // provided, matching the original renderer's behavior.
            if (html.children.len > 0 or !void_tags.has(html.name)) {
                try out.appendSlice(allocator, "</");
                try out.appendSlice(allocator, html.name);
                try out.append(allocator, '>');
            }
        },
    }
}

// The Go renderer only escapes quotes in attributes; this keeps the port's
// output compatible instead of broadening escaping behavior.
fn appendEscapedAttr(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    for (value) |c| {
        if (c == '"') {
            try out.appendSlice(allocator, "&quot;");
        } else {
            try out.append(allocator, c);
        }
    }
}

test "render html tree" {
    const children = [_]Node{.{ .string = "Hello" }};
    const attrs = [_]Attribute{.{ .name = "class", .value = .{ .string = "greeting" } }};
    const html = Node{ .html = .{ .name = "p", .attrs = &attrs, .children = &children } };
    const got = try renderNode(std.testing.allocator, html);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("<p class=\"greeting\">Hello</p>", got);
}

test "render source slices" {
    const got = try renderNode(std.testing.allocator, .{ .source = .{ .file = "x", .raw = "abcde", .start = 1, .end = 4 } });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("bcd", got);
}
