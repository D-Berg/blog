const std = @import("std");
const Io = std.Io;
const posix = std.posix;
pub const unix = @import("builtin").os.tag != .windows;

pub const Event = union(enum) {
    shutdown,
    failed: anyerror,
};

pub const max_connections = 4096;
const idle_ms = 5000;

pub const Connection = struct {
    stream: Io.net.Stream,
    expires: i64 = 0,
    input: [8192]u8 = undefined,
    seek: usize = 0,
    end: usize = 0,
    read_timeout_ms: i64 = 5000,
};

pub const Pool = struct {
    io: Io,
    gpa: std.mem.Allocator,
    work: Io.Queue(*Connection),
    parked: Io.Queue(*Connection),
    events: Io.Queue(Event),
    stopping: std.atomic.Value(bool) = .init(false),
    slots: Io.Semaphore = .{ .permits = max_connections },
    wake_pending: std.atomic.Value(bool) = .init(false),
    waiting_for_work_slot: std.atomic.Value(bool) = .init(false),
    pipe: if (unix) [2]posix.fd_t else void,

    pub fn init(io: Io, gpa: std.mem.Allocator, work: []*Connection, parked: []*Connection, events: []Event) !Pool {
        return .{
            .io = io,
            .gpa = gpa,
            .work = .init(work),
            .parked = .init(parked),
            .events = .init(events),
            .pipe = if (unix) try wakePipe() else {},
        };
    }

    pub fn stop(self: *Pool) void {
        self.stopping.store(true, .release);
        self.work.close(self.io);
        self.parked.close(self.io);
        if (unix) wake(self.pipe[1]);
    }

    pub fn deinit(self: *Pool) void {
        self.stop();
        self.discardQueued();
        if (unix) {
            _ = std.c.close(self.pipe[0]);
            _ = std.c.close(self.pipe[1]);
        }
    }

    pub fn discardQueued(self: *Pool) void {
        for ([_]*Io.Queue(*Connection){ &self.work, &self.parked }) |queue| {
            while (queue.getOneUncancelable(self.io)) |conn| self.close(conn) else |_| {}
        }
    }

    pub fn close(self: *Pool, conn: *Connection) void {
        conn.stream.close(self.io);
        self.gpa.destroy(conn);
        self.slots.post(self.io);
    }

    pub fn takeWork(self: *Pool) (Io.QueueClosedError || Io.Cancelable)!*Connection {
        const conn = try self.work.getOne(self.io);
        if (unix and self.waiting_for_work_slot.load(.acquire) and
            self.waiting_for_work_slot.swap(false, .acq_rel))
            self.notifyPoller();
        return conn;
    }

    pub fn park(self: *Pool, conn: *Connection) !void {
        conn.expires = Io.Clock.awake.now(self.io).toMilliseconds() + idle_ms;
        // Every live connection owns a slot, so the handoff queue has room.
        try self.parked.putOne(self.io, conn);
        self.notifyPoller();
    }

    fn notifyPoller(self: *Pool) void {
        if (!self.wake_pending.swap(true, .acq_rel)) wake(self.pipe[1]);
    }

    pub fn accept(self: *Pool, listener: *Io.net.Server) void {
        self.acceptLoop(listener) catch |err| {
            if (err != error.Canceled and err != error.Closed)
                self.events.putOneUncancelable(self.io, .{ .failed = err }) catch {};
        };
    }

    fn acceptLoop(self: *Pool, listener: *Io.net.Server) !void {
        while (!self.stopping.load(.acquire)) {
            // Wait before accept so the kernel backlog absorbs bursts while
            // the server is at capacity.
            try self.slots.wait(self.io);
            var handed_off = false;
            defer if (!handed_off) self.slots.post(self.io);
            const stream = listener.accept(self.io) catch |err| switch (err) {
                error.ConnectionAborted, error.BlockedByFirewall, error.ProtocolFailure => continue,
                error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => {
                    try self.io.sleep(.fromMilliseconds(100), .awake);
                    continue;
                },
                else => return err,
            };
            const conn = self.gpa.create(Connection) catch |err| {
                stream.close(self.io);
                return err;
            };
            conn.* = .{ .stream = stream };
            handed_off = true;
            if (unix) {
                configure(stream.socket.handle) catch {
                    self.close(conn);
                    continue;
                };
                self.park(conn) catch |err| {
                    self.close(conn);
                    return err;
                };
            } else {
                self.work.putOne(self.io, conn) catch |err| {
                    self.close(conn);
                    return err;
                };
            }
        }
    }

    pub fn watch(self: *Pool) void {
        self.pollLoop() catch |err|
            self.events.putOneUncancelable(self.io, .{ .failed = err }) catch {};
    }

    fn pollLoop(self: *Pool) !void {
        var fds: [max_connections + 1]posix.pollfd = undefined;
        var pending: [max_connections]*Connection = undefined;
        var ready: Ready = .{};
        var count: usize = 0;
        defer {
            for (pending[0..count]) |conn| self.close(conn);
            while (ready.len != 0) {
                const batch = ready.front();
                for (batch) |conn| self.close(conn);
                ready.consume(batch.len);
            }
        }
        fds[0] = .{ .fd = self.pipe[0], .events = posix.POLL.IN, .revents = 0 };

        var timeout: i32 = -1;
        while (!self.stopping.load(.acquire)) {
            _ = try posix.poll(fds[0 .. count + 1], timeout);
            if (fds[0].revents != 0) {
                var bytes: [1024]u8 = undefined;
                // Producers that saw the old flag have already queued their work.
                _ = std.c.read(self.pipe[0], &bytes, bytes.len);
                self.wake_pending.store(false, .release);
            }
            if (signal_received.load(.acquire)) {
                self.events.putOneUncancelable(self.io, .shutdown) catch {};
                return;
            }
            if (self.stopping.load(.acquire)) return;

            const now = Io.Clock.awake.now(self.io).toMilliseconds();
            timeout = -1;
            var index: usize = 0;
            while (index < count) {
                const conn = pending[index];
                if (fds[index + 1].revents != 0) {
                    ready.append(conn);
                } else if (conn.expires <= now) {
                    self.close(conn);
                } else {
                    const remaining: i32 = @intCast(conn.expires - now);
                    timeout = if (timeout < 0) remaining else @min(timeout, remaining);
                    index += 1;
                    continue;
                }
                count -= 1;
                pending[index] = pending[count];
                fds[index + 1] = fds[count + 1];
            }

            var incoming: [128]*Connection = undefined;
            var batches: usize = 0;
            while (batches < 8) : (batches += 1) {
                const len = self.parked.getUncancelable(self.io, &incoming, 0) catch 0;
                for (incoming[0..len]) |conn| {
                    if (conn.seek != conn.end) {
                        ready.append(conn);
                        continue;
                    }
                    pending[count] = conn;
                    count += 1;
                    fds[count] = .{ .fd = conn.stream.socket.handle, .events = posix.POLL.IN, .revents = 0 };
                    const remaining: i32 = @intCast(@max(0, conn.expires - now));
                    timeout = if (timeout < 0) remaining else @min(timeout, remaining);
                }
                if (len < incoming.len) break;
            } else {
                timeout = 0;
            }

            while (ready.len != 0) {
                const batch = ready.front();
                // Arm before putting work so a concurrent dequeue cannot leave
                // the poller asleep while a worker has made space.
                self.waiting_for_work_slot.store(true, .release);
                const accepted = self.work.putUncancelable(self.io, batch, 0) catch return;
                ready.consume(accepted);
                if (accepted < batch.len) break;
            }
            if (ready.len == 0) self.waiting_for_work_slot.store(false, .release);
        }
    }

    const Ready = struct {
        items: [max_connections]*Connection = undefined,
        head: usize = 0,
        len: usize = 0,

        fn append(self: *Ready, conn: *Connection) void {
            std.debug.assert(self.len < self.items.len);
            self.items[(self.head + self.len) % self.items.len] = conn;
            self.len += 1;
        }

        fn front(self: *const Ready) []const *Connection {
            return self.items[self.head..][0..@min(self.len, self.items.len - self.head)];
        }

        fn consume(self: *Ready, count: usize) void {
            self.head = (self.head + count) % self.items.len;
            self.len -= count;
        }
    };
};

fn wakePipe() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.WakePipeFailed;
    errdefer for (fds) |fd| {
        _ = std.c.close(fd);
    };
    for (fds) |fd| {
        if (std.c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)) < 0) return error.WakePipeFailed;
    }
    const nonblock: posix.O = .{ .NONBLOCK = true };
    const flags: c_int = @bitCast(nonblock);
    if (std.c.fcntl(fds[1], posix.F.SETFL, flags) < 0) return error.WakePipeFailed;
    return fds;
}

fn wake(fd: posix.fd_t) void {
    while (true) switch (posix.errno(std.c.write(fd, "w", 1))) {
        .INTR => continue,
        else => return,
    };
}

var signal_received: std.atomic.Value(bool) = .init(false);
var signal_fd: std.atomic.Value(posix.fd_t) = .init(-1);

fn onSignal(_: posix.SIG) callconv(.c) void {
    if (signal_received.swap(true, .acq_rel)) std.c._exit(1);
    const fd = signal_fd.load(.acquire);
    if (fd >= 0) wake(fd);
}

pub const Signals = if (unix) struct {
    int: posix.Sigaction,
    term: posix.Sigaction,

    pub fn install(pool: *Pool) !@This() {
        signal_received.store(false, .release);
        signal_fd.store(pool.pipe[1], .release);
        const action: posix.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        var self: @This() = undefined;
        posix.sigaction(.INT, &action, &self.int);
        posix.sigaction(.TERM, &action, &self.term);
        return self;
    }

    pub fn restore(self: *const @This()) void {
        posix.sigaction(.INT, &self.int, null);
        posix.sigaction(.TERM, &self.term, null);
        signal_fd.store(-1, .release);
    }
} else struct {
    const windows = std.os.windows;
    var event: Io.Event = .unset;
    var event_io: Io = undefined;

    extern "kernel32" fn SetConsoleCtrlHandler(
        handler: *const fn (windows.DWORD) callconv(.winapi) windows.BOOL,
        add: windows.BOOL,
    ) callconv(.winapi) windows.BOOL;

    fn onControl(kind: windows.DWORD) callconv(.winapi) windows.BOOL {
        // CTRL_C_EVENT and CTRL_BREAK_EVENT.
        if (kind > 1) return .FALSE;
        if (event.isSet()) std.process.exit(1);
        event.set(event_io);
        return .TRUE;
    }

    pub fn install(pool: *Pool) !@This() {
        event_io = pool.io;
        event.reset();
        if (SetConsoleCtrlHandler(onControl, .TRUE) == .FALSE) return error.ConsoleHandlerFailed;
        return .{};
    }

    pub fn watch(pool: *Pool) void {
        event.wait(pool.io) catch return;
        pool.events.putOneUncancelable(pool.io, .shutdown) catch {};
    }

    pub fn restore(_: *const @This()) void {
        _ = SetConsoleCtrlHandler(onControl, .FALSE);
    }
};

fn configure(fd: posix.fd_t) !void {
    const one: c_int = 1;
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, std.mem.asBytes(&one));
    if (@hasDecl(posix.SO, "NOSIGPIPE"))
        try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, std.mem.asBytes(&one));
    try setTimeout(fd, posix.SO.SNDTIMEO, 5000);
    try setTimeout(fd, posix.SO.RCVTIMEO, 5000);
}

fn setTimeout(fd: posix.fd_t, opt: u32, ms: i64) !void {
    const timeout: posix.timeval = .{
        .sec = @intCast(@divTrunc(ms, 1000)),
        .usec = @intCast(@mod(ms, 1000) * 1000),
    };
    try posix.setsockopt(fd, posix.SOL.SOCKET, opt, std.mem.asBytes(&timeout));
}

pub const Reader = struct {
    io: Io,
    fd: posix.fd_t,
    interface: Io.Reader,
    deadline: i64 = 0,
    timed_out: bool = false,
    timeout_set: i64,

    pub fn init(io: Io, conn: *Connection) Reader {
        return .{
            .io = io,
            .fd = conn.stream.socket.handle,
            .timeout_set = conn.read_timeout_ms,
            .interface = .{ .buffer = &conn.input, .seek = conn.seek, .end = conn.end, .vtable = &.{ .stream = stream, .readVec = readVec } },
        };
    }

    pub fn begin(self: *Reader, ms: i64) void {
        self.deadline = Io.Clock.awake.now(self.io).toMilliseconds() + ms;
        self.timed_out = false;
    }

    pub fn prefetch(self: *Reader) bool {
        if (self.interface.bufferedLen() != 0) return true;
        self.interface.seek = 0;
        self.interface.end = 0;
        if (@hasDecl(posix.MSG, "DONTWAIT")) {
            const n = std.c.recv(self.fd, self.interface.buffer.ptr, self.interface.buffer.len, posix.MSG.DONTWAIT);
            if (n > 0) self.interface.end = @intCast(n);
            // EOF and socket errors are readable too.
            return n >= 0 or posix.errno(n) != .AGAIN;
        }
        var fd: [1]posix.pollfd = .{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
        return (posix.poll(&fd, 0) catch 0) != 0;
    }

    fn recv(self: *Reader, dest: []u8) Io.Reader.Error!usize {
        while (true) {
            self.io.checkCancel() catch return error.ReadFailed;
            const remaining = self.deadline - Io.Clock.awake.now(self.io).toMilliseconds();
            if (remaining <= 0) {
                self.timed_out = true;
                return error.ReadFailed;
            }
            // Round a fresh timeout to the next 100 ms so hot connections reuse
            // the same socket option. Partial reads still use the remaining budget.
            const ms = @divTrunc(remaining + 99, 100) * 100;
            if (self.timeout_set != ms) {
                setTimeout(self.fd, posix.SO.RCVTIMEO, ms) catch return error.ReadFailed;
                self.timeout_set = ms;
            }
            const n = std.c.recv(self.fd, dest.ptr, dest.len, 0);
            if (n > 0) return @intCast(n);
            if (n == 0) return error.EndOfStream;
            switch (posix.errno(n)) {
                .INTR => continue,
                .AGAIN, .TIMEDOUT => self.timed_out = true,
                else => {},
            }
            return error.ReadFailed;
        }
    }

    fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const self: *Reader = @fieldParentPtr("interface", r);
        const available = r.buffer[r.end..];
        if (data[0].len >= available.len and data[0].len != 0) return self.recv(data[0]);
        r.end += try self.recv(available);
        return 0;
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *Reader = @fieldParentPtr("interface", r);
        if (r.buffer[r.end..].len != 0) {
            r.end += try self.recv(r.buffer[r.end..]);
            return 0;
        }
        const dest = try w.writableSliceGreedy(1);
        const len = try self.recv(limit.slice(dest));
        w.advance(len);
        return len;
    }
};

pub const Writer = struct {
    io: Io,
    fd: posix.fd_t,
    interface: Io.Writer,

    pub fn init(io: Io, conn: *const Connection, buffer: []u8) Writer {
        return .{
            .io = io,
            .fd = conn.stream.socket.handle,
            .interface = .{ .buffer = buffer, .vtable = &.{ .drain = drain } },
        };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Writer = @fieldParentPtr("interface", w);
        var vec: [16]posix.iovec_const = undefined;
        var len: usize = 0;
        addVec(&vec, &len, w.buffered());
        for (data[0 .. data.len - 1]) |bytes| addVec(&vec, &len, bytes);
        const pattern = data[data.len - 1];
        var repeated: [256]u8 = undefined;
        if (splat > 1 and pattern.len == 1) {
            const repeat_len = @min(splat, repeated.len);
            @memset(repeated[0..repeat_len], pattern[0]);
            addVec(&vec, &len, repeated[0..repeat_len]);
        } else if (pattern.len != 0) {
            for (0..@min(splat, vec.len - len)) |_| addVec(&vec, &len, pattern);
        }
        if (len == 0) return 0;
        const msg: posix.msghdr_const = .{
            .name = null,
            .namelen = 0,
            .iov = &vec,
            .iovlen = @intCast(len),
            .control = null,
            .controllen = 0,
            .flags = 0,
        };
        const flags = if (@hasDecl(posix.MSG, "NOSIGNAL")) posix.MSG.NOSIGNAL else 0;
        const dont_wait = if (@hasDecl(posix.MSG, "DONTWAIT")) posix.MSG.DONTWAIT else 0;
        var mode: u32 = dont_wait;
        while (true) {
            self.io.checkCancel() catch return error.WriteFailed;
            const n = std.c.sendmsg(self.fd, &msg, flags | mode);
            if (n > 0) return w.consume(@intCast(n));
            switch (posix.errno(n)) {
                .INTR => continue,
                .AGAIN => {
                    // Report immediate partial progress without waiting for the
                    // rest. Once the buffer stops accepting bytes, let the
                    // blocking socket's send timeout bound the wait.
                    if (mode == 0) return error.WriteFailed;
                    mode = 0;
                },
                else => return error.WriteFailed,
            }
        }
    }

    fn addVec(vec: []posix.iovec_const, len: *usize, bytes: []const u8) void {
        if (bytes.len == 0 or len.* == vec.len) return;
        vec[len.*] = .{ .base = bytes.ptr, .len = bytes.len };
        len.* += 1;
    }
};

// The Windows std.Io backend uses overlapped socket I/O. Bound each pending
// write with a cancelable timer, since blocking socket options do not apply.
pub const WindowsWriter = struct {
    interface: Io.Writer,
    inner: Io.net.Stream.Writer,

    pub fn init(io: Io, conn: *const Connection, buffer: []u8) WindowsWriter {
        return .{
            .interface = .{ .buffer = buffer, .vtable = &.{ .drain = drain } },
            .inner = conn.stream.writer(io, buffer),
        };
    }

    fn write(inner: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        return inner.vtable.drain(inner, data, splat);
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *WindowsWriter = @fieldParentPtr("interface", w);
        const io = self.inner.io;
        const inner = &self.inner.interface;
        inner.end = w.end;
        const Select = Io.Select(union(enum) {
            write: Io.Writer.Error!usize,
            timeout: Io.Cancelable!void,
        });
        var results: [2]Select.Union = undefined;
        var select = Select.init(io, &results);
        defer select.cancelDiscard();
        select.concurrent(.write, write, .{ inner, data, splat }) catch return error.WriteFailed;
        select.concurrent(.timeout, Io.sleep, .{ io, .fromSeconds(5), .awake }) catch return error.WriteFailed;
        switch (select.await() catch return error.WriteFailed) {
            .timeout => return error.WriteFailed,
            .write => |written| {
                w.end = inner.end;
                return written;
            },
        }
    }
};
