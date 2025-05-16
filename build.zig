const std = @import("std");
const Build = std.Build;
const Options = Build.Step.Options;
const log = std.log.scoped(.@"build");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const strip = b.option(bool, "strip", "strip binary of debug info") orelse false;

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = false,
    });

    const exe = b.addExecutable(.{
        .name = "blog",
        .root_module = exe_mod
    });

    const httpz = b.dependency("httpz", .{
        .target = target,
        .optimize = optimize,
    });

    const options = b.addOptions();

    try embedDirectory(b, options, "src/public/articles");

    // the executable from your call to b.addExecutable(...)
    exe_mod.addImport("httpz", httpz.module("httpz"));
    exe_mod.addOptions("articles", options);
    exe.step.dependOn(&options.step);

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);

    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);


    const exe_unit_tests = b.addTest(.{
        .root_module = exe_mod
    });

    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_unit_tests.step);
}

fn embedDirectory(b: *Build, options: *Options, dir_name: []const u8) !void {

    // keys
    var article_names = std.ArrayList([]const u8).init(b.allocator);
    defer article_names.deinit();

    // values
    var article_contents = std.ArrayList([]const u8).init(b.allocator);
    defer article_contents.deinit();

    var dir = try std.fs.cwd().openDir(dir_name, .{ .iterate = true });
    defer dir.close();

    var dir_iterator = dir.iterate();

    while (try dir_iterator.next()) |entry| {
        if (entry.kind != .file) continue;

        const path = entry.name;

        const file = try std.fs.cwd().openFile(b.pathJoin(&.{ dir_name, path }), .{});
        defer file.close();

        const stat = try file.stat();
        const content = try file.readToEndAlloc(b.allocator, stat.size);
        defer b.allocator.free(content);

        const maybe_name_idx = std.mem.indexOfAny(u8, path, ".");

        if (maybe_name_idx) |idx| {

            const name = path[0..idx];

            log.info("adding article: {s}", .{name});
            try article_names.append(name);

            // log.info("{s}", .{content});
            try article_contents.append(b.dupe(content[0..]));
        }

    }

    options.addOption([]const []const u8, "names", article_names.items);
    options.addOption([]const []const u8, "body", article_contents.items);

}
