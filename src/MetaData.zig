const std = @import("std");
const Allocator = std.mem.Allocator;

const MetaData = @This();

title: []const u8 = "",
date: []const u8 = "",
tags: [][]const u8 = &.{},

pub fn deinit(self: *const MetaData, gpa: Allocator) void {
    gpa.free(self.title);
    gpa.free(self.date);
    for (self.tags) |tag| gpa.free(tag);
    gpa.free(self.tags);
}
