const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const twig_types = @embedFile("twig.d.lua");

const starter_main_lua =
    \\local twig = require("twig")
    \\
    \\twig.static("/static", "static")
    \\
    \\twig.get("/", function()
    \\    return twig.render("templates/index.lsx", {
    \\        title = "Hello from Twig",
    \\        message = "Edit templates/index.lsx or main.lua and save to reload.",
    \\    })
    \\end, "home")
    \\
    \\twig.get("/api/hello", function(request)
    \\    return twig.json({
    \\        ok = true,
    \\        name = request.query.name or "world",
    \\    })
    \\end)
    \\
;

const starter_config_lua =
    \\return {
    \\    address = "127.0.0.1",
    \\    port = 8000,
    \\}
    \\
;

const starter_index_lsx =
    \\local props = ...
    \\
    \\return <><!DOCTYPE html>
    \\<html lang="en">
    \\<head>
    \\    <meta charset="utf-8" />
    \\    <meta name="viewport" content="width=device-width, initial-scale=1" />
    \\    <title>{ props.title }</title>
    \\    <link rel="stylesheet" href="/static/style.css" />
    \\</head>
    \\<body>
    \\    <main>
    \\        <h1>{ props.title }</h1>
    \\        <p>{ props.message }</p>
    \\        <p><a href="/api/hello?name=twig">Try the JSON API</a></p>
    \\    </main>
    \\</body>
    \\</html>
    \\</>
    \\
;

const starter_style_css =
    \\:root {
    \\    color-scheme: light dark;
    \\    font: 1rem/1.6 system-ui, sans-serif;
    \\}
    \\main {
    \\    max-width: 42rem;
    \\    margin: 4rem auto;
    \\    padding: 0 1.25rem;
    \\}
    \\
;

const starter_luarc =
    \\{
    \\  "runtime.version": "Lua 5.5",
    \\  "workspace.library": ["./types"]
    \\}
    \\
;

const FileSpec = struct {
    sub_path: []const u8,
    content: []const u8,
};

const starter_files = [_]FileSpec{
    .{ .sub_path = "main.lua", .content = starter_main_lua },
    .{ .sub_path = "config.lua", .content = starter_config_lua },
    .{ .sub_path = "templates/index.lsx", .content = starter_index_lsx },
    .{ .sub_path = "static/style.css", .content = starter_style_css },
    .{ .sub_path = ".luarc.json", .content = starter_luarc },
    .{ .sub_path = "types/twig.d.lua", .content = twig_types },
};

pub fn run(io: Io, gpa: Allocator, target_dir: []const u8) !void {
    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_writer.interface;

    try initSite(io, gpa, target_dir, out);
    try out.print("\nReady! Run:\n  twig --debug {s}\n", .{target_dir});
    try out.flush();
}

pub fn initSite(io: Io, gpa: Allocator, target_dir: []const u8, out: ?*Io.Writer) !void {
    if (!std.mem.eql(u8, target_dir, ".")) {
        Io.Dir.cwd().createDirPath(io, target_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }

    var dir = try Io.Dir.cwd().openDir(io, target_dir, .{});
    defer dir.close(io);

    inline for (.{ "templates", "static", "types" }) |sub| {
        dir.createDirPath(io, sub) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }

    for (starter_files) |spec| {
        const exists = if (dir.statFile(io, spec.sub_path, .{})) |_| true else |_| false;
        if (exists) {
            if (out) |w| try w.print("  skip   {s} (already exists)\n", .{spec.sub_path});
            continue;
        }
        try dir.writeFile(io, .{ .sub_path = spec.sub_path, .data = spec.content });
        if (out) |w| try w.print("  create {s}\n", .{spec.sub_path});
    }
    _ = gpa;
}

test "twig init scaffolds a new site without overwriting existing files" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const site_dir = try std.fs.path.join(gpa, &.{ std.testing.TmpDir.parent_dir_path, &tmp.sub_path, "mysites" });
    defer gpa.free(site_dir);

    try initSite(io, gpa, site_dir, null);

    var created = try Io.Dir.cwd().openDir(io, site_dir, .{});
    defer created.close(io);

    for (starter_files) |spec| {
        const st = try created.statFile(io, spec.sub_path, .{});
        try std.testing.expect(st.size > 0);
    }

    // Custom edit must not be overwritten by a second init run.
    try created.writeFile(io, .{ .sub_path = "main.lua", .data = "-- custom\n" });
    try initSite(io, gpa, site_dir, null);
    const data = try created.readFileAlloc(io, "main.lua", gpa, .limited(1024));
    defer gpa.free(data);
    try std.testing.expectEqualStrings("-- custom\n", data);
}
