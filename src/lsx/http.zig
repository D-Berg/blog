const std = @import("std");

// Port of HTTP-adjacent helpers from ../bhp/bhp.go and ../bhp/funcs.go.

pub const ResolvedPath = struct {
    // Filesystem path to the source file that should be served or rendered.
    // The caller owns this allocation for helpers that allocate paths.
    path: []const u8,

    // If non-null, the request should redirect here before serving the file.
    // This is used for directory paths missing a trailing slash.
    redirect_path: ?[]const u8 = null,
};

// Error set for the filesystem-backed resolver. It combines BHP-specific
// logical failures with allocator failures and Zig stdlib stat errors.
pub const ResolveError = error{
    NotFound,
    IndexIsDirectory,
} || std.mem.Allocator.Error || std.Io.Dir.StatFileError;

// Prefer explicit extensions over byte sniffing, like the Go implementation.
// The fallback is intentionally minimal until the full HTTP server is ported.
// Corresponds to detectContentType in ../bhp/bhp.go.
pub fn detectContentType(filename: []const u8, opening_bytes: []const u8) []const u8 {
    // These extensions are trusted because BHP is a site generator/server where
    // source filenames are under developer control. This mirrors the Go comment
    // about trusting file extensions instead of sniffing everything.
    if (std.mem.endsWith(u8, filename, ".lsx")) return "text/lsx";
    if (std.mem.endsWith(u8, filename, ".html")) return "text/html";
    if (std.mem.endsWith(u8, filename, ".css")) return "text/css";
    if (std.mem.endsWith(u8, filename, ".xml")) return "text/xml";
    if (std.mem.endsWith(u8, filename, ".svg")) return "image/svg+xml";
    if (std.mem.endsWith(u8, filename, ".jpg") or std.mem.endsWith(u8, filename, ".jpeg")) return "image/jpeg";
    if (std.mem.endsWith(u8, filename, ".js")) return "text/javascript";

    // Minimal content sniffing fallback. Go's http.DetectContentType is more
    // comprehensive; this port only includes the cases useful for examples.
    if (std.mem.startsWith(u8, opening_bytes, "<!doctype html") or
        std.mem.startsWith(u8, opening_bytes, "<!DOCTYPE html") or
        std.mem.startsWith(u8, opening_bytes, "<html")) return "text/html; charset=utf-8";
    if (std.mem.startsWith(u8, opening_bytes, "<svg")) return "image/svg+xml";
    return "application/octet-stream";
}

// Pure string helper used by tests and callers that only want BHP's path shape,
// not filesystem checks.
// Related to ResolveFile in ../bhp/funcs.go, but without stat calls.
pub fn resolvePath(allocator: std.mem.Allocator, src_dir: []const u8, abs_path: []const u8) !ResolvedPath {
    // URL paths start with '/', but site source paths are relative to src_dir.
    const trimmed = trimLeadingSlashes(abs_path);
    if (trimmed.len == 0) {
        // The root path serves the directory index.
        return .{ .path = try std.fs.path.join(allocator, &.{ src_dir, "index.lsx" }) };
    }

    if (std.mem.endsWith(u8, abs_path, "/")) {
        // A path that already ends in slash maps directly to its index page.
        return .{ .path = try std.fs.path.join(allocator, &.{ src_dir, trimmed, "index.lsx" }) };
    }

    // Otherwise just join the site root and request path. This pure string
    // helper does not try the `.lsx` fallback; resolveFile does.
    return .{ .path = try std.fs.path.join(allocator, &.{ src_dir, trimmed }) };
}

// Filesystem-backed version of LSX resolution: raw path, `.lsx` fallback,
// directory slash redirect, then `index.lsx` inside the directory.
// Corresponds to ResolveFile and ResolveRawFileOrDir in ../bhp/funcs.go.
pub fn resolveFile(io: std.Io, allocator: std.mem.Allocator, src_dir: []const u8, abs_path: []const u8) ResolveError!ResolvedPath {
    const rel = trimLeadingSlashes(abs_path);

    // First attempt: serve the exact path, e.g. /style.css -> site/style.css.
    var src_path = try std.fs.path.join(allocator, &.{ src_dir, rel });
    errdefer allocator.free(src_path);

    var stat = std.Io.Dir.cwd().statFile(io, src_path, .{}) catch |err| switch (err) {
        error.FileNotFound => blk: {
            // Second attempt: append .lsx, matching extensionless page URLs,
            // e.g. /about -> site/about.lsx.
            allocator.free(src_path);
            src_path = try std.fmt.allocPrint(allocator, "{s}/{s}.lsx", .{ src_dir, rel });
            break :blk std.Io.Dir.cwd().statFile(io, src_path, .{}) catch |err2| switch (err2) {
                error.FileNotFound => return error.NotFound,
                else => return err2,
            };
        },
        else => return err,
    };

    if (stat.kind == .directory) {
        // Real directories should redirect to a slash-suffixed URL, preserving
        // relative links inside that directory index.
        const redirect_path = if (!std.mem.endsWith(u8, abs_path, "/")) try std.fmt.allocPrint(allocator, "{s}/", .{abs_path}) else null;
        errdefer if (redirect_path) |p| allocator.free(p);

        allocator.free(src_path);
        // Directory pages are always index.lsx in this port.
        // resolver.
        src_path = try std.fs.path.join(allocator, &.{ src_dir, rel, "index.lsx" });
        stat = std.Io.Dir.cwd().statFile(io, src_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.NotFound,
            else => return err,
        };
        if (stat.kind == .directory) return error.IndexIsDirectory;
        return .{ .path = src_path, .redirect_path = redirect_path };
    }

    return .{ .path = src_path };
}

// Convert an absolute URL path into a relative filesystem-ish path by removing
// all leading slashes. Multiple leading slashes are treated the same as one.
fn trimLeadingSlashes(path: []const u8) []const u8 {
    var first_non_slash: usize = 0;
    while (first_non_slash < path.len and path[first_non_slash] == '/') first_non_slash += 1;
    return path[first_non_slash..];
}

test "content type by extension" {
    try std.testing.expectEqualStrings("text/lsx", detectContentType("index.lsx", ""));
    try std.testing.expectEqualStrings("image/svg+xml", detectContentType("github.svg", ""));
    try std.testing.expectEqualStrings("image/jpeg", detectContentType("ridgeline.jpg", ""));
}

test "resolve index path" {
    const got = try resolvePath(std.testing.allocator, "site", "/");
    defer std.testing.allocator.free(got.path);
    try std.testing.expectEqualStrings("site/index.lsx", got.path);
}
