const std = @import("std");
const unsupported = @import("../skip.zig").unsupported;
const support = @import("test_support");
const testing = std.testing;
const TcpConnection = support.tcp.TcpConnection;
const TestApp = support.app.configured_app_with_timeout(2, 1024, 4096, 0);

test "drain: a late HTTP/2 EOF preserves the last queued output" {
    try check_last_http2_write(true);
}

test "drain: peer half-close after the final HTTP/2 stream beats the next worker poll" {
    try check_last_http2_write(false);
}

fn check_last_http2_write(polled: bool) !void {
    if (@import("builtin").os.tag != .linux)
        return unsupported("HTTP/2 final write after peer half-close requires Linux");
    var loop = try support.loop.init();
    defer support.loop.deinit(&loop);
    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0)
        return error.SocketPairFailed;
    var queue = [_]u8{0};
    var conn = TcpConnection{
        .socket = @import("xev").TCP.initFd(pair[0]),
        .protocol_state = .http2,
        .write_queue = &queue,
        .write_len = queue.len,
        .draining = true,
        .io = testing.io,
    };
    conn.h2.connection.drain_state = .sent;
    support.tcp.read_start(&conn, &loop);
    if (polled) support.tcp.close_after_flush(&conn);
    support.tcp.close_socket(pair[1]);
    try support.loop.run(&loop);
    const preserved = conn.close_when_drained and !conn.closing and !conn.read_active and conn.write_len == queue.len;
    support.tcp.close_connection(&conn);
    try support.loop.run(&loop);
    try testing.expect(preserved);
}

test "drain: HTTP/2 peer half-close lets a parked PING ACK follow queued output" {
    if (@import("builtin").os.tag != .linux)
        return unsupported("HTTP/2 PING ACK after peer half-close requires Linux");
    const linux = std.os.linux;
    const Session = support.tcp.Http2Session;
    var storage = Session.Bundle(Session.default_capacities){};
    var loop = try support.loop.init();
    defer support.loop.deinit(&loop);
    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &pair) != 0) return error.SocketPairFailed;
    defer support.tcp.close_socket(pair[1]);

    var queue: [128]u8 = undefined;
    var conn = TcpConnection{
        .socket = @import("xev").TCP.initFd(pair[0]),
        .loop = loop.get_xev_loop(),
        .protocol_state = .http2,
        .h2 = try Session.init(storage.storage()),
        .write_queue = &queue,
        .write_batch_depth = 1,
        .draining = true,
        .io = testing.io,
    };
    const callbacks = conn.http2_callbacks();
    try conn.h2.receive(support.http2.client_preface ++ "\x00\x00\x00\x04\x00\x00\x00\x00\x00", callbacks);
    try conn.h2.begin_drain(callbacks);
    // Fill the visible ring with the already committed SETTINGS and GOAWAY.
    const committed = conn.write_len;
    const first = queue;
    conn.write_queue = queue[0..committed];
    conn.write_batch_depth = 0;
    try conn.h2.receive("\x00\x00\x08\x06\x00\x00\x00\x00\x00lastping", callbacks);
    try testing.expectEqual(1, conn.h2.pending_ack_count);
    support.tcp.read_start(&conn, &loop);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.shutdown(pair[1], linux.SHUT.WR)));
    try support.loop.run(&loop);
    try testing.expect(!conn.closing and !conn.close_when_drained and !conn.read_active);

    conn.start_write();
    try support.loop.run(&loop);
    try testing.expect(conn.h2.drain_complete());
    support.tcp.drain_connection(&conn);
    try support.loop.run(&loop);
    try testing.expect(conn.close_complete);
    var wire: [160]u8 = undefined;
    const n = std.c.recv(pair[1], &wire, wire.len, std.posix.MSG.DONTWAIT);
    const ack = "\x00\x00\x08\x06\x01\x00\x00\x00\x00lastping";
    try testing.expectEqual(@as(isize, @intCast(committed + ack.len)), n);
    try testing.expectEqualSlices(u8, first[0..committed], wire[0..committed]);
    try testing.expectEqualSlices(u8, ack, wire[committed..][0..ack.len]);
}

const ShutdownProbe = struct {
    app: *TestApp,
    calls: u32 = 0,
    delay_ms: u64 = 20,
    failure: ?anyerror = null,

    fn delayed(context: *anyopaque, _: *support.Request, token: support.AsyncResponse) void {
        const self: *ShutdownProbe = @ptrCast(@alignCast(context));
        self.calls += 1;
        token.sleep_complete(self.delay_ms, "200 OK", "Connection: keep-alive\r\nX-Test: true\r\n", "ready") catch |err| {
            self.failure = err;
        };
        self.app.shutdown() catch |err| {
            self.failure = err;
        };
        self.app.request_shutdown();
    }

    fn subscribe(context: *anyopaque, request: *support.Request, response: *support.Response) void {
        const self: *ShutdownProbe = @ptrCast(@alignCast(context));
        self.calls += 1;
        defer self.app.request_shutdown();
        const session = response.begin_sse(request, .{}) catch |err| {
            self.failure = err;
            return;
        };
        _ = session.send_comment("active") catch |err| {
            self.failure = err;
        };
    }
};

fn exchange(probe: *ShutdownProbe, request: []const u8, response: []u8) ![]const u8 {
    const server = probe.app;
    try server.listen("127.0.0.1", 0);
    const port = try support.tcp.listener_port(&server.listeners[0]);
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const client = try addr.connect(testing.io, .{ .mode = .stream });
    defer client.close(testing.io);
    var bytes: [256]u8 = undefined;
    var writer = client.writer(testing.io, &bytes);
    try writer.interface.writeAll(request);
    try writer.interface.flush();
    try server.run();
    if (probe.failure) |err| return err;
    try testing.expectEqual(1, probe.calls);
    try testing.expectEqual(0, server.pool.count_active());
    try testing.expectEqual(0, server.sse_pool.active_count());
    try testing.expect(server.listeners[0].close_complete);
    var reader = client.reader(testing.io, &bytes);
    const n = try reader.interface.readSliceShort(response);
    return response[0..n];
}

const delayed_request = "GET /delay HTTP/1.1\r\nHost: test\r\n\r\n";

test "drain: a loop callback preserves parked work and retires a pipelined socket once" {
    var server = try TestApp.init(testing.io);
    defer server.deinit();
    var probe = ShutdownProbe{ .app = &server };
    _ = try server.get_async_context("/delay", &probe, ShutdownProbe.delayed);
    var response: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-Test: true\r\nConnection: close\r\n\r\nready",
        try exchange(&probe, delayed_request ++ delayed_request, &response),
    );
}

const builder = support.Server.builder(testing.io).with_max_clients(2)
    .with_max_ws_message_size(1024).with_write_queue_size(4096).with_idle_timeout_ms(0);

test "drain: the grace deadline cancels an outstanding sleep even without services" {
    inline for (.{ 0, 20 }) |grace| {
        var server = try builder.with_drain_grace_ms(grace).build(testing.allocator);
        defer server.deinit();
        var probe = ShutdownProbe{ .app = &server, .delay_ms = 30_000 };
        _ = try server.get_async_context("/delay", &probe, ShutdownProbe.delayed);
        var response: [128]u8 = undefined;
        try testing.expectEqualStrings("", try exchange(&probe, delayed_request, &response));
        try testing.expect(server.drain_window == null);
    }
}

test "drain: an SSE subscription sends its queued data and final chunk before release" {
    var server = try builder.with_sse_sessions(1, 512).with_drain_grace_ms(200).build(testing.allocator);
    defer server.deinit();
    var probe = ShutdownProbe{ .app = &server };
    _ = try server.get_context("/events", &probe, ShutdownProbe.subscribe);
    var response: [512]u8 = undefined;
    const bytes = try exchange(&probe, "GET /events HTTP/1.1\r\nHost: test\r\n\r\n", &response);
    try testing.expect(std.mem.indexOf(u8, bytes, ": active\n\n") != null);
    try testing.expect(std.mem.endsWith(u8, bytes, "0\r\n\r\n"));
}

fn render(_: *anyopaque, writer: *std.Io.Writer) !void {
    try writer.writeAll("body");
}

test "drain: fixed, chunked and direct responses commit one close field" {
    const headers = "a: 1\r\nCoNnEcTion: keep-alive\r\nb: 2\r\nKeep-Alive: timeout=10\r\n";
    const fields = "a: 1\r\nb: 2\r\nConnection: close\r\n\r\n";
    var queue: [256]u8 = undefined;
    var conn = TcpConnection{ .socket = undefined, .write_queue = &queue, .write_batch_depth = 1, .draining = true };
    var response = support.Response{ .target = .{ .tcp = &conn } };
    try response.append_header("Connection", "close");
    try response.append_header("X-First", "yes");
    try response.end_with_headers("200 OK", headers, "body");
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nX-First: yes\r\n" ++ fields ++ "body", queue[0..conn.write_len]);
    try testing.expect(conn.close_when_drained);

    conn.set_write_len(0);
    conn.close_when_drained = false;
    response = .{ .target = .{ .tcp = &conn } };
    try response.begin_chunked("200 OK", headers);
    try testing.expect(!conn.close_when_drained);
    try response.end_chunks();
    try testing.expect(conn.close_when_drained);
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n" ++ fields ++ "0\r\n\r\n", queue[0..conn.write_len]);

    conn.set_write_len(0);
    conn.close_when_drained = false;
    try support.http_response.write_http1_rendered(&conn, "200 OK", headers, &response, render);
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n" ++ fields ++ "body", queue[conn.write_head..][0..conn.write_len]);
    try testing.expect(conn.close_when_drained);
}

test "drain: finish when quiet or force outstanding work at the deadline" {
    const window = support.drain.Window.start(100, 50);
    try testing.expectEqual(.finish, window.step(100, false));
    try testing.expectEqual(.wait, window.step(100, true));
    try testing.expectEqual(.wait, window.step(149, true));
    try testing.expectEqual(.abort, window.step(150, true));
    try testing.expectEqual(.abort, window.step(151, true));
    try testing.expectEqual(.finish, window.step(151, false));
}

test "drain: zero disables grace and large deadlines saturate" {
    const immediate = support.drain.Window.start(100, 0);
    try testing.expectEqual(.abort, immediate.step(100, true));
    const max = std.math.maxInt(u64);
    const saturated = support.drain.Window.start(max - 1, 10);
    try testing.expectEqual(.wait, saturated.step(max - 1, true));
    try testing.expectEqual(.abort, saturated.step(max, true));
}

test "drain: grace is independent of keep-alive and request timeouts" {
    try testing.expectEqual(5000, builder.configuration().drain_grace_ms);
    const configured = builder.with_drain_grace_ms(17).with_idle_timeout_ms(0).with_header_read_timeout_ms(0);
    var server = try configured.build(testing.allocator);
    defer server.deinit();
    try testing.expectEqual(17, server.worker_config.drain_grace_ms);
    try testing.expectEqual(0, configured.with_drain_grace_ms(0).configuration().drain_grace_ms);
}
