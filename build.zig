const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "blog",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const httpz = b.dependency("httpz", .{
        .target = target,
        .optimize = optimize,
    });

    const options = b.addOptions();

    var article_names = std.ArrayList([]const u8).init(b.allocator);
    defer article_names.deinit();

    var article_contents = std.ArrayList([]const u8).init(b.allocator);
    defer article_contents.deinit();

    const parent_dir = "src/public/articles";
    var dir = try std.fs.cwd().openDir("src/public/articles", .{ .iterate = true });
    defer dir.close();

    var dir_iterator = dir.iterate();

    while (try dir_iterator.next()) |entry| {
        if (entry.kind != .file) continue;

        const path = entry.name;
        std.debug.print("adding article {s}\n", .{path});

        const file = try std.fs.cwd().openFile(b.pathJoin(&.{ parent_dir, path }), .{});
        defer file.close();

        const stat = try file.stat();
        const content = try file.readToEndAlloc(b.allocator, stat.size);
        defer b.allocator.free(content);

        const maybe_name_idx = std.mem.indexOfAny(u8, path, ".");

        if (maybe_name_idx) |idx| {

            const name = path[0..idx];

            try article_names.append(name);

            std.log.debug("{s}", .{content});
            try article_contents.append(b.dupe(content[0..]));
        }

    }

    options.addOption([]const []const u8, "names", article_names.items);
    options.addOption([]const []const u8, "body", article_contents.items);

    // the executable from your call to b.addExecutable(...)
    exe.root_module.addImport("httpz", httpz.module("httpz"));
    exe.root_module.addOptions("articles", options);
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
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_unit_tests.step);
}
