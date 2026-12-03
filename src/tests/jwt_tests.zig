const std = @import("std");
const jwt = @import("test_support").public_api.jwt;
const testing = std.testing;
const base64 = std.base64.url_safe_no_pad;
const hmac = std.crypto.auth.hmac.sha2.HmacSha256;

// RFC 7515 Appendix A.1 publishes this key as part of the test vector.
const vector_secret = "AyM1SysPpbyDfgZld3umj1qzKObwVMkoqQ-EstJQLr_T-1qS0gZH75" ++
    "aKtMN3Yj0iPS4hcgUuTwjAzZr1Z9CAow";
const vector_claims = "eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFt" ++
    "cGxlLmNvbS9pc19yb290Ijp0cnVlfQ";
const hs256_vector = "eyJ0eXAiOiJKV1QiLA0KICJhbGciOiJIUzI1NiJ9." ++ vector_claims ++
    ".dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
const rs256_vector = "eyJhbGciOiJSUzI1NiJ9." ++ vector_claims ++
    ".cC4hiUPoj9Eetdgtv3hF80EGrhuB__dzERat0XF9g2VtQgr9PJbu3XOiZj5RZmh7" ++
    "AAuHIm4Bh-0Qc_lF5YKt_O8W2Fp5jujGbds9uJdbF9CUAr7t1dnZcAcQjbKBYNX4" ++
    "BAynRFdiuB--f_nZLgrnbyTyWzO75vRK5h6xBArLIARNPvkSjtQBMHlb1L07Qe7K" ++
    "0GarZRmB_eSN9383LcOLn6_dO--xi12jzDwusC-eOkHWEsqtFZESc6BfI7noOPqv" ++
    "hJ1phCnvWh6IeYI2w9QOYEUipUTI8np6LbgGY9Fs98rqVt5AXLIhWkWywlVmtVrB" ++
    "p0igcN_IoypGlUPQGe77Rw";
const es256_vector = "eyJhbGciOiJFUzI1NiJ9." ++ vector_claims ++
    ".DtEhU3ljbEg8L38VWAfUAqOyKAM6-Xx-F4GawxaepmXFCgfTjDxw5djxLa8ISlSA" ++
    "pmWQxfKTUJqPP3-Kg6NU1Q";
const ed25519_vector = "eyJhbGciOiJFZERTQSJ9.RXhhbXBsZSBvZiBFZDI1NTE5IHNpZ25pbmc" ++
    ".hgyY0il_MGCjP0JzlnLWG1PPOt7-09PGcvMg3AIbQR6dWbhijcNR4ki4iylGjg5BhVsPt9g7sVvpAr_MuM0KAg";

test "JWT verifies the RFC 7515 HS256 vector and returns borrowed typed claims" {
    var secret: [64]u8 = undefined;
    try base64.Decoder.decode(&secret, vector_secret);
    defer std.crypto.secureZero(u8, &secret);
    var keys = [_]jwt.Key{.{ .material = try jwt.hs256_key(&secret) }};
    defer keys[0].material.clear();
    var storage: jwt.Storage = undefined;
    const Model = struct { iss: []const u8, exp: i64, @"http://example.com/is_root": bool };
    var input = hs256_vector[0..hs256_vector.len].*;
    const claims = try jwt.verify(Model, &input, .{
        .algorithms = &.{.hs256},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 1_300_819_379, .expected_type = "JWT" },
    });
    @memset(&input, 0);
    try testing.expectEqualStrings("joe", claims.iss);
    try testing.expectEqual(@as(i64, 1_300_819_380), claims.exp);
    try testing.expect(claims.@"http://example.com/is_root");
}

test "JWT verifies the RFC 7515 RS256 and ES256 vectors" {
    const modulus_text = "ofgWCuLjybRlzo0tZWJjNiuSfb4p4fAkd_wWJcyQoTbji9k0l8W26mPddx" ++
        "HmfHQp-Vaw-4qPCJrcS2mJPMEzP1Pt0Bm4d4QlL-yRT-SFd2lZS-pCgNMs" ++
        "D1W_YpRPEwOWvG6b32690r2jZ47soMZo9wGzjb_7OMg0LOL-bSf63kpaSH" ++
        "SXndS5z5rexMdbBYUsLA9e-KXBdQOS-UTo7WTBEMa2R2CapHg665xsmtdV" ++
        "MTBQY4uDZlxvb3qCo5ZwKh9kG4LT6_I5IhlJH7aGhyxXFvUK-DWNmoudF8" ++
        "NAco9_h9iaGNj8q2ethFkMLs91kzk2PAcDTW9gb54h4FRWyuXpoQ";
    var modulus: [256]u8 = undefined;
    try base64.Decoder.decode(&modulus, modulus_text);
    var sec1: [65]u8 = undefined;
    sec1[0] = 4;
    try base64.Decoder.decode(sec1[1..33], "f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU");
    try base64.Decoder.decode(sec1[33..65], "x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0");
    const keys = [_]jwt.Key{
        .{ .material = try jwt.rs256_key(&modulus, &.{ 1, 0, 1 }) },
        .{ .material = try jwt.es256_key(&sec1) },
    };
    var storage: jwt.Storage = undefined;
    const options: jwt.VerifyOptions = .{
        .algorithms = &.{ .rs256, .es256 },
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 1_300_819_379 },
    };
    for ([_][]const u8{ rs256_vector, es256_vector }) |token| {
        const claims = try jwt.verify(jwt.Claims, token, options);
        try testing.expectEqualStrings("joe", claims.iss.?);
        try testing.expectEqual(@as(?i64, 1_300_819_380), claims.exp);
    }
}

test "JWT Ed25519 authenticates the RFC 8037 JWS before rejecting its text payload" {
    var public_key: [32]u8 = undefined;
    try base64.Decoder.decode(&public_key, "11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo");
    const keys = [_]jwt.Key{.{ .material = try jwt.ed25519_key(public_key) }};
    var storage: jwt.Storage = undefined;
    const options: jwt.VerifyOptions = .{
        .algorithms = &.{.eddsa},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 0, .required = .{ .exp = false } },
    };
    try testing.expectError(error.MalformedClaims, jwt.verify(jwt.Claims, ed25519_vector, options));
    var wrong = ed25519_vector[0..ed25519_vector.len].*;
    wrong[wrong.len - 2] = 'B';
    try testing.expectError(error.InvalidSignature, jwt.verify(jwt.Claims, &wrong, options));
}

test "JWT Ed25519 authenticates a signed JSON claims set" {
    const Ed25519 = std.crypto.sign.Ed25519;
    var pair = Ed25519.KeyPair.generate(testing.io);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&pair));
    const keys = [_]jwt.Key{.{ .material = try jwt.ed25519_key(pair.public_key.toBytes()) }};
    const signing_input = "eyJhbGciOiJFZERTQSJ9.eyJleHAiOjEwfQ";
    const signature = try pair.sign(signing_input, null);
    var token: [signing_input.len + 1 + base64.Encoder.calcSize(Ed25519.Signature.encoded_length)]u8 = undefined;
    @memcpy(token[0..signing_input.len], signing_input);
    token[signing_input.len] = '.';
    _ = base64.Encoder.encode(token[signing_input.len + 1 ..], &signature.toBytes());
    var storage: jwt.Storage = undefined;
    const claims = try jwt.verify(jwt.Claims, &token, .{
        .algorithms = &.{.eddsa},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 0 },
    });
    try testing.expectEqual(@as(?i64, 10), claims.exp);
}

test "JWT enforces issuer, audience, subject, clock skew and required claims" {
    var secret: [64]u8 = undefined;
    try base64.Decoder.decode(&secret, vector_secret);
    defer std.crypto.secureZero(u8, &secret);
    var keys = [_]jwt.Key{.{ .kid = "primary", .material = try jwt.hs256_key(&secret) }};
    defer keys[0].material.clear();
    var storage: jwt.Storage = undefined;
    var buffer: [1024]u8 = undefined;
    const token = sign_hs256(&buffer, &secret, "{\"alg\":\"HS256\",\"kid\":\"primary\"}", "{\"exp\":110,\"nbf\":90,\"iat\":95,\"iss\":\"issuer\",\"aud\":[\"a\",\"b\"],\"sub\":\"user\",\"jti\":\"id\"}");
    var options: jwt.VerifyOptions = .{
        .algorithms = &.{.hs256},
        .keys = &keys,
        .storage = &storage,
        .policy = .{
            .now = 93,
            .clock_skew_seconds = 2,
            .issuer = "issuer",
            .audience = "b",
            .subject = "user",
            .required = .{ .nbf = true, .iat = true, .jti = true },
        },
    };
    const claims = try jwt.verify(jwt.Claims, token, options);
    try testing.expectEqualStrings("id", claims.jti.?);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "b" }), claims.aud.?.multiple);
    options.policy.now = 112;
    try testing.expectError(error.Expired, jwt.verify(jwt.Claims, token, options));
    options.policy.now = 111;
    _ = try jwt.verify(jwt.Claims, token, options);
    options.policy.now = 87;
    try testing.expectError(error.NotYetValid, jwt.verify(jwt.Claims, token, options));
    options.policy.now = 92;
    try testing.expectError(error.IssuedInFuture, jwt.verify(jwt.Claims, token, options));
    options.policy.now = 99;
    options.policy.issuer = "another";
    try testing.expectError(error.IssuerMismatch, jwt.verify(jwt.Claims, token, options));
    options.policy.issuer = "issuer";
    options.policy.audience = "another";
    try testing.expectError(error.AudienceMismatch, jwt.verify(jwt.Claims, token, options));
    options.policy.audience = "b";
    options.policy.subject = "another";
    try testing.expectError(error.SubjectMismatch, jwt.verify(jwt.Claims, token, options));
    options.policy.subject = "user";
    const without_jti = sign_hs256(&buffer, &secret, "{\"alg\":\"HS256\",\"kid\":\"primary\"}", "{\"exp\":110,\"nbf\":90,\"iat\":95,\"iss\":\"issuer\",\"aud\":\"b\",\"sub\":\"user\"}");
    try testing.expectError(error.MissingClaim, jwt.verify(jwt.Claims, without_jti, options));
    options.policy.required.jti = false;
    try testing.expectEqualStrings("b", (try jwt.verify(jwt.Claims, without_jti, options)).aud.?.single);
}

test "JWT rejects unsupported or misconfigured algorithms and ambiguous keys" {
    var secret: [64]u8 = undefined;
    try base64.Decoder.decode(&secret, vector_secret);
    defer std.crypto.secureZero(u8, &secret);
    var key = jwt.Key{ .material = try jwt.hs256_key(&secret) };
    defer key.material.clear();
    var storage: jwt.Storage = undefined;
    var options: jwt.VerifyOptions = .{
        .algorithms = &.{.rs256},
        .keys = (&key)[0..1],
        .storage = &storage,
        .policy = .{ .now = 1_300_819_379 },
    };
    try testing.expectError(error.AlgorithmNotAllowed, jwt.verify(jwt.Claims, hs256_vector, options));
    try testing.expectError(error.KeyNotFound, jwt.verify(jwt.Claims, rs256_vector, options));
    options.algorithms = &.{};
    try testing.expectError(error.InvalidConfiguration, jwt.verify(jwt.Claims, hs256_vector, options));
    options.algorithms = &.{.hs256};
    var ambiguous = [_]jwt.Key{ key, key };
    defer for (&ambiguous) |*copy| copy.material.clear();
    options.keys = &ambiguous;
    try testing.expectError(error.AmbiguousKey, jwt.verify(jwt.Claims, hs256_vector, options));
    options.keys = (&key)[0..1];
    var buffer: [1024]u8 = undefined;
    const none = sign_hs256(&buffer, &secret, "{\"alg\":\"none\"}", "{}");
    try testing.expectError(error.UnsupportedAlgorithm, jwt.verify(jwt.Claims, none, options));
    try testing.expectError(error.InvalidKey, jwt.hs256_key("short"));
    key.material.clear();
    try testing.expectEqualSlices(u8, &@as([@sizeOf(jwt.KeyMaterial)]u8, @splat(0)), std.mem.asBytes(&key.material));
}

test "JWT rejects noncanonical compact encoding and duplicate JSON names" {
    var secret: [64]u8 = undefined;
    try base64.Decoder.decode(&secret, vector_secret);
    defer std.crypto.secureZero(u8, &secret);
    var keys = [_]jwt.Key{.{ .material = try jwt.hs256_key(&secret) }};
    defer keys[0].material.clear();
    var storage: jwt.Storage = undefined;
    const options: jwt.VerifyOptions = .{
        .algorithms = &.{.hs256},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 0 },
    };
    try testing.expectError(error.MalformedToken, jwt.verify(jwt.Claims, hs256_vector ++ "=", options));
    try testing.expectError(error.MalformedToken, jwt.verify(jwt.Claims, hs256_vector[0 .. hs256_vector.len - 1] ++ "l", options));
    try testing.expectError(error.MalformedToken, jwt.verify(jwt.Claims, "a.b.c.d", options));
    try testing.expectError(error.TokenTooLarge, jwt.verify(jwt.Claims, &@as([jwt.max_token_bytes + 1]u8, @splat('a')), options));
    var buffer: [1024]u8 = undefined;
    const repeated_header = sign_hs256(&buffer, &secret, "{\"alg\":\"HS256\",\"alg\":\"HS256\"}", "{\"exp\":10}");
    try testing.expectError(error.DuplicateField, jwt.verify(jwt.Claims, repeated_header, options));
    const repeated_claim = sign_hs256(&buffer, &secret, "{\"alg\":\"HS256\"}", "{\"exp\":10,\"e\\u0078p\":10}");
    try testing.expectError(error.DuplicateField, jwt.verify(jwt.Claims, repeated_claim, options));
    const repeated_nested = sign_hs256(&buffer, &secret, "{\"alg\":\"HS256\"}", "{\"exp\":10,\"custom\":{\"n\":1,\"n\":2}}");
    try testing.expectError(error.DuplicateField, jwt.verify(jwt.Claims, repeated_nested, options));
}

test "JWT rejects each compact section and JSON work above its bounds" {
    var secret: [64]u8 = undefined;
    try base64.Decoder.decode(&secret, vector_secret);
    defer std.crypto.secureZero(u8, &secret);
    var keys = [_]jwt.Key{.{ .material = try jwt.hs256_key(&secret) }};
    defer keys[0].material.clear();
    var storage: jwt.Storage = undefined;
    var buffer: [jwt.max_token_bytes]u8 = undefined;
    var options: jwt.VerifyOptions = .{
        .algorithms = &.{.hs256},
        .keys = &keys,
        .storage = &storage,
        .policy = .{ .now = 0 },
    };
    const header = "{\"alg\":\"HS256\"}";
    const payload = "{\"exp\":10}";
    const large_header = @as([jwt.max_header_bytes + 1 - header.len]u8, @splat(' ')) ++ header;
    const large_payload = @as([jwt.max_payload_bytes + 1 - payload.len]u8, @splat(' ')) ++ payload;
    const long_claim = "{\"exp\":10,\"text\":\"" ++ @as([1025]u8, @splat('a')) ++ "\"}";
    const nested_claim = "{\"exp\":10,\"nested\":" ++ @as([12]u8, @splat('[')) ++ "0" ++ @as([12]u8, @splat(']')) ++ "}";
    const many_values = "{\"exp\":10,\"array\":[" ++ repeat("0,", 192) ++ "0]}";
    const many_audiences = "{\"exp\":10,\"aud\":[" ++ repeat("\"a\",", 16) ++ "\"b\"]}";
    const large_signature = "eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjEwfQ." ++ @as([684]u8, @splat('A'));
    try testing.expectError(error.TokenTooLarge, jwt.verify(jwt.Claims, large_signature, options));
    try testing.expectError(error.TokenTooLarge, jwt.verify(jwt.Claims, sign_hs256(&buffer, &secret, large_header, payload), options));
    try testing.expectError(error.TokenTooLarge, jwt.verify(jwt.Claims, sign_hs256(&buffer, &secret, header, large_payload), options));
    for ([_][]const u8{ long_claim, nested_claim, many_values, many_audiences }) |malformed| {
        const token = sign_hs256(&buffer, &secret, header, malformed);
        try testing.expectError(error.CapacityExceeded, jwt.verify(jwt.Claims, token, options));
    }
    var excess_keys: [jwt.max_keys + 1]jwt.Key = undefined;
    options.keys = &excess_keys;
    try testing.expectError(error.InvalidConfiguration, jwt.verify(jwt.Claims, hs256_vector, options));
}

fn repeat(comptime part: []const u8, comptime count: usize) [part.len * count]u8 {
    var output: [part.len * count]u8 = undefined;
    for (0..count) |index| @memcpy(output[index * part.len ..][0..part.len], part);
    return output;
}

fn sign_hs256(out: []u8, secret: []const u8, header: []const u8, payload: []const u8) []const u8 {
    const header_end = base64.Encoder.encode(out, header).len;
    out[header_end] = '.';
    const payload_end = header_end + 1 + base64.Encoder.encode(out[header_end + 1 ..], payload).len;
    var tag: [hmac.mac_length]u8 = undefined;
    hmac.create(&tag, out[0..payload_end], secret);
    out[payload_end] = '.';
    return out[0 .. payload_end + 1 + base64.Encoder.encode(out[payload_end + 1 ..], &tag).len];
}
