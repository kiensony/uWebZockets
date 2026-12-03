const std = @import("std");
const support = @import("test_support");
const fixture = @import("sql_test_support.zig");
const sessions = support.public_api.sessions;
const postgres = sessions.postgres;
const sql = support.sql;
const client = support.client;
const log = std.log.scoped(.session_postgres_test);

const Pending = struct {
    operation: postgres.Operation = .{},
    outcome: ?postgres.Outcome = null,

    fn complete(context: *anyopaque, outcome: postgres.Outcome) void {
        const self: *Pending = @ptrCast(@alignCast(context));
        std.debug.assert(self.outcome == null);
        self.outcome = outcome;
    }

    fn submit(self: *Pending, store: postgres.Store, action: postgres.Action) !void {
        try store.submit(&self.operation, action, self, complete);
    }
};

const CookieClock = struct {
    now_s: i64 = 100,
    next_epoch: std.atomic.Value(u64) = .init(1),

    const key: sessions.Key = .{ .id = 7, .material = @splat(7) };

    fn now(context: *anyopaque) i64 {
        const self: *CookieClock = @ptrCast(@alignCast(context));
        return self.now_s;
    }

    fn reserve(context: *anyopaque, _: usize, _: [32]u8) error{NonceUnavailable}!u64 {
        const self: *CookieClock = @ptrCast(@alignCast(context));
        return self.next_epoch.fetchAdd(1, .monotonic);
    }

    fn config(self: *CookieClock) sessions.Config {
        return .{
            .active_key = &key,
            .nonce_source = .{ .context = self, .reserve = reserve },
            .clock = .{ .context = self, .now = now },
            .audience = "session-pg-fixture",
            .idle_timeout = 100,
            .absolute_timeout = 100,
        };
    }
};

test "session PostgreSQL rejects work when the store is unavailable" {
    var db = try sql.Db.init(std.testing.allocator, .{
        .user = "fixture",
        .database = "fixture",
        .allow_plaintext = true,
        .limits = .{ .max_message_bytes = 256, .max_response_bytes = 256 },
    });
    defer db.deinit();
    const store: postgres.Store = .{ .db = &db };
    var pending: Pending = .{};
    var invalid = store;
    invalid.timeout_ms = 10_001;
    try std.testing.expectError(error.InvalidTimeout, pending.submit(invalid, .{ .admit = .{ .id = @splat(1), .now_s = 1 } }));
    try std.testing.expectError(error.StoreUnavailable, pending.submit(store, .{ .admit = .{ .id = @splat(1), .now_s = 1 } }));
    try std.testing.expectEqual(@as(?postgres.Outcome, null), pending.outcome);
}

fn run_statement(live: *fixture.LiveDb, statement: []const u8) !void {
    var capture: fixture.QueryCapture = .{};
    var query = fixture.request(statement, &capture);
    query.mode = .migration;
    try live.db.query(&query);
    errdefer drain(live);
    try live.wait(&capture);
    if (capture.failure) |failure| return failure;
    try std.testing.expectEqual(@as(u8, 'I'), capture.status);
}

fn drain(live: *fixture.LiveDb) void {
    live.db.stop();
    live.scheduler.stop(&live.loop);
    live.loop.xev_loop.run(.until_done) catch @panic("session SQL test callbacks did not drain");
}

fn wait(live: *fixture.LiveDb, pending: *const Pending) !postgres.Outcome {
    const deadline = live.scheduler.current_time_ms() + 5000;
    while (pending.outcome == null) {
        if (live.scheduler.current_time_ms() >= deadline) return error.SessionDatabaseTimeout;
        try live.loop.xev_loop.run(.once);
    }
    return pending.outcome.?;
}

fn run(live: *fixture.LiveDb, action: postgres.Action) !postgres.Outcome {
    var pending: Pending = .{};
    try pending.submit(.{ .db = &live.db }, action);
    errdefer drain(live);
    return wait(live, &pending);
}

test "session PostgreSQL enforces revocation across workers and restart" {
    var first = try fixture.LiveDb.init();
    defer first.deinit();
    try first.start();
    try run_statement(&first, postgres.migration(1).sql);

    var clock: CookieClock = .{};
    var issuer: sessions.Worker = .{};
    try issuer.start(clock.config(), 0);
    defer issuer.deinit();
    var request: support.Request = .{};
    var cookie_buffer: sessions.CookieBuffer = undefined;
    const issued = try (sessions.Handle{ .worker = &issuer, .request = &request }).login("subject=1", &cookie_buffer);
    const end = std.mem.indexOfScalar(u8, issued.set_cookie, ';') orelse return error.InvalidSessionFixture;
    try request.add_header("Cookie", issued.set_cookie[0..end]);
    const original: postgres.Lookup = .{ .id = issued.identity.id, .now_s = clock.now_s };
    try std.testing.expectEqual(.applied, try run(&first, .{ .insert = .{ .id = original.id, .expires_at_s = issued.identity.expires_at } }));
    try std.testing.expectEqual(.denied, try run(&first, .{ .insert = .{ .id = original.id, .expires_at_s = 300 } }));

    {
        var second = try fixture.LiveDb.init();
        defer second.deinit();
        try second.start();
        var verifier: sessions.Worker = .{};
        try verifier.start(clock.config(), 1);
        defer verifier.deinit();
        var storage: sessions.OpenStorage = .{};
        defer storage.clear();
        const handle: sessions.Handle = .{ .worker = &verifier, .request = &request };
        const opened = try handle.open(&storage);
        try std.testing.expectEqual(.applied, try run(&second, .{ .admit = .{ .id = opened.identity.id, .now_s = clock.now_s } }));
        try std.testing.expectEqual(.denied, try run(&second, .{ .admit = .{ .id = opened.identity.id, .now_s = opened.identity.expires_at } }));
        try std.testing.expectEqual(.applied, try run(&first, .{ .revoke = original }));
        const copied = try handle.open(&storage);
        try std.testing.expectEqual(.denied, try run(&second, .{ .admit = .{ .id = copied.identity.id, .now_s = clock.now_s } }));
    }

    var restarted = try fixture.LiveDb.init();
    defer restarted.deinit();
    try restarted.start();
    var verifier: sessions.Worker = .{};
    try verifier.start(clock.config(), 1);
    defer verifier.deinit();
    var storage: sessions.OpenStorage = .{};
    defer storage.clear();
    const copied = try (sessions.Handle{ .worker = &verifier, .request = &request }).open(&storage);
    try std.testing.expectEqual(.denied, try run(&restarted, .{ .admit = .{ .id = copied.identity.id, .now_s = clock.now_s } }));
}

test "session PostgreSQL permits a single committed mutation of an active identity" {
    var first = try fixture.LiveDb.init();
    defer first.deinit();
    try first.start();
    try run_statement(&first, postgres.migration(1).sql);

    var second = try fixture.LiveDb.init();
    defer second.deinit();
    try second.start();

    const original: postgres.Lookup = .{ .id = @splat(20), .now_s = 100 };
    const replacement: postgres.Record = .{ .id = @splat(21), .expires_at_s = 200 };
    try std.testing.expectEqual(.applied, try run(&first, .{ .insert = .{ .id = original.id, .expires_at_s = 200 } }));

    var logout: Pending = .{};
    const store: postgres.Store = .{ .db = &first.db };
    try logout.submit(store, .{ .revoke = original });
    errdefer drain(&first);
    try std.testing.expectError(error.OperationBusy, logout.submit(store, .{ .admit = original }));
    var rotate: Pending = .{};
    try rotate.submit(.{ .db = &second.db }, .{ .replace = .{ .old = original, .new = replacement } });
    errdefer drain(&second);

    const deadline = first.scheduler.current_time_ms() + 5000;
    while (logout.outcome == null or rotate.outcome == null) {
        if (first.scheduler.current_time_ms() >= deadline) return error.SessionDatabaseTimeout;
        try first.loop.xev_loop.run(.no_wait);
        try second.loop.xev_loop.run(.no_wait);
    }
    try std.testing.expect(logout.outcome.? != rotate.outcome.?);
    try std.testing.expect(logout.outcome.? != .unavailable);
    try std.testing.expect(rotate.outcome.? != .unavailable);
    try std.testing.expectEqual(.denied, try run(&second, .{ .admit = original }));
    try std.testing.expectEqual(rotate.outcome.?, try run(&first, .{ .admit = .{ .id = replacement.id, .now_s = 100 } }));
    try std.testing.expectEqual(rotate.outcome.?, try run(&first, .{ .revoke = .{ .id = replacement.id, .now_s = 100 } }));
}

const HttpApp = support.ConfiguredAppWithTimeout(4, 1024, 4096, 5000);

const HttpWorker = struct {
    app: HttpApp = undefined,
    sql_owner: sql.Sql = undefined,
    operation: postgres.RouteOperation = .{},
    run_failure: ?anyerror = null,

    fn init(self: *HttpWorker, pg_port: u16, password: []const u8, clock: *CookieClock, index: usize) !u16 {
        self.app = try HttpApp.init(std.testing.io);
        errdefer self.app.deinit();
        self.app.worker_index = index;
        self.sql_owner = try sql.Sql.init(std.testing.allocator, .{
            .user = "uwz_test",
            .database = "uwz_test",
            .password = password,
            .port = pg_port,
            .allow_plaintext = true,
            .limits = .{ .max_message_bytes = 64 * 1024, .max_response_bytes = 64 * 1024 },
        });
        self.app.provide(self.sql_owner.hooks()) catch |err| {
            self.sql_owner.db.deinit();
            return err;
        };
        _ = try self.app.sessions(clock.config());
        _ = try self.app.get_context("/ready", self, ready);
        _ = try self.app.route_async_context(.post, "/login", self, route);
        _ = try self.app.route_async_context(.get, "/protected", self, route);
        _ = try self.app.route_async_context(.post, "/rotate", self, route);
        _ = try self.app.route_async_context(.post, "/logout", self, route);
        try self.app.listen("127.0.0.1", 0);
        return support.tcp.listener_port(&self.app.listeners[0]);
    }

    fn run(self: *HttpWorker) void {
        self.app.run() catch |err| {
            self.run_failure = err;
        };
    }

    fn stop(self: *HttpWorker, thread: std.Thread) void {
        self.app.request_shutdown();
        thread.join();
        if (self.run_failure) |err| std.debug.panic("session fixture App failed: {s}", .{@errorName(err)});
    }

    fn ready(context: *anyopaque, _: *support.Request, response: *support.public_api.Response) void {
        const self: *HttpWorker = @ptrCast(@alignCast(context));
        response.end_best_effort(if (self.sql_owner.db.ready()) "204 No Content" else "503 Service Unavailable", "");
    }

    fn route(context: *anyopaque, request: *support.Request, response: support.AsyncResponse) void {
        const self: *HttpWorker = @ptrCast(@alignCast(context));
        const handle = request.session() orelse {
            response.complete("503 Service Unavailable", "") catch |err| log.debug("complete unavailable session fixture: {s}", .{@errorName(err)});
            return;
        };
        const csrf = request.get_unique_header("x-csrf-token") orelse "";
        const action: postgres.RouteAction = if (std.mem.eql(u8, request.path, "/login"))
            .{ .login = "fixture subject" }
        else if (std.mem.eql(u8, request.path, "/rotate"))
            .{ .replace = .{ .payload = "fixture administrator", .csrf_token = csrf } }
        else if (std.mem.eql(u8, request.path, "/logout"))
            .{ .logout = csrf }
        else
            .{ .admit = .{ .context = self, .callback = protected } };
        self.operation.submit(.{ .db = &self.sql_owner.db }, handle, response, action);
    }

    fn protected(_: *anyopaque, session: sessions.Session, response: support.AsyncResponse) void {
        var buffer: sessions.CsrfBuffer = undefined;
        response.complete("200 OK", session.csrf_token(&buffer)) catch |err| log.debug("complete protected session fixture: {s}", .{@errorName(err)});
    }
};

fn get(port: u16, method: client.Method, path: []const u8, headers: []const client.Header, storage: *client.FetchStorage) !client.ResponseView {
    const outcome = try client.fetch_blocking(std.testing.io, .{
        .method = method,
        .host = "127.0.0.1",
        .path = path,
        .headers = headers,
    }, .{ .port = port, .read_timeout_ms = 2000, .response_body_capacity = 1024 }, storage);
    return switch (outcome) {
        .response => |view| view,
        .failure => error.SessionFixtureFetchFailed,
    };
}

fn wait_ready(port: u16) !void {
    var storage: client.FetchStorage = .{};
    for (0..100) |_| {
        const result = try get(port, .get, "/ready", &.{}, &storage);
        if (result.status == 204) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
    return error.SessionFixtureStartupTimeout;
}

fn header_value(view: client.ResponseView, name: []const u8) ?[]const u8 {
    for (view.headers) |header| if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    return null;
}

fn cookie_header(view: client.ResponseView, output: *sessions.CookieBuffer) !client.Header {
    const issued = header_value(view, "set-cookie") orelse return error.MissingSessionCookie;
    const end = std.mem.indexOfScalar(u8, issued, ';') orelse return error.InvalidSessionFixture;
    if (end > output.len) return error.InvalidSessionFixture;
    @memcpy(output[0..end], issued[0..end]);
    return .{ .name = "Cookie", .value = output[0..end] };
}

test "session PostgreSQL routes commit logout before rejecting a copied cookie on another worker" {
    var migration_owner = try fixture.LiveDb.init();
    defer migration_owner.deinit();
    try migration_owner.start();
    try run_statement(&migration_owner, postgres.migration(1).sql);

    const config = migration_owner.db.config;
    var clock: CookieClock = .{ .next_epoch = .init(100) };
    var first: HttpWorker = .{};
    const first_port = try first.init(config.port, config.password, &clock, 0);
    defer first.app.deinit();
    const first_thread = try std.Thread.spawn(.{}, HttpWorker.run, .{&first});
    defer first.stop(first_thread);
    try wait_ready(first_port);

    var second: HttpWorker = .{};
    const second_port = try second.init(config.port, config.password, &clock, 1);
    defer second.app.deinit();
    const second_thread = try std.Thread.spawn(.{}, HttpWorker.run, .{&second});
    var second_running = true;
    defer if (second_running) second.stop(second_thread);
    try wait_ready(second_port);

    var storage: client.FetchStorage = .{};
    const login = try get(first_port, .post, "/login", &.{}, &storage);
    try std.testing.expectEqual(@as(u16, 204), login.status);
    var old_cookie: sessions.CookieBuffer = undefined;
    var new_cookie: sessions.CookieBuffer = undefined;
    var headers: [2]client.Header = undefined;
    headers[0] = try cookie_header(login, &old_cookie);
    const admitted = try get(second_port, .get, "/protected", headers[0..1], &storage);
    try std.testing.expectEqual(@as(u16, 200), admitted.status);
    var csrf: sessions.CsrfBuffer = undefined;
    try std.testing.expectEqual(csrf.len, admitted.body.len);
    @memcpy(&csrf, admitted.body);
    const refused_logout = try get(first_port, .post, "/logout", headers[0..1], &storage);
    try std.testing.expectEqual(@as(u16, 403), refused_logout.status);
    try std.testing.expect(header_value(refused_logout, "set-cookie") == null);
    headers[1] = .{ .name = "X-CSRF-Token", .value = &csrf };

    const rotated = try get(first_port, .post, "/rotate", &headers, &storage);
    try std.testing.expectEqual(@as(u16, 204), rotated.status);
    const replacement_header = try cookie_header(rotated, &new_cookie);
    try std.testing.expectEqual(@as(u16, 401), (try get(second_port, .get, "/protected", headers[0..1], &storage)).status);
    headers[0] = replacement_header;
    try std.testing.expectEqual(@as(u16, 403), (try get(first_port, .post, "/logout", &headers, &storage)).status);
    const read_replacement = try get(second_port, .get, "/protected", headers[0..1], &storage);
    try std.testing.expectEqual(@as(u16, 200), read_replacement.status);
    try std.testing.expectEqual(csrf.len, read_replacement.body.len);
    @memcpy(&csrf, read_replacement.body);

    const logout = try get(first_port, .post, "/logout", &headers, &storage);
    try std.testing.expectEqual(@as(u16, 204), logout.status);
    try std.testing.expect(std.mem.indexOf(u8, header_value(logout, "set-cookie") orelse return error.MissingSessionCookie, "Max-Age=0") != null);
    try std.testing.expectEqual(@as(u16, 401), (try get(second_port, .get, "/protected", headers[0..1], &storage)).status);

    const reauthenticated = try get(second_port, .post, "/login", headers[0..1], &storage);
    try std.testing.expectEqual(@as(u16, 204), reauthenticated.status);
    try std.testing.expect(header_value(reauthenticated, "set-cookie") != null);
    try std.testing.expectEqual(@as(u16, 401), (try get(first_port, .get, "/protected", headers[0..1], &storage)).status);

    second_running = false;
    second.stop(second_thread);
    var restarted: HttpWorker = .{};
    const restarted_port = try restarted.init(config.port, config.password, &clock, 1);
    defer restarted.app.deinit();
    const restarted_thread = try std.Thread.spawn(.{}, HttpWorker.run, .{&restarted});
    defer restarted.stop(restarted_thread);
    try wait_ready(restarted_port);
    try std.testing.expectEqual(@as(u16, 401), (try get(restarted_port, .get, "/protected", headers[0..1], &storage)).status);
}
