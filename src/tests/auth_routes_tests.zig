//! Loopback correctness fixture for the production-stack auth routes.
const std = @import("std");
const support = @import("test_support");
const auth_routes = @import("auth_routes");
const uz = support.public_api;

const Secrets = struct {
    const signing_key: [32]u8 = @splat(0x23);
    const session_key: uz.sessions.Key = .{ .id = 1, .material = @splat(0x54) };

    fn now(_: *anyopaque) i64 {
        return 100;
    }

    fn reserve(context: *anyopaque, _: usize, _: [32]u8) error{NonceUnavailable}!u64 {
        const next: *u64 = @ptrCast(@alignCast(context));
        defer next.* += 1;
        return next.*;
    }
};

fn make_bearer(out: []u8) []const u8 {
    const signed = "eyJhbGciOiJIUzI1NiJ9." ++
        "eyJpc3MiOiJmaXh0dXJlIiwiYXVkIjoicHJvZHVjdGlvbi1zdGFjayIsInN1YiI6InRlc3QtdXNlciIsImV4cCI6MjAwfQ";
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, signed, &Secrets.signing_key);
    const prefix = "Bearer " ++ signed ++ ".";
    @memcpy(out[0..prefix.len], prefix);
    const suffix = std.base64.url_safe_no_pad.Encoder.encode(out[prefix.len..], &mac);
    return out[0 .. prefix.len + suffix.len];
}

const Run = struct {
    app: *auth_routes.App,
    failure: ?anyerror = null,

    fn run(self: *Run) void {
        self.app.run() catch |err| {
            self.failure = err;
        };
    }
};

fn fetch(storage: *uz.client.FetchStorage, port: u16, method: uz.client.Method, path: []const u8, headers: []const uz.client.Header) !uz.client.ResponseView {
    const result = try uz.client.fetch_blocking(std.testing.io, .{
        .host = "127.0.0.1",
        .authority = "localhost",
        .method = method,
        .path = path,
        .headers = headers,
    }, .{ .port = port, .tls = .{ .verify = false }, .read_timeout_ms = 2000 }, storage);
    return switch (result) {
        .response => |response| response,
        .failure => error.FetchFailed,
    };
}

fn field(response: uz.client.ResponseView, name: []const u8) ![]const u8 {
    for (response.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return error.MissingHeader;
}

test "auth routes handle bearer login, session CSRF and logout over loopback" {
    var next_epoch: u64 = 1;
    const clock: uz.sessions.Clock = .{ .context = &next_epoch, .now = Secrets.now };
    var keys = [_]uz.jwt.Key{.{ .material = try uz.jwt.hs256_key(&Secrets.signing_key) }};
    defer keys[0].material.clear();
    var app = try auth_routes.App.init_https_ephemeral(std.testing.io);
    defer app.deinit();
    var routes: auth_routes.Routes = .{ .keys = &keys, .issuer = "fixture", .audience = "production-stack", .clock = clock };
    try routes.configure(&app, .{
        .active_key = &Secrets.session_key,
        .nonce_source = .{ .context = &next_epoch, .reserve = Secrets.reserve },
        .clock = clock,
        .audience = "production-stack",
    });
    try app.listen("127.0.0.1", 0);
    app.cluster_wakeup = try support.xev.Async.init();
    const port = try support.tcp.listener_port(&app.listeners[0]);
    var run: Run = .{ .app = &app };
    const thread = try std.Thread.spawn(.{}, Run.run, .{&run});
    defer {
        app.request_shutdown();
        thread.join();
        if (run.failure) |err| std.debug.panic("auth fixture failed: {s}", .{@errorName(err)});
    }

    var storage: uz.client.FetchStorage = .{};
    try std.testing.expectEqual(@as(u16, 401), (try fetch(&storage, port, .get, "/session", &.{})).status);
    var bearer_storage: [256]u8 = undefined;
    const bearer = [_]uz.client.Header{.{ .name = "Authorization", .value = make_bearer(&bearer_storage) }};
    const bearer_result = try fetch(&storage, port, .get, "/bearer", &bearer);
    try std.testing.expectEqual(@as(u16, 200), bearer_result.status);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", try field(bearer_result, "content-type"));
    try std.testing.expectEqualStrings("nosniff", try field(bearer_result, "x-content-type-options"));
    try std.testing.expectEqualStrings("test-user", bearer_result.body);

    const login = try fetch(&storage, port, .post, "/login", &bearer);
    try std.testing.expectEqual(@as(u16, 204), login.status);
    const set_cookie = try field(login, "set-cookie");
    try std.testing.expect(std.mem.indexOf(u8, set_cookie, "Secure") != null);
    try std.testing.expect(std.mem.indexOf(u8, set_cookie, "HttpOnly") != null);
    const pair = set_cookie[0..std.mem.indexOfScalar(u8, set_cookie, ';').?];
    var cookie: uz.sessions.CookieBuffer = undefined;
    @memcpy(cookie[0..pair.len], pair);
    const session_header: uz.client.Header = .{ .name = "Cookie", .value = cookie[0..pair.len] };
    const protected = try fetch(&storage, port, .get, "/session", &.{session_header});
    try std.testing.expectEqual(@as(u16, 200), protected.status);
    var csrf: uz.sessions.CsrfBuffer = undefined;
    try std.testing.expectEqual(csrf.len, protected.body.len);
    @memcpy(&csrf, protected.body);
    try std.testing.expectEqual(@as(u16, 401), (try fetch(&storage, port, .post, "/logout", &.{session_header})).status);
    const logout = try fetch(&storage, port, .post, "/logout", &.{ session_header, .{ .name = "X-CSRF-Token", .value = &csrf } });
    try std.testing.expectEqual(@as(u16, 204), logout.status);
    try std.testing.expect(std.mem.indexOf(u8, try field(logout, "set-cookie"), "Max-Age=0") != null);
    try std.testing.expectEqual(@as(u16, 200), (try fetch(&storage, port, .get, "/session", &.{session_header})).status);
}
