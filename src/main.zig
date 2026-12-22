const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const zalloc = @import("zalloc");
const server = @import("server.zig");
const lsp = @import("lsp.zig");
const site_init = @import("init.zig");

const log = std.log.scoped(.server);
const twig_types = @embedFile("twig.d.lua");

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .debug => .debug,
        else => .info,
    },
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;

    var args_it = try init.minimal.args.iterateAllocator(arena);
    defer args_it.deinit();
    _ = args_it.next();
    var path: ?[]const u8 = null;
    var options: server.ListenOptions = .{};
    var run_tests = false;
    var run_init = false;
    var parse_options = true;
    while (args_it.next()) |arg| {
        if (parse_options and std.mem.eql(u8, arg, "--")) {
            parse_options = false;
        } else if (parse_options and !run_init and path == null and std.mem.eql(u8, arg, "init")) {
            run_init = true;
        } else if (parse_options and std.mem.eql(u8, arg, "--debug")) {
            options.debug = true;
        } else if (parse_options and std.mem.eql(u8, arg, "--test")) {
            run_tests = true;
        } else if (parse_options and std.mem.eql(u8, arg, "--lsp")) {
            zalloc.allocator = gpa;
            zalloc.io = io;
            try lsp.run(io, gpa);
            return;
        } else if (parse_options and std.mem.eql(u8, arg, "--types")) {
            var stdout_buf: [4096]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
            const stdout = &stdout_writer.interface;
            try stdout.writeAll(twig_types);
            try stdout.flush();
            return;
        } else if (parse_options and (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v"))) {
            var stdout_buf: [64]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
            const stdout = &stdout_writer.interface;
            try stdout.print("{s}\n", .{build_options.version});
            try stdout.flush();
            return;
        } else if (parse_options and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) {
            std.debug.print("{s}\n", .{usage});
            return;
        } else if (path != null or (parse_options and std.mem.startsWith(u8, arg, "-"))) {
            log.err("Unexpected argument '{s}'. {s}", .{ arg, usage });
            return error.InvalidArgument;
        } else {
            path = arg;
        }
    }

    // set allocator for c libs
    zalloc.allocator = gpa;
    zalloc.io = io;

    if (run_init) return site_init.run(io, gpa, path orelse ".");
    if (run_tests) return server.runTests(io, gpa, arena, path orelse ".");
    log.info("version: {s}", .{build_options.version});
    try server.listen(io, gpa, arena, path orelse ".", options);
}

const usage = "Usage: twig [init [dir]] | [--debug] [--test] [--types] [--lsp] [--version] [site-directory]";

test "all" {
    std.testing.refAllDecls(@This());
    _ = @import("watch.zig");
    _ = @import("db.zig");
    _ = @import("lsp.zig");
    _ = @import("init.zig");
}
