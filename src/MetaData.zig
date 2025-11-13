const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log;

const MetaData = @This();

title: []const u8 = "",
date: []const u8 = "",
tags: [][]const u8 = &.{},
preview: []const u8 = "",

pub fn deinit(self: *const MetaData, gpa: Allocator) void {
    gpa.free(self.title);
    gpa.free(self.date);
    gpa.free(self.preview);
    for (self.tags) |tag| gpa.free(tag);
    gpa.free(self.tags);
}

test "fromZon" {
    const zon_str =
        \\.{
        \\  .title = "title",
        \\  .date = "2025-11-12",
        \\}
    ;

    const gpa = std.testing.allocator;

    var diag = std.zon.parse.Diagnostics{};
    defer diag.deinit(gpa);

    var meta_data = std.zon.parse.fromSliceAlloc(MetaData, gpa, zon_str, &diag, .{}) catch |err| {
        std.debug.print("failed to create metadata from zon: {f}\n", .{diag});
        return err;
    };
    defer meta_data.deinit(gpa);

    try std.testing.expectEqualStrings("title", meta_data.title);
}
