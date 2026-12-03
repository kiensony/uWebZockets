//! Prepared verification keys with one algorithm per key.
const std = @import("std");
const crypto = std.crypto;
const HmacSha256 = crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = crypto.hash.sha2.Sha256;
const Rsa = crypto.Certificate.rsa;
const Ecdsa = crypto.sign.ecdsa.EcdsaP256Sha256;
const Ed25519 = crypto.sign.Ed25519;

/// Verification algorithms supported by the compact JWT profile.
pub const Algorithm = enum { hs256, rs256, es256, eddsa };

/// Largest accepted key identifier in UTF-8 bytes.
pub const max_key_id_bytes = 128;
/// Largest supported RSA modulus and signature in bytes.
pub const max_signature_bytes = 512;

const HmacKey = struct {
    state: HmacSha256,
    active: bool,
};

const RsaSize = enum(usize) { rsa2048 = 256, rsa3072 = 384, rsa4096 = 512 };

const RsaKey = struct {
    public: Rsa.PublicKey,
    size: RsaSize,
};

/// Owned prepared key. Keep secret-bearing copies to a minimum and clear each
/// one before reclaiming its storage.
pub const KeyMaterial = union(Algorithm) {
    hs256: HmacKey,
    rs256: RsaKey,
    es256: Ecdsa.PublicKey,
    eddsa: Ed25519.PublicKey,

    /// Wipes the complete storage, including inactive union bytes.
    pub fn clear(self: *KeyMaterial) void {
        crypto.secureZero(u8, std.mem.asBytes(self));
    }
};

/// Prepared key with an optional borrowed case-sensitive identifier.
pub const Key = struct {
    kid: ?[]const u8 = null,
    material: KeyMaterial,
};

/// JOSE names are case-sensitive and are independent of Zig enum spellings.
pub fn parse_algorithm(name: []const u8) ?Algorithm {
    const names = std.StaticStringMap(Algorithm).initComptime(.{
        .{ "HS256", .hs256 },
        .{ "RS256", .rs256 },
        .{ "ES256", .es256 },
        .{ "EdDSA", .eddsa },
    });
    return names.get(name);
}

/// Returns whether an identifier can be matched by the compact verifier.
pub fn valid_key_id(kid: []const u8) bool {
    if (kid.len == 0 or kid.len > max_key_id_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(kid)) return false;
    for (kid) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

/// Prepares a high-entropy shared secret with the minimum size in RFC 7518 §3.2.
/// The input stays caller-owned and should be cleared after preparation.
pub fn hs256_key(secret: []const u8) error{InvalidKey}!KeyMaterial {
    if (secret.len < HmacSha256.mac_length) return error.InvalidKey;
    return .{ .hs256 = .{ .state = HmacSha256.init(secret), .active = true } };
}

/// Prepares unsigned big-endian RSA parameters with 2048, 3072, or 4096 bits.
pub fn rs256_key(modulus: []const u8, exponent: []const u8) error{InvalidKey}!KeyMaterial {
    const size: RsaSize = switch (modulus.len) {
        256 => .rsa2048,
        384 => .rsa3072,
        512 => .rsa4096,
        else => return error.InvalidKey,
    };
    if (modulus[0] < 0x80 or exponent.len == 0 or exponent[0] == 0) return error.InvalidKey;
    const public = Rsa.PublicKey.fromBytes(exponent, modulus) catch return error.InvalidKey;
    return .{ .rs256 = .{ .public = public, .size = size } };
}

/// Prepares a SEC 1 compressed or uncompressed P-256 public key.
pub fn es256_key(sec1: []const u8) error{InvalidKey}!KeyMaterial {
    if (sec1.len != Ecdsa.PublicKey.compressed_sec1_encoded_length and
        sec1.len != Ecdsa.PublicKey.uncompressed_sec1_encoded_length)
        return error.InvalidKey;
    return .{ .es256 = Ecdsa.PublicKey.fromSec1(sec1) catch return error.InvalidKey };
}

/// Prepares a canonical Ed25519 public key in its prime-order subgroup.
pub fn ed25519_key(bytes: [Ed25519.PublicKey.encoded_length]u8) error{InvalidKey}!KeyMaterial {
    const public = Ed25519.PublicKey.fromBytes(bytes) catch return error.InvalidKey;
    const point = Ed25519.Curve.fromBytes(bytes) catch return error.InvalidKey;
    point.rejectUnexpectedSubgroup() catch return error.InvalidKey;
    return .{ .eddsa = public };
}

/// Verifies only with the algorithm carried by the prepared key.
pub fn verify_signature(key: *const KeyMaterial, input: []const u8, sig: []const u8) bool {
    return switch (key.*) {
        .hs256 => |*prepared| verify_hmac(prepared, input, sig),
        .rs256 => |*prepared| verify_rsa(prepared, input, sig),
        .es256 => |public| verify_ecdsa(public, input, sig),
        .eddsa => |public| verify_ed25519(public, input, sig),
    };
}

fn verify_hmac(prepared: *const HmacKey, input: []const u8, signature: []const u8) bool {
    if (!prepared.active or signature.len != HmacSha256.mac_length) return false;
    var hmac = prepared.state;
    defer crypto.secureZero(u8, std.mem.asBytes(&hmac));
    hmac.update(input);
    var actual: [HmacSha256.mac_length]u8 = undefined;
    defer crypto.secureZero(u8, &actual);
    hmac.final(&actual);
    return crypto.timing_safe.eql([HmacSha256.mac_length]u8, actual, signature[0..HmacSha256.mac_length].*);
}

fn verify_rsa(key: *const RsaKey, input: []const u8, signature: []const u8) bool {
    if (signature.len != @backingInt(key.size)) return false;
    switch (key.size) {
        inline else => |size| {
            const bytes = @backingInt(size);
            Rsa.PKCS1v1_5Signature.verify(bytes, signature[0..bytes], input, key.public, Sha256) catch return false;
            return true;
        },
    }
}

fn verify_ecdsa(key: Ecdsa.PublicKey, input: []const u8, signature: []const u8) bool {
    const length = Ecdsa.Signature.encoded_length;
    if (signature.len != length) return false;
    const sig = Ecdsa.Signature.fromBytes(signature[0..length].*);
    sig.verify(input, key) catch return false;
    return true;
}

fn verify_ed25519(key: Ed25519.PublicKey, input: []const u8, signature: []const u8) bool {
    const length = Ed25519.Signature.encoded_length;
    if (signature.len != length) return false;
    const sig = Ed25519.Signature.fromBytes(signature[0..length].*);
    sig.verifyStrict(input, key) catch return false;
    return true;
}
