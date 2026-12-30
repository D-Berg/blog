const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.server);
const Watcher = @This();

pub const Revision = std.atomic.Value(usize);

path: []const u8,
snapshot: Snapshot,

pub fn init(io: Io, gpa: Allocator, path: []const u8) !Watcher {
    return .{ .path = path, .snapshot = try Snapshot.read(io, gpa, path) };
}

pub fn deinit(self: *Watcher) void {
    self.snapshot.deinit();
}

const Change = struct {
    path: []const u8,
    extra: usize,
};

pub fn run(self: *Watcher, io: Io, revision: *Revision) Io.Cancelable!void {
    var last_error: ?anyerror = null;
    while (true) {
        try io.sleep(.fromMilliseconds(250), .awake);
        var next = Snapshot.read(io, self.snapshot.arena.child_allocator, self.path) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            if (last_error == null or last_error.? != err) {
                log.warn("Could not scan {s} for changes: {t}", .{ self.path, err });
            }
            last_error = err;
            continue;
        };
        last_error = null;
        if (detectChange(&self.snapshot, &next)) |change| {
            if (std.mem.eql(u8, change.path, ".")) {
                log.info("detected change in '{s}', reloading", .{self.path});
            } else if (change.extra == 0) {
                log.info("detected change in '{s}', reloading", .{change.path});
            } else {
                log.info("detected change in '{s}' (+{d} more), reloading", .{ change.path, change.extra });
            }
            self.snapshot.deinit();
            self.snapshot = next;
            _ = revision.fetchAdd(1, .release);
        } else {
            next.deinit();
        }
    }
}

fn detectChange(old: *const Snapshot, new: *const Snapshot) ?Change {
    var file_path: ?[]const u8 = null;
    var file_count: usize = 0;
    var dir_path: ?[]const u8 = null;
    var dir_count: usize = 0;

    var new_it = new.paths.iterator();
    while (new_it.next()) |entry| {
        const key = entry.key_ptr.*;
        const changed = if (old.paths.get(key)) |prev|
            !std.meta.eql(prev, entry.value_ptr.*)
        else
            true;
        if (!changed or std.mem.eql(u8, key, ".")) continue;
        if (entry.value_ptr.kind == .directory) {
            if (dir_path == null) dir_path = key;
            dir_count += 1;
        } else {
            if (file_path == null) file_path = key;
            file_count += 1;
        }
    }

    var old_it = old.paths.iterator();
    while (old_it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (new.paths.contains(key) or std.mem.eql(u8, key, ".")) continue;
        if (entry.value_ptr.kind == .directory) {
            if (dir_path == null) dir_path = key;
            dir_count += 1;
        } else {
            if (file_path == null) file_path = key;
            file_count += 1;
        }
    }

    if (file_path) |path| return .{ .path = path, .extra = file_count - 1 };
    if (dir_path) |path| return .{ .path = path, .extra = dir_count - 1 };
    if (!old.eql(new)) return .{ .path = ".", .extra = 0 };
    return null;
}

fn scan(self: *Watcher, io: Io) !bool {
    var next = try Snapshot.read(io, self.snapshot.arena.child_allocator, self.path);
    if (self.snapshot.eql(&next)) {
        next.deinit();
        return false;
    }

    self.snapshot.deinit();
    self.snapshot = next;
    return true;
}

const Signature = struct {
    inode: Io.File.INode,
    kind: Io.File.Kind,
    size: u64,
    mtime: Io.Timestamp,
    ctime: Io.Timestamp,

    fn fromStat(stat: Io.File.Stat) Signature {
        if (stat.kind == .directory) {
            // Directory mtime/ctime changes when ignored files (hidden paths, SQLite WAL/SHM)
            // are created or removed; real additions/deletions appear as child entries.
            return .{
                .inode = stat.inode,
                .kind = stat.kind,
                .size = 0,
                .mtime = .{ .nanoseconds = 0 },
                .ctime = .{ .nanoseconds = 0 },
            };
        }
        return .{
            .inode = stat.inode,
            .kind = stat.kind,
            .size = stat.size,
            .mtime = stat.mtime,
            .ctime = stat.ctime,
        };
    }
};

const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    paths: std.StringHashMapUnmanaged(Signature) = .empty,

    fn read(io: Io, gpa: Allocator, path: []const u8) !Snapshot {
        var snapshot: Snapshot = .{ .arena = .init(gpa) };
        errdefer snapshot.deinit();

        const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return snapshot,
            else => return err,
        };
        defer dir.close(io);

        try snapshot.paths.put(snapshot.arena.allocator(), ".", .fromStat(try dir.stat(io)));
        var relative: std.ArrayList(u8) = .empty;
        defer relative.deinit(gpa);
        try snapshot.readDir(io, gpa, dir, &relative);
        return snapshot;
    }

    fn readDir(self: *Snapshot, io: Io, gpa: Allocator, dir: Io.Dir, relative: *std.ArrayList(u8)) !void {
        const arena = self.arena.allocator();
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            if (shouldIgnore(entry.name)) continue;
            const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };

            const parent_len = relative.items.len;
            defer relative.shrinkRetainingCapacity(parent_len);
            if (parent_len > 0) try relative.append(gpa, '/');
            try relative.appendSlice(gpa, entry.name);
            try self.paths.put(arena, try arena.dupe(u8, relative.items), .fromStat(stat));

            if (stat.kind == .directory) {
                const child = dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir, error.SymLinkLoop => continue,
                    else => return err,
                };
                defer child.close(io);
                try self.readDir(io, gpa, child, relative);
            }
        }
    }

    fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }

    fn eql(self: *const Snapshot, other: *const Snapshot) bool {
        if (self.paths.count() != other.paths.count()) return false;
        var entries = self.paths.iterator();
        while (entries.next()) |entry| {
            const signature = other.paths.get(entry.key_ptr.*) orelse return false;
            if (!std.meta.eql(entry.value_ptr.*, signature)) return false;
        }
        return true;
    }
};

fn shouldIgnore(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, ".")) return true;
    inline for (.{
        ".sqlite",         ".sqlite-wal",  ".sqlite-shm",  ".sqlite-journal",
        ".sqlite3",        ".sqlite3-wal", ".sqlite3-shm", ".sqlite3-journal",
        ".db",             ".db-wal",      ".db-shm",      ".db-journal",
    }) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }
    return false;
}

test "watch detects nested edits, atomic saves, and deletion" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(gpa, &.{ std.testing.TmpDir.parent_dir_path, &tmp.sub_path });
    defer gpa.free(path);

    var watcher = try Watcher.init(io, gpa, path);
    defer watcher.deinit();
    try std.testing.expect(!try watcher.scan(io));

    // Hidden files and directories (e.g. .git, .jj, .env, nested hidden dirs) must not trigger reloads.
    try tmp.dir.createDirPath(io, ".git/objects");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.createDirPath(io, ".jj/repo");
    try tmp.dir.writeFile(io, .{ .sub_path = ".jj/repo/op_heads", .data = "op" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".DS_Store", .data = "meta" });
    try std.testing.expect(!try watcher.scan(io));

    try tmp.dir.writeFile(io, .{ .sub_path = ".jj/repo/op_heads", .data = "op2" });
    try tmp.dir.deleteFile(io, ".DS_Store");
    try std.testing.expect(!try watcher.scan(io));

    // SQLite database & WAL/SHM writes must not trigger site reloads.
    try tmp.dir.writeFile(io, .{ .sub_path = "app.sqlite", .data = "db" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app.sqlite-wal", .data = "wal" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app.sqlite-shm", .data = "shm" });
    try std.testing.expect(!try watcher.scan(io));

    try tmp.dir.createDirPath(io, "templates");
    try tmp.dir.writeFile(io, .{ .sub_path = "templates/page.lsx", .data = "original" });
    try std.testing.expect(try watcher.scan(io));
    try std.testing.expect(!try watcher.scan(io));

    // Nested hidden files and directories inside watched subdirectories must also be ignored.
    try tmp.dir.createDirPath(io, "templates/.cache");
    try tmp.dir.writeFile(io, .{ .sub_path = "templates/.cache/tmp", .data = "cached" });
    try tmp.dir.writeFile(io, .{ .sub_path = "templates/.page.lsx.swp", .data = "swap" });
    try std.testing.expect(!try watcher.scan(io));

    try tmp.dir.writeFile(io, .{ .sub_path = "templates/page.lsx", .data = "edited" });
    try std.testing.expect(try watcher.scan(io));

    try tmp.dir.writeFile(io, .{ .sub_path = "templates/page.tmp", .data = "edited" });
    try tmp.dir.rename("templates/page.tmp", tmp.dir, "templates/page.lsx", io);
    try std.testing.expect(try watcher.scan(io));

    try tmp.dir.deleteFile(io, "templates/page.lsx");
    try std.testing.expect(try watcher.scan(io));
    try std.testing.expect(!try watcher.scan(io));
}
