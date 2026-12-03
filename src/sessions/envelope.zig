//! Bounded parsing for the sealed-cookie wire envelope.
const std = @import("std");

pub const nonce_bytes = 12;
pub const tag_bytes = 16;
pub const id_bytes = 16;
pub const csrf_bytes = 32;
pub const wire_version = 1;
pub const header_bytes = 1 + @sizeOf(u32) + nonce_bytes;
pub const identity_bytes = id_bytes + 3 * @sizeOf(i64);
pub const metadata_bytes = identity_bytes + csrf_bytes;
pub const max_payload_bytes = 512;
pub const max_plaintext_bytes = metadata_bytes + max_payload_bytes;
pub const max_wire_bytes = header_bytes + max_plaintext_bytes + tag_bytes;
pub const max_cookie_value_bytes = base64.Encoder.calcSize(max_wire_bytes);

const base64 = std.base64.url_safe_no_pad;

/// Unauthenticated fields borrowed from the provided decode buffer.
pub const Decoded = struct {
    header: *const [header_bytes]u8,
    nonce: *const [nonce_bytes]u8,
    ciphertext: []const u8,
    id: u32,
};

/// Accepts the single canonical base64url encoding of a versioned envelope.
pub fn decode(value: []const u8, wire: *[max_wire_bytes]u8) error{InvalidCookie}!Decoded {
    if (value.len > max_cookie_value_bytes) return error.InvalidCookie;
    const length = base64.Decoder.calcSizeForSlice(value) catch return error.InvalidCookie;
    if (length < header_bytes + metadata_bytes + tag_bytes) return error.InvalidCookie;
    base64.Decoder.decode(wire[0..length], value) catch return error.InvalidCookie;
    if (wire[0] != wire_version) return error.InvalidCookie;
    return .{
        .header = wire[0..header_bytes],
        .nonce = wire[5..header_bytes],
        .ciphertext = wire[header_bytes..length],
        .id = std.mem.readInt(u32, wire[1..5], .big),
    };
}
