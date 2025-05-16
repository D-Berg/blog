const std = @import("std");
const log = std.log.scoped(.@"server");
const httpz = @import("httpz");
const Allocator = std.mem.Allocator;

pub const std_options: std.Options = .{
    .log_level = .info,
};

const articles = @import("articles");

const EmbeddedAsset = struct {
    []const u8, // key
    []const u8, // value
};

const embeddedFilesMap = std.StaticStringMap([]const u8).initComptime(genMap());

fn genMap() [articles.body.len]EmbeddedAsset {
    var embassets: [articles.body.len]EmbeddedAsset = undefined;
    comptime var i = 0;
    inline for (articles.names, articles.body) |name, body| {
        embassets[i][0] = name;
        embassets[i][1] = body;
        i += 1;
    }
    return embassets;
}

const index_html = @embedFile("public/index.html");
const css = @embedFile("public/styles.css");

const builtin = @import("builtin");


const ADDRESS = "0.0.0.0";
const PORT = 6969;

var server_instance: ?*httpz.Server(void) = null;

pub fn main() !void {

    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const allocator = gpa.allocator();

    for (embeddedFilesMap.keys()) |key| {
        log.debug("key = {s}", .{key});
    }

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
    router.get("/styles.css", style, .{});
    router.get(":article", getArticle, .{});

    log.info("listening http://{s}:{d}/\n", .{ADDRESS, PORT});

    // Starts the server, this is blocking.
    server_instance = &server;
    try server.listen();


}

fn index(req: *httpz.Request, res: *httpz.Response) !void {
    const addr = req.conn.address;
    log.info("{} requested index", .{addr});
    logClient(req);
    res.body = index_html;
}

fn getArticle(req: *httpz.Request, res: *httpz.Response) !void {
    const addr = req.conn.address;
    if (req.param("article")) |name| {

        log.info("{} requested article {s}", .{addr, name});

    } else {

        log.err("{} requested no article", .{addr});
        res.status = 69;

    }
    logClient(req);
}

fn style(_: *httpz.Request, res: *httpz.Response) !void {
    res.content_type = .CSS;
    res.body = css;
}


/// Logs the client ip and port forwarded by caddy
fn logClient(req: *httpz.Request) void {

    if (req.header("x-forwarded-for")) |origin| {
        log.info("requested from: {s}", .{origin});
    }

}
