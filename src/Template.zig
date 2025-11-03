const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayListUnmanaged;

const Template = @This();

source: []const u8,

pub fn init(source: []const u8) Template {
    return .{ .source = source };
}

pub fn insert(self: *Template, gpa: Allocator, replacements: anytype) ![]const u8 {
    var arena_alloc: std.heap.ArenaAllocator = .init(gpa);
    defer arena_alloc.deinit();

    const arena = arena_alloc.allocator();

    var split_template = try self.split(arena);

    inline for (@typeInfo(@TypeOf(replacements)).@"struct".fields) |field| {
        const replacement = @field(replacements, field.name);
        const Replacement = @TypeOf(replacement);
        // @compileLog(@TypeOf(replacement));

        if (split_template.getPtr(field.name)) |place_holder| {
            if (Replacement == []u8 or Replacement == []const u8) {
                place_holder.* = try std.fmt.allocPrint(arena, "{s}", .{replacement});
            } else {
                place_holder.* = try std.fmt.allocPrint(arena, "{f}", .{replacement});
            }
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
