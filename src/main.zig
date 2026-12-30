const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const zalloc = @import("zalloc");
const server = @import("server.zig");
const lsp = @import("lsp.zig");
const site_init = @import("init.zig");
const diagnostic = @import("diagnostic.zig");

const log = std.log.scoped(.server);
const twig_types = @embedFile("twig.d.lua");

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .debug => .debug,
        else => .info,
    },
};

const Command = union(enum) {
    serve: struct {
        path: []const u8 = ".",
        options: server.ListenOptions = .{},
    },
    init: struct {
        path: []const u8 = ".",
    },
    @"test": struct {
        path: []const u8 = ".",
    },
    lsp,
    types,
    version,
    help,
};

const BoolFlag = struct {
    name: []const u8,
    enabled: bool,
};

fn parseBoolFlag(arg: []const u8) ?BoolFlag {
    if (std.mem.startsWith(u8, arg, "--") and arg.len > 2) {
        return .{ .name = arg[2..], .enabled = true };
    }
    if (std.mem.startsWith(u8, arg, "-/") and arg.len > 2) {
        return .{ .name = arg[2..], .enabled = false };
    }
    return null;
}

const ParseError = error{
    InvalidArgument,
};

fn parseArgs(args: []const []const u8, bad_arg: *?[]const u8) ParseError!Command {
    if (args.len == 0) return .{ .serve = .{} };

    var index: usize = 0;
    const first = args[0];

    if (std.mem.eql(u8, first, "help") or std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h")) {
        if (args.len > 1) {
            bad_arg.* = args[1];
            return error.InvalidArgument;
        }
        return .help;
    }
    if (std.mem.eql(u8, first, "version")) {
        if (args.len > 1) {
            bad_arg.* = args[1];
            return error.InvalidArgument;
        }
        return .version;
    }
    if (std.mem.eql(u8, first, "types")) {
        if (args.len > 1) {
            bad_arg.* = args[1];
            return error.InvalidArgument;
        }
        return .types;
    }
    if (std.mem.eql(u8, first, "lsp")) {
        if (args.len > 1) {
            bad_arg.* = args[1];
            return error.InvalidArgument;
        }
        return .lsp;
    }
    if (std.mem.eql(u8, first, "init")) {
        const path = try parseSinglePath(args[1..], bad_arg);
        return .{ .init = .{ .path = path orelse "." } };
    }
    if (std.mem.eql(u8, first, "test")) {
        const path = try parseSinglePath(args[1..], bad_arg);
        return .{ .@"test" = .{ .path = path orelse "." } };
    }
    if (std.mem.eql(u8, first, "serve")) {
        index = 1;
    }

    var path: ?[]const u8 = null;
    var options: server.ListenOptions = .{};
    var parse_flags = true;
    for (args[index..]) |arg| {
        if (parse_flags and std.mem.eql(u8, arg, "--")) {
            parse_flags = false;
            continue;
        }
        if (parse_flags and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) {
            return .help;
        }
        if (parse_flags) {
            if (parseBoolFlag(arg)) |flag| {
                if (std.mem.eql(u8, flag.name, "debug")) {
                    options.debug = flag.enabled;
                    continue;
                }
                bad_arg.* = arg;
                return error.InvalidArgument;
            }
            if (std.mem.startsWith(u8, arg, "-")) {
                bad_arg.* = arg;
                return error.InvalidArgument;
            }
        }
        if (path != null) {
            bad_arg.* = arg;
            return error.InvalidArgument;
        }
        path = arg;
    }
    return .{ .serve = .{ .path = path orelse ".", .options = options } };
}

fn parseSinglePath(args: []const []const u8, bad_arg: *?[]const u8) ParseError!?[]const u8 {
    var path: ?[]const u8 = null;
    var parse_flags = true;
    for (args) |arg| {
        if (parse_flags and std.mem.eql(u8, arg, "--")) {
            parse_flags = false;
            continue;
        }
        if (parse_flags and std.mem.startsWith(u8, arg, "-")) {
            bad_arg.* = arg;
            return error.InvalidArgument;
        }
        if (path != null) {
            bad_arg.* = arg;
            return error.InvalidArgument;
        }
        path = arg;
    }
    return path;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;

    var args_list: std.ArrayList([]const u8) = .empty;
    var args_it = try init.minimal.args.iterateAllocator(arena);
    defer args_it.deinit();
    _ = args_it.next(); // program name
    while (args_it.next()) |arg| try args_list.append(arena, arg);

    var bad_arg: ?[]const u8 = null;
    const cmd = parseArgs(args_list.items, &bad_arg) catch |err| {
        var msg_buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "unexpected argument `{s}`", .{bad_arg orelse ""}) catch "unexpected argument";
        diagnostic.report(gpa, msg, .{ .level = .err, .note = "run `twig help` for usage" });
        return err;
    };

    // set allocator for c libs
    zalloc.allocator = gpa;
    zalloc.io = io;

    switch (cmd) {
        .help => {
            var stdout_buf: [1024]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
            const stdout = &stdout_writer.interface;
            try stdout.writeAll(usage);
            try stdout.flush();
        },
        .version => {
            var stdout_buf: [64]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
            const stdout = &stdout_writer.interface;
            try stdout.print("{s}\n", .{build_options.version});
            try stdout.flush();
        },
        .types => {
            var stdout_buf: [4096]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
            const stdout = &stdout_writer.interface;
            try stdout.writeAll(twig_types);
            try stdout.flush();
        },
        .lsp => try lsp.run(io, gpa),
        .init => |cfg| try site_init.run(io, gpa, cfg.path),
        .@"test" => |cfg| try server.runTests(io, gpa, arena, cfg.path),
        .serve => |cfg| {
            log.info("version: {s}", .{build_options.version});
            try server.listen(io, gpa, arena, cfg.path, cfg.options);
        },
    }
}

const usage =
    \\Usage: twig [command] [flags] [site-directory]
    \\
    \\Commands:
    \\  serve [dir]   Start the server (default command)
    \\  init [dir]    Scaffold a new site directory
    \\  test [dir]    Run the site's test.lua suite
    \\  types         Print embedded twig.d.lua type definitions
    \\  lsp           Start the LSX language server over stdio
    \\  version       Print the Twig version
    \\  help          Show this help text
    \\
    \\Flags (--flag to enable, -/flag to disable):
    \\  --debug, -/debug   Enable or disable debug mode (live reload, diagnostics, route & request logs)
    \\
;

test "CLI subcommands and --flag / -/flag toggles" {
    var bad: ?[]const u8 = null;

    const default_cmd = try parseArgs(&.{}, &bad);
    try std.testing.expectEqualStrings(".", default_cmd.serve.path);
    try std.testing.expect(!default_cmd.serve.options.debug);

    const serve_on = try parseArgs(&.{ "serve", "--debug", "my-site" }, &bad);
    try std.testing.expectEqualStrings("my-site", serve_on.serve.path);
    try std.testing.expect(serve_on.serve.options.debug);

    const serve_toggled_off = try parseArgs(&.{ "--debug", "-/debug", "my-site" }, &bad);
    try std.testing.expectEqualStrings("my-site", serve_toggled_off.serve.path);
    try std.testing.expect(!serve_toggled_off.serve.options.debug);

    const serve_toggled_on = try parseArgs(&.{ "-/debug", "--debug" }, &bad);
    try std.testing.expectEqualStrings(".", serve_toggled_on.serve.path);
    try std.testing.expect(serve_toggled_on.serve.options.debug);

    const test_cmd = try parseArgs(&.{ "test", "examples/common-kiln" }, &bad);
    try std.testing.expectEqualStrings("examples/common-kiln", test_cmd.@"test".path);

    const init_cmd = try parseArgs(&.{ "init", "blog" }, &bad);
    try std.testing.expectEqualStrings("blog", init_cmd.init.path);

    try std.testing.expectEqual(Command.lsp, try parseArgs(&.{"lsp"}, &bad));
    try std.testing.expectEqual(Command.types, try parseArgs(&.{"types"}, &bad));
    try std.testing.expectEqual(Command.version, try parseArgs(&.{"version"}, &bad));
    try std.testing.expectEqual(Command.help, try parseArgs(&.{"help"}, &bad));

    // `--` lets a site directory share a subcommand name.
    const literal_dir = try parseArgs(&.{ "--", "test" }, &bad);
    try std.testing.expectEqualStrings("test", literal_dir.serve.path);

    // Old flag forms and unknown flags are rejected.
    try std.testing.expectError(error.InvalidArgument, parseArgs(&.{"--test"}, &bad));
    try std.testing.expectError(error.InvalidArgument, parseArgs(&.{"--watch"}, &bad));
    try std.testing.expectError(error.InvalidArgument, parseArgs(&.{"-/unknown"}, &bad));
    try std.testing.expectError(error.InvalidArgument, parseArgs(&.{ "types", "extra" }, &bad));
}

test "all" {
    std.testing.refAllDecls(@This());
    _ = @import("watch.zig");
    _ = @import("db.zig");
    _ = @import("lsp.zig");
    _ = @import("init.zig");
    _ = @import("stdlib.zig");
    _ = @import("diagnostic.zig");
    _ = @import("error_page.zig");
}
