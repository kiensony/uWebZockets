//! Verification of signed JWTs using JWS Compact Serialization.
const std = @import("std");
const claims = @import("claims.zig");
const keys = @import("keys.zig");
const decoder = std.base64.url_safe_no_pad.Decoder;
const encoder = std.base64.url_safe_no_pad.Encoder;

pub const Algorithm = keys.Algorithm;
pub const Key = keys.Key;
pub const KeyMaterial = keys.KeyMaterial;
pub const hs256_key = keys.hs256_key;
pub const rs256_key = keys.rs256_key;
pub const es256_key = keys.es256_key;
pub const ed25519_key = keys.ed25519_key;
pub const parse_algorithm = keys.parse_algorithm;
pub const valid_key_id = keys.valid_key_id;
pub const max_key_id_bytes = keys.max_key_id_bytes;
pub const Claims = claims.Claims;
pub const Audience = claims.Audience;
pub const Policy = claims.Policy;
pub const RequiredClaims = claims.RequiredClaims;

/// Maximum decoded protected-header length.
pub const max_header_bytes = 512;
/// Maximum decoded claims length.
pub const max_payload_bytes = 4096;
/// Maximum compact serialization length, including the two separators.
pub const max_token_bytes = encoder.calcSize(max_header_bytes) + encoder.calcSize(max_payload_bytes) +
    encoder.calcSize(keys.max_signature_bytes) + 2;
/// Maximum prepared key slots searched for one token.
pub const max_keys = 32;

const max_json_depth = 12;
const max_header_tokens = 64;
const max_claim_tokens = 192;
const max_claim_value_bytes = 1024;

/// Caller-owned decode and JSON storage. Returned views remain live until
/// this storage is used again. The token buffer may be released on return.
pub const Storage = struct {
    payload: [max_payload_bytes]u8,
    json: [32 * 1024]u8 align(16),

    /// Wipes previously decoded claims after all borrowed views are released.
    pub fn clear(self: *Storage) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }
};

/// Mandatory caller-selected algorithm allowlist, prepared keys, and clock.
pub const VerifyOptions = struct {
    algorithms: []const Algorithm,
    keys: []const Key,
    storage: *Storage,
    policy: Policy,
};

/// Stable local verification failures. Unknown algorithms, policy refusals,
/// and key or signature failures are distinct.
pub const VerifyError = claims.ClaimError || error{
    AlgorithmNotAllowed,
    AmbiguousKey,
    DuplicateField,
    InvalidConfiguration,
    InvalidSignature,
    KeyNotFound,
    MalformedHeader,
    MalformedToken,
    TokenTooLarge,
    TypeMismatch,
    UnsupportedAlgorithm,
    UnsupportedHeader,
};

const Compact = struct {
    header: []const u8,
    payload: []const u8,
    signature: []const u8,
    signing_input: []const u8,
};

const Header = struct {
    algorithm: Algorithm,
    kid: ?[]const u8,
    typ: ?[]const u8,
};

const JsonError = error{ CapacityExceeded, DuplicateField, MalformedJson };

/// Verifies the compact signature before interpreting claims. Use Claims
/// for the registered fields, or a type supported by std.json for application
/// claims. All returned slices borrow storage, including escaped strings.
pub fn verify(comptime T: type, token: []const u8, options: VerifyOptions) VerifyError!T {
    if (options.algorithms.len == 0 or options.algorithms.len > std.enums.values(Algorithm).len or
        options.keys.len > max_keys) return error.InvalidConfiguration;
    const compact = try split_token(token);

    var header_bytes: [max_header_bytes]u8 = undefined;
    var header_storage: [8 * 1024]u8 align(16) = undefined;
    var header_allocator = std.heap.FixedBufferAllocator.init(&header_storage);
    const header = try parse_header(try decode(&header_bytes, compact.header), header_allocator.allocator());
    if (std.mem.indexOfScalar(Algorithm, options.algorithms, header.algorithm) == null) {
        return error.AlgorithmNotAllowed;
    }
    if (options.policy.expected_type) |expected| {
        const actual = header.typ orelse return error.TypeMismatch;
        if (!std.mem.eql(u8, actual, expected)) return error.TypeMismatch;
    }
    if (compact.signature.len == 0) return error.MalformedToken;
    var signature_bytes: [keys.max_signature_bytes]u8 = undefined;
    const signature = try decode(&signature_bytes, compact.signature);
    const payload = try decode(&options.storage.payload, compact.payload);
    const key = try select_key(options.keys, header);
    if (!keys.verify_signature(key, compact.signing_input, signature)) return error.InvalidSignature;

    var claims_allocator = std.heap.FixedBufferAllocator.init(&options.storage.json);
    return verify_claims(T, payload, options.policy, claims_allocator.allocator());
}

fn split_token(token: []const u8) VerifyError!Compact {
    if (token.len > max_token_bytes) return error.TokenTooLarge;
    const first = std.mem.indexOfScalar(u8, token, '.') orelse return error.MalformedToken;
    const second = std.mem.indexOfScalarPos(u8, token, first + 1, '.') orelse return error.MalformedToken;
    if (first == 0 or second == first + 1) return error.MalformedToken;
    const signature = token[second + 1 ..];
    if (std.mem.indexOfScalar(u8, signature, '.') != null) return error.MalformedToken;
    return .{
        .header = token[0..first],
        .payload = token[first + 1 .. second],
        .signature = signature,
        .signing_input = token[0..second],
    };
}

fn decode(buffer: []u8, encoded: []const u8) VerifyError![]const u8 {
    const len = decoder.calcSizeForSlice(encoded) catch return error.MalformedToken;
    if (len > buffer.len) return error.TokenTooLarge;
    // The strict URL decoder rejects both padding and nonzero unused bits.
    decoder.decode(buffer[0..len], encoded) catch return error.MalformedToken;
    return buffer[0..len];
}

fn select_key(prepared: []const Key, header: Header) VerifyError!*const KeyMaterial {
    var match: ?*const KeyMaterial = null;
    for (prepared) |*key| {
        if (std.meta.activeTag(key.material) != header.algorithm or !same_id(key.kid, header.kid)) continue;
        if (match != null) return error.AmbiguousKey;
        match = &key.material;
    }
    return match orelse error.KeyNotFound;
}

fn same_id(configured: ?[]const u8, presented: ?[]const u8) bool {
    const name = configured orelse return presented == null;
    const kid = presented orelse return false;
    return std.mem.eql(u8, name, kid);
}

fn parse_header(input: []const u8, allocator: std.mem.Allocator) VerifyError!Header {
    const value = parse_json(input, allocator, max_header_tokens, max_header_bytes) catch |err| switch (err) {
        error.MalformedJson => return error.MalformedHeader,
        else => |bounded_error| return bounded_error,
    };
    const object = value.object;
    // This profile has no critical extensions, nested JWT, or token-provided
    // key sources. Keys are selected exclusively from caller-owned policy.
    for ([_][]const u8{ "crit", "b64", "cty", "jwk", "jku", "x5c", "x5u" }) |parameter| {
        if (object.contains(parameter)) return error.UnsupportedHeader;
    }
    const name = (try header_string(object, "alg")) orelse return error.MalformedHeader;
    const algorithm = parse_algorithm(name) orelse return error.UnsupportedAlgorithm;
    const kid = try header_string(object, "kid");
    if (kid) |id| {
        if (!valid_key_id(id)) return error.MalformedHeader;
    }
    return .{ .algorithm = algorithm, .kid = kid, .typ = try header_string(object, "typ") };
}

fn header_string(object: std.json.ObjectMap, name: []const u8) VerifyError!?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) return error.MalformedHeader;
    return value.string;
}

fn verify_claims(comptime T: type, input: []const u8, policy: Policy, allocator: std.mem.Allocator) VerifyError!T {
    const value = parse_json(input, allocator, max_claim_tokens, max_claim_value_bytes) catch |err| switch (err) {
        error.MalformedJson => return error.MalformedClaims,
        else => |bounded_error| return bounded_error,
    };
    const registered = try claims.validate(value.object, policy, allocator);
    if (T == Claims) return registered;
    return std.json.parseFromValueLeaky(T, allocator, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.CapacityExceeded,
        else => error.MalformedClaims,
    };
}

fn parse_json(input: []const u8, allocator: std.mem.Allocator, max_tokens: usize, max_value_bytes: usize) JsonError!std.json.Value {
    try check_json_structure(input, max_tokens);
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, input, .{
        .max_value_len = max_value_bytes,
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.DuplicateField => return error.DuplicateField,
        error.OutOfMemory, error.ValueTooLong => return error.CapacityExceeded,
        else => return error.MalformedJson,
    };
    if (value != .object) return error.MalformedJson;
    return value;
}

fn check_json_structure(input: []const u8, max_tokens: usize) JsonError!void {
    // Bound the structural work before building any decoded JSON values.
    // BitStack's byte list reserves one cache line in addition to its payload.
    var stack_bytes: [std.atomic.cache_line + 4]u8 align(16) = undefined;
    var stack_allocator = std.heap.FixedBufferAllocator.init(&stack_bytes);
    var scanner = std.json.Scanner.initCompleteInput(stack_allocator.allocator(), input);
    defer scanner.deinit();
    var tokens: usize = 0;
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.CapacityExceeded,
            else => return error.MalformedJson,
        };
        if (scanner.stackHeight() > max_json_depth) return error.CapacityExceeded;
        switch (token) {
            .end_of_document => return,
            .partial_string,
            .partial_number,
            .partial_string_escaped_1,
            .partial_string_escaped_2,
            .partial_string_escaped_3,
            .partial_string_escaped_4,
            => continue,
            else => tokens += 1,
        }
        if (tokens > max_tokens) return error.CapacityExceeded;
    }
}
