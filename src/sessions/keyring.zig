//! Worker-owned AES-GCM contexts and deterministic nonce allocation.
const std = @import("std");
const c = @import("c");
const envelope = @import("envelope.zig");

pub const max_previous_keys = 4;

const Sha256 = std.crypto.hash.sha2.Sha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
pub const Fingerprint = [Sha256.digest_length]u8;

/// A uniformly random 256-bit key and its public identifier.
pub const Key = struct {
    material: [32]u8,
    id: u32,
};

/// Durably reserves one never-reused epoch under the SHA-256 key fingerprint.
/// Implementations must coordinate all workers and issuers of the same key.
pub const ReserveNonceEpoch = *const fn (
    context: *anyopaque,
    worker_index: usize,
    fingerprint: Fingerprint,
) error{NonceUnavailable}!u64;

/// Startup or rotation callback for persistent nonce epochs.
pub const NonceSource = struct {
    context: *anyopaque,
    reserve: ReserveNonceEpoch,
};

pub const Error = error{
    ActiveKey,
    ContextCreationFailed,
    InvalidConfiguration,
    NonceExhausted,
    NonceUnavailable,
    UnknownKey,
};

/// The active AES context occupies slot zero; all other slots are open-only.
const Slot = struct {
    context: ?*c.EVP_AEAD_CTX = null,
    id: u32 = 0,
};

pub const Nonce = [envelope.nonce_bytes]u8;
pub const Secrets = struct {
    id: [envelope.id_bytes]u8,
    csrf: [envelope.csrf_bytes]u8,

    pub fn clear(self: *Secrets) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }
};

pub const Keyring = struct {
    slots: [1 + max_previous_keys]Slot = @splat(.{}),
    identity_key: [Hmac.mac_length]u8 = @splat(0),
    epoch: u64 = 0,
    next_counter: u64 = 0,

    /// Leaves a previously initialized ring intact if preparation fails.
    pub fn rotate(
        self: *Keyring,
        active: *const Key,
        previous: []const Key,
        nonce_source: NonceSource,
        worker_index: usize,
    ) Error!void {
        try validate(active, previous);
        var replacement: Keyring = .{};
        errdefer replacement.deinit();

        replacement.epoch = try reserve_epoch(active, nonce_source, worker_index);
        // Initialize the thread's BoringSSL error queue before opening any cookies.
        _ = c.ERR_peek_error();
        replacement.slots[0] = try prepare(active);
        for (previous, 1..) |*key, index| replacement.slots[index] = try prepare(key);

        hmac(&replacement.identity_key, "uwz-session identity v1", &active.material);
        self.deinit();
        self.* = replacement;
        std.crypto.secureZero(u8, &replacement.identity_key);
    }

    pub fn deinit(self: *Keyring) void {
        for (&self.slots) |*slot| {
            if (slot.context) |context| destroy(context);
            slot.* = .{};
        }
        std.crypto.secureZero(u8, &self.identity_key);
        self.epoch = 0;
        self.next_counter = 0;
    }

    pub fn retire(self: *Keyring, id: u32) Error!void {
        if (self.slots[0].id == id) return error.ActiveKey;
        for (self.slots[1..]) |*slot| {
            if (slot.id != id) continue;
            const context = slot.context orelse continue;
            destroy(context);
            slot.* = .{};
            return;
        }
        return error.UnknownKey;
    }

    pub fn next_nonce(self: *Keyring) error{NonceExhausted}!Nonce {
        // A reserved epoch owns exactly the 2^32 values of its counter.
        if (self.next_counter > std.math.maxInt(u32)) return error.NonceExhausted;
        var nonce: Nonce = undefined;
        std.mem.writeInt(u64, nonce[0..8], self.epoch, .big);
        std.mem.writeInt(u32, nonce[8..12], @intCast(self.next_counter), .big);
        self.next_counter += 1;
        return nonce;
    }

    pub fn derive_secrets(self: *const Keyring, nonce: Nonce, secrets: *Secrets) void {
        var input: [envelope.nonce_bytes + 1]u8 = undefined;
        @memcpy(input[0..envelope.nonce_bytes], &nonce);
        input[envelope.nonce_bytes] = 0;
        var digest: [Hmac.mac_length]u8 = undefined;
        defer std.crypto.secureZero(u8, &digest);
        hmac(&digest, &input, &self.identity_key);
        @memcpy(&secrets.id, digest[0..envelope.id_bytes]);
        input[envelope.nonce_bytes] = 1;
        hmac(&secrets.csrf, &input, &self.identity_key);
    }

    pub fn seal(
        self: *const Keyring,
        nonce: *const Nonce,
        plaintext: []const u8,
        aad: []const u8,
        ciphertext: []u8,
    ) error{SealFailed}!usize {
        const context = self.slots[0].context orelse return error.SealFailed;
        const marked = c.ERR_set_mark() == 1;
        var written: usize = 0;
        const result = c.EVP_AEAD_CTX_seal(
            context,
            ciphertext.ptr,
            &written,
            ciphertext.len,
            nonce,
            nonce.len,
            plaintext.ptr,
            plaintext.len,
            aad.ptr,
            aad.len,
        );
        restore_error_queue(marked, result);
        if (result != 1) return error.SealFailed;
        return written;
    }

    pub fn open(
        self: *const Keyring,
        id: u32,
        nonce: *const Nonce,
        ciphertext: []const u8,
        aad: []const u8,
        plaintext: []u8,
    ) error{InvalidCookie}!usize {
        const context = self.find_context(id) orelse return error.InvalidCookie;
        const marked = c.ERR_set_mark() == 1;
        var written: usize = 0;
        const result = c.EVP_AEAD_CTX_open(
            context,
            plaintext.ptr,
            &written,
            plaintext.len,
            nonce,
            nonce.len,
            ciphertext.ptr,
            ciphertext.len,
            aad.ptr,
            aad.len,
        );
        restore_error_queue(marked, result);
        if (result != 1) return error.InvalidCookie;
        return written;
    }

    fn find_context(self: *const Keyring, id: u32) ?*c.EVP_AEAD_CTX {
        for (&self.slots) |*slot| {
            if (slot.id != id) continue;
            return slot.context orelse continue;
        }
        return null;
    }
};

fn validate(active: *const Key, previous: []const Key) Error!void {
    if (previous.len > max_previous_keys) return error.InvalidConfiguration;
    for (previous, 0..) |*key, index| {
        if (same_key(active, key)) return error.InvalidConfiguration;
        for (previous[0..index]) |*other| {
            if (same_key(other, key)) return error.InvalidConfiguration;
        }
    }
}

fn same_key(left: *const Key, right: *const Key) bool {
    return left.id == right.id or c.CRYPTO_memcmp(&left.material, &right.material, left.material.len) == 0;
}

fn reserve_epoch(active: *const Key, nonce_source: NonceSource, worker_index: usize) Error!u64 {
    var digest: Fingerprint = undefined;
    defer std.crypto.secureZero(u8, &digest);
    fingerprint(active, &digest);
    return nonce_source.reserve(nonce_source.context, worker_index, digest);
}

pub fn fingerprint(key: *const Key, out: *Fingerprint) void {
    var hash = Sha256.init(.{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hash));
    hash.update(&key.material);
    hash.final(out);
}

fn prepare(key: *const Key) Error!Slot {
    const algorithm = c.EVP_aead_aes_256_gcm() orelse return error.ContextCreationFailed;
    const context = c.EVP_AEAD_CTX_new(algorithm, &key.material, key.material.len, envelope.tag_bytes) orelse {
        return error.ContextCreationFailed;
    };
    return .{ .context = context, .id = key.id };
}

fn destroy(context: *c.EVP_AEAD_CTX) void {
    c.EVP_AEAD_CTX_cleanup(context);
    // Clear the schedule even when an application supplies a native allocator.
    c.OPENSSL_cleanse(context, @sizeOf(c.EVP_AEAD_CTX));
    c.EVP_AEAD_CTX_free(context);
}

fn hmac(out: *[Hmac.mac_length]u8, input: []const u8, key: []const u8) void {
    var state = Hmac.init(key);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&state));
    state.update(input);
    state.final(out);
}

fn restore_error_queue(marked: bool, result: c_int) void {
    if (marked) {
        _ = c.ERR_pop_to_mark();
    } else if (result != 1) {
        c.ERR_clear_error();
    }
}
