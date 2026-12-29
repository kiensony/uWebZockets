//! Deliver shutdown signals only after the owning loop reaches each checkpoint.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const xev = @import("xev");
const support = @import("test_support");
const runtime = @import("runtime_backend.zig");
const testing = std.testing;
const IpAddress = std.Io.net.IpAddress;
const TcpConnection = support.tcp.TcpConnection;
const TestApp = support.app.configured_app_with_timeout(1, 1024, 4096, 0);

test "event loop: signal delivery: pending accept retires without a client" {
    try exercise_tcp(.accept, "");
}

test "event loop: signal delivery: stalled TLS handshake releases its BIO and pending read" {
    // The record header announces a ClientHello whose body never arrives.
    try exercise_tcp(.tls, "\x16\x03\x01\x00\x40\x01");
}

test "event loop: signal delivery: an open HTTP/2 stream enters graceful shutdown" {
    // SETTINGS followed by POST / with END_HEADERS but no END_STREAM.
    try exercise_tcp(.http2, support.http2.client_preface ++
        "\x00\x00\x00\x04\x00\x00\x00\x00\x00" ++
        "\x00\x00\x03\x01\x04\x00\x00\x00\x01\x83\x86\x84");
}

test "event loop: signal delivery: a partial WebSocket frame drains without dispatching a message" {
    // One of five masked payload bytes follows the upgrade in the same write.
    try exercise_tcp(.websocket, "GET /ws HTTP/1.1\r\nHost: localhost\r\n" ++
        "Connection: Upgrade\r\nUpgrade: websocket\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Sec-WebSocket-Version: 13\r\n\r\n" ++
        "\x81\x85\x37\xfa\x21\x3d\x7f");
}

test "event loop: signal delivery: a second signal during drain preserves the first deadline" {
    try exercise_tcp(.drain, "GET / HTTP/1.1\r\nHost: localhost\r\n");
}

test "event loop: signal delivery: QUIC packet dispatch finishes before cooldown" {
    var loop = try runtime.init_loop();
    defer support.loop.deinit(&loop);
    var tls = try support.tls.TlsContext.init_http3_ephemeral(.{});
    defer tls.deinit();
    const router = support.radix.Router{};
    var transport = try Transport.init(tls.ctx, &router, "127.0.0.1", 0);
    defer transport.deinit();
    var watcher = try support.signal.SignalWatcher.init(&loop, stop_quic, &transport);
    defer watcher.deinit();
    watcher.start();
    defer {
        watcher.stop();
        transport.shutdown();
        support.loop.run(&loop) catch @panic("QUIC signal cleanup did not drain");
    }
    transport.engine.watcher = &watcher;
    try transport.start(loop.get_xev_loop());
    const sender = try xev.UDP.init(.{ .ip4 = .loopback(0) });
    const fd = xev.udp_fd(sender);
    defer support.tcp.close_socket(fd);
    const destination = try bound_address(&transport);
    var request: [1200]u8 = @splat(0);
    @memcpy(request[0..negotiation_header.len], negotiation_header);
    const socket = if (builtin.target.os.tag == .windows) @intFromPtr(fd) else fd;
    const sent = c.sendto(socket, &request, request.len, 0, destination.ptr(), destination.length);
    try testing.expect(sent == request.len);
    for (0..2000) |_| {
        try loop.xev_loop.run(.no_wait);
        if (transport.shutting_down) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    } else return error.SignalNotDelivered;
    try support.loop.run(&loop);
    try testing.expect(watcher.is_drained());
    try testing.expectEqual(.dead, watcher.completion.state());
    try testing.expect(transport.is_drained());
    try testing.expect(transport.close_complete);
    try testing.expectEqual(.dead, transport.close_completion.state());
    try testing.expectEqual(.dead, transport.read_completion.state());
    try testing.expectEqual(.dead, transport.timer_completion.state());
    try testing.expectEqual(.dead, transport.read_cancel_completion.state());
    try testing.expectEqual(.dead, transport.timer_cancel_completion.state());
    try loop.xev_loop.run(.no_wait);
    try testing.expectEqual(1, transport.engine.packets);
    try testing.expectEqual(1, transport.engine.signals);
    try testing.expectEqual(1, transport.engine.cooldowns);
    const native = &transport.engine.native;
    try testing.expect(native.children_shutdown);
    try testing.expectEqual(0, native.callback_depth);
    try testing.expectEqual(0, native.active_connections);
    try testing.expectEqual(0, native.packet_pool.count_active());
}

const ShutdownSignal = enum { terminate, interrupt };

fn deliver(signal: ShutdownSignal) !void {
    // A console broadcast could interrupt unrelated processes on the same CI host.
    if (builtin.target.os.tag == .windows) {
        const control: u32 = if (signal == .interrupt) 0 else 1;
        try testing.expect(support.signal.handle_console_control(control).toBool());
        return;
    }
    try std.posix.raise(if (signal == .interrupt) .INT else .TERM);
}

const Stage = enum { accept, tls, http2, websocket, drain };

/// The test borrows the app's callbacks to count delivery and release without
/// bypassing either the worker's shutdown path or its pool accounting.
const Probe = struct {
    server: *TestApp,
    stage: Stage,
    timer: xev.Timer,
    completion: xev.Completion = .{},
    shutdown: support.signal.Callback,
    release: ?support.tcp.CloseCallback = null,
    ticks: u32 = 0,
    signals: u32 = 0,
    releases: u32 = 0,
    sent: bool = false,
    interrupted: bool = false,
    failure: ?anyerror = null,
};

fn exercise_tcp(stage: Stage, request: []const u8) !void {
    try runtime.before_app();
    const builder = support.Server.builder(testing.io).with_max_clients(1)
        .with_max_ws_message_size(1024).with_write_queue_size(4096)
        .with_idle_timeout_ms(0).with_drain_grace_ms(30);
    var server = try builder.build(testing.allocator);
    defer server.deinit();
    if (stage == .tls) try server.enable_http3_ephemeral();
    if (stage == .websocket) {
        _ = try server.ws("/ws", .{
            .max_frame_size = 1024,
            .max_message_size = 1024,
            .message = unexpected_message,
        });
    }
    try server.listen("127.0.0.1", 0);
    const port = try support.tcp.listener_port(&server.listeners[0]);
    const client = if (stage == .accept) null else try connect_peer(port, request);
    defer if (client) |fd| support.tcp.close_socket(fd);

    try server.catch_shutdown_signals();
    const watcher = &server.signal_watcher.?;
    var probe = Probe{
        .stage = stage,
        .server = &server,
        .timer = try xev.Timer.init(),
        .shutdown = watcher.callback,
    };
    defer probe.timer.deinit();
    watcher.callback = record_signal;
    watcher.context = &probe;
    probe.timer.run(server.loop.get_xev_loop(), &probe.completion, 1, Probe, &probe, check_stage);
    try server.run();
    if (probe.failure) |err| return err;
    try testing.expect(probe.sent);
    try testing.expectEqual(stage == .drain, probe.interrupted);
    try testing.expect(server.shutting_down);
    try testing.expect(server.drain_window == null);
    try testing.expect(server.listeners[0].is_drained());
    try testing.expect(watcher.is_drained());
    try testing.expectEqual(.dead, watcher.completion.state());
    try testing.expectEqual(.dead, probe.completion.state());
    try testing.expect(!server.cluster_wakeup_active);
    try testing.expectEqual(.dead, server.cluster_completion.state());
    try testing.expectEqual(.dead, server.service_completion.state());
    try testing.expectEqual(0, server.pool.count_active());
    try server.loop.xev_loop.run(.no_wait);
    try server.deinit_checked();
    try testing.expectEqual(1, probe.signals);
    try testing.expectEqual(@intFromBool(stage != .accept), probe.releases);
}

// Keep the peer outside the server's event loop. Winsock also works on hosts
// that lack the AFD operations used by the threaded Zig network client.
fn connect_peer(port: u16, request: []const u8) !xev.SocketFd {
    const windows = builtin.target.os.tag == .windows;
    const socket = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    const invalid = if (windows) socket == c.INVALID_SOCKET else socket < 0;
    if (invalid) return error.SocketFailed;
    const fd: xev.SocketFd = if (windows) @ptrFromInt(socket) else socket;
    errdefer support.tcp.close_socket(fd);
    const address = support.quic_api.Sockaddr.init(.{ .ip4 = .loopback(port) });
    if (c.connect(socket, address.ptr(), address.length) != 0) return error.ConnectFailed;
    var remaining = request;
    while (remaining.len != 0) {
        const sent = c.send(socket, remaining.ptr, @intCast(remaining.len), 0);
        if (sent <= 0) return error.SendFailed;
        remaining = remaining[@intCast(sent)..];
    }
    return fd;
}

fn unexpected_message(
    _: *support.ws_socket.WebSocket,
    _: []const u8,
    _: support.public_api.Opcode,
) void {
    @panic("partial WebSocket frame reached the application");
}

fn reached(probe: *Probe) bool {
    const server = probe.server;
    if (server.listeners[0].accept_completion.state() != .active) return false;
    if (probe.stage == .accept) return server.pool.count_active() == 0;
    if (!server.pool.is_active(0)) return false;
    const conn = &server.pool.storage[0];
    if (!conn.read_active or conn.closing) return false;
    switch (probe.stage) {
        .accept => unreachable,
        .tls => {
            const ssl = conn.ssl orelse return false;
            return !conn.is_tls_handshake_done and c.SSL_want_read(ssl) and
                c.BIO_ctrl_get_read_request(conn.network_bio) != 0;
        },
        .http2 => {
            if (conn.protocol_state != .http2) return false;
            const streams = &conn.h2.connection.streams;
            const index = streams.find(1) orelse return false;
            return streams.active_count == 1 and streams.states[index] == .open;
        },
        .websocket => {
            if (conn.protocol_state != .websocket or !conn.ws.initialized) return false;
            const header = conn.ws.z_conn.decoded_header orelse return false;
            return header.payload_len == 5 and conn.ws.z_conn.payload_bytes_processed == 1 and
                conn.ws.message_len == 1 and conn.ws_message_buffer[0] == 'H';
        },
        .drain => return conn.protocol_state == .http and conn.request_len != 0,
    }
}

fn check_stage(
    context: ?*Probe,
    loop: *xev.Loop,
    completion: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    const probe = context.?;
    result catch @panic("signal checkpoint timer failed");
    if (probe.signals != 0) return .disarm;
    probe.ticks += 1;
    if (probe.ticks == 2000) {
        probe.failure = if (probe.sent) error.SignalNotDelivered else error.CheckpointNotReached;
        probe.server.request_shutdown();
        return .disarm;
    }
    if (!probe.sent and reached(probe)) {
        if (probe.stage != .accept) {
            const conn = &probe.server.pool.storage[0];
            probe.release = conn.on_close_cb.?;
            conn.on_close_cb = record_release;
            conn.pool_ptr = probe;
        }
        deliver(.terminate) catch |err| {
            probe.failure = err;
            probe.server.request_shutdown();
            return .disarm;
        };
        probe.sent = true;
    }
    probe.timer.run(loop, completion, 1, Probe, probe, check_stage);
    return .disarm;
}

fn record_signal(context: *anyopaque) void {
    const probe: *Probe = @ptrCast(@alignCast(context));
    if (probe.releases != 0) @panic("shutdown callback after release");
    probe.signals += 1;
    const server = probe.server;
    probe.shutdown(server);
    if (probe.stage == .accept) return;
    const conn = &server.pool.storage[0];
    if (!conn.draining) @panic("signal bypassed graceful drain");
    switch (probe.stage) {
        .accept => unreachable,
        .tls => return,
        .http2 => {
            const h2 = &conn.h2.connection;
            if (h2.drain_state != .sent or h2.last_admitted_stream_id != 1)
                @panic("GOAWAY lost the admitted stream");
            return;
        },
        .websocket => {
            if (!conn.ws.close_sent or conn.ws.close_received)
                @panic("expected an outstanding WebSocket Close");
            return;
        },
        .drain => {},
    }
    const deadline = server.drain_window.?.deadline_ms;
    if (!server.shutting_down or !server.signal_watcher.?.stopping)
        @panic("second signal preceded drain");
    deliver(.interrupt) catch |err| {
        probe.failure = err;
        return;
    };
    probe.interrupted = true;
    if (server.drain_window.?.deadline_ms != deadline) @panic("signal extended drain");
}

fn record_release(context: *anyopaque, conn: *TcpConnection) void {
    const probe: *Probe = @ptrCast(@alignCast(context));
    if (probe.releases != 0) @panic("duplicate TCP slot release");
    if (!conn.close_complete or conn.read_active or conn.is_writing or
        conn.read_cancel_active or conn.write_cancel_active or
        conn.read_completion.state() != .dead or conn.write_completion.state() != .dead or
        conn.read_cancel_completion.state() != .dead or
        conn.write_cancel_completion.state() != .dead)
        @panic("TCP slot released before completions retired");
    if (conn.ssl != null or conn.network_bio != null or conn.ws.initialized)
        @panic("protocol state survived TCP release");
    probe.releases += 1;
    probe.release.?(&probe.server.pool, conn);
}

// A reserved version asks lsquic for negotiation without starting a TLS session.
const negotiation_header = "\xc0\x0a\x0a\x0a\x0a\x08server01\x08client01";
const NativeEngine = support.quic_engine.quic_engine(
    1,
    4096,
    0,
    support.quic_stream.default_capacities,
);
const Transport = support.udp.quic_transport(PacketProbe);

/// Interpose at the receive boundary so the signal runs while dispatch owns
/// the datagram, independently of the backend's readiness ordering.
const PacketProbe = struct {
    native: NativeEngine,
    watcher: *support.signal.SignalWatcher = undefined,
    packets: u32 = 0,
    signals: u32 = 0,
    cooldowns: u32 = 0,

    pub fn init() !PacketProbe {
        return .{ .native = try NativeEngine.init() };
    }

    pub fn start(
        probe: *PacketProbe,
        tls: *c.SSL_CTX,
        router: *const support.radix.Router,
        fd: xev.SocketFd,
        local: IpAddress,
    ) !void {
        try probe.native.start(tls, router, fd, local);
    }

    pub fn process_datagram(probe: *PacketProbe, data: []const u8, peer: IpAddress) void {
        const transport: *Transport = @fieldParentPtr("engine", probe);
        if (!transport.engine_processing or transport.shutting_down)
            @panic("packet outside receive dispatch");
        if (data.len != 1200 or !std.mem.startsWith(u8, data, negotiation_header))
            @panic("unexpected QUIC packet");
        probe.packets += 1;
        deliver(.terminate) catch @panic("could not signal QUIC dispatch");
        probe.native.process_datagram(data, peer);
        if (probe.cooldowns != 0) @panic("shutdown reentered QUIC");
    }

    pub fn process(probe: *PacketProbe) void {
        if (probe.cooldowns != 0) @panic("timer callback after QUIC cooldown");
        probe.native.process();
    }

    pub fn next_timeout_ms(probe: *PacketProbe) u64 {
        return probe.native.next_timeout_ms();
    }

    pub fn cooldown(probe: *PacketProbe) void {
        const transport: *Transport = @fieldParentPtr("engine", probe);
        if (transport.engine_processing) @panic("QUIC cooldown during dispatch");
        probe.cooldowns += 1;
        probe.native.cooldown();
    }

    pub fn deinit(probe: *PacketProbe) void {
        probe.native.deinit();
    }
};

fn stop_quic(context: *anyopaque) void {
    const transport: *Transport = @ptrCast(@alignCast(context));
    const probe = &transport.engine;
    if (probe.packets != 1 or probe.cooldowns != 0) @panic("unexpected QUIC shutdown");
    probe.signals += 1;
    probe.watcher.stop();
    transport.shutdown();
}

fn bound_address(transport: *const Transport) !support.quic_api.Sockaddr {
    // Some backends keep the requested port zero in the transport's address.
    const fd = xev.udp_fd(transport.socket);
    const socket = if (builtin.target.os.tag == .windows) @intFromPtr(fd) else fd;
    var address = support.quic_api.Sockaddr.init(transport.local_address);
    if (c.getsockname(socket, @ptrCast(&address.storage), &address.length) != 0)
        return error.SocketAddressFailed;
    return address;
}
