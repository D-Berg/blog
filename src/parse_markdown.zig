const std = @import("std");
const md4c = @import("md4c");
const zalloc = @import("zalloc");
const MetaData = @import("MetaData.zig");
const Template = @import("Template.zig");

const log = std.log.scoped(.parse_markdown);

const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayListUnmanaged;

pub const Articles = struct {
    entries: []const []const u8,

    pub fn format(
        self: @This(),
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        for (self.entries) |entry| {
            try writer.print("{s}\n", .{entry});
        }
    }
};

/// Caller is responsible of freeing returned string
pub fn generateHtml(gpa: Allocator, markdown: []const u8, template_str: []const u8) ![]const u8 {
    var arena_alloc: std.heap.ArenaAllocator = .init(gpa);
    defer arena_alloc.deinit();

    const arena = arena_alloc.allocator();

    // var content: ArrayList(u8) = .empty;
    var content_writer = std.Io.Writer.Allocating.init(gpa);
    defer content_writer.deinit();

    const cw = &content_writer.writer;

    const meta_data = try metadata(arena, markdown) orelse
        return error.NoMetaData;

    const pure_markdown = getMarkdown(markdown);

    const rc = md4c.md_html(
        pure_markdown.ptr,
        @intCast(pure_markdown.len),
        processHtml,
        @ptrCast(cw),
        md4c.MD_FLAG_COLLAPSEWHITESPACE,
        0,
    );
    if (rc != 0) return error.FailedToParseMarkdown;

    var template = Template.init(template_str);

    return try template.insert(gpa, .{
        .content = content_writer.written(),
        .title = meta_data.title,
        .date = meta_data.date,
    });
}

pub fn getZON(markdown: []const u8) ?[]const u8 {
    std.debug.print("finding zon in {s}", .{markdown});
    const zon_start = if (std.mem.find(u8, markdown, "%%")) |idx| idx + 2 else return null;

    const zon_end = std.mem.findLast(u8, markdown[zon_start..], "%%") orelse return null;

    return markdown[zon_start..(zon_end + 1)];
}

pub fn getMarkdown(markdown: []const u8) []const u8 {
    if (std.mem.lastIndexOf(u8, markdown, "%%")) |idx| {
        return markdown[(idx + 2)..];
    }

    return markdown;
}

/// Caller is responsible for calling deinit on MetaData
pub fn metadata(gpa: Allocator, markdown: []const u8) !?MetaData {
    var arena_impl: std.heap.ArenaAllocator = .init(gpa);
    defer arena_impl.deinit();

    const arena = arena_impl.allocator();

    std.debug.print("getting meta_data\n", .{});
    if (getZON(markdown)) |zon_str| {
        std.debug.print("zon = '{s}'\n", .{zon_str});
        // TODO: use a buffer
        const zon_str_Z = try arena.dupeZ(u8, zon_str);

        var diag = std.zon.parse.Diagnostics{};
        defer diag.deinit(gpa);

        const meta_data = std.zon.parse.fromSliceAlloc(MetaData, gpa, zon_str_Z, &diag, .{}) catch |err| {
            std.debug.print("{f}\n", .{diag});
            return err;
        };
        std.debug.print("meta_data = {}\n", .{meta_data});
        return meta_data;
    }

    return null;
}

pub fn generateIndex(gpa: Allocator, index_template: []const u8, articles_html: []const []const u8) ![]const u8 {
    var template = Template.init(index_template);

    return try template.insert(gpa, .{
        .entry = Articles{ .entries = articles_html },
    });
}

fn processHtml(ptr: [*c]const md4c.MD_CHAR, len: md4c.MD_SIZE, user_data: ?*anyopaque) callconv(.c) void {
    const writer: *std.Io.Writer = @ptrCast(@alignCast(user_data.?));

    var text: []const u8 = undefined;
    text.ptr = ptr;
    text.len = len;

    handleHTML(text, writer) catch {};
}

fn handleHTML(html: []const u8, writer: *std.Io.Writer) !void {
    try writer.writeAll(html);
}

test "md to html" {
    // std.testing.log_level = .debug;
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

test "generate index" {
    const gpa = std.testing.allocator;
    const index_template_src =
        \\<html>
        \\<h1>hello</h1>
        \\{{entry}}
        \\</html>
    ;
    const expected =
        \\<html>
        \\<h1>hello</h1>
        \\entry 1
        \\entry 2
        \\
        \\</html>
    ;

    const actual = try generateIndex(gpa, index_template_src, &.{ "entry 1", "entry 2" });
    defer gpa.free(actual);

    try std.testing.expectEqualStrings(expected, actual);
}
