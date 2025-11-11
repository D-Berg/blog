const std = @import("std");
const server = @import("server.zig");
pub const Server = server.Server;
pub const Router = @import("Router.zig").Router;
pub const should_shutdown: *bool = &server.should_shutdown;

pub const Method = enum {
    GET,
    POST,
    unknown,
};

pub const Request = struct {
    url: Url,
    method: Method,
    headers: std.StringArrayHashMapUnmanaged([]const u8),
    params: std.StringArrayHashMapUnmanaged([]const u8),
};

const ContentType = enum {
    @"text/html; charset=utf-8",
    @"text/plain",
    @"text/css",
    @"text/javascript",
    @"image/x-icon",
};

pub const Response = struct {
    status: Status = .OK,
    content: []const u8 = &.{},
    content_type: ContentType = .@"text/html; charset=utf-8",

    pub fn format(
        self: @This(),
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {

        // header
        try writer.print("HTTP/1.1 {} {t}\r\n", .{
            @intFromEnum(self.status),
            self.status,
        });

        if (self.content.len > 0) {
            try writer.print("Content-Type: {t}\r\n", .{self.content_type});
            try writer.print("Content-Length: {d}\r\n", .{self.content.len});
        }

        try writer.print("\r\n", .{});

        if (self.content.len > 0) try writer.print("{s}", .{self.content});
    }
};

pub const Status = enum(u16) {
    OK = 200,
    @"Not Found" = 404,
};

pub const Url = struct {
    path: []const u8,
    query: []const u8,

    pub fn parse(txt: []const u8) Url {
        if (std.mem.indexOf(u8, txt, "?")) |query_idx| {
            return .{ .path = txt[0..query_idx], .query = txt[query_idx + 1 ..] };
        }
        return .{ .path = txt[0..], .query = txt[txt.len..] };
    }

    pub fn format(
        self: @This(),
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try writer.print("{s}", .{self.path});
        if (self.query.len > 0) {
            try writer.print("?{s}", .{self.query});
        }
    }
};

test Url {
    const str = "/";
    const url: Url = .parse(str);
    try std.testing.expectEqualStrings("/", url.path);
    try std.testing.expectEqualStrings("", url.query);
}

test "all" {
    std.testing.refAllDeclsRecursive(@This());
}
