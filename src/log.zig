const std = @import("std");
const Io = std.Io;

var threaded: Io.Threaded = .init_single_threaded;
var arena_impl: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var ts_arena: std.heap.ThreadSafeAllocator = .{ .child_allocator = arena_impl.allocator() };
const io = threaded.io();
const arena = ts_arena.allocator();

fn log(
    comptime level: std.log.Level,
    comptime scope: @Type(.enum_literal),
    comptime format: []const u8,
    return_addr: usize,
    args: anytype,
) void {
    if (comptime !std.log.logEnabled(level, scope)) return;

    if (std.debug.getSelfDebugInfo()) |debug_info| {
        if (debug_info.getSymbol(arena, io, return_addr)) |symbol| {
            if (symbol.source_location) |loc| {
                defer arena.free(loc.file_name);
                const start = if (std.mem.findScalarLast(u8, loc.file_name, '/')) |idx|
                    idx + 1
                else
                    0;
                std.options.logFn(
                    level,
                    scope,
                    "{s}:{d}: " ++ format,
                    .{ loc.file_name[start..], loc.line } ++ args,
                );
                return;
            }
        } else |_| {}
    } else |_| {}

    std.options.logFn(level, scope, format, args);
}

pub const default_log_scope = .default;

// noinline to get correct returnAddress even during optimization

pub noinline fn debug(comptime format: []const u8, args: anytype) void {
    log(.debug, default_log_scope, format, @returnAddress(), args);
}

pub noinline fn err(comptime format: []const u8, args: anytype) void {
    log(.err, default_log_scope, format, @returnAddress(), args);
}

pub noinline fn warn(comptime format: []const u8, args: anytype) void {
    log(.warn, default_log_scope, format, @returnAddress(), args);
}

pub noinline fn info(comptime format: []const u8, args: anytype) void {
    log(.info, default_log_scope, format, @returnAddress(), args);
}

pub fn scoped(comptime scope: @Type(.enum_literal)) type {
    return struct {
        /// Log an error message. This log level is intended to be used
        /// when something has gone wrong. This might be recoverable or might
        /// be followed by the program exiting.
        pub noinline fn err(
            comptime format: []const u8,
            args: anytype,
        ) void {
            @branchHint(.cold);
            log(.err, scope, format, @returnAddress(), args);
        }

        /// Log a warning message. This log level is intended to be used if
        /// it is uncertain whether something has gone wrong or not, but the
        /// circumstances would be worth investigating.
        pub noinline fn warn(
            comptime format: []const u8,
            args: anytype,
        ) void {
            log(.warn, scope, format, @returnAddress(), args);
        }

        /// Log an info message. This log level is intended to be used for
        /// general messages about the state of the program.
        pub noinline fn info(
            comptime format: []const u8,
            args: anytype,
        ) void {
            log(.info, scope, format, @returnAddress(), args);
        }

        /// Log a debug message. This log level is intended to be used for
        /// messages which are only useful for debugging.
        pub noinline fn debug(
            comptime format: []const u8,
            args: anytype,
        ) void {
            log(.debug, scope, format, @returnAddress(), args);
        }
    };
}

test "log" {
    std.testing.log_level = .debug;

    info("hello world", .{});
}
