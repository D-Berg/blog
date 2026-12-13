const std = @import("std");
const Io = std.Io;
const Request = @import("http.zig").Request;
const lsx = @import("lsx.zig");
const ServerRequest = std.http.Server.Request;
const Status = std.http.Status;
const unix = @import("connections.zig").unix;

pub fn respond(
    io: Io,
    arena: std.mem.Allocator,
    site: []const u8,
    directory: []const u8,
    relative: []const u8,
    req: *ServerRequest,
    request: Request,
) !Status {
    const root = try std.fs.path.join(arena, &.{ site, directory });
    const file = open(io, arena, root, relative) catch |err| switch (@as(anyerror, err)) {
        error.Canceled, error.OutOfMemory => return err,
        error.FileNotFound, error.NotDir, error.IsDir, error.SymLinkLoop, error.AccessDenied, error.InvalidPath => return respondError(req, .not_found),
        else => {
            std.log.scoped(.server).warn("Could not open static file {s}: {t}", .{ relative, err });
            return respondError(req, .internal_server_error);
        },
    };
    defer file.close(io);

    const stat = try file.stat(io);
    if (stat.kind != .file) return respondError(req, .not_found);

    var etag_buf: [160]u8 = undefined;
    const etag = try std.fmt.bufPrint(&etag_buf, "W/\"{x}-{x}-{x}-{x}\"", .{
        stat.inode, stat.size, stat.mtime.nanoseconds, stat.ctime.nanoseconds,
    });
    for (request.headers) |header| {
        if (std.mem.eql(u8, header.name, "if-none-match") and matchesEtag(header.value, etag)) {
            try req.respond("", .{
                .status = .not_modified,
                .transfer_encoding = .none,
                .extra_headers = &.{.{ .name = "ETag", .value = etag }},
            });
            return .not_modified;
        }
    }

    var read_buf: [8192]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    var content_type = lsx.detectContentType(request.path, "");
    if (std.mem.eql(u8, content_type, "application/octet-stream") and stat.size != 0) {
        const opening = file_reader.interface.peek(@intCast(@min(stat.size, 14))) catch return respondError(req, .internal_server_error);
        content_type = lsx.detectContentType(request.path, opening);
    }
    var body_buf: [4096]u8 = undefined;
    var body = try req.respondStreaming(&body_buf, .{
        .content_length = stat.size,
        .respond_options = .{ .extra_headers = &.{
            .{ .name = "Content-Type", .value = content_type },
            .{ .name = "ETag", .value = etag },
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

fn respondError(req: *ServerRequest, status: Status) !Status {
    try req.respond(status.phrase().?, .{
        .status = status,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "text/plain; charset=utf-8" }},
    });
    return status;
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
    const status = try respond(io, arena.allocator(), path[0..path_len], "", "style.css", &req, .{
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
