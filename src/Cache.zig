const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const parse_markdown = @import("parse_markdown.zig");
const files = @import("files.zig");
const builtin = @import("builtin");
const MetaData = @import("MetaData.zig");
const ArrayList = std.ArrayList;
const Template = @import("Template.zig");
const log = std.log.scoped(.Cache);
const git = @import("git.zig");
const RWLock = @import("RWLock.zig");

const Cache = @This();

const ENTRY_TEMPLATE = @embedFile("web/entry_template.html");
const INDEX_TEMPLATE = @embedFile("web/index.html");

rwl: RWLock = .{},
entries: std.StringHashMapUnmanaged(File),

pub const empty = Cache{
    .entries = .empty,
};

const Entry = struct {
    key: []const u8,
    file: File,
};

const File = struct {
    content: []const u8,
    meta_data: ?MetaData = null,

    fn deinit(self: *File, gpa: Allocator) void {
        gpa.free(self.content);
        if (self.meta_data) |meta_data| meta_data.deinit(gpa);
    }
};

pub fn deinit(self: *Cache, gpa: Allocator) void {
    var it = self.entries.iterator();
    while (it.next()) |entry| {
        gpa.free(entry.key_ptr.*);
        entry.value_ptr.deinit(gpa);
    }
    self.entries.deinit(gpa);
}

pub fn get(self: *Cache, io: Io, path: []const u8) ?File {
    self.rwl.lockShared(io) catch {
        log.err("Failed to require lock", .{});
        return null;
    };
    defer self.rwl.unlockShared(io);

    return self.entries.get(path);
}

pub fn update(self: *Cache, io: Io, gpa: Allocator, dir: []const u8) !void {
    try self.rwl.lock(io);
    defer self.rwl.unlock(io);
    var timer: std.time.Timer = try .start();

    self.deinit(gpa);

    git.pull(io) catch |err| log.err("Failed to pull: {s}", .{@errorName(err)});

    self.entries = .empty;

    try self.addDirectory(io, gpa, dir);
    std.log.info("cache was updated", .{});

    const elapsed = timer.lap();
    log.info("cache took {D} to update\n", .{elapsed});
}

const OPEN_DIR_OPTS = std.fs.Dir.OpenDirOptions{ .iterate = true };
/// Iterates over a physical dir and adds its content to root
pub fn addDirectory(
    self: *Cache,
    io: Io,
    gpa: Allocator,
    path: []const u8,
) !void {
    std.debug.print("adding dir: {s}\n", .{path});
    var arena_impl: std.heap.ArenaAllocator = .init(gpa);
    defer arena_impl.deinit();

    const arena = arena_impl.allocator();

    var dir = std.fs.cwd().openDir(path, .{ .iterate = true }) catch blk: {
        // TODO: fix so clone only runs once
        // try git.clone(io, "https://github.com/D-Berg/articles.git");
        break :blk try std.fs.cwd().openDir(path, .{ .iterate = true });
    };
    defer dir.close();

    var file_paths: ArrayList([]const u8) = .empty;

    try self.iterateDir(io, gpa, arena, dir, "", &file_paths);

    if (file_paths.items.len > 0) {
        // TODO: replace dir up top with this when Io.Dir can be iterated
        const io_dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer io_dir.close(io);

        try self.entries.ensureUnusedCapacity(gpa, @intCast(file_paths.items.len));

        var group: Io.Group = .init;
        defer group.cancel(io);

        const queue_buf = try arena.alloc(Entry, file_paths.items.len);
        var queue: Io.Queue(Entry) = .init(queue_buf);

        for (file_paths.items) |file_path| {
            group.async(io, addFile, .{ io, gpa, &queue, io_dir, file_path });
        }

        while (queue.getOne(io)) |entry| {
            std.debug.print("{s} finished\n", .{entry.key});
            self.entries.putAssumeCapacity(entry.key, entry.file);
            if (self.entries.count() == queue_buf.len) break;
        } else |err| {
            return err;
        }

        group.wait(io);
    }

    try self.makeIndex(gpa, arena);
}

fn iterateDir(
    self: *Cache,
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    dir: std.fs.Dir,
    dir_path: []const u8,
    file_paths: *ArrayList([]const u8),
) !void {
    var dir_it = dir.iterate();
    while (try dir_it.next()) |entry| {
        switch (entry.kind) {
            .directory => {
                if (entry.name[0] == '.') continue; // skip hidden dir
                var sub_dir = try dir.openDir(entry.name, .{ .iterate = true });
                errdefer sub_dir.close();

                const sub_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, entry.name });

                try self.iterateDir(io, gpa, arena, sub_dir, sub_path, file_paths);
            },
            .file => {
                // TODO: errdefer cleanup
                if (entry.name[0] == '.') continue; // skip hidden file

                try file_paths.ensureUnusedCapacity(arena, 1);
                const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, entry.name });
                file_paths.appendAssumeCapacity(path);
            },

            else => {},
        }
    }
}

fn addFile(io: Io, gpa: Allocator, queue: *Io.Queue(Entry), dir: Io.Dir, path: []const u8) void {
    std.debug.print("adding file {s}\n", .{path});
    defer std.debug.print("finished adding file {s}\n", .{path});
    addFileFallable(io, gpa, queue, dir, path) catch |err| {
        log.err("Failed to add file {s}: {t}", .{ path, err });
    };
}

fn addFileFallable(io: Io, gpa: Allocator, queue: *Io.Queue(Entry), dir: Io.Dir, path: []const u8) !void {
    const file_handle = try dir.openFile(io, path[1..], .{ .mode = .read_only });
    defer file_handle.close(io);

    var read_buf: [4096]u8 = undefined;
    var file_reader = file_handle.reader(io, &read_buf);
    const content: []const u8 = readAll: {
        var alloc_writer = Io.Writer.Allocating.init(gpa);
        defer alloc_writer.deinit();
        _ = try file_reader.interface.streamRemaining(&alloc_writer.writer);
        break :readAll try alloc_writer.toOwnedSlice();
    };

    var cache_file: File = .{
        .content = content,
        .meta_data = null,
    };
    errdefer cache_file.deinit(gpa);

    const key = blk: {
        if (std.mem.findScalarLast(u8, path, '.')) |idx| {
            const file_extension = path[(idx + 1)..];

            if (std.mem.eql(u8, file_extension, "md")) {
                const html = parse_markdown.generateHtml(gpa, content, files.ARTICLE_TEMPLATE) catch {
                    log.warn("tried to add {s} which misses meta data", .{path});
                    cache_file.deinit(gpa);
                    return;
                };
                defer gpa.free(content);

                cache_file.content = html;
                cache_file.meta_data = try parse_markdown.metadata(gpa, content);

                break :blk try std.fmt.allocPrint(gpa, "{s}.html", .{path[0..idx]});
            }
        }
        break :blk try gpa.dupe(u8, path);
    };

    try queue.putOne(io, .{ .key = key, .file = cache_file });
}

fn makeIndex(self: *Cache, gpa: Allocator, arena: Allocator) !void {
    log.debug("creating index", .{});
    defer log.debug("finished creating index", .{});
    var articles_entries: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    var entry_template: Template = .init(ENTRY_TEMPLATE);

    const file_count = self.entries.count();
    try articles_entries.ensureUnusedCapacity(arena, file_count);

    var file_it = self.entries.iterator();
    while (file_it.next()) |entry| {
        const file = entry.value_ptr;
        const path = entry.key_ptr.*;
        if (file.meta_data) |meta_data| {
            articles_entries.putAssumeCapacity(meta_data.date, try entry_template.insert(arena, .{
                .title = meta_data.title,
                .date = meta_data.date,
                .link = path,
                .content = meta_data.preview,
            }));
        }
    }

    articles_entries.sort(SortDates{ .hm = &articles_entries });

    const index = try parse_markdown.generateIndex(gpa, INDEX_TEMPLATE, articles_entries.entries.items(.value));

    try self.entries.ensureUnusedCapacity(gpa, 1);
    self.entries.putAssumeCapacity(try gpa.dupe(u8, "index"), .{ .content = index });
}

const SortDates = struct {
    hm: *std.StringArrayHashMapUnmanaged([]const u8),

    pub fn lessThan(ctx: *const SortDates, a_idx: usize, b_idx: usize) bool {
        const a_str = ctx.hm.entries.items(.key)[a_idx];
        const b_str = ctx.hm.entries.items(.key)[b_idx];

        return std.mem.order(u8, a_str, b_str) == .gt;
    }
};

fn fakeWebRequest(cache: *Cache, io: Io, gpa: Allocator, id: usize) !void {
    std.log.debug("thread {d} updating cache...", .{id});
    std.debug.print("updating cache\n", .{});
    try cache.update(io, gpa, "src/web");
}

test "update cache" {
    // std.testing.log_level = .debug;
    const gpa = std.testing.allocator;

    const io = std.testing.io;

    var cache: Cache = .empty;
    defer cache.deinit(gpa);

    try cache.addDirectory(io, gpa, "src/web");

    try cache.update(io, gpa, "src/web");

    // var threads: [10]std.Thread = undefined;
    //
    // for (0..threads.len) |i| {
    //     threads[i] = try std.Thread.spawn(.{}, fakeWebRequest, .{ &cache, io, gpa, i });
    // }
    //
    // for (threads) |t| t.join();
}

test "make index" {
    const gpa = std.testing.allocator;

    var arena_impl: std.heap.ArenaAllocator = .init(gpa);
    defer arena_impl.deinit();

    const arena = arena_impl.allocator();

    var cache: Cache = .empty;
    defer cache.deinit(gpa);

    try cache.entries.put(gpa, try gpa.dupe(u8, "/articles/test2.html"), .{
        .content = try gpa.dupe(u8, "test content 2"),
        .meta_data = MetaData{
            .date = try gpa.dupe(u8, "2024-07-12"),
            .tags = try gpa.dupe([]const u8, &.{}),
            .title = try gpa.dupe(u8, "2"),
        },
    });

    try cache.entries.put(gpa, try gpa.dupe(u8, "/articles/test4.html"), .{
        .content = try gpa.dupe(u8, "test content 4"),
        .meta_data = MetaData{
            .date = try gpa.dupe(u8, "2022-07-12"),
            .tags = try gpa.dupe([]const u8, &.{}),
            .title = try gpa.dupe(u8, "4"),
        },
    });

    try cache.entries.put(gpa, try gpa.dupe(u8, "/articles/test3.html"), .{
        .content = try gpa.dupe(u8, "test content 3"),
        .meta_data = MetaData{
            .date = try gpa.dupe(u8, "2023-07-12"),
            .tags = try gpa.dupe([]const u8, &.{}),
            .title = try gpa.dupe(u8, "3"),
        },
    });

    try cache.entries.put(gpa, try gpa.dupe(u8, "/articles/test 1.html"), .{
        .content = try gpa.dupe(u8, "test content 1"),
        .meta_data = MetaData{
            .date = try gpa.dupe(u8, "2025-07-12"),
            .tags = try gpa.dupe([]const u8, &.{}),
            .title = try gpa.dupe(u8, "1"),
        },
    });

    try cache.makeIndex(gpa, arena);
}
