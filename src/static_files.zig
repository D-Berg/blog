const std = @import("std");
const Io = std.Io;
const http = @import("http.zig");
const Request = http.Request;
const lsx = @import("lsx.zig");
const ServerRequest = std.http.Server.Request;
const Status = std.http.Status;
const unix = @import("connections.zig").unix;

const max_static_gzip_size = 256 * 1024;

// Leave error responses to the caller so the site can supply a custom page.
pub fn respond(
    io: Io,
    arena: std.mem.Allocator,
    flate_buf: ?[]u8,
    site: []const u8,
    directory: []const u8,
    relative: []const u8,
    req: *ServerRequest,
    request: Request,
) !Status {
    const root = try std.fs.path.join(arena, &.{ site, directory });
    const file = open(io, arena, root, relative) catch |err| switch (@as(anyerror, err)) {
        error.Canceled, error.OutOfMemory => return err,
        error.FileNotFound, error.NotDir, error.IsDir, error.SymLinkLoop, error.AccessDenied, error.InvalidPath => return .not_found,
        else => {
            std.log.scoped(.server).warn("Could not open static file {s}: {t}", .{ relative, err });
            return .internal_server_error;
        },
    };
    defer file.close(io);

    const stat = try file.stat(io);
    if (stat.kind != .file) return .not_found;

    var read_buf: [8192]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    // Determine static MIME type strictly by file extension (never sniff unknown
    // static files into text/html or image/svg+xml) and disable browser sniffing.
    const content_type = lsx.detectContentType(request.path, "");

    const should_gzip = flate_buf != null and
        request.method != .HEAD and
        stat.size >= http.min_gzip_size and
        stat.size <= max_static_gzip_size and
        http.isCompressibleContentType(content_type) and
        http.acceptsGzip(request.getHeader("accept-encoding"));

    var etag_buf: [164]u8 = undefined;
    const etag = try std.fmt.bufPrint(&etag_buf, "W/\"{x}-{x}-{x}-{x}{s}\"", .{
        stat.inode, stat.size, stat.mtime.nanoseconds, stat.ctime.nanoseconds,
        if (should_gzip) "-gz" else "",
    });
    if (request.getHeader("if-none-match")) |inm| {
        if (matchesEtag(inm, etag)) {
            try req.respond("", .{
                .status = .not_modified,
                .transfer_encoding = .none,
                .extra_headers = &.{
                    .{ .name = "ETag", .value = etag },
                    .{ .name = "Vary", .value = "Accept-Encoding" },
                    .{ .name = "X-Content-Type-Options", .value = "nosniff" },
                },
            });
            return .not_modified;
        }
    }

    if (should_gzip) {
        const raw = try arena.alloc(u8, @intCast(stat.size));
        file_reader.interface.readSliceAll(raw) catch return .internal_server_error;
        if (http.gzipCompress(arena, flate_buf.?, raw, .fastest)) |compressed| {
            if (compressed.len < raw.len) {
                try req.respond(compressed, .{
                    .status = .ok,
                    .extra_headers = &.{
                        .{ .name = "Content-Type", .value = content_type },
                        .{ .name = "Content-Encoding", .value = "gzip" },
                        .{ .name = "Vary", .value = "Accept-Encoding" },
                        .{ .name = "ETag", .value = etag },
                        .{ .name = "X-Content-Type-Options", .value = "nosniff" },
                    },
                });
                return .ok;
            }
        } else |_| {}
        try req.respond(raw, .{
            .status = .ok,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = content_type },
                .{ .name = "Vary", .value = "Accept-Encoding" },
                .{ .name = "ETag", .value = etag },
                .{ .name = "X-Content-Type-Options", .value = "nosniff" },
            },
        });
        return .ok;
    }

    var body_buf: [4096]u8 = undefined;
    var body = try req.respondStreaming(&body_buf, .{
        .content_length = stat.size,
        .respond_options = .{ .extra_headers = &.{
            .{ .name = "Content-Type", .value = content_type },
            .{ .name = "Vary", .value = "Accept-Encoding" },
            .{ .name = "ETag", .value = etag },
            .{ .name = "X-Content-Type-Options", .value = "nosniff" },
        } },
    });
    if (body.isEliding()) {
        // HEAD sends the representation length in the headers without writing a body.
        try body.flush();
    } else {
        try file_reader.interface.streamExact64(&body.writer, stat.size);
        try body.end();
    }
    return .ok;
}

fn open(io: Io, arena: std.mem.Allocator, root: []const u8, relative: []const u8) !Io.File {
    var parts = std.mem.tokenizeScalar(u8, relative, '/');
    var part = parts.next() orelse return error.InvalidPath;

    // Keep an open directory handle at every step. A concurrent rename or
    // symlink replacement cannot redirect a subsequent open outside this root.
    var dir = try Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    while (true) {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or
            std.mem.indexOfAny(u8, part, if (unix) "\\\x00" else "\\\x00:") != null)
            return error.InvalidPath;

        if (parts.next()) |next| {
            const child = try dir.openDir(io, part, .{ .follow_symlinks = false });
            if (!unix) {
                errdefer child.close(io);
                if ((try child.stat(io)).kind != .directory) return error.InvalidPath;
            }
            dir.close(io);
            dir = child;
            part = next;
        } else {
            if (!unix) return dir.openFile(io, part, .{ .follow_symlinks = false, .allow_directory = false });
            // Opening a FIFO must not block a request worker.
            const name = try arena.dupeSentinel(u8, part, 0);
            const flags: std.posix.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true };
            while (true) {
                try io.checkCancel();
                const fd = std.c.openat(dir.handle, name.ptr, flags);
                switch (std.posix.errno(fd)) {
                    .SUCCESS => return .{ .handle = fd, .flags = .{ .nonblocking = false } },
                    .INTR => continue,
                    .NOENT => return error.FileNotFound,
                    .NOTDIR => return error.NotDir,
                    .LOOP => return error.SymLinkLoop,
                    .ACCES, .PERM => return error.AccessDenied,
                    else => return error.StaticOpenFailed,
                }
            }
        }
    }
}

fn matchesEtag(value: []const u8, etag: []const u8) bool {
    if (std.mem.eql(u8, std.mem.trim(u8, value, " \t"), "*")) return true;
    var tags = std.mem.splitScalar(u8, value, ',');
    while (tags.next()) |tag| {
        const trimmed = std.mem.trim(u8, tag, " \t");
        const tag_value = if (std.mem.startsWith(u8, trimmed, "W/")) trimmed[2..] else trimmed;
        if (std.mem.eql(u8, tag_value, etag[2..])) return true;
    }
    return false;
}

test "static HEAD sends the file length and no body" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "style.css", .data = "abc" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path);

    var input: Io.Reader = .fixed("HEAD /style.css HTTP/1.1\r\nHost: local\r\n\r\n");
    var buffer: [1024]u8 = undefined;
    var output: Io.Writer = .fixed(&buffer);
    var server = std.http.Server.init(&input, &output);
    var req = try server.receiveHead();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const status = try respond(io, arena.allocator(), null, path[0..path_len], "", "style.css", &req, .{
        .method = .HEAD,
        .path = "/style.css",
        .raw_query = "",
        .headers = &.{},
        .content_type = "",
        .body = "",
    });
    try std.testing.expectEqual(Status.ok, status);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "\r\ncontent-length: 3\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, output.buffered(), "\r\n\r\n"));
}

test "static GET compresses compressible files when Accept-Encoding includes gzip" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const css_chunk = "body { color: #112233; margin: 0; padding: 0; }\n";
    var css_buf: [css_chunk.len * 32]u8 = undefined;
    for (0..32) |i| @memcpy(css_buf[i * css_chunk.len ..][0..css_chunk.len], css_chunk);
    const css = css_buf[0..];
    try tmp.dir.writeFile(io, .{ .sub_path = "app.css", .data = css });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path);

    const flate_buf = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(flate_buf);

    const raw_req = "GET /app.css HTTP/1.1\r\nHost: local\r\nAccept-Encoding: gzip\r\n\r\n";
    var input: Io.Reader = .fixed(raw_req);
    var buffer: [4096]u8 = undefined;
    var output: Io.Writer = .fixed(&buffer);
    var server = std.http.Server.init(&input, &output);
    var req = try server.receiveHead();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const status = try respond(io, arena.allocator(), flate_buf, path[0..path_len], "", "app.css", &req, .{
        .method = .GET,
        .path = "/app.css",
        .raw_query = "",
        .headers = &.{.{ .name = "accept-encoding", .value = "gzip" }},
        .content_type = "",
        .body = "",
    });
    try std.testing.expectEqual(Status.ok, status);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "\r\nContent-Encoding: gzip\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "\r\nVary: Accept-Encoding\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "\r\nX-Content-Type-Options: nosniff\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "-gz\"\r\n") != null);
}

test "static files do not sniff unknown extensions into HTML and include nosniff" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "payload.bin", .data = "<html><script>alert(1)</script></html>" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path);

    var input: Io.Reader = .fixed("GET /payload.bin HTTP/1.1\r\nHost: local\r\n\r\n");
    var buffer: [1024]u8 = undefined;
    var output: Io.Writer = .fixed(&buffer);
    var server = std.http.Server.init(&input, &output);
    var req = try server.receiveHead();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const status = try respond(io, arena.allocator(), null, path[0..path_len], "", "payload.bin", &req, .{
        .method = .GET,
        .path = "/payload.bin",
        .raw_query = "",
        .headers = &.{},
        .content_type = "",
        .body = "",
    });
    try std.testing.expectEqual(Status.ok, status);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "\r\nContent-Type: application/octet-stream\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "\r\nX-Content-Type-Options: nosniff\r\n") != null);
}
