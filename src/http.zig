const std = @import("std");
const server = @import("server.zig");
pub const Server = server.Server;
const router = @import("router.zig");
pub const Router = router.Router;

pub const Request = struct {
    arena: std.mem.Allocator,
    http_req: std.http.Server.Request,
    params: *const router.Params,
};
