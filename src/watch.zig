const std = @import("std");
const builtin = @import("builtin");

const Watcher = @This();

backend: Backend,

/// User supplied Event Queue which the watcher sends
/// events to of file events.
pub const EventQueue = std.Io.Queue(Event);

const Event = union(enum) {
    changed,
    renamed,
};

pub fn init(self: *Watcher, io: std.Io, event_queue: *EventQueue) !void {
    try self.backend.init(io, event_queue);
}

pub fn deinit(self: *Watcher, io: std.Io) void {
    self.backend.deinit(io);
}

pub fn watch(self: *const Watcher, path: []const u8) !void {
    self.backend.watch(path);
}

const Backend = union(enum) {
    macos: MacOsBackend,
    linux: LinuxBackend,

    fn init(self: *Backend, io: std.Io, eq: *EventQueue) !void {
        switch (builtin.os.tag) {
            .macos => {
                self.macos = undefined;
                try self.macos.init(io, eq);
            },
            .linux => comptime unreachable, // TODO: implement
            else => comptime unreachable,
        }
    }

    fn deinit(self: *Backend, io: std.Io) void {
        switch (self.*) {
            .macos => |*m| m.deinit(io),
            .linux => @panic("UNIMPLEMENTED"),
        }
    }

    fn watch(self: *const Backend, path: []const u8) !void {
        _ = self;
        _ = path;
    }
};

const MacOsBackend = struct {
    kq: std.c.fd_t,
    thread: std.Io.Future((std.Io.Cancelable || std.Io.QueueClosedError)!void),

    loop_should_end: std.Io.Event,
    loop_is_stopped: std.Io.Event,

    fn init(self: *MacOsBackend, io: std.Io, eq: *EventQueue) !void {
        const rc = std.c.kqueue();
        if (rc == -1) switch (std.posix.errno(rc)) {
            .NFILE => return error.ENFILE,
            .MFILE => return error.EMFILE,
            .NOMEM => return error.ENOMEM,
            // TODO: add rest of errors from man page
            else => return error.Unknown,
        };
        self.loop_should_end = .unset;
        self.loop_is_stopped = .unset;

        self.kq = rc;
        self.thread = try io.concurrent(loop, .{ self, io, eq });
    }

    fn deinit(self: *MacOsBackend, io: std.Io) void {
        self.loop_should_end.set(io);
        self.thread.cancel(io) catch {};
        std.debug.print("waiting for loop to finnish\n", .{});
        self.loop_is_stopped.wait(io) catch {};
        std.debug.print("loop finished\n", .{});
        _ = std.c.close(self.kq);
    }

    fn loop(
        self: *MacOsBackend,
        io: std.Io,
        event_queue: *EventQueue,
    ) (std.Io.Cancelable || std.Io.QueueClosedError)!void {
        defer std.debug.print("goodbye looop\n", .{});
        defer self.loop_is_stopped.set(io);

        while (!self.loop_should_end.isSet()) {
            std.debug.print("sending event\n", .{});
            try event_queue.putOne(io, .changed);
            try io.sleep(.fromSeconds(1), .real);
        }
    }
};

const LinuxBackend = struct {};

test Watcher {
    const io = std.testing.io;
    var event_buf: [1024]Event = undefined;
    var event_queue: EventQueue = .init(&event_buf);

    // need stable pointer
    var watcher: Watcher = undefined;
    try watcher.init(io, &event_queue);
    defer watcher.deinit(io);

    std.debug.print("WAITING FOR EVENT\n", .{});
    var count: usize = 0;
    while (event_queue.getOne(io)) |event| {
        if (count == 4) break;
        std.debug.print("GOT EVENT {t}\n", .{event});
        count += 1;
    } else |_| {
        std.debug.print("GOT ERROR IN QUEUE\n", .{});
    }

    std.debug.print("GOODBYE\n", .{});
}
