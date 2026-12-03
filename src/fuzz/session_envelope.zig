//! Shared checks for the sealed-cookie framing parser.
const std = @import("std");
const envelope = @import("../sessions/envelope.zig");
const base64 = std.base64.url_safe_no_pad;

const minimum_wire_bytes = envelope.header_bytes + envelope.metadata_bytes + envelope.tag_bytes;

/// A minimum-size envelope in wire format for parser-only smoke tests.
pub const minimum_envelope = minimum: {
    const wire = [_]u8{envelope.wire_version} ++ @as([minimum_wire_bytes - 1]u8, @splat(0));
    var encoded: [base64.Encoder.calcSize(minimum_wire_bytes)]u8 = undefined;
    _ = base64.Encoder.encode(&encoded, &wire);
    break :minimum encoded;
};

pub fn fuzz_one(input: []const u8) void {
    var wire: [envelope.max_wire_bytes]u8 = undefined;
    const parsed = envelope.decode(input, &wire) catch return;
    std.debug.assert(parsed.header[0] == envelope.wire_version);
    std.debug.assert(parsed.id == std.mem.readInt(u32, parsed.header[1..5], .big));
    std.debug.assert(parsed.ciphertext.len >= envelope.metadata_bytes + envelope.tag_bytes);
    const length = parsed.header.len + parsed.ciphertext.len;
    var canonical: [envelope.max_cookie_value_bytes]u8 = undefined;
    std.debug.assert(std.mem.eql(u8, input, base64.Encoder.encode(&canonical, wire[0..length])));
}
