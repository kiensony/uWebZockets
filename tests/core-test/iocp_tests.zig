const std = @import("std");
const xev = @import("xev");
const support = @import("test_support");
const accept_socket_open = @import("iocp_handle.zig").accept_socket_open;
const loop = support.loop;
const tcp = support.tcp;
const sockaddr = std.os.windows.ws2_32.sockaddr;

extern "ws2_32" fn getsockname(socket: usize, address: *sockaddr, length: *c_int) callconv(.winapi) c_int;
extern "ws2_32" fn connect(socket: usize, address: *const sockaddr, length: c_int) callconv(.winapi) c_int;
/// Winsock reports WSAENOTSOCK for a retired handle.
const LastErrorFn = *const fn () callconv(.winapi) c_int;
const last_error = @extern(LastErrorFn, .{ .name = "WSAGetLastError", .library_name = "ws2_32" });

/// Probe the original bound socket without posting any additional IOCP work.
pub fn socket_open(fd: xev.SocketFd) !bool {
    var address: sockaddr.in = undefined;
    var length: c_int = @sizeOf(sockaddr.in);
    if (getsockname(@intFromPtr(fd), @ptrCast(&address), &length) == 0) return true;
    const wsa_not_socket = 10038;
    if (last_error() == wsa_not_socket) return false;
    return error.SocketProbeFailed;
}

/// Keep the first failure visible even if cancellation itself fails while draining.
pub fn expect_pending(fd: xev.SocketFd, complete: bool) !void {
    try std.testing.expectEqual(true, try socket_open(fd));
    try std.testing.expectEqual(false, complete);
}

fn unexpected_accept(socket: xev.TCP, _: ?*anyopaque) void {
    tcp.close_socket(xev.tcp_fd(socket));
    @panic("unexpected peer on isolated listener");
}

test "iocp-retire: queued accept without a peer" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var server = try tcp.init_server("127.0.0.1", 0, unexpected_accept, null);
    defer tcp.deinit_server(&server);
    const fd = xev.tcp_fd(server.listener);
    tcp.accept_start(&server, &event_loop);
    const queued = server.accept_completion.flags.state;
    const before_submit = server.accept_completion.op.accept.internal_accept_socket;
    tcp.close_server(&server, &event_loop);
    tcp.close_server(&server, &event_loop);

    // Capture the pre-tick state, then drain before returning an error.
    const pending = expect_pending(fd, server.close_complete);
    const submitted = server.accept_completion.flags.state;
    const internal = server.accept_completion.op.accept.internal_accept_socket;
    const live = accept_socket_open(internal);
    const armed = server.accept_completion.state() == .active and
        server.accept_cancel_completion.state() == .active;
    try loop.run(&event_loop);
    try pending;
    try std.testing.expectEqual(.adding, queued);
    try std.testing.expect(before_submit == null);
    try std.testing.expectEqual(.active, submitted);
    try std.testing.expect(armed);
    try std.testing.expect(try live);
    try std.testing.expect(server.accept_completion.op.accept.internal_accept_socket == null);
    try std.testing.expect(!try accept_socket_open(internal));
    try std.testing.expect(server.close_complete);
    try std.testing.expect(!try socket_open(fd));
    try std.testing.expect(server.accept_completion.state() == .dead);
    try std.testing.expect(server.accept_cancel_completion.state() == .dead);
}

/// The cancel acknowledgment and the failed accept retire independently.
const AcceptCancellation = struct {
    accept_calls: usize = 0,
    cancel_calls: usize = 0,
    accept_result: xev.AcceptError!void = error.Unexpected,
    cancel_result: xev.CancelError!void = error.Unexpected,
    cleared_on_error: bool = false,

    fn accepted(
        context: ?*AcceptCancellation,
        _: *xev.Loop,
        completion: *xev.Completion,
        result: xev.AcceptError!xev.TCP,
    ) xev.CallbackAction {
        const probe = context.?;
        probe.accept_calls += 1;
        probe.cleared_on_error = completion.op.accept.internal_accept_socket == null;
        const socket = result catch |err| {
            probe.accept_result = err;
            return .disarm;
        };
        tcp.close_socket(xev.tcp_fd(socket));
        probe.accept_result = {};
        return .disarm;
    }

    fn canceled(
        context: ?*AcceptCancellation,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.CancelError!void,
    ) xev.CallbackAction {
        context.?.cancel_calls += 1;
        context.?.cancel_result = result;
        return .disarm;
    }
};

test "iocp-retire: submitted AcceptEx cancellation clears and closes the internal socket" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var server = try tcp.init_server("127.0.0.1", 0, unexpected_accept, null);
    defer tcp.deinit_server(&server);
    const listener = xev.tcp_fd(server.listener);
    defer tcp.close_socket(listener);

    // Leave the listener open so only the cancellation can retire the pending socket.
    var probe = AcceptCancellation{};
    const target = &server.accept_completion;
    const cancel = &server.accept_cancel_completion;
    const backend = event_loop.get_xev_loop();
    server.listener.accept(
        backend,
        target,
        AcceptCancellation,
        &probe,
        AcceptCancellation.accepted,
    );
    try xev.submit(backend);
    const submitted = target.flags.state;
    const internal = target.op.accept.internal_accept_socket;
    const live = accept_socket_open(internal);
    loop.cancel(backend, target, cancel, AcceptCancellation, &probe, AcceptCancellation.canceled);
    try loop.run(&event_loop);

    try std.testing.expectEqual(.active, submitted);
    try std.testing.expectEqual(1, probe.accept_calls);
    try std.testing.expectEqual(1, probe.cancel_calls);
    try std.testing.expectError(error.Canceled, probe.accept_result);
    try probe.cancel_result;
    try std.testing.expect(try live);
    try std.testing.expect(probe.cleared_on_error);
    try std.testing.expect(target.op.accept.internal_accept_socket == null);
    try std.testing.expect(!try accept_socket_open(internal));
    try std.testing.expect(try socket_open(listener));
    try std.testing.expectEqual(.dead, target.state());
    try std.testing.expectEqual(.dead, cancel.state());
}

fn connect_peer(port: u16) !xev.TCP {
    const address = sockaddr.in{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };
    const socket = try xev.TCP.init(try std.Io.net.IpAddress.parse("127.0.0.1", port));
    const fd = xev.tcp_fd(socket);
    errdefer tcp.close_socket(fd);
    if (connect(@intFromPtr(fd), @ptrCast(&address), @sizeOf(sockaddr.in)) != 0) return error.ConnectFailed;
    return socket;
}

const AcceptedPair = struct {
    completion: *const xev.Completion,
    handles: [2]xev.SocketFd = undefined,
    count: usize = 0,
    uncleared: bool = false,
};

fn retain_accepted(socket: xev.TCP, context: ?*anyopaque) void {
    const pair: *AcceptedPair = @ptrCast(@alignCast(context.?));
    std.debug.assert(pair.count < pair.handles.len);
    if (pair.completion.op.accept.internal_accept_socket != null) pair.uncleared = true;
    pair.handles[pair.count] = xev.tcp_fd(socket);
    pair.count += 1;
}

fn await_pair(event_loop: *loop.Loop, pair: *const AcceptedPair) !void {
    try xev.submit(event_loop.get_xev_loop());
    for (0..1024) |_| {
        // Re-arm only happens after dispatch, so each IOCP batch transfers at most one.
        const index = pair.count;
        const expected = pair.completion.op.accept.internal_accept_socket orelse
            return error.MissingAcceptSocket;
        try event_loop.xev_loop.run(.no_wait);
        if (pair.count != index) {
            try std.testing.expectEqual(index + 1, pair.count);
            try std.testing.expectEqual(expected, pair.handles[index]);
            const next = pair.completion.op.accept.internal_accept_socket orelse
                return error.MissingAcceptSocket;
            try std.testing.expect(next != expected);
        }
        if (pair.count == pair.handles.len) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.AcceptTimeout;
}

test "iocp-retire: rearm accepts a second peer while the first socket stays live" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    // XEV-001 must transfer the first socket before reusing the completion.
    var server: tcp.TcpServer = undefined;
    var pair = AcceptedPair{ .completion = &server.accept_completion };
    defer for (pair.handles[0..pair.count]) |fd| tcp.close_socket(fd);
    server = try tcp.init_server("127.0.0.1", 0, retain_accepted, &pair);
    defer tcp.deinit_server(&server);
    errdefer if (!server.closing) tcp.close_socket(xev.tcp_fd(server.listener));
    const port = try tcp.listener_port(&server);
    const first = try connect_peer(port);
    defer tcp.close_socket(xev.tcp_fd(first));
    const second = try connect_peer(port);
    defer tcp.close_socket(xev.tcp_fd(second));

    tcp.accept_start(&server, &event_loop);
    const received = await_pair(&event_loop, &pair);
    tcp.close_server(&server, &event_loop);
    try loop.run(&event_loop);
    try received;
    try std.testing.expect(server.is_drained());
    try std.testing.expect(!pair.uncleared);
    try std.testing.expect(pair.completion.op.accept.internal_accept_socket == null);
    try std.testing.expect(pair.handles[0] != pair.handles[1]);
    for (pair.handles) |fd| {
        try std.testing.expect(try socket_open(fd));
        var connection = tcp.TcpConnection{ .socket = xev.TCP.initFd(fd) };
        connection.capture_peer();
        try std.testing.expectEqualStrings("127.0.0.1", connection.peer_ip());
    }
}

const SlotPool = support.pool.freelist_pool(tcp.TcpConnection, 1);

/// Record ownership at the exact point where the pool may reuse the slot.
const Release = struct {
    pool: *SlotPool,
    reuse: bool,
    reused: ?*tcp.TcpConnection = null,
    count: usize = 0,
    retired: bool = false,

    fn record(context: *anyopaque, conn: *tcp.TcpConnection) void {
        const release: *Release = @ptrCast(@alignCast(context));
        release.count += 1;
        release.retired = conn.on_close_cb == null and conn.pool_ptr == null and
            conn.close_complete and !conn.read_active and !conn.is_writing and
            !conn.read_cancel_active and !conn.write_cancel_active and
            conn.read_completion.state() == .dead and conn.write_completion.state() == .dead and
            conn.read_cancel_completion.state() == .dead and conn.write_cancel_completion.state() == .dead;
        if (!release.retired) return;
        release.retired = release.pool.release(conn);
        if (!release.retired or !release.reuse) return;

        // A stale callback must not clear the next owner's partial request.
        const next = release.pool.acquire() orelse return;
        release.reused = next;
        next.closing = false;
        next.close_complete = false;
        next.request_len = 1;
        next.pool_ptr = context;
        next.on_close_cb = record;
    }
};

const CloseCase = enum { active_read, queued_write, queued_read_write };

fn check_connection(operation: CloseCase) !void {
    var slots: [1]tcp.TcpConnection = undefined;
    var indices: [1]usize = undefined;
    var pool = try SlotPool.from_slices(&slots, &indices);
    defer pool.deinit();
    const conn = pool.acquire() orelse return error.MissingSlot;
    var release = Release{ .pool = &pool, .reuse = operation == .queued_read_write };
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var server = try tcp.init_server("127.0.0.1", 0, unexpected_accept, null);
    defer tcp.deinit_server(&server);
    defer tcp.close_socket(xev.tcp_fd(server.listener));

    // The listener backlog keeps the peer silent without a second watcher.
    const port = try tcp.listener_port(&server);
    const socket = try connect_peer(port);
    const fd = xev.tcp_fd(socket);
    var buffer = [_]u8{'x'};
    conn.* = .{
        .socket = socket,
        .loop = event_loop.get_xev_loop(),
        .pool_ptr = &release,
        .on_close_cb = Release.record,
        .write_queue = &buffer,
    };
    switch (operation) {
        .active_read => {
            tcp.read_start(conn, &event_loop);
            try xev.submit(conn.loop);
        },
        .queued_write, .queued_read_write => {
            if (operation == .queued_read_write) tcp.read_start(conn, &event_loop);
            conn.write_len = buffer.len;
            conn.arm_write();
        },
    }
    // Completion.state() collapses queued and submitted operations into .active.
    const read_before = conn.read_completion.flags.state;
    const write_before = conn.write_completion.flags.state;
    tcp.close_connection(conn);
    tcp.close_connection(conn);
    const pending = expect_pending(fd, conn.close_complete);
    const reading = conn.read_active and conn.read_cancel_active and
        conn.read_completion.flags.state == .active and
        conn.read_cancel_completion.op.cancel.c == &conn.read_completion and
        conn.read_completion.state() == .active and conn.read_cancel_completion.state() == .active;
    const writing = conn.is_writing and conn.write_cancel_active and
        conn.write_completion.flags.state == .active and
        conn.write_cancel_completion.op.cancel.c == &conn.write_completion and
        conn.write_completion.state() == .active and conn.write_cancel_completion.state() == .active;
    const armed = release.count == 0 and pool.count_active() == 1 and switch (operation) {
        .active_read => reading,
        .queued_write => writing,
        .queued_read_write => reading and writing,
    };
    try loop.run(&event_loop);
    try pending;
    switch (operation) {
        .active_read => try std.testing.expectEqual(.active, read_before),
        .queued_write => try std.testing.expectEqual(.dead, read_before),
        .queued_read_write => try std.testing.expectEqual(.adding, read_before),
    }
    switch (operation) {
        .active_read => try std.testing.expectEqual(.dead, write_before),
        .queued_write, .queued_read_write => try std.testing.expectEqual(.adding, write_before),
    }
    try std.testing.expect(armed);
    try std.testing.expectEqual(0, event_loop.xev_loop.active);
    try std.testing.expect(event_loop.xev_loop.cancellations.empty());
    try std.testing.expect(!try socket_open(fd));
    try std.testing.expect(release.retired);
    try std.testing.expectEqual(@as(usize, 1), release.count);
    tcp.release_closed_connection(conn);
    try std.testing.expectEqual(@as(usize, 1), release.count);
    if (operation == .queued_read_write) {
        try std.testing.expect(release.reused == conn);
        try std.testing.expectEqual(@as(usize, 1), conn.request_len);
        try std.testing.expect(pool.release(conn));
    }
    try std.testing.expectEqual(@as(usize, 0), pool.count_active());
}

test "iocp-retire: active TCP read" {
    try check_connection(.active_read);
}

test "iocp-retire: queued TCP write" {
    try check_connection(.queued_write);
}

test "iocp-retire: queued read and write retire before the same slot is reused" {
    try check_connection(.queued_read_write);
}

/// The callback can synchronously return the slot to a new owner.
const Reuse = struct {
    event_loop: *loop.Loop,
    server: *tcp.TcpServer,
    conn: tcp.TcpConnection = .{ .socket = undefined },
    releases: usize = 0,

    fn accepted(socket: xev.TCP, context: ?*anyopaque) void {
        const state: *Reuse = @ptrCast(@alignCast(context.?));
        state.conn.socket = socket;
        state.conn.pool_ptr = state;
        state.conn.on_close_cb = released;
        tcp.read_start(&state.conn, state.event_loop);
        tcp.close_server(state.server, state.event_loop);
    }

    fn released(context: *anyopaque, conn: *tcp.TcpConnection) void {
        const state: *Reuse = @ptrCast(@alignCast(context));
        state.releases += 1;
        // A second release would consume the new owner's callback.
        conn.pool_ptr = context;
        conn.on_close_cb = released;
    }
};

test "iocp-retire: closing inside accept disarms the listener and EOF releases once" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var server: tcp.TcpServer = undefined;
    var state = Reuse{ .event_loop = &event_loop, .server = &server };
    server = try tcp.init_server("127.0.0.1", 0, Reuse.accepted, &state);
    defer tcp.deinit_server(&server);
    var transferred = false;
    errdefer if (!transferred) tcp.close_socket(xev.tcp_fd(server.listener));
    const port = try tcp.listener_port(&server);
    const socket = try connect_peer(port);
    const fd = xev.tcp_fd(socket);
    defer tcp.close_socket(fd);
    if (shutdown(@intFromPtr(fd), 1) != 0) return error.ShutdownFailed;
    tcp.accept_start(&server, &event_loop);
    transferred = true;
    try loop.run(&event_loop);
    try std.testing.expect(server.close_complete);
    try std.testing.expect(server.accept_completion.state() == .dead);
    try std.testing.expectEqual(@as(usize, 1), state.releases);
}

extern "ws2_32" fn shutdown(socket: usize, how: c_int) callconv(.winapi) c_int;

const WebSocket = support.ws_socket.WebSocket;

extern "ws2_32" fn accept(socket: usize, address: ?*sockaddr, length: ?*c_int) callconv(.winapi) usize;
extern "ws2_32" fn send(socket: usize, bytes: [*]const u8, length: c_int, flags: c_int) callconv(.winapi) c_int;

/// Record when a synchronous pool handoff occurs relative to the user handler.
const InlineClose = struct {
    returned: bool = false,
    released_after_handler: bool = false,
    releases: usize = 0,

    fn message(ws: *WebSocket, data: []const u8, opcode: support.public_api.Opcode) void {
        std.debug.assert(opcode == .text and std.mem.eql(u8, data, "x"));
        terminate(ws);
    }

    fn terminate(ws: *WebSocket) void {
        const state: *InlineClose = @ptrCast(@alignCast(ws.conn.pool_ptr.?));
        ws.terminate();
        state.returned = true;
    }

    fn released(context: *anyopaque, conn: *tcp.TcpConnection) void {
        const state: *InlineClose = @ptrCast(@alignCast(context));
        state.releases += 1;
        if (state.releases == 1) state.released_after_handler = state.returned;
        // Publish a new owner's callback and partial message immediately.
        conn.pool_ptr = context;
        conn.on_close_cb = released;
        conn.ws.message_len = 1;
    }
};

const Operation = enum { read, write };

fn check_inline_close(operation: Operation) !void {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var server = try tcp.init_server("127.0.0.1", 0, unexpected_accept, null);
    defer tcp.deinit_server(&server);
    const listener = xev.tcp_fd(server.listener);
    defer tcp.close_socket(listener);
    const port = try tcp.listener_port(&server);
    const client = try connect_peer(port);
    const peer = xev.tcp_fd(client);
    defer tcp.close_socket(peer);

    // A synchronous accept isolates the data callbacks from listener shutdown.
    const accepted = accept(@intFromPtr(listener), null, null);
    if (accepted == std.math.maxInt(usize)) return error.AcceptFailed;
    const fd: xev.SocketFd = @ptrFromInt(accepted);
    var state = InlineClose{};
    var ring: [8]u8 = @splat('x');
    var conn = tcp.TcpConnection{
        .socket = xev.TCP.initFd(fd),
        .loop = event_loop.get_xev_loop(),
        .io = std.testing.io,
        .protocol_state = .websocket,
        .pool_ptr = &state,
        .on_close_cb = InlineClose.released,
        .write_queue = &ring,
    };
    defer if (!conn.close_complete) tcp.close_socket(fd);
    conn.ws = .{ .conn = &conn, .initialized = true };
    switch (operation) {
        .read => {
            conn.ws.behavior.message = InlineClose.message;
            conn.ws.z_conn = try .init(&conn.ws.tx_nodes, .{
                .role = .server,
                .max_frame_len = 64,
                .max_message_len = 64,
            });
            const frame = [_]u8{ 0x81, 0x81, 1, 2, 3, 4, 'x' ^ 1 };
            if (send(@intFromPtr(peer), &frame, frame.len, 0) != frame.len) return error.SendFailed;
            if (shutdown(@intFromPtr(peer), 1) != 0) return error.ShutdownFailed;
            tcp.read_start(&conn, &event_loop);
        },
        .write => {
            conn.ws.behavior.drain = InlineClose.terminate;
            conn.was_backpressured = true;
            conn.write_len = ring.len;
            conn.arm_write();
        },
    }
    try loop.run(&event_loop);
    try std.testing.expect(state.returned);
    try std.testing.expect(state.released_after_handler);
    try std.testing.expectEqual(@as(usize, 1), state.releases);
    try std.testing.expectEqual(@as(usize, 1), conn.ws.message_len);
    try std.testing.expect(!try socket_open(fd));
}

test "iocp-retire: inline close on successful read defers slot reuse" {
    try check_inline_close(.read);
}

test "iocp-retire: inline close on successful write defers slot reuse" {
    try check_inline_close(.write);
}
