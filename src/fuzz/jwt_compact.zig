//! Shared checks for the compact token and authenticated claims parsers.
const std = @import("std");
const jwt = @import("../jwt/jwt.zig");
const encoder = std.base64.url_safe_no_pad.Encoder;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

/// Fixed tokenizer fixture material. It grants no authority outside this harness.
const fixture_key: [32]u8 = @splat(0xa5);
const header = "eyJhbGciOiJIUzI1NiJ9.";

pub fn fuzz_one(input: []const u8) void {
    if (input.len > jwt.max_token_bytes) return;
    const material = comptime prepared: {
        @setEvalBranchQuota(10_000);
        break :prepared jwt.hs256_key(&fixture_key) catch @compileError("invalid JWT test fixture");
    };
    var keys = [_]jwt.Key{.{ .material = material }};
    defer keys[0].material.clear();
    var storage: jwt.Storage = undefined;
    const options: jwt.VerifyOptions = .{
        .algorithms = &.{.hs256},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 0, .required = .{ .exp = false } },
    };

    check(input, options);
    if (input.len == 0 or input.len > jwt.max_payload_bytes) return;

    // Authenticate a second copy so mutations can reach the claims parser.
    var compact: [jwt.max_token_bytes]u8 = undefined;
    @memcpy(compact[0..header.len], header);
    const payload = encoder.encode(compact[header.len..], input);
    const signing_end = header.len + payload.len;
    var signature: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&signature, compact[0..signing_end], &fixture_key);
    compact[signing_end] = '.';
    const tail = encoder.encode(compact[signing_end + 1 ..], &signature);
    check(compact[0 .. signing_end + 1 + tail.len], options);
}

fn check(token: []const u8, options: jwt.VerifyOptions) void {
    const claims = jwt.verify(jwt.Claims, token, options) catch return;
    if (claims.exp) |expiration| std.debug.assert(expiration > 0);
    if (claims.nbf) |not_before| std.debug.assert(not_before <= 0);
    if (claims.iat) |issued_at| std.debug.assert(issued_at <= 0);
}
