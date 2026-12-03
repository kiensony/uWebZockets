//! Bounded, authenticated browser sessions. Each worker owns its key schedules.
const std = @import("std");
const cookie = @import("../http/cookie.zig");
const Request = @import("../http/request.zig").Request;
const keyring = @import("keyring.zig");
const envelope = @import("envelope.zig");

pub const Key = keyring.Key;
pub const NonceSource = keyring.NonceSource;
pub const NonceFile = @import("nonce_file.zig").NonceFile;
pub const max_previous_keys = keyring.max_previous_keys;
/// Shared revocation is available when both sessions and PostgreSQL are enabled.
pub const postgres = if (@import("module_options").sql) @import("postgres.zig") else struct {};

const max_unix_seconds = 253_402_300_799;
const base64 = std.base64.url_safe_no_pad;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Aad = [envelope.header_bytes + Sha256.digest_length]u8;

/// Maximum size of the caller's opaque serialized application payload.
pub const max_payload_bytes = envelope.max_payload_bytes;
/// Maximum size of the unpadded base64url cookie value.
pub const max_cookie_value_bytes = envelope.max_cookie_value_bytes;
/// Caller-owned Set-Cookie scratch, sized to the response writer's field bound.
pub const CookieBuffer = [1024]u8;
/// Caller-owned printable CSRF token storage.
pub const CsrfBuffer = [base64.Encoder.calcSize(envelope.csrf_bytes)]u8;

/// Stable errors from startup, issuance and authenticated cookie parsing.
pub const Error = keyring.Error || error{
    AlreadyStarted,
    Expired,
    InvalidClock,
    InvalidCookie,
    MissingCookie,
    PayloadTooLarge,
    SealFailed,
    Unavailable,
};

/// Supplies Unix seconds under an application-controlled wall clock policy.
pub const ReadClock = *const fn (context: *anyopaque) i64;

/// Borrowed clock input used at issuance and verification boundaries.
pub const Clock = struct {
    context: *anyopaque,
    now: ReadClock,
};

/// Session cookies always use HttpOnly and Secure. Domain scope is explicit.
pub const CookiePolicy = struct {
    name: []const u8 = "__Host-uwz-session",
    path: []const u8 = "/",
    domain: ?[]const u8 = null,
    same_site: cookie.SameSite = .lax,
};

/// Key input and nonce source are borrowed through worker startup.
/// Cookie attributes and the clock context stay valid through worker deinit.
pub const Config = struct {
    active_key: *const Key,
    previous_keys: []const Key = &.{},
    nonce_source: NonceSource,
    clock: Clock,
    /// Stable application or issuer name, shared across its workers.
    audience: []const u8,
    cookie: CookiePolicy = .{},
    idle_timeout: u32 = 30 * 60,
    absolute_timeout: u32 = 24 * 60 * 60,
};

/// Authenticated identity and deadlines, all Unix seconds under the configured clock.
pub const Identity = struct {
    id: [envelope.id_bytes]u8,
    issued_at: i64,
    last_seen: i64,
    expires_at: i64,
};

/// Decrypted bytes are valid until the next open or clear of this storage.
pub const OpenStorage = struct {
    bytes: [envelope.max_plaintext_bytes]u8 = @splat(0),

    /// Wipes plaintext and CSRF secret after use.
    pub fn clear(self: *OpenStorage) void {
        std.crypto.secureZero(u8, &self.bytes);
    }
};

/// View returned after successful authentication and expiry checks.
pub const Session = struct {
    identity: Identity,
    payload: []const u8,
    csrf: *const [envelope.csrf_bytes]u8,

    /// Returns the printable session-bound token from caller-owned storage.
    pub fn csrf_token(self: Session, out: *CsrfBuffer) []const u8 {
        return base64.Encoder.encode(out, self.csrf);
    }

    /// Checks a separately supplied CSRF token in constant time after decoding.
    pub fn verify_csrf(self: Session, token: []const u8) bool {
        if (token.len != @sizeOf(CsrfBuffer)) return false;
        var supplied: [envelope.csrf_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &supplied);
        base64.Decoder.decode(&supplied, token) catch return false;
        return std.crypto.timing_safe.eql([envelope.csrf_bytes]u8, self.csrf.*, supplied);
    }
};

/// Newly sealed identity and Set-Cookie field value borrowed from CookieBuffer.
pub const Issued = struct {
    identity: Identity,
    set_cookie: []const u8,
};

/// Stable-address state owned by one event-loop worker. Do not copy after start.
pub const Worker = struct {
    keys: keyring.Keyring = .{},
    clock: ?Clock = null,
    policy: CookiePolicy = .{},
    binding: [Sha256.digest_length]u8 = undefined,
    idle_timeout: u32 = 0,
    absolute_timeout: u32 = 0,

    /// Reserves a durable nonce epoch and prepares the active and verification keys.
    pub fn start(self: *Worker, config: Config, worker_index: usize) Error!void {
        if (self.running()) return error.AlreadyStarted;
        try validate_config(config);
        try self.keys.rotate(config.active_key, config.previous_keys, config.nonce_source, worker_index);
        self.policy = config.cookie;
        self.binding = bind_cookie(config.audience, config.cookie.name);
        self.idle_timeout = config.idle_timeout;
        self.absolute_timeout = config.absolute_timeout;
        self.clock = config.clock;
    }

    pub fn running(self: *const Worker) bool {
        return self.clock != null;
    }

    /// Rechecks a previously authenticated identity after asynchronous work.
    /// Returns Unix seconds for an authoritative store check.
    pub fn check_expiry(self: *const Worker, identity: Identity) Error!i64 {
        const now = try self.clock_now();
        _ = try self.deadline(identity, now);
        return now;
    }

    /// Atomically replaces the prepared ring on its owning worker.
    pub fn rotate_keys(
        self: *Worker,
        active: *const Key,
        previous: []const Key,
        nonce_source: NonceSource,
        worker_index: usize,
    ) Error!void {
        if (!self.running()) return error.Unavailable;
        try self.keys.rotate(active, previous, nonce_source, worker_index);
    }

    /// Removes a verification key and destroys its AES context.
    pub fn retire(self: *Worker, id: u32) Error!void {
        if (!self.running()) return error.Unavailable;
        try self.keys.retire(id);
    }

    /// Destroys native key schedules and clears derived key material.
    pub fn deinit(self: *Worker) void {
        self.clock = null;
        self.keys.deinit();
    }

    fn clock_now(self: *const Worker) Error!i64 {
        const clock = self.clock orelse return error.Unavailable;
        const now = clock.now(clock.context);
        if (now < 0 or now > max_unix_seconds) return error.InvalidClock;
        return now;
    }

    fn deadline(self: *const Worker, identity: Identity, now: i64) Error!i64 {
        if (identity.issued_at < 0 or identity.issued_at > identity.last_seen or
            identity.last_seen > now or identity.last_seen >= identity.expires_at or
            identity.expires_at > max_unix_seconds) return error.InvalidCookie;
        const absolute = @min(identity.expires_at, identity.issued_at + self.absolute_timeout);
        const deadline_at = @min(absolute, identity.last_seen + self.idle_timeout);
        if (now >= deadline_at) return error.Expired;
        return deadline_at;
    }

    fn aad(self: *const Worker, header: *const [envelope.header_bytes]u8) Aad {
        var result: Aad = undefined;
        @memcpy(result[0..envelope.header_bytes], header);
        @memcpy(result[envelope.header_bytes..], &self.binding);
        return result;
    }

    fn issue_new(self: *Worker, identity: *Identity, now: i64, payload: []const u8, out: *CookieBuffer) Error!Issued {
        if (payload.len > max_payload_bytes) return error.PayloadTooLarge;
        const nonce = try self.keys.next_nonce();
        var secrets: keyring.Secrets = undefined;
        defer secrets.clear();
        self.keys.derive_secrets(nonce, &secrets);
        identity.id = secrets.id;
        return self.issue(identity.*, now, &secrets.csrf, payload, &nonce, out);
    }

    fn issue(
        self: *Worker,
        identity: Identity,
        now: i64,
        csrf: *const [envelope.csrf_bytes]u8,
        payload: []const u8,
        nonce: *const keyring.Nonce,
        out: *CookieBuffer,
    ) Error!Issued {
        const deadline_at = try self.deadline(identity, now);
        var wire: [envelope.max_wire_bytes]u8 = undefined;
        wire[0] = envelope.wire_version;
        std.mem.writeInt(u32, wire[1..5], self.keys.slots[0].id, .big);
        @memcpy(wire[5..envelope.header_bytes], nonce);

        var plaintext: [envelope.max_plaintext_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &plaintext);
        const length = write_plaintext(&plaintext, identity, csrf, payload);
        const aad_bytes = self.aad(wire[0..envelope.header_bytes]);
        const written = try self.keys.seal(nonce, plaintext[0..length], &aad_bytes, wire[envelope.header_bytes..]);

        var encoded: [max_cookie_value_bytes]u8 = undefined;
        const value = base64.Encoder.encode(&encoded, wire[0 .. envelope.header_bytes + written]);
        return .{
            .identity = identity,
            .set_cookie = try format_cookie(self.policy, value, deadline_at - now, deadline_at, out),
        };
    }
};

/// Per-request view of a worker-owned session service.
pub const Handle = struct {
    worker: *Worker,
    request: *const Request,

    /// Authenticates one unambiguous cookie and checks idle and absolute expiry.
    pub fn open(self: Handle, storage: *OpenStorage) Error!Session {
        storage.clear();
        errdefer storage.clear();
        const now = try self.worker.clock_now();
        const value = try unique_cookie(self.request, self.worker.policy.name);
        var wire: [envelope.max_wire_bytes]u8 = undefined;
        const decoded = try envelope.decode(value, &wire);
        const aad_bytes = self.worker.aad(decoded.header);
        const written = try self.worker.keys.open(decoded.id, decoded.nonce, decoded.ciphertext, &aad_bytes, &storage.bytes);
        const session = read_plaintext(storage.bytes[0..written]);
        _ = try self.worker.deadline(session.identity, now);
        return session;
    }

    /// After the application authenticates a login, starts a fresh identity.
    pub fn login(self: Handle, payload: []const u8, out: *CookieBuffer) Error!Issued {
        const now = try self.worker.clock_now();
        const expires_at = now + self.worker.absolute_timeout;
        if (expires_at > max_unix_seconds) return error.InvalidClock;
        var identity: Identity = .{
            .id = undefined,
            .issued_at = now,
            .last_seen = now,
            .expires_at = expires_at,
        };
        return self.worker.issue_new(&identity, now, payload, out);
    }

    /// A privilege change replaces the identity and CSRF secret within its original lifetime.
    pub fn rotate(self: Handle, previous: Session, payload: []const u8, out: *CookieBuffer) Error!Issued {
        const now = try self.worker.clock_now();
        _ = try self.worker.deadline(previous.identity, now);
        var identity = previous.identity;
        identity.last_seen = now;
        return self.worker.issue_new(&identity, now, payload, out);
    }

    /// Reissues an authenticated session with a fresh idle deadline and the same identity.
    pub fn refresh(self: Handle, previous: Session, out: *CookieBuffer) Error!Issued {
        const now = try self.worker.clock_now();
        _ = try self.worker.deadline(previous.identity, now);
        if (previous.payload.len > max_payload_bytes) return error.PayloadTooLarge;
        var identity = previous.identity;
        identity.last_seen = now;
        const nonce = try self.worker.keys.next_nonce();
        return self.worker.issue(identity, now, previous.csrf, previous.payload, &nonce, out);
    }

    /// Clears the browser cookie. Stateless copies remain valid until expiry or key retirement.
    pub fn logout(self: Handle, out: *CookieBuffer) Error![]const u8 {
        if (!self.worker.running()) return error.Unavailable;
        return format_cookie(self.worker.policy, "", 0, 0, out);
    }
};

fn write_plaintext(
    out: *[envelope.max_plaintext_bytes]u8,
    identity: Identity,
    csrf: *const [envelope.csrf_bytes]u8,
    payload: []const u8,
) usize {
    @memcpy(out[0..envelope.id_bytes], &identity.id);
    std.mem.writeInt(i64, out[envelope.id_bytes..][0..8], identity.issued_at, .big);
    std.mem.writeInt(i64, out[envelope.id_bytes + 8 ..][0..8], identity.last_seen, .big);
    std.mem.writeInt(i64, out[envelope.id_bytes + 16 ..][0..8], identity.expires_at, .big);
    @memcpy(out[envelope.identity_bytes..envelope.metadata_bytes], csrf);
    @memcpy(out[envelope.metadata_bytes..][0..payload.len], payload);
    return envelope.metadata_bytes + payload.len;
}

fn read_plaintext(bytes: []const u8) Session {
    return .{
        .identity = .{
            .id = bytes[0..envelope.id_bytes].*,
            .issued_at = std.mem.readInt(i64, bytes[envelope.id_bytes..][0..8], .big),
            .last_seen = std.mem.readInt(i64, bytes[envelope.id_bytes + 8 ..][0..8], .big),
            .expires_at = std.mem.readInt(i64, bytes[envelope.id_bytes + 16 ..][0..8], .big),
        },
        .payload = bytes[envelope.metadata_bytes..],
        .csrf = bytes[envelope.identity_bytes..][0..envelope.csrf_bytes],
    };
}

fn unique_cookie(request: *const Request, name: []const u8) Error![]const u8 {
    var headers = request.header_entries();
    var found: ?[]const u8 = null;
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "cookie")) continue;
        const value = try cookie.find_unique(header.value, name) orelse continue;
        if (found != null) return error.InvalidCookie;
        found = value;
    }
    return found orelse error.MissingCookie;
}

fn format_cookie(
    policy: CookiePolicy,
    value: []const u8,
    age: i64,
    expiry: i64,
    out: *CookieBuffer,
) Error![]const u8 {
    const field = cookie.format(out, policy.name, value, .{
        .path = policy.path,
        .domain = policy.domain,
        .max_age = age,
        .http_only = true,
        .secure = true,
        .same_site = policy.same_site,
        .enforce_prefixes = true,
        .expires_unix = expiry,
    }) catch return error.InvalidConfiguration;
    return field["Set-Cookie: ".len .. field.len - "\r\n".len];
}

fn validate_config(config: Config) Error!void {
    if (config.idle_timeout == 0 or config.absolute_timeout == 0 or
        config.audience.len == 0 or config.audience.len > 128 or
        config.cookie.name.len > 64 or !valid_path(config.cookie.path)) return error.InvalidConfiguration;
    if (config.cookie.domain) |domain| {
        if (!valid_domain(domain)) return error.InvalidConfiguration;
    }
    const largest_value: [max_cookie_value_bytes]u8 = @splat('A');
    var buffer: CookieBuffer = undefined;
    _ = try format_cookie(config.cookie, &largest_value, config.absolute_timeout, max_unix_seconds, &buffer);
}

fn valid_path(path: []const u8) bool {
    if (path.len == 0 or path.len > 128 or path[0] != '/') return false;
    for (path) |byte| {
        if (byte < 0x21 or byte > 0x7e or byte == ';') return false;
    }
    return true;
}

fn valid_domain(domain: []const u8) bool {
    if (domain.len == 0 or domain.len > 253) return false;
    var labels = std.mem.splitScalar(u8, domain, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
        }
    }
    return true;
}

fn bind_cookie(audience: []const u8, name: []const u8) [Sha256.digest_length]u8 {
    var hasher = Sha256.init(.{});
    hasher.update("uwz-session-v1\x00");
    hasher.update(name);
    hasher.update("\x00");
    hasher.update(audience);
    return hasher.finalResult();
}
