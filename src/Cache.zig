const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const parse_markdown = @import("parse_markdown.zig");
const files = @import("files.zig");
const builtin = @import("builtin");
const MetaData = @import("MetaData.zig");
const ArrayList = std.ArrayListUnmanaged;
const Template = @import("Template.zig");
const log = std.log.scoped(.Cache);
const git = @import("git.zig");

const Cache = @This();

const ENTRY_TEMPLATE = @embedFile("web/entry_template.html");
const INDEX_TEMPLATE = @embedFile("web/index.html");

mutex: std.Thread.Mutex,
entries: std.StringHashMapUnmanaged(File),
last_updated: ?std.time.Instant,

pub const empty = Cache{
    .mutex = .{},
    .entries = .empty,
    .last_updated = null,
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

pub fn get(self: *Cache, path: []const u8) ?File {
    return self.entries.get(path);
}

pub fn update(self: *Cache, io: Io, gpa: Allocator, dir: []const u8) !void {
    self.mutex.lock();
    defer self.mutex.unlock();

    if (self.last_updated) |last_updated| {
        const now = try std.time.Instant.now();

        const elapsed = now.since(last_updated);

        const treshold = if (builtin.is_test) 0 else std.time.ns_per_hour * 60;

        if (elapsed > treshold) {
            self.last_updated = now;
            try self.actuallyUpdate(io, gpa, dir);
        } else {
            std.log.debug("cache wasnt updated", .{});
        }
    } else {
        try self.actuallyUpdate(io, gpa, dir);
        self.last_updated = try std.time.Instant.now();
    }
}

fn actuallyUpdate(self: *Cache, io: Io, gpa: Allocator, dir: []const u8) !void {
    self.deinit(gpa);

    git.pull(io) catch |err| log.err("Failed to pull: {s}", .{@errorName(err)});

    self.entries = .empty;

    try self.addDirectory(io, gpa, dir);
    std.log.info("cache was updated", .{});
}

const OPEN_DIR_OPTS = std.fs.Dir.OpenDirOptions{ .iterate = true };
/// Iterates over a physical dir and adds its content to root
pub fn addDirectory(
    self: *Cache,
    io: Io,
    gpa: Allocator,
    path: []const u8,
) !void {
    var arena_impl: std.heap.ArenaAllocator = .init(gpa);
    defer arena_impl.deinit();

    const arena = arena_impl.allocator();

    var dir = std.fs.cwd().openDir(path, .{ .iterate = true }) catch blk: {
        try git.clone(io, "https://github.com/D-Berg/articles.git");
        break :blk try std.fs.cwd().openDir(path, .{ .iterate = true });
    };
    defer dir.close();

    try self.iterateDir(io, gpa, arena, dir, "");

    try self.makeIndex(gpa, arena);
}

fn iterateDir(
    self: *Cache,
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    dir: std.fs.Dir,
    dir_path: []const u8,
) !void {
    var dir_it = dir.iterate();
    while (try dir_it.next()) |entry| {
        switch (entry.kind) {
            .directory => {
                if (entry.name[0] == '.') continue; // skip hidden dir
                var sub_dir = try dir.openDir(entry.name, .{ .iterate = true });
                defer sub_dir.close();

                const sub_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, entry.name });

                var future = io.async(iterateDir, .{ self, io, gpa, arena, sub_dir, sub_path });
                defer future.cancel(io) catch {};

                try future.await(io);
            },
            .file => {
                // TODO: errdefer cleanup

                if (entry.name[0] == '.') continue; // skip hidden file

                std.debug.print("adding file: {s}\n", .{entry.name});
                try self.entries.ensureUnusedCapacity(gpa, 1);
                const file_handle = try dir.openFile(entry.name, .{ .mode = .read_only });
                defer file_handle.close();

                var key = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir_path, entry.name });
                errdefer gpa.free(key);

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
                };
                errdefer cache_file.deinit(gpa);

                if (std.mem.lastIndexOfScalar(u8, entry.name, '.')) |idx| {
                    const file_extension = entry.name[(idx + 1)..];

                    if (std.mem.eql(u8, file_extension, "md")) {
                        const html = parse_markdown.generateHtml(gpa, content, files.ARTICLE_TEMPLATE) catch {
                            log.warn("tried to add {s} which misses meta data", .{entry.name});
                            gpa.free(key);
                            cache_file.deinit(gpa);
                            continue;
                        };
                        std.debug.print("generated html\n", .{});

                        defer gpa.free(content);
                        cache_file.content = html;

                        cache_file.meta_data = try parse_markdown.metadata(gpa, content);
                        std.debug.print("got metadata\n", .{});

                        const tmp_key = key;
                        key = try std.fmt.allocPrint(gpa, "{s}/{s}.html", .{ dir_path, entry.name[0..idx] });
                        gpa.free(tmp_key);
                    }
                }

                self.entries.putAssumeCapacity(key, cache_file);
            },

            else => {},
        }
    }
}

fn makeIndex(self: *Cache, gpa: Allocator, arena: Allocator) !void {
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
                .content = try arena.dupe(u8, "TODO"),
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

fn fakeWebRequest(cache: *Cache, gpa: Allocator, id: usize) !void {
    std.log.debug("thread {d} updating cache...", .{id});
    try cache.update(gpa, "src/web");
}

test "update cache" {
    // std.testing.log_level = .debug;
    const gpa = std.testing.allocator;

    var cache: Cache = .empty;
    defer cache.deinit(gpa);

    try cache.addDirectory(gpa, "src/web");

    try cache.update(gpa, "src/web");

    var threads: [10]std.Thread = undefined;

    for (0..threads.len) |i| {
        threads[i] = try std.Thread.spawn(.{}, fakeWebRequest, .{ &cache, gpa, i });
    }

    for (threads) |t| t.join();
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
        .handle = null,
        .meta_data = MetaData{
            .date = try gpa.dupe(u8, "2024-07-12"),
            .tags = try gpa.dupe([]const u8, &.{}),
            .title = try gpa.dupe(u8, "2"),
        },
    });

    try cache.entries.put(gpa, try gpa.dupe(u8, "/articles/test4.html"), .{
        .content = try gpa.dupe(u8, "test content 4"),
        .handle = null,
        .meta_data = MetaData{
            .date = try gpa.dupe(u8, "2022-07-12"),
            .tags = try gpa.dupe([]const u8, &.{}),
            .title = try gpa.dupe(u8, "4"),
        },
    });

    try cache.entries.put(gpa, try gpa.dupe(u8, "/articles/test3.html"), .{
        .content = try gpa.dupe(u8, "test content 3"),
        .handle = null,
        .meta_data = MetaData{
            .date = try gpa.dupe(u8, "2023-07-12"),
            .tags = try gpa.dupe([]const u8, &.{}),
            .title = try gpa.dupe(u8, "3"),
        },
    });

    try cache.entries.put(gpa, try gpa.dupe(u8, "/articles/test 1.html"), .{
        .content = try gpa.dupe(u8, "test content 1"),
        .handle = null,
        .meta_data = MetaData{
            .date = try gpa.dupe(u8, "2025-07-12"),
            .tags = try gpa.dupe([]const u8, &.{}),
            .title = try gpa.dupe(u8, "1"),
        },
    });

    try cache.makeIndex(gpa, arena);
}
