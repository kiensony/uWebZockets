//! Runtime backend selection and the allocation-free HTTP/1.1 framing writer.

const std = @import("std");
const unsupported = @import("../skip.zig").unsupported;
const support = @import("test_support");
const status = support.status;
const core_loop = support.loop;
const xev = @import("xev");
const tcp = support.tcp;

test "xev: detect selects an available backend" {
    const previous = xev.backend();
    try xev.detect();
    try std.testing.expect(@tagName(xev.backend()).len != 0);
    // The first loop fixes libxev's process-global backend; probing detection
    // must not leave later loops on a backend the established one cannot use.
    if (xev.backend() != previous) try std.testing.expect(xev.prefer(previous));
}

test "xev: ring retry policy bounds transient io_uring resource failures" {
    if (comptime !@hasField(xev.Backend, "io_uring"))
        return unsupported("ring retry policy requires io_uring");

    const backend = xev.Backend.io_uring;
    try std.testing.expectEqual(
        core_loop.RingRetryDecision.retry,
        core_loop.ring_retry_decision(0, error.SystemResources, backend),
    );
    try std.testing.expectEqual(
        core_loop.RingRetryDecision.retry,
        core_loop.ring_retry_decision(core_loop.ring_init_attempts - 2, error.SystemResources, backend),
    );
    // The last attempt index gives up instead of starting another retry.
    try std.testing.expectEqual(
        core_loop.RingRetryDecision.give_up,
        core_loop.ring_retry_decision(core_loop.ring_init_attempts - 1, error.SystemResources, backend),
    );
    try std.testing.expectEqual(
        core_loop.RingRetryDecision.give_up,
        core_loop.ring_retry_decision(core_loop.ring_init_attempts, error.SystemResources, backend),
    );
    // Only the transient resource error retries; every other error is terminal.
    try std.testing.expectEqual(
        core_loop.RingRetryDecision.give_up,
        core_loop.ring_retry_decision(0, error.AccessDenied, backend),
    );
}

test "xev: ring retry policy never retries a non-io_uring backend" {
    if (comptime !@hasField(xev.Backend, "io_uring"))
        return unsupported("ring retry comparison requires io_uring");
    if (comptime !@hasField(xev.Backend, "epoll"))
        return unsupported("ring retry comparison requires epoll");

    try std.testing.expectEqual(
        core_loop.RingRetryDecision.give_up,
        core_loop.ring_retry_decision(0, error.SystemResources, .epoll),
    );
}

test "status: format_http1_framing does not reserve the worst-case digit count" {
    // A 78-byte reason phrase plus a one-digit length fits the 128-byte
    // response framing buffer, so the bound must count actual digits.
    const long_status = "200 " ++ @import("test_support").repeat_fixture("x", 74);
    var buffer: [128]u8 = undefined;
    const head = try status.format_http1_framing(&buffer, long_status, 5);
    try std.testing.expectEqual(@as(usize, 108), head.len);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\r\nContent-Length: 5\r\n",
        head,
    );
}

test "status: format_http1_framing writes the largest length" {
    var buffer: [128]u8 = undefined;
    const head = try status.format_http1_framing(&buffer, "200 OK", std.math.maxInt(u64));
    try std.testing.expectEqualStrings(
        "HTTP/1.1 200 OK\r\nContent-Length: 18446744073709551615\r\n",
        head,
    );
}

/// Callback state for the backend consistency test's timer and wake cycle.
const BackendCycle = struct {
    ticks: usize = 0,
    woke: bool = false,

    fn on_timer(
        userdata: ?*BackendCycle,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        result catch return .disarm;
        userdata.?.ticks += 1;
        return .disarm;
    }

    fn on_wake(
        userdata: ?*BackendCycle,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Async.WaitError!void,
    ) xev.CallbackAction {
        result catch return .disarm;
        userdata.?.woke = true;
        return .disarm;
    }
};

test "xev: every loop in one process uses the same backend" {
    if (comptime !xev.dynamic) return unsupported("backend selection requires dynamic libxev");

    var loops: [4]core_loop.Loop = undefined;
    var loop_count: usize = 0;
    defer {
        for (loops[0..loop_count]) |*l| core_loop.deinit(l);
    }

    loops[0] = try core_loop.init();
    loop_count = 1;
    const selected = xev.backend();

    // libxev dispatches every operation through its process-global backend.
    // Re-running detection after the first loop must not make the next init
    // build a loop for a different backend.
    if (comptime @hasField(xev.Backend, "epoll") and @hasField(xev.Backend, "io_uring")) {
        if (selected == .io_uring) {
            try std.testing.expect(xev.prefer(.epoll));
            if (core_loop.init()) |extra_value| {
                var extra = extra_value;
                core_loop.deinit(&extra);
                return error.MixedBackendLoop;
            } else |err| {
                try std.testing.expectEqual(error.BackendChanged, err);
            }
            try std.testing.expect(xev.prefer(selected));
        }
    }

    while (loop_count < loops.len) : (loop_count += 1) {
        loops[loop_count] = try core_loop.init();
        try std.testing.expectEqual(selected, xev.backend());
    }

    var timer = try xev.Timer.init();
    defer timer.deinit();
    var notifier = try xev.Async.init();
    defer notifier.deinit();

    var cycle = BackendCycle{};
    var timer_completion: xev.Completion = .{};
    var wake_completion: xev.Completion = .{};
    const event_loop = loops[0].get_xev_loop();
    timer.run(event_loop, &timer_completion, 0, BackendCycle, &cycle, BackendCycle.on_timer);
    notifier.wait(event_loop, &wake_completion, BackendCycle, &cycle, BackendCycle.on_wake);
    try notifier.notify();
    try core_loop.run(&loops[0]);
    try std.testing.expectEqual(@as(usize, 1), cycle.ticks);
    try std.testing.expect(cycle.woke);
}

const EpollCase = enum {
    accept,
    ready_accept,
    read,
    ready_read,
    ready_write,
    retire,
    linger,
    watch,
    client_connect,
    client_io,
};

fn check_epoll_cancel(scenario: EpollCase) !void {
    if (comptime !xev.dynamic or !@hasField(xev.Backend, "epoll"))
        return unsupported("epoll cancellation requires dynamic libxev on Linux");

    // Only raw loops can exercise a different backend. Retire every watcher
    // before restoring the process-wide selection, including on failure.
    const previous = xev.backend();
    try std.testing.expect(xev.prefer(.epoll));
    const result = run_epoll_case(scenario);
    if (previous != .epoll) try std.testing.expect(xev.prefer(previous));
    try result;
}

fn run_epoll_case(scenario: EpollCase) !void {
    // A linger worker can still read the completion to wake the loop after
    // publishing its result. Keep each generation alive until the join.
    var retirements: [8]?Retirement = @splat(null);
    defer {
        for (&retirements) |*entry| {
            if (entry.*) |*trace| trace.pool.deinit();
        }
    }
    var pool = xev.ThreadPool.init(.{ .max_threads = 1 });
    var loop = core_loop.Loop{
        .xev_loop = try xev.Loop.init(.{ .entries = 256, .thread_pool = &pool }),
    };
    defer loop.xev_loop.deinit();
    defer {
        xev.shutdown_workers(&pool);
        pool.deinit();
    }
    const before = try count_fds();
    var port: u16 = 0;
    for (&retirements, 0..) |*entry, generation| {
        const arm = generation % 2 == 0;
        switch (scenario) {
            .accept, .ready_accept => port = try close_listener(&loop, port, arm, scenario == .ready_accept),
            .read, .ready_read, .ready_write => try close_io(&loop, arm, scenario),
            .retire, .linger => {
                entry.* = .{ .pool = try Retirement.Pool.init() };
                try check_slot_retirement(&loop.xev_loop, &entry.*.?, scenario == .linger, arm);
            },
            .watch => try close_watch(&loop.xev_loop),
            .client_connect, .client_io => try close_client(&loop.xev_loop, scenario == .client_io),
        }
    }
    try std.testing.expectEqual(before, try count_fds());

    // This pool starts empty. A normal TCP close must never let a worker
    // access a completion after the loop returns its slot to the caller.
    const worker_started = pool.threads.load(.acquire) != null;
    switch (scenario) {
        .accept, .ready_accept, .client_connect, .client_io, .retire => try std.testing.expect(!worker_started),
        .linger => try std.testing.expect(worker_started),
        else => {},
    }
}

fn count_fds() !usize {
    const io = std.testing.io;
    var dir = try std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |_| count += 1;
    return count;
}

const AcceptProbe = struct {
    loop: *core_loop.Loop,
    count: usize = 0,

    fn accepted(socket: xev.TCP, userdata: ?*anyopaque) void {
        const self: *AcceptProbe = @ptrCast(@alignCast(userdata.?));
        self.count += 1;
        tcp.close_socket(xev.tcp_fd(socket));
    }

    fn stop(
        server: ?*tcp.TcpServer,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        result catch @panic("accept cancellation timer failed");
        const self: *AcceptProbe = @ptrCast(@alignCast(server.?.user_data.?));
        tcp.close_server(server.?, self.loop);
        return .disarm;
    }
};

fn close_listener(loop: *core_loop.Loop, port: u16, arm: bool, ready: bool) !u16 {
    var probe = AcceptProbe{ .loop = loop };
    var server = try tcp.init_server("127.0.0.1", port, AcceptProbe.accepted, &probe);
    defer tcp.deinit_server(&server);
    const bound = try tcp.listener_port(&server);
    tcp.accept_start(&server, loop);
    if (arm or ready) try loop.xev_loop.run(.no_wait);
    // A kernel close completion may arrive before a queued accept retires.
    server.close_complete = true;
    const finished_early = server.is_drained();
    server.close_complete = false;
    try std.testing.expect(!finished_early);
    if (ready) {
        server.finish_accepted = true;
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", bound);
        const client = try address.connect(std.testing.io, .{ .mode = .stream });
        defer client.close(std.testing.io);
        var bytes: [1]u8 = undefined;
        var writer = client.writer(std.testing.io, &bytes);
        try writer.interface.writeAll("x");
        try writer.interface.flush();
        var timer = try xev.Timer.init();
        defer timer.deinit();
        var tick: xev.Completion = .{};
        timer.run(&loop.xev_loop, &tick, 0, tcp.TcpServer, &server, AcceptProbe.stop);
        try loop.xev_loop.run(.no_wait);
        try std.testing.expect(server.closing);
    } else {
        tcp.close_server(&server, loop);
    }
    try core_loop.run(loop);
    try std.testing.expectEqual(@as(usize, @intFromBool(ready)), probe.count);
    try std.testing.expect(server.is_drained());
    try std.testing.expect(server.close_complete);
    try std.testing.expectEqual(.dead, server.accept_completion.state());
    try std.testing.expectEqual(.dead, server.accept_cancel_completion.state());
    return bound;
}

fn cancel_ready_io(
    conn: ?*tcp.TcpConnection,
    _: *xev.Loop,
    _: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    result catch @panic("I/O cancellation timer failed");
    tcp.close_connection(conn.?);
    return .disarm;
}

fn close_io(loop: *core_loop.Loop, arm: bool, scenario: EpollCase) !void {
    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0)
        return error.SocketPairFailed;
    defer tcp.close_socket(pair[1]);
    var conn = tcp.TcpConnection{ .socket = xev.TCP.initFd(pair[0]) };
    tcp.read_start(&conn, loop);
    if (arm or scenario != .read) try loop.xev_loop.run(.no_wait);
    var data = [_]u8{'x'};
    var timer = try xev.Timer.init();
    defer timer.deinit();
    var tick: xev.Completion = .{};
    if (scenario != .read) {
        // epoll fires timers before dispatching ready descriptors. Close queues
        // a cancel for the next tick while the ready operation can still run.
        if (scenario == .ready_write) {
            conn.write_queue = &data;
            conn.set_write_len(data.len);
            conn.arm_write();
        } else {
            try std.testing.expectEqual(1, std.c.write(pair[1], "x", 1));
        }
        timer.run(&loop.xev_loop, &tick, 0, tcp.TcpConnection, &conn, cancel_ready_io);
        try loop.xev_loop.run(.no_wait);
        try std.testing.expect(conn.closing);
    } else {
        tcp.close_connection(&conn);
    }
    try core_loop.run(loop);
    try std.testing.expect(conn.close_complete);
    try std.testing.expect(!conn.read_active);
    try std.testing.expect(!conn.read_cancel_active);
    try std.testing.expect(!conn.is_writing);
    try std.testing.expect(!conn.write_cancel_active);
    var response: [1]u8 = undefined;
    if (scenario == .ready_write) {
        try std.testing.expectEqual(1, std.c.recv(pair[1], &response, 1, std.posix.MSG.DONTWAIT));
        try std.testing.expectEqualSlices(u8, &data, &response);
    }
    try std.testing.expectEqual(0, std.c.recv(pair[1], &response, 1, std.posix.MSG.DONTWAIT));
}

test "xev: epoll cancel releases the listener for immediate rebind" {
    try check_epoll_cancel(.accept);
}

test "xev: epoll cancel closes queued and active reads" {
    try check_epoll_cancel(.read);
}

test "xev: epoll cancel tolerates a ready read in the closing tick" {
    try check_epoll_cancel(.ready_read);
}

test "xev: epoll cancel retires a ready write in the closing tick" {
    try check_epoll_cancel(.ready_write);
}

test "xev: epoll cancel delivers an accept that won the closing tick" {
    try check_epoll_cancel(.ready_accept);
}

const Retirement = struct {
    const Pool = support.pool.freelist_pool(tcp.TcpConnection, 1);

    pool: Pool,
    releases: usize = 0,
    reusable: ?bool = null,

    fn release(userdata: *anyopaque, conn: *tcp.TcpConnection) void {
        const self: *Retirement = @ptrCast(@alignCast(userdata));
        if (!conn.close_complete or !self.pool.release(conn)) @panic("premature or duplicate release");
        self.releases += 1;
    }

    fn probe(
        userdata: ?*Retirement,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        result catch @panic("retirement timer failed");
        const self = userdata.?;
        const slot = self.pool.acquire();
        self.reusable = slot != null;
        if (slot) |conn| {
            if (!self.pool.release(conn)) @panic("probe lost its slot");
        }
        return .disarm;
    }
};

fn check_slot_retirement(loop: *xev.Loop, trace: *Retirement, blocking: bool, abortive: bool) !void {
    const linux = std.os.linux;
    var timer = try xev.Timer.init();
    defer timer.deinit();
    var tick: xev.Completion = .{};
    const socket = try xev.TCP.init(try std.Io.net.IpAddress.parse("127.0.0.1", 0));
    const fd = xev.tcp_fd(socket);
    if (blocking or abortive) {
        const linger = linux.linger{ .onoff = 1, .linger = @intFromBool(blocking) };
        const bytes = std.mem.asBytes(&linger);
        if (linux.errno(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.LINGER, bytes, bytes.len)) != .SUCCESS) {
            tcp.close_socket(fd);
            return error.SetLingerFailed;
        }
    }
    const conn = trace.pool.acquire().?;
    conn.* = .{ .loop = loop, .socket = socket, .pool_ptr = trace, .on_close_cb = Retirement.release };
    tcp.close_connection(conn);
    const deferred = trace.pool.count_active() == 1 and std.c.fcntl(fd, std.posix.F.GETFD) >= 0;
    // The pinned backend runs timers after submissions, before polling new
    // accepts or collecting thread-pool completions. No wall-clock race.
    timer.run(loop, &tick, 0, Retirement, trace, Retirement.probe);
    try loop.run(.until_done);
    try std.testing.expect(deferred);
    try std.testing.expectEqual(@as(usize, 1), trace.releases);
    try std.testing.expectEqual(@as(?bool, !blocking), trace.reusable);
    try std.testing.expect(std.c.fcntl(fd, std.posix.F.GETFD) < 0);
}

test "xev: epoll TCP close retires the slot before the next accept poll" {
    try check_epoll_cancel(.retire);
}

test "xev: epoll TCP close keeps positive SO_LINGER on the thread pool" {
    try check_epoll_cancel(.linger);
}

const Watcher = support.file_watch.Watcher;

fn stop_watch(
    watcher: ?*Watcher,
    loop: *xev.Loop,
    _: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    result catch @panic("watch cancellation timer failed");
    watcher.?.stop(loop);
    return .disarm;
}

fn close_watch(loop: *xev.Loop) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&storage, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var watch = Watcher{};
    try watch.start(std.testing.io, loop, &.{path});
    defer watch.deinit();
    try loop.run(.no_wait);
    const file = try tmp.dir.createFile(std.testing.io, "ready.zig", .{});
    file.close(std.testing.io);
    var timer = try xev.Timer.init();
    defer timer.deinit();
    var tick: xev.Completion = .{};
    timer.run(loop, &tick, 0, Watcher, &watch, stop_watch);
    try loop.run(.until_done);
    try std.testing.expect(watch.is_drained());
}

test "xev: epoll cancel retires a ready file watch in the closing tick" {
    try check_epoll_cancel(.watch);
}

const ClientConnection = support.client.ClientConnection;
const ClientProbe = struct {
    canceled: usize = 0,
    released: usize = 0,

    fn stop(
        connection: ?*ClientConnection,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        result catch @panic("client cancellation timer failed");
        connection.?.cancel();
        return .disarm;
    }

    fn complete(context: *anyopaque, outcome: support.client.FetchOutcome) void {
        const self: *ClientProbe = @ptrCast(@alignCast(context));
        if (outcome == .failure and outcome.failure.kind == .closed) self.canceled += 1;
    }

    fn release(context: *anyopaque, _: *ClientConnection) void {
        const self: *ClientProbe = @ptrCast(@alignCast(context));
        self.released += 1;
    }
};

fn close_client(loop: *xev.Loop, connected: bool) !void {
    const io = std.testing.io;
    const address = std.Io.net.IpAddress{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var conn = ClientConnection{ .timer = try xev.Timer.init() };
    defer conn.timer.deinit();
    var probe = ClientProbe{};
    try conn.start(.{
        .loop = loop,
        .io = io,
        .request = .{ .host = "127.0.0.1" },
        .options = .{ .port = listener.socket.address.getPort() },
        .ssl_ctx = null,
        .context = &probe,
        .callback = ClientProbe.complete,
        .release_callback = ClientProbe.release,
        .release_context = &probe,
        .slot_index = 0,
    });
    var peer: ?std.Io.net.Stream = null;
    defer if (peer) |stream| stream.close(io);
    if (connected) {
        // Let connect finish, then make the client read and write ready in
        // the same batch as the cancellation timer.
        while (conn.connect_active) try loop.run(.no_wait);
        peer = try listener.accept(io);
        var bytes: [1]u8 = undefined;
        var writer = peer.?.writer(io, &bytes);
        try writer.interface.writeAll("x");
        try writer.interface.flush();
        try std.testing.expect(conn.read_active and conn.write_active);
    }
    var timer = try xev.Timer.init();
    defer timer.deinit();
    var tick: xev.Completion = .{};
    timer.run(loop, &tick, 0, ClientConnection, &conn, ClientProbe.stop);
    try loop.run(.until_done);
    try std.testing.expectEqual(1, probe.canceled);
    try std.testing.expectEqual(1, probe.released);
    try std.testing.expect(!conn.is_active());
}

test "xev: epoll cancel retires a ready connect in the closing tick" {
    try check_epoll_cancel(.client_connect);
}

test "xev: epoll cancel retires ready client reads and writes in the closing tick" {
    try check_epoll_cancel(.client_io);
}
