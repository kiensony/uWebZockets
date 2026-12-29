//! Mixed loopback cancellation with immediate reuse of one server slot.

const std = @import("std");
const builtin = @import("builtin");
const xev = @import("xev");
const support = @import("test_support");
const core_loop = support.loop;
const tcp = support.tcp;
const Client = support.client.ClientConnection;
const Pool = support.pool.freelist_pool(tcp.TcpConnection, 1);
const testing = std.testing;
const init_test_loop = @import("runtime_backend.zig").init_loop;

const Phase = enum { queued, submitted, accept_callback, connected };
const phases = [_]Phase{ .queued, .submitted, .accept_callback, .connected };

fn soak_duration() !i64 {
    const value = testing.environ.getAlloc(testing.allocator, "UWZ_SOAK_SECONDS") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return 0,
        else => return err,
    };
    defer testing.allocator.free(value);
    const seconds = try std.fmt.parseUnsigned(u32, value, 10);
    if (seconds == 0 or seconds > 86_400) return error.InvalidSoakDuration;
    return seconds;
}

// epoll drains its submission queue at the start of a tick. The other
// backends expose a flush that never dispatches a completion callback.
fn submit_pending(loop: *xev.Loop) !void {
    if (xev.cancel_abandons_target()) return loop.run(.no_wait);
    try xev.submit(loop);
}

/// Completion.state() treats queued and submitted work as equally active.
/// Inspect a silent listener so readiness cannot race this observation.
fn queued(loop: *xev.Loop, completion: *xev.Completion) bool {
    if (comptime !xev.dynamic) return completion.flags.state == .adding;
    if (xev.backend() == .epoll) return completion.value.epoll.flags.state == .adding;
    const sq = &loop.backend.io_uring.ring.sq;
    return sq.sqe_head != sq.sqe_tail;
}

fn unexpected_peer(socket: xev.TCP, _: ?*anyopaque) void {
    tcp.close_socket(xev.tcp_fd(socket));
    @panic("unexpected peer on an isolated listener");
}

test "event loop: completion matrix: a silent accept crosses submit before cancellation" {
    var loop = try init_test_loop();
    defer core_loop.deinit(&loop);
    var server = try tcp.init_server("127.0.0.1", 0, unexpected_peer, null);
    defer tcp.deinit_server(&server);
    tcp.accept_start(&server, &loop);
    const was_queued = queued(&loop.xev_loop, &server.accept_completion);
    try submit_pending(&loop.xev_loop);
    const submitted = server.accept_completion.state() == .active and
        !queued(&loop.xev_loop, &server.accept_completion);
    // kqueue workers use an intrusive queue anchored on the first tick.
    const anchored = if (comptime !xev.dynamic and builtin.os.tag != .windows)
        loop.xev_loop.flags.init
    else
        true;
    tcp.close_server(&server, &loop);
    tcp.close_server(&server, &loop);
    try core_loop.run(&loop);
    try testing.expect(was_queued and submitted);
    try testing.expect(anchored);
    try testing.expect(server.is_drained());
}

test "event loop: completion matrix: simultaneous cancellation storm retires every listener" {
    var loop = try init_test_loop();
    defer core_loop.deinit(&loop);
    const before = try fd_count();
    for (0..8) |round| {
        var listeners: [32]tcp.TcpServer = undefined;
        for (&listeners) |*listener| {
            listener.* = try tcp.init_server("127.0.0.1", 0, unexpected_peer, null);
            tcp.accept_start(listener, &loop);
        }
        if (round % 2 == 1) try submit_pending(&loop.xev_loop);
        for (&listeners) |*listener| {
            tcp.close_server(listener, &loop);
            tcp.close_server(listener, &loop);
        }
        try core_loop.run(&loop);
        for (&listeners) |*listener| {
            try testing.expect(listener.is_drained());
            try testing.expect(listener.close_complete);
            try testing.expectEqual(.dead, listener.accept_completion.state());
            try testing.expectEqual(.dead, listener.accept_cancel_completion.state());
            tcp.deinit_server(listener);
        }
        try testing.expectEqual(before, try fd_count());
    }
}

// The fork's single-wake notification can coexist with other sleepers. Ask
// the kernel to observe a queued waiter without waking it or moving its key.
fn wait_for_idle_worker(pool: *xev.ThreadPool) !void {
    const linux = std.os.linux;
    const word = &pool.idle_event.state.raw;
    const start = std.Io.Timestamp.now(testing.io, .awake);
    while (true) {
        const waiting = linux.futex(word, .{ .cmd = .REQUEUE, .private = true }, 0, .{ .val2 = 1 }, word, 0);
        if (linux.errno(waiting) != .SUCCESS) return error.WorkerProbeFailed;
        if (waiting == 1) return;
        if (start.durationTo(.now(testing.io, .awake)).toSeconds() >= 5) return error.WorkerDidNotSleep;
        std.atomic.spinLoopHint();
    }
}

fn finish_task(_: *xev.ThreadPool.Task) void {}

test "epoll worker: shutdown wakes a sleeper behind a coalesced notification" {
    if (builtin.os.tag != .linux) return @import("../skip.zig").unsupported("worker probe requires Linux futex queues");
    var pool = xev.ThreadPool.init(.{ .max_threads = 1 });
    var task = xev.ThreadPool.Task{ .callback = finish_task };
    pool.schedule(.from(&task));
    defer {
        // Release an otherwise stranded worker even if the regression fails.
        pool.shutdown();
        testing.io.futexWake(u32, &pool.idle_event.state.raw, std.math.maxInt(u32));
        pool.deinit();
    }
    try wait_for_idle_worker(&pool);
    // Reproduce the pinned Event.NOTIFIED state left by a concurrent notify
    // that wakes only one thread while this worker stays parked.
    const notified = 2;
    pool.idle_event.state.store(notified, .release);
    xev.shutdown_workers(&pool);
    const start = std.Io.Timestamp.now(testing.io, .awake);
    while (pool.join_event.state.load(.acquire) != notified) {
        if (start.durationTo(.now(testing.io, .awake)).toSeconds() >= 2) return error.WorkerStranded;
        std.atomic.spinLoopHint();
    }
}

/// The timer posts through the same async handle the owner retires after drain.
const Probe = struct {
    notifier: *xev.Async,
    reads: usize = 0,
    ticks: usize = 0,
    wakes: usize = 0,
    received: usize = 0,

    fn complete(
        context: ?*Probe,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.File,
        _: xev.ReadBuffer,
        result: xev.ReadError!usize,
    ) xev.CallbackAction {
        const probe = context.?;
        probe.reads += 1;
        probe.received = result catch @panic("positional read failed");
        return .disarm;
    }

    fn tick(
        context: ?*Probe,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        result catch @panic("timer failed");
        const probe = context.?;
        probe.ticks += 1;
        probe.notifier.notify() catch @panic("timer failed to wake loop");
        return .disarm;
    }

    fn wake(
        context: ?*Probe,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Async.WaitError!void,
    ) xev.CallbackAction {
        result catch @panic("async wait failed");
        context.?.wakes += 1;
        return .disarm;
    }
};

/// Windows synchronous file handles cannot issue overlapped positional reads.
fn overlapped_handle(file: std.Io.File) !std.Io.File.Handle {
    if (builtin.os.tag != .windows) return file.handle;
    const windows = std.os.windows;
    const ReopenFn = *const fn (windows.HANDLE, u32, u32, u32) callconv(.winapi) windows.HANDLE;
    const reopen = @extern(ReopenFn, .{ .name = "ReOpenFile", .library_name = "kernel32" });
    const generic_read = 0x80000000;
    const share_read_write_delete = 7;
    const flag_overlapped = 0x40000000;
    const handle = reopen(file.handle, generic_read, share_read_write_delete, flag_overlapped);
    if (handle == windows.INVALID_HANDLE_VALUE) return error.ReopenFailed;
    return handle;
}

test "event loop: completion matrix: first submit wakes a file reader and timer wakes async exactly once" {
    var loop = try init_test_loop();
    defer core_loop.deinit(&loop);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "probe", .{ .read = true });
    defer file.close(testing.io);
    try file.writePositionalAll(testing.io, "prefixDATA", 0);
    const handle = try overlapped_handle(file);
    defer if (builtin.os.tag == .windows) std.os.windows.CloseHandle(handle);
    const watcher = xev.File.initFd(handle);
    defer if (!xev.dynamic) watcher.deinit();
    var timer = try xev.Timer.init();
    defer timer.deinit();
    var notifier = try xev.Async.init();
    defer notifier.deinit();
    var probe = Probe{ .notifier = &notifier };
    var read: xev.Completion = .{};
    var tick: xev.Completion = .{};
    var wake: xev.Completion = .{};
    var bytes: [4]u8 = undefined;

    // No other ready operation can wake a blocked worker completion.
    watcher.pread(&loop.xev_loop, &read, .{ .slice = &bytes }, 6, Probe, &probe, Probe.complete);
    try xev.submit(&loop.xev_loop);
    try testing.expectEqual(0, probe.reads);
    try core_loop.run(&loop);
    try testing.expectEqual(bytes.len, probe.received);
    try testing.expectEqualStrings("DATA", &bytes);

    notifier.wait(&loop.xev_loop, &wake, Probe, &probe, Probe.wake);
    timer.run(&loop.xev_loop, &tick, 0, Probe, &probe, Probe.tick);
    try core_loop.run(&loop);
    try loop.xev_loop.run(.no_wait);
    try testing.expectEqual(1, probe.reads);
    try testing.expectEqual(1, probe.ticks);
    try testing.expectEqual(1, probe.wakes);
    try testing.expectEqual(.dead, read.state());
    try testing.expectEqual(.dead, tick.state());
    try testing.expectEqual(.dead, wake.state());
}

/// Each callback borrows this state until the loop has fully drained.
const Cycle = struct {
    loop: *core_loop.Loop,
    server: *tcp.TcpServer,
    client: *Client,
    slots: *Pool,
    phase: Phase,
    accepted: ?xev.TCP = null,
    payload: [1]u8 = .{'x'},
    accepts: usize = 0,
    outcomes: usize = 0,
    client_releases: usize = 0,
    server_releases: usize = 0,
    reused: ?*tcp.TcpConnection = null,

    fn complete(context: *anyopaque, outcome: support.client.FetchOutcome) void {
        const cycle: *Cycle = @ptrCast(@alignCast(context));
        if (outcome != .failure or outcome.failure.kind != .closed) @panic("unexpected client outcome");
        if (cycle.client_releases != 0) @panic("callback after release");
        cycle.outcomes += 1;
    }

    fn release_client(context: *anyopaque, client: *Client) void {
        const cycle: *Cycle = @ptrCast(@alignCast(context));
        if (cycle.outcomes != 1 or client != cycle.client or client.is_active() or
            !client.close_complete or client.connect_active or client.read_active or client.write_active or
            client.connect_cancel_active or client.read_cancel_active or client.write_cancel_active or
            client.timer_active or client.timer_cancel_active) @panic("client still owned by a completion");
        cycle.client_releases += 1;
    }

    fn release_server(context: *anyopaque, conn: *tcp.TcpConnection) void {
        const cycle: *Cycle = @ptrCast(@alignCast(context));
        if (!conn.close_complete or conn.read_active or conn.is_writing or
            conn.read_cancel_active or conn.write_cancel_active or
            conn.read_completion.state() != .dead or conn.write_completion.state() != .dead or
            conn.read_cancel_completion.state() != .dead or conn.write_cancel_completion.state() != .dead)
            @panic("server still owned by a completion");
        if (!cycle.slots.release(conn)) @panic("duplicate release");
        cycle.server_releases += 1;

        // Reacquire inside the release callback, before any siblings can run.
        const next = cycle.slots.acquire() orelse @panic("lost slot");
        if (next != conn) @panic("unexpected slot");
        cycle.reused = next;
        next.closing = false;
        next.close_complete = false;
        next.request_len = 1;
        next.pool_ptr = context;
        next.on_close_cb = release_server;
    }

    fn accept(socket: xev.TCP, context: ?*anyopaque) void {
        const cycle: *Cycle = @ptrCast(@alignCast(context.?));
        cycle.accepts += 1;
        if (cycle.accepts != 1) @panic("duplicate accept");
        cycle.accepted = socket;
        if (cycle.phase == .accept_callback) close(cycle);
    }

    fn close(cycle: *Cycle) void {
        cycle.client.cancel();
        cycle.client.cancel();
        tcp.close_server(cycle.server, cycle.loop);
        tcp.close_server(cycle.server, cycle.loop);
        const socket = cycle.accepted orelse return;
        const conn = cycle.slots.acquire() orelse @panic("slot was stranded");
        conn.* = .{
            .socket = socket,
            .pool_ptr = cycle,
            .on_close_cb = release_server,
            .write_queue = &cycle.payload,
        };
        tcp.read_start(conn, cycle.loop);
        conn.set_write_len(cycle.payload.len);
        conn.arm_write();
        tcp.close_connection(conn);
        tcp.close_connection(conn);
    }
};

fn check_cycle(loop: *core_loop.Loop, client: *Client, slots: *Pool, phase: Phase) !void {
    var server: tcp.TcpServer = undefined;
    var cycle = Cycle{ .loop = loop, .client = client, .slots = slots, .server = &server, .phase = phase };
    server = try tcp.init_server("127.0.0.1", 0, Cycle.accept, &cycle);
    defer tcp.deinit_server(&server);
    try client.start(.{
        .loop = &loop.xev_loop,
        .io = testing.io,
        .request = .{ .host = "127.0.0.1" },
        .options = .{ .port = try tcp.listener_port(&server) },
        .ssl_ctx = null,
        .context = &cycle,
        .callback = Cycle.complete,
        .release_callback = Cycle.release_client,
        .release_context = &cycle,
        .slot_index = 0,
    });
    tcp.accept_start(&server, loop);
    var connected = false;
    switch (phase) {
        .queued => Cycle.close(&cycle),
        .submitted => {
            try submit_pending(&loop.xev_loop);
            Cycle.close(&cycle);
        },
        .accept_callback => {},
        .connected => {
            // Accept and connect readiness can arrive on separate ticks.
            const start = std.Io.Timestamp.now(testing.io, .awake);
            while (client.is_active() and (cycle.accepted == null or !client.read_active)) {
                try loop.xev_loop.run(.no_wait);
                if (start.durationTo(.now(testing.io, .awake)).toSeconds() >= 10) break;
            }
            connected = cycle.accepted != null and client.read_active;
            Cycle.close(&cycle);
        },
    }
    try core_loop.run(loop);
    try loop.xev_loop.run(.no_wait);
    try testing.expect(server.is_drained());
    try testing.expectEqual(1, cycle.outcomes);
    try testing.expectEqual(1, cycle.client_releases);
    if (phase == .connected) try testing.expect(connected);
    if (phase == .accept_callback or phase == .connected) try testing.expectEqual(1, cycle.accepts);
    try testing.expectEqual(cycle.accepts, cycle.server_releases);
    if (cycle.reused) |next| {
        try testing.expect(!next.closing and !next.close_complete and next.request_len == 1);
        try testing.expect(slots.release(next));
    }
    try testing.expectEqual(0, slots.count_active());
}

fn fd_count() !usize {
    if (builtin.os.tag != .linux) return 0;
    var dir = try std.Io.Dir.openDirAbsolute(testing.io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(testing.io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(testing.io)) |_| count += 1;
    return count;
}

test "completion soak: mixed connect close and immediate slot reuse" {
    const seconds = try soak_duration();
    var loop = try init_test_loop();
    defer core_loop.deinit(&loop);
    var slots = try Pool.init();
    defer slots.deinit();
    const client = try testing.allocator.create(Client);
    defer testing.allocator.destroy(client);
    client.* = .{ .timer = try xev.Timer.init() };
    defer client.timer.deinit();
    const before = try fd_count();
    const start = std.Io.Timestamp.now(testing.io, .awake);
    var cycles: u64 = 0;
    while (true) {
        for (phases) |phase| try check_cycle(&loop, client, &slots, phase);
        cycles += phases.len;
        const elapsed = start.durationTo(.now(testing.io, .awake)).toMilliseconds();
        if (elapsed >= seconds * 1000) {
            try testing.expectEqual(before, try fd_count());
            if (seconds != 0) std.debug.print("completion soak backend={s} elapsed_ms={d} cycles={d} active_slots=0\n", .{
                @tagName(xev.backend()), elapsed, cycles,
            });
            break;
        }
        // Keep a sustained loopback run below the ephemeral port budget.
        try std.Io.sleep(testing.io, .fromMilliseconds(50), .awake);
    }
}
