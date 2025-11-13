const std = @import("std");
const util = @import("util.zig");
const Io = std.Io;
const log = std.log.scoped(.git);

pub fn clone(io: Io, repo: []const u8) !void {
    var arena_impl: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_impl.deinit();

    const arena = arena_impl.allocator();

    const out_dir = "public";
    var git = std.process.Child.init(&.{ "git", "clone", repo, out_dir }, arena);
    git.stdout_behavior = .Pipe;
    git.stdin_behavior = .Pipe;
    git.stderr_behavior = .Pipe;

    log.info("cloning {s} into {s}", .{ repo, out_dir });
    try git.spawn();

    const stderr = git.stderr.?;
    var read_buf: [4096]u8 = undefined;
    var reader = stderr.reader(io, &read_buf);

    const err = util.readAllocRemaining(&reader.interface, arena) catch "";

    switch (try git.wait()) {
        .Exited => |exit_code| {
            if (exit_code != 0) {
                log.err("git clone exited {d}: {s}", .{ exit_code, err });
                return error.BadExitCode;
            }
        },
        else => {
            return error.GitCloneFailed;
        },
    }
}

pub fn pull(io: Io) !void {
    var arena_impl: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_impl.deinit();

    const arena = arena_impl.allocator();
    var git = std.process.Child.init(&.{ "git", "pull", "origin", "main" }, arena);
    git.stdout_behavior = .Pipe;
    git.stdin_behavior = .Pipe;
    git.stderr_behavior = .Pipe;
    git.cwd = "public";

    log.info("pulling", .{});
    try git.spawn();

    const err = blk: {
        const stderr = git.stderr orelse break :blk "";
        var read_buf: [4096]u8 = undefined;
        var reader = stderr.reader(io, &read_buf);
        const err = util.readAllocRemaining(&reader.interface, arena) catch "";
        break :blk err;
    };

    switch (try git.wait()) {
        .Exited => |exit_code| {
            if (exit_code != 0) {
                log.err("git pull exited {d}: {s}", .{ exit_code, err });
                return error.BadExitCode;
            }
        },
        else => {
            return error.GitPullFailed;
        },
    }
}

test "git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    _ = try std.process.Child.run(.{
        .allocator = gpa,
        .argv = &.{ "rm", "-rf", "public" },
    });
    try clone(io, "https://github.com/D-Berg/zalloc.git");
    try pull(io);
}
