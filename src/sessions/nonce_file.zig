//! Durable startup-only nonce epochs for workers sharing a trusted directory.
const std = @import("std");
const keyring = @import("keyring.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const Fingerprint = keyring.Fingerprint;
const Path = [2 * Sha256.digest_length]u8;
const counter_bytes = @sizeOf(u64);
const Record = [counter_bytes + Sha256.digest_length]u8;

/// Fixed-size, lock-protected per-key counters in a private persistent directory.
///
/// The directory and filesystem must support exclusive locks and directory
/// sync. Every issuer of a key must share this registry or use a different key.
/// After the registry is lost, rolled back, or corrupted, provision a new key.
pub const NonceFile = struct {
    dir: std.Io.Dir,
    io: std.Io,

    /// Provision once for a new key. Existing records are never overwritten.
    pub fn provision(self: *const NonceFile, key: *const keyring.Key) error{ AlreadyProvisioned, NonceUnavailable }!void {
        var fingerprint: Fingerprint = undefined;
        defer std.crypto.secureZero(u8, &fingerprint);
        keyring.fingerprint(key, &fingerprint);
        const path = filename(fingerprint);
        const file = self.dir.createFile(self.io, &path, .{
            .exclusive = true,
            .lock = .exclusive,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => return error.AlreadyProvisioned,
            else => return error.NonceUnavailable,
        };
        defer file.close(self.io);
        try self.persist(file, fingerprint, 0);
    }

    /// Borrows the directory and I/O through startup or rotation.
    pub fn source(self: *NonceFile) keyring.NonceSource {
        return .{ .context = self, .reserve = reserve };
    }

    fn reserve(context: *anyopaque, _: usize, fingerprint: Fingerprint) error{NonceUnavailable}!u64 {
        const self: *const NonceFile = @ptrCast(@alignCast(context));
        const path = filename(fingerprint);
        const file = self.dir.openFile(self.io, &path, .{
            .mode = .read_write,
            .allow_directory = false,
            .follow_symlinks = false,
            .lock = .exclusive,
        }) catch return error.NonceUnavailable;
        defer file.close(self.io);

        var read_buffer: [@sizeOf(Record) + 1]u8 = undefined;
        const read_len = file.readPositionalAll(self.io, &read_buffer, 0) catch return error.NonceUnavailable;
        if (read_len != @sizeOf(Record)) return error.NonceUnavailable;
        const current = std.mem.readInt(u64, read_buffer[0..counter_bytes], .big);
        if (current == std.math.maxInt(u64)) return error.NonceUnavailable;
        const expected = record(fingerprint, current);
        if (!std.mem.eql(u8, read_buffer[0..@sizeOf(Record)], &expected)) return error.NonceUnavailable;

        try self.persist(file, fingerprint, current + 1);
        return current;
    }

    fn persist(self: *const NonceFile, file: std.Io.File, fingerprint: Fingerprint, next: u64) error{NonceUnavailable}!void {
        const encoded = record(fingerprint, next);
        file.writePositionalAll(self.io, &encoded, 0) catch return error.NonceUnavailable;
        file.sync(self.io) catch return error.NonceUnavailable;
        // A prior provisioning attempt may have written the file without
        // syncing the name. No epoch can escape before both are durable.
        const opened = self.dir.openDir(self.io, ".", .{ .iterate = true }) catch return error.NonceUnavailable;
        defer opened.close(self.io);
        const directory: std.Io.File = .{ .handle = opened.handle, .flags = .{ .nonblocking = false } };
        directory.sync(self.io) catch return error.NonceUnavailable;
    }
};

fn filename(fingerprint: Fingerprint) Path {
    return std.fmt.bytesToHex(fingerprint, .lower);
}

fn record(fingerprint: Fingerprint, next: u64) Record {
    var result: Record = undefined;
    std.mem.writeInt(u64, result[0..counter_bytes], next, .big);
    // Bind the counter to its key and reject torn writes rather than reset it.
    var hash = Sha256.init(.{});
    hash.update("uwz-session-nonce-file-v1");
    hash.update(&fingerprint);
    hash.update(result[0..counter_bytes]);
    hash.final(result[counter_bytes..]);
    return result;
}
