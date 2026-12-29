//! Observe outbound requests through the public client and a loopback peer.
const std = @import("std");
const unsupported = @import("../skip.zig").unsupported;
const testing = std.testing;
const options = @import("module_options");
const support = @import("test_support");
const client = support.public_api.client;
const trace = support.public_api.trace;
const metrics = support.public_api.metrics;
const peer = @import("../transport-test/client_tests.zig");

/// A separate entropy sequence per test keeps parent/child comparisons deterministic.
const Fixture = struct {
    slots: [3]trace.Slot = @splat(.{}),
    completed: [4]trace.Span = undefined,
    worker: trace.Worker = undefined,
    next: u8 = 1,
};

fn fill(context: ?*anyopaque, bytes: []u8) error{EntropyFailed}!void {
    const next: *u8 = @ptrCast(@alignCast(context.?));
    @memset(bytes, next.*);
    next.* += 1;
}

fn begin(fixture: *Fixture, sampled: bool) !trace.Handle {
    fixture.worker = .{
        .queue = .{ .storage = &fixture.completed },
        .slots = &fixture.slots,
        .entropy = .{ .context = &fixture.next, .fill = fill },
    };
    return trace.start(&fixture.worker, .{
        .name = "incoming",
        .kind = .server,
        .start_ns = 1,
        .parent = .{
            .context = .{
                .trace_id = @splat(0xaa),
                .span_id = @splat(0xbb),
                .flags = @intFromBool(sampled),
            },
            .tracestate = "tenant=blue",
        },
    });
}

fn completed(context: *anyopaque, outcome: client.FetchOutcome) void {
    const status: *u16 = @ptrCast(@alignCast(context));
    status.* = switch (outcome) {
        .response => |response| response.status,
        .failure => 0,
    };
}

fn check_child(span: *const trace.Span, parent: trace.Handle, status: trace.Status) !void {
    try testing.expectEqual(trace.Kind.client, span.kind);
    try testing.expectEqual(status, span.status);
    try testing.expectEqual(parent.context.trace_id, span.context.trace_id);
    try testing.expectEqual(parent.context.span_id, span.parent_span_id.?);
    try testing.expect(span.start_ns > 0 and span.end_ns >= span.start_ns);
    try testing.expectEqualStrings("GET", span.name[0..span.name_len]);
    for (span.attributes[0..span.attribute_count]) |*attribute| {
        const key = attribute.key[0..attribute.key_len];
        const value = attribute.value[0..attribute.value_len];
        try testing.expect(std.mem.find(u8, key, "private") == null);
        try testing.expect(std.mem.find(u8, value, "private") == null);
    }
}

test "client observation propagates the child and state without recording sampled-out spans" {
    if (!options.trace) return unsupported("client span propagation requires -Dtrace=true");
    const wire = "HTTP/1.1 204 No Content\r\n\r\n";
    for ([_]bool{ true, false }) |sampled| {
        var fixture: Fixture = .{};
        const parent = try begin(&fixture, sampled);
        defer trace.end(parent, 10);
        var server = try peer.start_peer(.{ .plain = wire });
        defer peer.stop_peer(&server);
        var instance = try client.client(1).init(testing.io);
        defer instance.deinit();
        var status: u16 = 0;
        try instance.fetch(.{
            .host = "127.0.0.1",
            .trace_parent = parent,
            .path = "/private?token=private",
            .headers = &.{.{ .name = "Authorization", .value = "Bearer private" }},
        }, .{ .port = server.listener.socket.address.getPort() }, &status, completed);
        const slot = &instance.slots[0];
        const head = slot.request_head[0..slot.request_head_len];
        try instance.run();
        try testing.expectEqual(204, status);
        const prefix = "\r\ntraceparent: ";
        const offset = std.mem.find(u8, head, prefix) orelse return error.MissingTraceparent;
        const child = try trace.parse_traceparent(head[offset + prefix.len ..][0..55]);
        try testing.expectEqual(1, std.mem.count(u8, head, prefix));
        try testing.expectEqual(1, std.mem.count(u8, head, "\r\ntracestate: tenant=blue\r\n"));
        try testing.expectEqual(parent.context.trace_id, child.trace_id);
        try testing.expect(!std.mem.eql(u8, &parent.context.span_id, &child.span_id));
        try testing.expectEqual(parent.context.flags, child.flags);
        try testing.expect(!fixture.slots[1].active);
        var span: trace.Span = undefined;
        try testing.expectEqual(sampled, trace.pop(&fixture.worker.queue, &span));
        if (!sampled) continue;
        try check_child(&span, parent, .ok);
        try testing.expectEqual(child.span_id, span.context.span_id);
        try testing.expectEqual(0, trace.pending(&fixture.worker.queue));
    }
}

fn unavailable(_: ?*anyopaque, _: []u8) error{EntropyFailed}!void {
    return error.EntropyFailed;
}

test "client observation keeps header ownership when trace entropy is unavailable" {
    if (!options.trace) return unsupported("client trace entropy check requires -Dtrace=true");
    var fixture: Fixture = .{};
    const parent = try begin(&fixture, true);
    defer trace.end(parent, 10);
    fixture.worker.entropy.fill = unavailable;
    var instance = try client.client(1).init(testing.io);
    defer instance.deinit();
    var status: u16 = 0;
    try testing.expectError(error.ReservedHeader, instance.fetch(.{
        .host = "invalid",
        .trace_parent = parent,
        .headers = &.{.{ .name = "TraceParent", .value = "manual" }},
    }, .{ .port = 80 }, &status, completed));
    var server = try peer.start_peer(.{ .plain = "HTTP/1.1 204 No Content\r\n\r\n" });
    defer peer.stop_peer(&server);
    try instance.fetch(.{
        .host = "127.0.0.1",
        .trace_parent = parent,
    }, .{ .port = server.listener.socket.address.getPort() }, &status, completed);
    try instance.run();
    try testing.expectEqual(204, status);
    const slot = &instance.slots[0];
    const head = slot.request_head[0..slot.request_head_len];
    try testing.expect(std.mem.find(u8, head, "traceparent") == null);
    try testing.expect(std.mem.find(u8, head, "tracestate") == null);
    try testing.expectEqual(0, trace.pending(&fixture.worker.queue));
    try testing.expectEqual(2, trace.dropped(&fixture.worker));
}

test "client observation cancellation ends one child, and an independent fetch has no context" {
    if (!options.trace) return unsupported("client cancellation spans require -Dtrace=true");
    var fixture: Fixture = .{};
    const parent = try begin(&fixture, true);
    defer trace.end(parent, 10);
    var instance = try client.client(1).init(testing.io);
    defer instance.deinit();
    var status: u16 = 1;
    var stalled = try peer.start_peer(.stall);
    defer peer.stop_peer(&stalled);
    try instance.fetch(.{
        .host = "127.0.0.1",
        .trace_parent = parent,
    }, .{ .port = stalled.listener.socket.address.getPort() }, &status, completed);
    instance.slots[0].cancel();
    try instance.run();
    try testing.expectEqual(0, status);
    var child: trace.Span = undefined;
    try testing.expect(trace.pop(&fixture.worker.queue, &child));
    try check_child(&child, parent, .failed);

    var server = try peer.start_peer(.{ .plain = "HTTP/1.1 204 No Content\r\n\r\n" });
    defer peer.stop_peer(&server);
    try instance.fetch(.{ .host = "127.0.0.1" }, .{
        .port = server.listener.socket.address.getPort(),
    }, &status, completed);
    try instance.run();
    try testing.expectEqual(204, status);
    const slot = &instance.slots[0];
    const head = slot.request_head[0..slot.request_head_len];
    try testing.expect(std.mem.find(u8, head, "traceparent") == null);
    try testing.expect(std.mem.find(u8, head, "tracestate") == null);
    try testing.expectEqual(0, trace.pending(&fixture.worker.queue));
}

test "client observation reserves propagation headers only for an explicit parent" {
    if (!options.trace) return unsupported("client propagation headers require -Dtrace=true");
    var fixture: Fixture = .{};
    const parent = try begin(&fixture, true);
    defer trace.end(parent, 10);
    var instance = try client.client(1).init(testing.io);
    defer instance.deinit();
    for ([_][]const u8{ "Traceparent", "TRACEstate" }) |name| {
        var request: client.Request = .{
            .host = "127.0.0.1",
            .headers = &.{.{ .name = name, .value = "manual" }},
        };
        var buffer: [256]u8 = undefined;
        const head = try client.request_writer.write_head(request, .{
            .port = 80,
            .tls = false,
        }, &buffer);
        try testing.expect(std.mem.find(u8, head, "manual") != null);
        request.trace_parent = parent;
        var status: u16 = 0;
        try testing.expectError(error.ReservedHeader, instance.fetch(
            request,
            .{ .port = 80 },
            &status,
            completed,
        ));
        var child: trace.Span = undefined;
        try testing.expect(trace.pop(&fixture.worker.queue, &child));
        try testing.expectEqual(trace.Status.failed, child.status);
        try testing.expectEqual(parent.context.span_id, child.parent_span_id.?);
    }
}

test "client observation closes blocking spans and counts each result exactly once" {
    if (!options.trace or !options.metrics)
        return unsupported("blocking client spans require -Dtrace=true and -Dmetrics=true");
    var fixture: Fixture = .{};
    const parent = try begin(&fixture, true);
    defer trace.end(parent, 10);
    var registry: metrics.Registry = .{};
    var storage: client.FetchStorage = .{};
    const request: client.Request = .{
        .host = "127.0.0.1",
        .path = "/private?key=private",
        .trace_parent = parent,
        .metrics = &registry,
    };
    const wire = "HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n";
    var server = try peer.start_peer(.{ .plain = wire });
    defer peer.stop_peer(&server);
    const port = server.listener.socket.address.getPort();
    const result = try client.fetch_blocking(testing.io, request, .{ .port = port }, &storage);
    try testing.expectEqual(503, result.response.status);
    const rejected = try client.fetch_blocking(testing.io, request, .{
        .port = port,
        .tls = .{},
    }, &storage);
    try testing.expectEqual(client.FailureKind.tls, rejected.failure.kind);
    try testing.expectEqual(2, metrics.get(&registry, .client_calls));
    try testing.expectEqual(2, metrics.get(&registry, .client_errors));
    var child: trace.Span = undefined;
    for (0..2) |_| {
        try testing.expect(trace.pop(&fixture.worker.queue, &child));
        try check_child(&child, parent, .failed);
    }
    try testing.expectEqual(0, trace.pending(&fixture.worker.queue));
}

test "client observation records streamed request and response byte counts" {
    if (!options.trace) return unsupported("streamed client byte counts require -Dtrace=true");
    var fixture = Fixture{};
    const parent = try begin(&fixture, true);
    defer trace.end(parent, 10);
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const ca_path = try std.fs.path.joinZ(testing.allocator, &.{
        ".zig-cache", "tmp", &directory.sub_path, "ca.pem",
    });
    defer testing.allocator.free(ca_path);
    var pki = try peer.generate_test_pki();
    defer pki.deinit();
    const tls = try peer.prepare_tls(&pki, ca_path, .default);
    defer @import("c").SSL_CTX_free(tls);

    var upload = peer.Transfer{ .bytes = "the request body" };
    var download = peer.Transfer{ .bytes = "abc" };
    var server = try peer.start_peer(.{ .tls = .{
        .context = tls,
        .expected_post = .{ .path = "/", .content_type = "text/plain", .body = upload.bytes },
        .responses = &.{
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n",
        },
    } });
    defer peer.stop_peer(&server);
    var storage: client.FetchStorage = .{};
    const result = try client.fetch_blocking(testing.io, .{
        .host = "127.0.0.1",
        .method = .post,
        .headers = &.{.{ .name = "Content-Type", .value = "text/plain" }},
        .trace_parent = parent,
        .source = upload.source(),
    }, .{
        .port = server.listener.socket.address.getPort(),
        .tls = .{ .ca_path = ca_path, .server_name = "localhost" },
        .sink = download.sink(),
    }, &storage);
    try testing.expect(result == .response);
    try testing.expectEqual(0, result.response.body.len);
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&fixture.worker.queue, &span));
    var sent: ?i64 = null;
    var received: ?i64 = null;
    for (span.attributes[0..span.attribute_count]) |*attr| {
        const key = attr.key[0..attr.key_len];
        if (std.mem.eql(u8, key, "http.request.body.size")) sent = attr.integer;
        if (std.mem.eql(u8, key, "http.response.body.size")) received = attr.integer;
    }
    try testing.expectEqual(@as(i64, @intCast(upload.bytes.len)), sent.?);
    try testing.expectEqual(@as(i64, @intCast(download.bytes.len)), received.?);
}

test "client observation counts JWKS transport, status and document failures before recovery" {
    if (!options.metrics or !options.jwt)
        return unsupported("JWKS counters require -Dmetrics=true and -Djwt=true");
    const uz = support.public_api;
    const c = @import("c");
    const vectors = @import("../support/jwt_vectors.zig");
    const body = "{\"keys\":[" ++ vectors.jwks_members ++ "]}";
    const valid = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    );
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const ca_path = try std.fs.path.joinZ(testing.allocator, &.{
        ".zig-cache", "tmp", &directory.sub_path, "ca.pem",
    });
    defer testing.allocator.free(ca_path);
    var pki = try peer.generate_test_pki();
    defer pki.deinit();
    const tls = try peer.prepare_tls(&pki, ca_path, .default);
    defer c.SSL_CTX_free(tls);
    var issuer = try peer.start_peer(.{ .tls = .{
        .context = tls,
        .expected_host = "localhost",
        .responses = &.{
            "",
            "HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\n\r\n",
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}",
            valid,
        },
    } });
    defer peer.stop_peer(&issuer);

    var loop = try support.loop.init();
    defer support.loop.deinit(&loop);
    var scheduler = try support.timer.Scheduler.init(testing.io);
    defer scheduler.deinit();
    scheduler.start(&loop);
    var counters: metrics.Registry = .{};
    var cache: uz.jwt.jwks.Cache = .{
        .config = .{
            .peer = "127.0.0.1",
            .authority = "localhost",
            .path = "/jwks",
            .ca_path = ca_path,
            .port = issuer.listener.socket.address.getPort(),
            .refresh_interval_ms = 20,
            .timeout_ms = 1000,
        },
        .metrics = &counters,
    };
    const config: uz.ServerConfig = .{};
    const worker: uz.modules.WorkerContext = .{
        .worker_index = 0,
        .io = testing.io,
        .loop = &loop,
        .config = &config,
        .scheduler = &scheduler,
    };
    var registry: uz.modules.Registry = .{};
    defer {
        registry.stop(&worker);
        scheduler.stop(&loop);
        loop.xev_loop.run(.until_done) catch @panic("JWKS observation test did not drain");
        registry.deinit();
    }
    try registry.provide(cache.hooks());
    try registry.start(&worker);
    const deadline = scheduler.current_time_ms() + 5000;
    while (cache.expires_at == 0) {
        if (scheduler.current_time_ms() >= deadline) return error.JwksTestTimeout;
        try loop.xev_loop.run(.once);
    }
    try testing.expectEqual(4, metrics.get(&counters, .jwks_calls));
    try testing.expectEqual(3, metrics.get(&counters, .jwks_errors));
    try testing.expectEqual(4, metrics.get(&counters, .client_calls));
    try testing.expectEqual(2, metrics.get(&counters, .client_errors));
}
