const std = @import("std");
const builtin = @import("builtin");
const log = std.log.scoped(.server);
const httpz = @import("httpz");
const Allocator = std.mem.Allocator;
const md4c = @import("md4c");

const NOT_FOUND =
    \\<!DOCTYPE html>
    \\<html lang="en">
    \\    <head>
    \\        <meta charset="UTF-8">
    \\        <meta name="viewport" content="width=device-width, initial-scale=1">
    \\        <title>404!!!!!!!!!!!!!!!!!!!!</title>
    \\    </head>
    \\    <body>
    \\    
    \\
    \\        <h1>YOU DID SOMETHING STUPID</h1>
    \\    </body>
    \\</html>
;

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .Debug => .debug,
        else => .info,
    },
};

const ADDRESS = "0.0.0.0";
const PORT = 6969;

var server_instance: ?*httpz.Server(void) = null;

var cache: std.StringArrayHashMap(Article) = .empty;

const Article = struct {};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const allocator = gpa.allocator();

    // We pass a "void" handler. This is the simplest, but limits what we can do
    // The last parameter is an instance of our handler. Since we have
    // a void handler, we pass a void value: i.e. {}.
    var server = try httpz.Server(void).init(allocator, .{
        .address = ADDRESS,
        .port = PORT,
        .workers = .{ .count = 8 },
    }, {});
    defer server.deinit();

    // ensures a clean shutdown, finishing off any existing requests
    // see 09_shutdown.zig for how to to break server.listen with an interrupt
    defer server.stop();

    var router = try server.router(.{});

    // Register routes. The last parameter is a Route Config. For these basic
    // examples, we aren't using it.
    // Other support methods: post, put, delete, head, trace, options and all
    router.get("/", index, .{});
    router.get("/style.css", style, .{});
    router.get("/favicon.ico", favicon, .{});
    router.get("articles/:article", getArticle, .{});

    log.info("listening http://{s}:{d}/\n", .{ ADDRESS, PORT });

    // Starts the server, this is blocking.
    server_instance = &server;
    try server.listen();
}

fn index(req: *httpz.Request, res: *httpz.Response) !void {
    logClient(req);

    var public_dir = try std.fs.cwd().openDir("public", .{});
    defer public_dir.close();

    const index_html = try public_dir.openFile("index.html", .{ .mode = .read_only });
    defer index_html.close();

    res.body = try index_html.readToEndAlloc(res.arena, 1024 * 1024);
}

fn style(_: *httpz.Request, res: *httpz.Response) !void {
    // logClient(req);
    res.content_type = .CSS;

    var public_dir = try std.fs.cwd().openDir("public", .{});
    defer public_dir.close();

    const style_css = try public_dir.openFile("style.css", .{ .mode = .read_only });
    defer style_css.close();

    res.body = try style_css.readToEndAlloc(res.arena, 1024 * 1024);
}

fn favicon(_: *httpz.Request, res: *httpz.Response) !void {
    // logClient(req);
    res.content_type = .ICO;

    var public_dir = try std.fs.cwd().openDir("public", .{});
    defer public_dir.close();

    const favicon_ico = try public_dir.openFile("favicon.ico", .{ .mode = .read_only });
    defer favicon_ico.close();

    res.body = try favicon_ico.readToEndAlloc(res.arena, 1024 * 1024);
}

fn getArticle(req: *httpz.Request, res: *httpz.Response) !void {
    logClient(req);

    if (req.param("article")) |name| {
        const arena = res.arena;

        const path = try std.fmt.allocPrint(arena, "{s}.html", .{name});

        var public_dir = try std.fs.cwd().openDir("public", .{});
        defer public_dir.close();

        var articles = try public_dir.openDir("articles", .{ .access_sub_paths = true });
        defer articles.close();

        if (articles.openFile(path, .{ .mode = .read_only })) |file| {
            defer file.close();

            const content = try file.readToEndAlloc(arena, 1024 * 1024);

            res.body = content;

            log.info("found file: {s}", .{path});
        } else |err| {
            log.err("404: {s}, file: {s}", .{ @errorName(err), path });
            res.body = NOT_FOUND;
            res.status = 404;
        }
    }
}

/// Logs the client ip and port forwarded by caddy
fn logClient(req: *httpz.Request) void {
    var buffer: [50]u8 = undefined;
    const origin = origin: {
        if (req.header("x-forwarded-for")) |caddy_origin| {
            break :origin caddy_origin;
        } else {
            if (std.fmt.bufPrint(&buffer, "{}", .{req.address})) |addr| {
                break :origin addr;
            } else |_| {
                break :origin "error: couldnt get address";
            }
        }
    };

    log.info("requested from: {s}", .{origin});
}
