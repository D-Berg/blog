const std = @import("std");
const log = std.log.scoped(.build);
const manifest = @import("build.zig.zon");

const zalloc = @import("zalloc");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const version = getVersion(b) catch |err| {
        std.debug.panic("Failed to get version: error: {t}", .{err});
    };

    const strip = b.option(bool, "strip", "strip binary of debug info") orelse false;
    const use_heap = b.option(bool, "heap", "use heap allocator") orelse true;
    const fba_size: usize = b.option(usize, "fba_size", "specify size for fba in MiB") orelse switch (use_heap) {
        false => 16, // no heap default to 4
        true => 0, // set to 0 when using heap
    };

    const build_options = b.addOptions();
    build_options.addOption(bool, "use_heap", use_heap);
    build_options.addOption([]const u8, "version", version);
    build_options.addOption(usize, "fba_size", fba_size);

    const mod = makeModule(b, target, optimize, strip, build_options);
    const exe = b.addExecutable(.{
        .name = @tagName(manifest.name),
        .root_module = mod,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);

    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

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
    optimize: std.lang.Optimize,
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

    const zlua_dep = b.dependency("zlua", .{
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("zlua", zlua_dep.module("zlua"));

    const etlua = b.dependency("etlua", .{});
    exe_mod.addAnonymousImport("etlua", .{
        .root_source_file = etlua.path("etlua.lua"),
    });
    exe_mod.addAnonymousImport("twig.d.lua", .{
        .root_source_file = b.path("types/twig.d.lua"),
    });

    const md4c_dep = b.dependency("md4c", .{});
    const md4c_h = b.addTranslateC(.{
        .root_source_file = b.path("include/c.h"),
        .target = target,
        .optimize = optimize,
    });
    md4c_h.addIncludePath(md4c_dep.path("src"));

    const md4c_mod = b.createModule(.{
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

    const sqlite3_dep = b.dependency("sqlite3", .{});
    const sqlite3_h = b.addTranslateC(.{
        .root_source_file = sqlite3_dep.path("sqlite3.h"),
        .target = target,
        .optimize = optimize,
    });
    const sqlite3_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sqlite3_mod.addCSourceFile(.{
        .file = sqlite3_dep.path("sqlite3.c"),
        .flags = &.{
            "-DSQLITE_THREADSAFE=1",
            "-DSQLITE_DQS=0",
            "-DSQLITE_ENABLE_FTS5",
            "-DSQLITE_ENABLE_JSON1",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_DEFAULT_FOREIGN_KEYS=1",
            "-DSQLITE_USE_URI=1",
            "-Wno-implicit-fallthrough",
        },
    });
    const sqlite3_lib = b.addLibrary(.{
        .name = "sqlite3",
        .root_module = sqlite3_mod,
        .linkage = .static,
    });

    exe_mod.linkLibrary(zalloc_dep.artifact("zalloc"));
    exe_mod.addImport("md4c", md4c_h.createModule());
    exe_mod.linkLibrary(md4c_lib);
    exe_mod.addImport("sqlite3", sqlite3_h.createModule());
    exe_mod.linkLibrary(sqlite3_lib);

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
    }), .fast, true, build_options);

    const exe = b.addExecutable(.{
        .name = @tagName(manifest.name),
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

// https://codeberg.org/ziglang/zig/src/branch/master/build.zig
fn getVersion(b: *std.Build) ![]const u8 {
    const version = manifest.version;
    // VCS tags and refs can change independently of the build files.
    b.graph.poisonCache();
    const repo_root = try b.root.joinString(b.allocator, ".");

    if (try getJjVersion(b, repo_root, version)) |jj_version| {
        return jj_version;
    }

    return try getGitVersion(b, repo_root, version);
}

fn getJjVersion(b: *std.Build, repo_root: []const u8, version: []const u8) !?[]const u8 {
    const target_rev = "latest(coalesce(@ ~ empty(), @-, @))";
    const commit_untrimmed = switch (b.runFallible(
        &.{ "jj", "-R", ".", "--no-pager", "--ignore-working-copy", "log", "-r", target_rev, "--no-graph", "-T", "commit_id.short(8)" },
        .{ .cwd = .{ .path = repo_root }, .stderr_behavior = .ignore },
    )) {
        .success => |output| output,
        else => return null,
    };

    const commit_id = std.mem.trim(u8, commit_untrimmed, " \n\r");
    if (commit_id.len == 0) return null;

    const tag_rev = "latest(ancestors(" ++ target_rev ++ ") & tags(glob:\"*.*.*\"))";
    const tags_untrimmed = switch (b.runFallible(
        &.{ "jj", "-R", ".", "--no-pager", "--ignore-working-copy", "log", "-r", tag_rev, "--no-graph", "-T", "tags.map(|t| t.name()).join(\"\\n\")" },
        .{ .cwd = .{ .path = repo_root }, .stderr_behavior = .ignore },
    )) {
        .success => |output| output,
        else => "",
    };

    var tagged_ancestor: ?[]const u8 = null;
    var ancestor_ver: std.SemanticVersion = undefined;
    var tag_lines = std.mem.tokenizeAny(u8, tags_untrimmed, " \n\r");
    while (tag_lines.next()) |candidate| {
        if (std.SemanticVersion.parse(candidate)) |parsed| {
            tagged_ancestor = candidate;
            ancestor_ver = parsed;
            break;
        } else |_| {}
    }

    const height_rev = if (tagged_ancestor != null)
        tag_rev ++ ".." ++ target_rev
    else
        "root().." ++ target_rev;
    const height_output = switch (b.runFallible(
        &.{ "jj", "-R", ".", "--no-pager", "--ignore-working-copy", "log", "-r", height_rev, "--no-graph", "-T", "\"x\\n\"" },
        .{ .cwd = .{ .path = repo_root }, .stderr_behavior = .ignore },
    )) {
        .success => |output| output,
        else => return b.fmt("{s}-dev+{s}", .{ version, commit_id }),
    };

    const commit_height = std.mem.count(u8, height_output, "\n");
    if (tagged_ancestor) |ancestor_tag| {
        if (commit_height == 0) {
            if (!std.mem.eql(u8, ancestor_tag, version)) {
                std.debug.panic(
                    "twig version '{s}' does not match tag '{s}'\n",
                    .{ version, ancestor_tag },
                );
            }
            return version;
        }

        const sem_ver = try std.SemanticVersion.parse(version);
        if (sem_ver.order(ancestor_ver) == .lt) {
            std.debug.panic(
                "version '{f}' must be greater or equal to tagged ancestor '{f}'\n",
                .{ sem_ver, ancestor_ver },
            );
        }
    }

    return b.fmt("{s}-dev.{d}+{s}", .{ version, commit_height, commit_id });
}

fn getGitVersion(b: *std.Build, repo_root: []const u8, version: []const u8) ![]const u8 {
    const git_describe_untrimmed = switch (b.runFallible(
        &.{ "git", "--git-dir", ".git", "describe", "--match", "*.*.*", "--tags", "--abbrev=8" },
        .{ .cwd = .{ .path = repo_root }, .stderr_behavior = .ignore },
    )) {
        .success => |output| output,
        else => {
            const hash_untrimmed = switch (b.runFallible(
                &.{ "git", "--git-dir", ".git", "rev-parse", "--short=8", "HEAD" },
                .{ .cwd = .{ .path = repo_root }, .stderr_behavior = .ignore },
            )) {
                .success => |output| output,
                else => return version,
            };
            const hash = std.mem.trim(u8, hash_untrimmed, " \n\r");
            if (hash.len == 0) return version;
            const count_untrimmed = switch (b.runFallible(
                &.{ "git", "--git-dir", ".git", "rev-list", "--count", "HEAD" },
                .{ .cwd = .{ .path = repo_root }, .stderr_behavior = .ignore },
            )) {
                .success => |output| output,
                else => return b.fmt("{s}-dev+{s}", .{ version, hash }),
            };
            const count = std.mem.trim(u8, count_untrimmed, " \n\r");
            if (count.len == 0) return b.fmt("{s}-dev+{s}", .{ version, hash });
            return b.fmt("{s}-dev.{s}+{s}", .{ version, count, hash });
        },
    };

    const git_describe = std.mem.trim(u8, git_describe_untrimmed, " \n\r");
    switch (std.mem.count(u8, git_describe, "-")) {
        0 => {
            // Tagged release version (e.g. 0.10.0).
            if (!std.mem.eql(u8, git_describe, version)) {
                std.debug.panic(
                    "twig version '{s}' does not match Git tag '{s}'\n",
                    .{ version, git_describe },
                );
            }
            return version;
        },
        2 => {
            // Untagged development build (e.g. 0.10.0-dev.2025+ecf0050a).
            var it = std.mem.splitScalar(u8, git_describe, '-');
            const tagged_ancestor = it.first();
            const commit_height = it.next().?;
            const commit_id = it.next().?;

            const ancestor_ver = try std.SemanticVersion.parse(tagged_ancestor);
            const sem_ver = try std.SemanticVersion.parse(version);
            if (sem_ver.order(ancestor_ver) == .lt) {
                std.debug.panic(
                    "version '{f}' must be greater or equal to tagged ancestor '{f}'\n",
                    .{ sem_ver, ancestor_ver },
                );
            }

            // Check that the commit hash is prefixed with a 'g' (a Git convention).
            if (commit_id.len < 1 or commit_id[0] != 'g') {
                log.err("Unexpected `git describe` output: {s}\n", .{git_describe});
                return version;
            }

            // The version is reformatted in accordance with the https://semver.org specification.
            return b.fmt("{s}-dev.{s}+{s}", .{ version, commit_height, commit_id[1..] });
        },
        else => {
            log.err("Unexpected `git describe` output: {s}\n", .{git_describe});
            return version;
        },
    }
}
