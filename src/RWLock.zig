const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Semaphore = @import("Semaphore.zig");

const RWLock = @This();

state: usize = 0,
mutex: std.Io.Mutex = .{ .state = .unlocked },
semaphore: Semaphore = .{},

const IS_WRITING: usize = 1;
const WRITER: usize = 1 << 1;
const READER: usize = 1 << (1 + @bitSizeOf(Count));
const WRITER_MASK: usize = std.math.maxInt(Count) << @ctz(WRITER);
const READER_MASK: usize = std.math.maxInt(Count) << @ctz(READER);
const Count = std.meta.Int(.unsigned, @divFloor(@bitSizeOf(usize) - 1, 2));

pub fn tryLock(rwl: *RWLock, io: Io) bool {
    if (rwl.mutex.tryLock()) {
        const state = @atomicLoad(usize, &rwl.state, .seq_cst);
        if (state & READER_MASK == 0) {
            _ = @atomicRmw(usize, &rwl.state, .Or, IS_WRITING, .seq_cst);
            return true;
        }

        rwl.mutex.unlock(io);
    }

    return false;
}

pub fn lock(rwl: *RWLock, io: Io) !void {
    _ = @atomicRmw(usize, &rwl.state, .Add, WRITER, .seq_cst);
    try rwl.mutex.lock(io);

    const state = @atomicRmw(usize, &rwl.state, .Add, IS_WRITING -% WRITER, .seq_cst);
    if (state & READER_MASK != 0)
        try rwl.semaphore.wait(io);
}

pub fn unlock(rwl: *RWLock, io: Io) void {
    _ = @atomicRmw(usize, &rwl.state, .And, ~IS_WRITING, .seq_cst);
    rwl.mutex.unlock(io);
}

pub fn tryLockShared(rwl: *RWLock, io: Io) bool {
    const state = @atomicLoad(usize, &rwl.state, .seq_cst);
    if (state & (IS_WRITING | WRITER_MASK) == 0) {
        _ = @cmpxchgStrong(
            usize,
            &rwl.state,
            state,
            state + READER,
            .seq_cst,
            .seq_cst,
        ) orelse return true;
    }

    if (rwl.mutex.tryLock()) {
        _ = @atomicRmw(usize, &rwl.state, .Add, READER, .seq_cst);
        rwl.mutex.unlock(io);
        return true;
    }

    return false;
}

pub fn lockShared(rwl: *RWLock, io: Io) !void {
    var state = @atomicLoad(usize, &rwl.state, .seq_cst);
    while (state & (IS_WRITING | WRITER_MASK) == 0) {
        state = @cmpxchgWeak(
            usize,
            &rwl.state,
            state,
            state + READER,
            .seq_cst,
            .seq_cst,
        ) orelse return;
    }

    try rwl.mutex.lock(io);
    _ = @atomicRmw(usize, &rwl.state, .Add, READER, .seq_cst);
    rwl.mutex.unlock(io);
}

pub fn unlockShared(rwl: *RWLock, io: Io) void {
    const state = @atomicRmw(usize, &rwl.state, .Sub, READER, .seq_cst);

    if ((state & READER_MASK == READER) and (state & IS_WRITING != 0))
        rwl.semaphore.post(io) catch return;
}

const testing = std.testing;

test "RWLock - internal state" {
    var rwl = RWLock{};

    // The following failed prior to the fix for Issue #13163,
    // where the WRITER flag was subtracted by the lock method.

    const io = testing.io;
    try rwl.lock(io);
    rwl.unlock(io);
    try testing.expectEqual(rwl, RWLock{});
}

test "smoke test" {
    var rwl = RWLock{};

    const io = testing.io;

    try rwl.lock(io);
    try testing.expect(!rwl.tryLock(io));
    try testing.expect(!rwl.tryLockShared(io));
    rwl.unlock(io);

    try testing.expect(rwl.tryLock(io));
    try testing.expect(!rwl.tryLock(io));
    try testing.expect(!rwl.tryLockShared(io));
    rwl.unlock(io);

    try rwl.lockShared(io);
    try testing.expect(!rwl.tryLock(io));
    try testing.expect(rwl.tryLockShared(io));
    rwl.unlockShared(io);
    rwl.unlockShared(io);

    try testing.expect(rwl.tryLockShared(io));
    try testing.expect(!rwl.tryLock(io));
    try testing.expect(rwl.tryLockShared(io));
    rwl.unlockShared(io);
    rwl.unlockShared(io);

    try rwl.lock(io);
    rwl.unlock(io);
}

test "concurrent access" {
    if (builtin.single_threaded)
        return;

    const num_writers: usize = 2;
    const num_readers: usize = 4;
    const num_writes: usize = 1000;
    const num_reads: usize = 2000;

    const Runner = struct {
        const Runner = @This();

        rwl: RWLock,
        writes: usize,
        reads: std.atomic.Value(usize),

        val_a: usize,
        val_b: usize,

        fn reader(run: *Runner, io: Io, thread_idx: usize) !void {
            var prng = std.Random.DefaultPrng.init(thread_idx);
            const rnd = prng.random();
            while (true) {
                try run.rwl.lockShared(io);
                defer run.rwl.unlockShared(io);

                try testing.expect(run.writes <= num_writes);
                if (run.reads.fetchAdd(1, .monotonic) >= num_reads) break;

                // We use `volatile` accesses so that we can make sure the memory is accessed either
                // side of a yield, maximising chances of a race.
                const a_ptr: *const volatile usize = &run.val_a;
                const b_ptr: *const volatile usize = &run.val_b;

                const old_a = a_ptr.*;
                if (rnd.boolean()) try std.Thread.yield();
                const old_b = b_ptr.*;
                try testing.expect(old_a == old_b);
            }
        }

        fn writer(run: *Runner, io: Io, thread_idx: usize) !void {
            var prng = std.Random.DefaultPrng.init(thread_idx);
            const rnd = prng.random();
            while (true) {
                try run.rwl.lock(io);
                defer run.rwl.unlock(io);

                try testing.expect(run.writes <= num_writes);
                if (run.writes == num_writes) break;

                // We use `volatile` accesses so that we can make sure the memory is accessed either
                // side of a yield, maximising chances of a race.
                const a_ptr: *volatile usize = &run.val_a;
                const b_ptr: *volatile usize = &run.val_b;

                const new_val = rnd.int(usize);

                const old_a = a_ptr.*;
                a_ptr.* = new_val;
                if (rnd.boolean()) try std.Thread.yield();
                const old_b = b_ptr.*;
                b_ptr.* = new_val;
                try testing.expect(old_a == old_b);

                run.writes += 1;
            }
        }
    };

    const io = testing.io;

    var run: Runner = .{
        .rwl = .{},
        .writes = 0,
        .reads = .init(0),
        .val_a = 0,
        .val_b = 0,
    };
    var write_threads: [num_writers]std.Thread = undefined;
    var read_threads: [num_readers]std.Thread = undefined;

    for (&write_threads, 0..) |*t, i| t.* = try .spawn(.{}, Runner.writer, .{ &run, io, i });
    for (&read_threads, num_writers..) |*t, i| t.* = try .spawn(.{}, Runner.reader, .{ &run, io, i });

    for (write_threads) |t| t.join();
    for (read_threads) |t| t.join();

    try testing.expect(run.writes == num_writes);
    try testing.expect(run.reads.raw >= num_reads);
}
