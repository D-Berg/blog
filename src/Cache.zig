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
const RWLock = @import("RWLock.zig");
const zlua = @import("zlua");

const Cache = @This();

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

pub fn update(
    self: *Cache,
    io: Io,
    gpa: Allocator,
    dir: []const u8,
    lua: *const zlua.State,
) !void {
    try self.rwl.lock(io);
    defer self.rwl.unlock(io);

    const start = Io.Clock.real.now(io);

    self.deinit(gpa);

    self.entries = .empty;

    try self.addDirectory(io, gpa, dir, lua);
    std.log.info("cache was updated", .{});

    const elapsed = Io.Timestamp.untilNow(start, io, .real);
    log.info("cache took {f} to update\n", .{elapsed});
}

const OPEN_DIR_OPTS = std.fs.Dir.OpenDirOptions{ .iterate = true };
/// Iterates over a physical dir and adds its content to root
pub fn addDirectory(
    self: *Cache,
    io: Io,
    gpa: Allocator,
    path: []const u8,
    lua: *const zlua.State,
) !void {
    std.debug.print("adding dir: {s}\n", .{path});

    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        log.debug("walking {t}: {s}", .{ entry.kind, entry.basename });
        switch (entry.kind) {
            .file => {
                if (std.mem.startsWith(u8, entry.basename, ".")) continue;

                try self.entries.ensureUnusedCapacity(gpa, 1);

                const file_handle = try entry.dir.openFile(io, entry.basename, .{ .mode = .read_only });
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
                    if (std.mem.findScalarLast(u8, entry.basename, '.')) |idx| {
                        const file_extension = entry.basename[(idx + 1)..];

                        if (std.mem.eql(u8, file_extension, "md")) {
                            const html = parse_markdown.generateHtml(gpa, lua, content) catch {
                                log.warn("tried to add {s} which misses meta data", .{entry.basename});
                                cache_file.deinit(gpa);
                                return;
                            };
                            defer gpa.free(content);

                            cache_file.content = html;
                            cache_file.meta_data = try parse_markdown.metadata(gpa, content);

                            break :blk try std.fmt.allocPrint(gpa, "{s}.html", .{entry.basename[0..idx]});
                        }
                    }
                    break :blk try gpa.dupe(u8, entry.path);
                };

                log.debug("adding {s} with metadata {?}", .{ key, cache_file.meta_data });
                self.entries.putAssumeCapacity(key, cache_file);
            },
            .directory => {
                if (std.mem.startsWith(u8, entry.basename, ".")) walker.leave(io);
            },
            else => {},
        }
    }

    try self.makeIndex(gpa, lua);
}

fn makeIndex(self: *Cache, gpa: Allocator, lua: *const zlua.State) !void {
    log.debug("creating index", .{});
    defer log.debug("finished creating index", .{});

    const file_count = self.entries.count();

    log.debug("{t}", .{lua.getGlobal("IndexTemplate")});
    lua.createTable(0, 1); // passed to template
    const etlua_env = lua.getTop();

    lua.createTable(file_count, 0);
    const lua_entries = lua.getTop();

    log.debug("cache contains {d} entries", .{file_count});

    var file_it = self.entries.iterator();
    var i: zlua.LuaInteger = 1;
    while (file_it.next()) |entry| : (i += 1) {
        const file = entry.value_ptr;
        const path = entry.key_ptr.*;
        log.debug("path = {s}", .{path});
        if (file.meta_data) |meta_data| {
            lua.createTable(0, 4);
            const lua_entry = lua.getTop();

            _ = lua.pushLString(meta_data.title);
            lua.setField(lua_entry, "title");

            _ = lua.pushLString(meta_data.date);
            lua.setField(lua_entry, "date");

            _ = lua.pushLString(path);
            lua.setField(lua_entry, "link");

            _ = lua.pushLString(meta_data.preview);
            lua.setField(lua_entry, "content");

            lua.rawSetI(lua_entries, i);
        } else log.debug("entry {s} is missing metadata", .{path});
    }
    lua.setField(etlua_env, "entries");

    // enables eventSource script in debug mode
    lua.pushBoolean(builtin.mode == .Debug);
    lua.setField(etlua_env, "is_debug");

    lua.pcall(1, 1, 0) catch |err| {
        log.err("lua: {s}", .{lua.toLString(-1)});
        return err;
    };

    try self.entries.ensureUnusedCapacity(gpa, 1);
    self.entries.putAssumeCapacity(try gpa.dupe(u8, "index"), .{
        .content = try gpa.dupe(u8, lua.toLString(-1)),
    });

    lua.pop(1);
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

// test "update cache" {
//     // std.testing.log_level = .debug;
//     const gpa = std.testing.allocator;
//
//     const io = std.testing.io;
//
//     var cache: Cache = .empty;
//     defer cache.deinit(gpa);
//
//     try cache.addDirectory(io, gpa, "src/web");
//     try cache.update(io, gpa, "src/web");
//
//     // var threads: [10]std.Thread = undefined;
//     //
//     // for (0..threads.len) |i| {
//     //     threads[i] = try std.Thread.spawn(.{}, fakeWebRequest, .{ &cache, io, gpa, i });
//     // }
//     //
//     // for (threads) |t| t.join();
// }

// test "make index" {
//     const gpa = std.testing.allocator;
//
//     var arena_impl: std.heap.ArenaAllocator = .init(gpa);
//     defer arena_impl.deinit();
//
//     const arena = arena_impl.allocator();
//
//     var cache: Cache = .empty;
//     defer cache.deinit(gpa);
//
//     try cache.entries.put(gpa, try gpa.dupe(u8, "/articles/test2.html"), .{
//         .content = try gpa.dupe(u8, "test content 2"),
//         .meta_data = MetaData{
//             .date = try gpa.dupe(u8, "2024-07-12"),
//             .tags = try gpa.dupe([]const u8, &.{}),
//             .title = try gpa.dupe(u8, "2"),
//         },
//     });
//
//     try cache.entries.put(gpa, try gpa.dupe(u8, "/articles/test4.html"), .{
//         .content = try gpa.dupe(u8, "test content 4"),
//         .meta_data = MetaData{
//             .date = try gpa.dupe(u8, "2022-07-12"),
//             .tags = try gpa.dupe([]const u8, &.{}),
//             .title = try gpa.dupe(u8, "4"),
//         },
//     });
//
//     try cache.entries.put(gpa, try gpa.dupe(u8, "/articles/test3.html"), .{
//         .content = try gpa.dupe(u8, "test content 3"),
//         .meta_data = MetaData{
//             .date = try gpa.dupe(u8, "2023-07-12"),
//             .tags = try gpa.dupe([]const u8, &.{}),
//             .title = try gpa.dupe(u8, "3"),
//         },
//     });
//
//     try cache.entries.put(gpa, try gpa.dupe(u8, "/articles/test 1.html"), .{
//         .content = try gpa.dupe(u8, "test content 1"),
//         .meta_data = MetaData{
//             .date = try gpa.dupe(u8, "2025-07-12"),
//             .tags = try gpa.dupe([]const u8, &.{}),
//             .title = try gpa.dupe(u8, "1"),
//         },
//     });
//
//     try cache.makeIndex(arena, lua);
// }
