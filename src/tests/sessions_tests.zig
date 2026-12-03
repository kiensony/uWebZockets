const std = @import("std");
const support = @import("test_support");

const sessions = support.public_api.sessions;
const Request = support.Request;
const testing = std.testing;

const test_key: sessions.Key = .{ .id = 10, .material = @splat(0x11) };
const replacement_key: sessions.Key = .{ .id = 11, .material = @splat(0x22) };

const TestState = struct {
    now: i64 = 1_700_000_000,
    next_epoch: u64 = 20,
    unavailable: bool = false,

    fn clock(context: *anyopaque) i64 {
        const state: *const TestState = @ptrCast(@alignCast(context));
        return state.now;
    }

    fn reserve(context: *anyopaque, _: usize, _: [32]u8) error{NonceUnavailable}!u64 {
        const state: *TestState = @ptrCast(@alignCast(context));
        if (state.unavailable) return error.NonceUnavailable;
        defer state.next_epoch += 1;
        return state.next_epoch;
    }

    fn config(state: *TestState) sessions.Config {
        return .{
            .active_key = &test_key,
            .nonce_source = .{ .context = state, .reserve = reserve },
            .clock = .{ .context = state, .now = clock },
            .audience = "sessions-test",
            .idle_timeout = 30,
            .absolute_timeout = 45,
        };
    }
};

fn handle(worker: *sessions.Worker, request: *const Request) sessions.Handle {
    return .{ .worker = worker, .request = request };
}

fn pair(set_cookie: []const u8) []const u8 {
    return set_cookie[0..std.mem.indexOfScalar(u8, set_cookie, ';').?];
}

test "sessions seal a bounded payload and expire a browser cookie at logout" {
    var state = TestState{};
    var worker: sessions.Worker = .{};
    try worker.start(state.config(), 0);
    defer worker.deinit();

    var request: Request = .{};
    var buffer: sessions.CookieBuffer = undefined;
    var plaintext: sessions.OpenStorage = .{};
    defer plaintext.clear();

    const view = handle(&worker, &request);
    try testing.expectError(error.MissingCookie, view.open(&plaintext));
    const payload = "subject=42";
    const issued = try view.login(payload, &buffer);
    try testing.expect(std.mem.indexOf(u8, issued.set_cookie, payload) == null);
    try testing.expectStringEndsWith(issued.set_cookie, "; HttpOnly; Secure; SameSite=Lax");
    try testing.expect(std.mem.indexOf(u8, issued.set_cookie, "; Path=/; Max-Age=30; Expires=") != null);
    try testing.expect(std.mem.indexOf(u8, issued.set_cookie, "Domain=") == null);
    try request.add_header("Cookie", pair(issued.set_cookie));
    const opened = try view.open(&plaintext);
    try testing.expectEqual(issued.identity, opened.identity);
    try testing.expectEqualStrings(payload, opened.payload);

    var clearing: sessions.CookieBuffer = undefined;
    const cleared = try view.logout(&clearing);
    try testing.expect(std.mem.startsWith(u8, cleared, "__Host-uwz-session=; Path=/; Max-Age=0; Expires=Thu, 01 Jan 1970"));
    try testing.expectEqual(issued.identity, (try view.open(&plaintext)).identity);
}

test "sessions reject ambiguous, damaged, truncated, and oversized cookie values" {
    var state = TestState{};
    var worker: sessions.Worker = .{};
    try worker.start(state.config(), 0);
    defer worker.deinit();
    var plaintext: sessions.OpenStorage = .{};
    defer plaintext.clear();
    var request: Request = .{};
    var buffer: sessions.CookieBuffer = undefined;
    const view = handle(&worker, &request);
    const original_pair = pair((try view.login("data", &buffer)).set_cookie);
    const equals = std.mem.indexOfScalar(u8, original_pair, '=').?;

    var mutated_pair: sessions.CookieBuffer = undefined;
    @memcpy(mutated_pair[0..original_pair.len], original_pair);
    const changed = equals + 1 + 28;
    mutated_pair[changed] = if (mutated_pair[changed] == 'A') 'B' else 'A';
    try request.add_header("cookie", mutated_pair[0..original_pair.len]);
    try testing.expectError(error.InvalidCookie, view.open(&plaintext));

    request = .{};
    try request.add_header("cookie", original_pair[0 .. equals + 6]);
    try testing.expectError(error.InvalidCookie, view.open(&plaintext));

    request = .{};
    const oversized: [sessions.max_cookie_value_bytes + 1]u8 = @splat('A');
    const oversized_pair = "__Host-uwz-session=" ++ oversized;
    try request.add_header("cookie", oversized_pair);
    try testing.expectError(error.InvalidCookie, view.open(&plaintext));

    request = .{};
    try request.add_header("cookie", original_pair);
    try request.add_header("COOKIE", "__Host-uwz-session=bogus");
    try testing.expectError(error.InvalidCookie, view.open(&plaintext));

    request = .{};
    const duplicate = try std.fmt.bufPrint(&mutated_pair, "{s}; __Host-uwz-session=invalid value", .{original_pair});
    try request.add_header("cookie", duplicate);
    try testing.expectError(error.InvalidCookie, view.open(&plaintext));

    const over_limit: [sessions.max_payload_bytes + 1]u8 = @splat(1);
    try testing.expectError(error.PayloadTooLarge, view.login(&over_limit, &buffer));
    request = .{};
    const at_limit = over_limit[0..sessions.max_payload_bytes];
    const largest = try view.login(at_limit, &buffer);
    try request.add_header("cookie", pair(largest.set_cookie));
    try testing.expectEqualSlices(u8, at_limit, (try view.open(&plaintext)).payload);
    plaintext.clear();
    try testing.expect(std.mem.allEqual(u8, &plaintext.bytes, 0));
}

test "sessions reject idle expiry and enforce the original absolute expiry after refresh" {
    var state = TestState{};
    var worker: sessions.Worker = .{};
    try worker.start(state.config(), 0);
    defer worker.deinit();

    var plaintext: sessions.OpenStorage = .{};
    defer plaintext.clear();
    var request: Request = .{};
    var initial_buffer: sessions.CookieBuffer = undefined;
    const view = handle(&worker, &request);
    const initial = try view.login("payload", &initial_buffer);
    try request.add_header("cookie", pair(initial.set_cookie));

    state.now += 29;
    const before_idle_expiry = try view.open(&plaintext);
    var refreshed_buffer: sessions.CookieBuffer = undefined;
    const refreshed = try view.refresh(before_idle_expiry, &refreshed_buffer);
    try testing.expectEqual(initial.identity.id, refreshed.identity.id);
    try testing.expectEqual(initial.identity.expires_at, refreshed.identity.expires_at);
    try testing.expectEqual(state.now, refreshed.identity.last_seen);

    state.now += 1;
    try testing.expectError(error.Expired, view.open(&plaintext));
    request = .{};
    try request.add_header("cookie", pair(refreshed.set_cookie));
    _ = try view.open(&plaintext);

    state.now = initial.identity.expires_at;
    try testing.expectError(error.Expired, view.open(&plaintext));
}

test "sessions rotate identities and bind CSRF tokens to the specific session" {
    var state = TestState{};
    var worker: sessions.Worker = .{};
    try worker.start(state.config(), 0);
    defer worker.deinit();
    var first_storage: sessions.OpenStorage = .{};
    defer first_storage.clear();
    var rotated_storage: sessions.OpenStorage = .{};
    defer rotated_storage.clear();

    var request: Request = .{};
    var first_buffer: sessions.CookieBuffer = undefined;
    const view = handle(&worker, &request);
    const first = try view.login("normal", &first_buffer);
    try request.add_header("cookie", pair(first.set_cookie));
    const opened = try view.open(&first_storage);

    var first_csrf: sessions.CsrfBuffer = undefined;
    const token = opened.csrf_token(&first_csrf);
    try testing.expect(opened.verify_csrf(token));
    try testing.expect(!opened.verify_csrf("wrong"));

    state.now += 2;
    var rotated_buffer: sessions.CookieBuffer = undefined;
    const rotated = try view.rotate(opened, "admin", &rotated_buffer);
    try testing.expect(!std.mem.eql(u8, &first.identity.id, &rotated.identity.id));
    try testing.expectEqual(first.identity.expires_at, rotated.identity.expires_at);
    request = .{};
    try request.add_header("cookie", pair(rotated.set_cookie));
    const rotated_opened = try view.open(&rotated_storage);
    try testing.expectEqualStrings("admin", rotated_opened.payload);
    try testing.expect(!rotated_opened.verify_csrf(token));

    var fresh_login_buffer: sessions.CookieBuffer = undefined;
    const fresh_login = try view.login("another subject", &fresh_login_buffer);
    try testing.expect(!std.mem.eql(u8, &fresh_login.identity.id, &rotated.identity.id));
}

test "sessions open previous keys only while configured for verification" {
    var state = TestState{};
    var worker: sessions.Worker = .{};
    try worker.start(state.config(), 0);
    defer worker.deinit();

    var request: Request = .{};
    const view = handle(&worker, &request);
    var cookie_buffer: sessions.CookieBuffer = undefined;
    const prior = try view.login("prior", &cookie_buffer);
    try request.add_header("cookie", pair(prior.set_cookie));

    var config = state.config();
    config.active_key = &replacement_key;
    config.previous_keys = &.{test_key};
    try worker.rotate_keys(&replacement_key, &.{test_key}, config.nonce_source, 0);
    var plaintext: sessions.OpenStorage = .{};
    defer plaintext.clear();
    try testing.expectEqual(prior.identity, (try view.open(&plaintext)).identity);
    var new_buffer: sessions.CookieBuffer = undefined;
    const new = try view.refresh(try view.open(&plaintext), &new_buffer);
    try testing.expect(!std.mem.eql(u8, pair(new.set_cookie), pair(prior.set_cookie)));

    try worker.retire(test_key.id);
    try testing.expectError(error.InvalidCookie, view.open(&plaintext));
    request = .{};
    try request.add_header("cookie", pair(new.set_cookie));
    try testing.expectEqual(prior.identity, (try view.open(&plaintext)).identity);
}

test "sessions reserve distinct nonce epochs across workers and restarts" {
    var state = TestState{};
    var worker_a: sessions.Worker = .{};
    var worker_b: sessions.Worker = .{};
    try worker_a.start(state.config(), 0);
    defer worker_a.deinit();
    try worker_b.start(state.config(), 1);
    defer worker_b.deinit();

    var request: Request = .{};
    var first_buffer: sessions.CookieBuffer = undefined;
    var second_buffer: sessions.CookieBuffer = undefined;
    var restarted_buffer: sessions.CookieBuffer = undefined;
    const first = try handle(&worker_a, &request).login("", &first_buffer);
    const second = try handle(&worker_b, &request).login("", &second_buffer);
    worker_a.deinit();
    try worker_a.start(state.config(), 0);
    const restarted = try handle(&worker_a, &request).login("", &restarted_buffer);

    try testing.expectEqual(@as(u64, 23), state.next_epoch);
    try testing.expect(!std.mem.eql(u8, &first.identity.id, &second.identity.id));
    try testing.expect(!std.mem.eql(u8, &first.identity.id, &restarted.identity.id));
    try request.add_header("cookie", pair(first.set_cookie));
    var plaintext: sessions.OpenStorage = .{};
    defer plaintext.clear();
    try testing.expectEqual(first.identity, (try handle(&worker_b, &request).open(&plaintext)).identity);
    try testing.expectEqual(first.identity, (try handle(&worker_a, &request).open(&plaintext)).identity);

    var stopped: sessions.Worker = .{};
    state.unavailable = true;
    try testing.expectError(error.NonceUnavailable, stopped.start(state.config(), 0));
    try testing.expect(!stopped.running());
    try testing.expectError(error.Unavailable, handle(&stopped, &request).open(&plaintext));
}

test "sessions stop issuing when the nonce counter is exhausted" {
    var state = TestState{};
    var worker: sessions.Worker = .{};
    try worker.start(state.config(), 0);
    defer worker.deinit();
    worker.keys.next_counter = std.math.maxInt(u32);
    var request: Request = .{};
    var cookie_buffer: sessions.CookieBuffer = undefined;
    const view = handle(&worker, &request);
    _ = try view.login("last nonce", &cookie_buffer);
    try testing.expectError(error.NonceExhausted, view.login("would wrap", &cookie_buffer));
}

test "sessions key rotation bounds the verification ring and preserves it on failure" {
    var state = TestState{};
    var config = state.config();
    var previous: [sessions.max_previous_keys + 1]sessions.Key = undefined;
    for (&previous, 0..) |*key, index| {
        key.* = .{ .id = @intCast(100 + index), .material = @splat(@intCast(index + 1)) };
    }
    var worker: sessions.Worker = .{};
    config.previous_keys = previous[0..sessions.max_previous_keys];
    try worker.start(config, 0);
    defer worker.deinit();
    try testing.expectError(error.InvalidConfiguration, worker.rotate_keys(&test_key, &previous, config.nonce_source, 0));
    try testing.expectError(error.ActiveKey, worker.retire(test_key.id));
    try worker.retire(previous[0].id);
    try testing.expectError(error.UnknownKey, worker.retire(previous[0].id));
}

test "sessions bind authentication to the configured audience and clear derived keys" {
    var state = TestState{};
    var origin: sessions.Worker = .{};
    try origin.start(state.config(), 0);
    defer origin.deinit();

    var other_audience: sessions.Worker = .{};
    var config = state.config();
    config.audience = "other-application";
    try other_audience.start(config, 1);
    defer other_audience.deinit();

    var request: Request = .{};
    var buffer: sessions.CookieBuffer = undefined;
    const issued = try handle(&origin, &request).login("opaque", &buffer);
    try request.add_header("cookie", pair(issued.set_cookie));
    var plaintext: sessions.OpenStorage = .{};
    defer plaintext.clear();
    try testing.expectError(error.InvalidCookie, handle(&other_audience, &request).open(&plaintext));
    try testing.expect(std.mem.allEqual(u8, &plaintext.bytes, 0));

    origin.deinit();
    try testing.expect(!origin.running());
    try testing.expect(std.mem.allEqual(u8, &origin.keys.identity_key, 0));
}

test "sessions require an explicit valid domain and reject configuration injection" {
    var state = TestState{};
    var worker: sessions.Worker = .{};
    var config = state.config();
    config.cookie.domain = "example.com";
    try testing.expectError(error.InvalidConfiguration, worker.start(config, 0));
    config.cookie.name = "__Secure-session";
    config.cookie.domain = "bad\r\nheader";
    try testing.expectError(error.InvalidConfiguration, worker.start(config, 0));
    config.cookie.domain = "www.example.com";
    config.cookie.path = "/; Secure";
    try testing.expectError(error.InvalidConfiguration, worker.start(config, 0));
    config.cookie.path = "/app";
    config.cookie.same_site = .strict;
    try worker.start(config, 0);
    defer worker.deinit();
    var request: Request = .{};
    var buffer: sessions.CookieBuffer = undefined;
    const issued = try handle(&worker, &request).login("", &buffer);
    try testing.expect(std.mem.startsWith(u8, issued.set_cookie, "__Secure-session="));
    try testing.expect(std.mem.indexOf(u8, issued.set_cookie, "; Path=/app; Domain=www.example.com") != null);
    try testing.expectStringEndsWith(issued.set_cookie, "; HttpOnly; Secure; SameSite=Strict");
}

test "sessions nonce file persists reservation across reopened worker state" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var file_source: sessions.NonceFile = .{ .dir = temp.dir, .io = testing.io };
    var state = TestState{};
    var config = state.config();
    config.nonce_source = file_source.source();

    var worker: sessions.Worker = .{};
    try testing.expectError(error.NonceUnavailable, worker.start(config, 0));
    try file_source.provision(&test_key);
    try testing.expectError(error.AlreadyProvisioned, file_source.provision(&test_key));
    try worker.start(config, 0);

    var request: Request = .{};
    var first_buffer: sessions.CookieBuffer = undefined;
    const issued = try handle(&worker, &request).login("payload", &first_buffer);
    worker.deinit();

    var reopened_source: sessions.NonceFile = .{ .dir = temp.dir, .io = testing.io };
    config.nonce_source = reopened_source.source();
    var reopened_worker: sessions.Worker = .{};
    try reopened_worker.start(config, 0);
    defer reopened_worker.deinit();
    var next_buffer: sessions.CookieBuffer = undefined;
    const next = try handle(&reopened_worker, &request).login("payload", &next_buffer);
    try testing.expect(!std.mem.eql(u8, &issued.identity.id, &next.identity.id));
    try request.add_header("cookie", pair(issued.set_cookie));
    var plaintext: sessions.OpenStorage = .{};
    defer plaintext.clear();
    try testing.expectEqual(issued.identity, (try handle(&reopened_worker, &request).open(&plaintext)).identity);
}

test "sessions nonce file refuses state corruption and unknown keys" {
    var temp = testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    var file_source: sessions.NonceFile = .{ .dir = temp.dir, .io = testing.io };
    try file_source.provision(&test_key);

    var state = TestState{};
    var config = state.config();
    config.nonce_source = file_source.source();
    config.active_key = &replacement_key;
    var worker: sessions.Worker = .{};
    try testing.expectError(error.NonceUnavailable, worker.start(config, 0));

    var entries = temp.dir.iterate();
    const entry = (try entries.next(testing.io)).?;
    const file = try temp.dir.openFile(testing.io, entry.name, .{ .mode = .write_only });
    try file.writePositionalAll(testing.io, "bad", 0);
    file.close(testing.io);
    config.active_key = &test_key;
    try testing.expectError(error.NonceUnavailable, worker.start(config, 0));
    try testing.expect(!worker.running());
}

const Reservation = struct {
    source: sessions.NonceSource,
    fingerprint: [32]u8,
    epoch: ?u64 = null,

    fn run(self: *Reservation) void {
        self.epoch = self.source.reserve(self.source.context, 0, self.fingerprint) catch null;
    }
};

test "sessions nonce file serializes concurrent reservations for one key" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var file_source: sessions.NonceFile = .{ .dir = temp.dir, .io = testing.io };
    try file_source.provision(&test_key);

    var fingerprint: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&test_key.material, &fingerprint, .{});
    const concurrency = 4;
    var reservations: [concurrency]Reservation = @splat(.{ .source = file_source.source(), .fingerprint = fingerprint });
    var threads: [concurrency]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer for (threads[0..spawned]) |thread| thread.join();
    for (&reservations, &threads) |*reservation, *thread| {
        thread.* = try std.Thread.spawn(.{}, Reservation.run, .{reservation});
        spawned += 1;
    }
    for (&threads) |thread| thread.join();
    spawned = 0;

    var observed: [concurrency]u64 = undefined;
    for (&reservations, &observed) |*reservation, *epoch| epoch.* = reservation.epoch orelse return error.MissingEpoch;
    std.mem.sort(u64, &observed, {}, std.sort.asc(u64));
    try testing.expectEqualSlices(u64, &.{ 0, 1, 2, 3 }, &observed);
}
