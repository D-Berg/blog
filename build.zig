const std = @import("std");
const Build = std.Build;
const Options = Build.Step.Options;
const log = std.log.scoped(.build);
const manifest = @import("build.zig.zon");

const zalloc = @import("zalloc");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    var sem_ver = try std.SemanticVersion.parse(manifest.version);

    var code: u8 = 0;
    if (b.runAllowFail(&.{ "git", "rev-parse", "--short", "HEAD" }, &code, .ignore)) |git_hash| {
        if (std.mem.findScalar(u8, git_hash, '\n')) |idx| {
            sem_ver.build = git_hash[0..idx];
        } else {
            sem_ver.build = git_hash;
        }
    } else |_| {}

    const strip = b.option(bool, "strip", "strip binary of debug info") orelse false;
    const use_heap = b.option(bool, "heap", "use heap allocator") orelse true;
    const fba_size: usize = b.option(usize, "fba_size", "specify size for fba in MiB") orelse switch (use_heap) {
        false => 16, // no heap default to 4
        true => 0, // set to 0 when using heap
    };

    const build_options = b.addOptions();
    build_options.addOption(bool, "use_heap", use_heap);
    build_options.addOption(std.SemanticVersion, "version", sem_ver);
    build_options.addOption(usize, "fba_size", fba_size);

    const mod = makeModule(b, target, optimize, strip, build_options);
    const exe = b.addExecutable(.{
        .name = "blog",
        .root_module = mod,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);

    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const exe_unit_tests = b.addTest(.{ .root_module = mod });

    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_unit_tests.step);

    const install_tests_exe = b.addInstallArtifact(exe_unit_tests, .{});
    const install_tests = b.step("install-test", "install the test runner");

    install_tests.dependOn(&install_tests_exe.step);

    try makeDeployment(b, build_options);
}

fn makeModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: bool,
    build_options: *std.Build.Step.Options,
) *std.Build.Module {
    const zalloc_dep = b.dependency("zalloc", .{
        .optimize = optimize,
        .target = target,
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
        .unwind_tables = if (strip) .none else null,
        .omit_frame_pointer = if (strip) true else null,
    });
    exe_mod.addOptions("build_options", build_options);

    if (target.result.os.tag == .macos) {
        const core_services = b.addTranslateC(.{
            .link_libc = true,
            .optimize = optimize,
            .target = target,
            .root_source_file = b.path("include/fsevent.h"),
        });
        exe_mod.addImport("coreservices", core_services.createModule());
        exe_mod.linkFramework("coreservices", .{ .needed = true });
        exe_mod.linkFramework("corefoundation", .{ .needed = true });
    }

    const zlua_dep = b.dependency("zlua", .{
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("zlua", zlua_dep.module("zlua"));

    const etlua = b.dependency("etlua", .{});
    exe_mod.addAnonymousImport("etlua", .{
        .root_source_file = etlua.path("etlua.lua"),
    });

    const md4c_dep = b.dependency("md4c", .{});
    const md4c_h = b.addTranslateC(.{
        .root_source_file = b.path("include/c.h"),
        .target = target,
        .optimize = optimize,
    });
    md4c_h.addIncludePath(md4c_dep.path("src"));

    const md4c_mod = b.addModule("md4c", .{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    zalloc.infect(md4c_mod);

    md4c_mod.addCSourceFiles(.{
        .root = md4c_dep.path("src"),
        .files = &.{
            "md4c.c",
            "entity.c",
            "md4c-html.c",
        },
    });

    const md4c_lib = b.addLibrary(.{
        .name = "md4c",
        .root_module = md4c_mod,
        .linkage = .static,
    });

    // the executable from your call to b.addExecutable(...)
    exe_mod.linkLibrary(zalloc_dep.artifact("zalloc"));
    exe_mod.addImport("md4c", md4c_h.createModule());
    exe_mod.linkLibrary(md4c_lib);

    exe_mod.addImport("zalloc", zalloc_dep.module("zalloc"));
    return exe_mod;
}

fn makeDeployment(b: *std.Build, build_options: *std.Build.Step.Options) !void {
    // TODO: name executable to blog-<git-hash>
    // ans soft link it before restarting systemd
    const deploy = b.step("deploy", "deploy to server");
    const mod = makeModule(b, b.resolveTargetQuery(.{
        .os_tag = .linux,
        .cpu_arch = .x86_64,
        .abi = .musl,
    }), .ReleaseFast, true, build_options);

    const exe = b.addExecutable(.{
        .name = "blog",
        .root_module = mod,
    });

    const install_exe = b.addInstallArtifact(exe, .{ .dest_dir = .{
        .override = .{ .custom = "deployed" },
    } });

    const rsync = b.addSystemCommand(&.{"rsync"});
    rsync.addArgs(&.{
        "-zvhP",
        "-e",
        "'ssh'",
    });
    rsync.addArtifactArg(exe);
    rsync.addArg("orion@138.199.144.11:~/");

    const restart_blog = b.addSystemCommand(&.{
        "ssh", "orion@138.199.144.11",
        "-t",  "systemctl --user restart blog",
    });

    restart_blog.step.dependOn(&rsync.step);
    deploy.dependOn(&install_exe.step);
    deploy.dependOn(&restart_blog.step);
}
