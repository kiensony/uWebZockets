const std = @import("std");

/// Zig's build summary counts skipped tests without naming the missing prerequisite.
pub fn unsupported(comptime reason: []const u8) error{SkipZigTest} {
    std.debug.print("skip: {s}\n", .{reason});
    return error.SkipZigTest;
}
