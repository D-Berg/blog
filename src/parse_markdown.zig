const std = @import("std");
const md4c = @import("md4c");
const zalloc = @import("zalloc");
const log = std.log.scoped(.parse_markdown);

const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayListUnmanaged;

/// Caller is responsible of freeing returned string
pub fn generateHtml(gpa: Allocator, markdown: []const u8, template_str: []const u8) ![]const u8 {
    var arena_alloc: std.heap.ArenaAllocator = .init(gpa);
    defer arena_alloc.deinit();

    const arena = arena_alloc.allocator();

    var content: ArrayList(u8) = .empty;

    const zon_start = if (std.mem.indexOf(u8, markdown, "%%")) |idx| idx + 2 else 0;
    const zon_end = std.mem.lastIndexOf(u8, markdown, "%%") orelse 0;

    const zon = markdown[zon_start..zon_end];

    const zon_sentinel = try arena.dupeZ(u8, zon);

    const meta_data = try std.zon.parse.fromSlice(MetaData, gpa, zon_sentinel, null, .{});
    defer std.zon.parse.free(gpa, meta_data);

    const md_start = zon_end + 2;
    const pure_markdown = markdown[md_start..];

    const rc = md4c.md_html(
        pure_markdown.ptr,
        @intCast(pure_markdown.len),
        processHtml,
        @ptrCast(@constCast(&content.writer(arena).any())),
        md4c.MD_FLAG_COLLAPSEWHITESPACE,
        0,
    );
    if (rc != 0) return error.FailedToParseMarkdown;

    var template = Template.init(template_str);

    return try template.insert(gpa, .{ .content = content.items, .title = meta_data.title });

    // return try gpa.dupe(u8, result);
}

const Template = struct {
    source: []const u8,

    fn init(source: []const u8) Template {
        return .{ .source = source };
    }

    fn insert(self: *Template, gpa: Allocator, replacements: anytype) ![]const u8 {
        var arena_alloc: std.heap.ArenaAllocator = .init(gpa);
        defer arena_alloc.deinit();

        const arena = arena_alloc.allocator();

        var split_template = try self.split(arena);

        inline for (@typeInfo(@TypeOf(replacements)).@"struct".fields) |field| {
            const replacement = @field(replacements, field.name);

            if (split_template.getPtr(field.name)) |place_holder| {
                place_holder.* = replacement;
            }
        }

        return try join(gpa, &split_template);
    }

    fn split(self: *Template, arena: Allocator) !std.StringArrayHashMapUnmanaged([]const u8) {
        var hm: std.StringArrayHashMapUnmanaged([]const u8) = .empty;

        var it = self.iterator();
        while (it.next()) |token| {
            try hm.put(arena, token.before, token.before);
            try hm.put(arena, token.place_holder, token.place_holder);
        }

        const remainder = self.source[it.idx..];
        try hm.put(arena, remainder, remainder);

        return hm;
    }

    fn join(gpa: Allocator, split_template: *std.StringArrayHashMapUnmanaged([]const u8)) ![]const u8 {
        var result: ArrayList(u8) = .empty;
        errdefer result.deinit(gpa);

        const values = split_template.values();

        for (values) |value| {
            try result.appendSlice(gpa, value);
        }

        return try result.toOwnedSlice(gpa);
    }

    fn iterator(self: *const Template) Iterator {
        return Iterator{
            .source = self.source,
        };
    }

    const Iterator = struct {
        source: []const u8,
        idx: usize = 0,
        const Token = struct {
            before: []const u8,
            place_holder: []const u8,
        };

        fn next(self: *Iterator) ?Token {
            const maybe_start = std.mem.indexOfPos(u8, self.source, self.idx, "{{");
            const maybe_end = std.mem.indexOfPos(u8, self.source, self.idx, "}}");

            if (maybe_start != null and maybe_end != null) {
                const start = maybe_start.? + 2;
                const end = maybe_end.?;
                std.debug.assert(start < end);

                defer self.idx = end + 2;
                return .{ .before = self.source[self.idx..(start - 2)], .place_holder = self.source[start..end] };
            }

            return null;
        }
    };
};

fn processHtml(ptr: [*c]const md4c.MD_CHAR, len: md4c.MD_SIZE, user_data: ?*anyopaque) callconv(.c) void {
    const writer: std.io.AnyWriter = blk: {
        const writer_ptr: *std.io.AnyWriter = @ptrCast(@alignCast(user_data));
        break :blk writer_ptr.*;
    };
    var text: []const u8 = undefined;
    text.ptr = ptr;
    text.len = len;

    handleHTML(text, writer) catch {};
}

fn handleHTML(html: []const u8, writer: std.io.AnyWriter) !void {
    try writer.writeAll(html);
}

const MetaData = struct {
    title: []const u8 = "",
    date: []const u8 = "",
    tags: [][]const u8 = &.{},
};

test "md to html" {
    std.testing.log_level = .debug;
    const template =
        \\<html>
        \\<h1>{{title}}</h1>
        \\{{content}}
        \\</html>
    ;

    const post =
        \\%%
        \\.{
        \\  .title = "The Title of the Blog Post",
        \\  .date = "2025-07-12",
        \\  .tags = .{
        \\      "tag1", "tag2",
        \\   },
        \\}
        \\%%
        \\
        \\## Hello world
        \\
        \\this is markdown
        \\
        \\```c
        \\
        \\int main(int argc, **char argv) {
        \\
        \\}
        \\
        \\```
    ;

    const gpa = std.testing.allocator;
    zalloc.allocator = gpa;

    const html = try generateHtml(gpa, post, template);
    defer gpa.free(html);

    log.debug("\n{s}", .{html});
}

test "template iterator" {
    // std.testing.log_level = .debug;

    const gpa = std.testing.allocator;

    const template_src =
        \\<html>
        \\<h1>{{title}}</h1>
        \\{{content}}
        \\</html>
    ;

    const expected_tokens = [_][]const u8{ "title", "content" };

    var tokens: ArrayList([]const u8) = .empty;
    defer tokens.deinit(gpa);

    var template = Template.init(template_src);

    var it = template.iterator();
    while (it.next()) |token| {
        try tokens.append(gpa, token.place_holder);
    }

    try std.testing.expectEqual(expected_tokens.len, tokens.items.len);

    for (expected_tokens, tokens.items) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "insert into template" {
    // std.testing.log_level = .debug;
    //
    const gpa = std.testing.allocator;
    const template_src =
        \\<html>
        \\<h1>{{title}}</h1>
        \\{{content}}
        \\</html>
    ;

    const expected =
        \\<html>
        \\<h1>hello</h1>
        \\world
        \\</html>
    ;

    var template = Template.init(template_src);

    const actual = try template.insert(gpa, .{ .title = "hello", .content = "world" });
    defer gpa.free(actual);

    try std.testing.expectEqualStrings(expected, actual);

    // log.debug("Filled in template:\n{s}", .{result});
}
