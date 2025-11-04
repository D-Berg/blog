const std = @import("std");
const Allocator = std.mem.Allocator;

/// allocate all remaining data from reader
pub fn readAllocRemaining(reader: *std.Io.Reader, gpa: Allocator) ![]const u8 {
    var alloc_writer = std.Io.Writer.Allocating.init(gpa);
    errdefer alloc_writer.deinit();

    _ = try reader.streamRemaining(&alloc_writer.writer);

    return try alloc_writer.toOwnedSlice();
}

test readAllocRemaining {
    const gpa = std.testing.allocator;
    const expected = "ewofjoiejwfojefwobgbwkoi";
    var input_stream = std.Io.Reader.fixed(expected);

    const actual = try readAllocRemaining(&input_stream, gpa);
    defer gpa.free(actual);

    try std.testing.expectEqualStrings(expected, actual);
}
