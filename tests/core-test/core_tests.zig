const std = @import("std");
const unsupported = @import("../skip.zig").unsupported;
const builtin = @import("builtin");
const support = @import("test_support");
const context = support.context;
const loop = support.loop;
const pool_mod = support.pool;
const tcp = support.tcp;
const timer = support.timer;
const zero_copy = support.zero_copy;
const WebSocket = support.ws_socket.WebSocket;

// test generic bitset pool logic.
test "core: bitset pool acquires and releases slots" {
    var pool = context.bitset_pool(usize, 10).init();
    try std.testing.expectEqual(@as(usize, 0), pool.count_active());

    const item = pool.acquire();
    try std.testing.expect(item != null);
    try std.testing.expectEqual(@as(usize, 1), pool.count_active());

    try std.testing.expect(pool.release(item.?));
    try std.testing.expect(!pool.release(item.?));
    var foreign: usize = 0;
    try std.testing.expect(!pool.release(&foreign));
    try std.testing.expectEqual(@as(usize, 0), pool.count_active());
}

// test generic freelist pool logic.
test "core: freelist pool acquires and releases slots" {
    var pool = try pool_mod.freelist_pool(usize, 10).init();
    defer pool.deinit();
    try std.testing.expectEqual(@as(usize, 0), pool.count_active());

    const item = pool.acquire();
    try std.testing.expect(item != null);
    try std.testing.expectEqual(@as(usize, 1), pool.count_active());

    try std.testing.expect(pool.release(item.?));
    try std.testing.expect(!pool.release(item.?));
    var foreign: usize = 0;
    try std.testing.expect(!pool.release(&foreign));
    try std.testing.expectEqual(@as(usize, 0), pool.count_active());
}

// test loop initialization and deinitialization.
test "core: loop init and deinit" {
    var l = try loop.init();
    defer loop.deinit(&l);

    // ensure the underlying xev loop is available by taking its pointer.
    const xev_loop = l.get_xev_loop();
    _ = xev_loop;
}

fn dummy_accept(socket: @import("xev").TCP, user_data: ?*anyopaque) void {
    _ = socket;
    _ = user_data;
}

// test tcp server initialization.
test "core: tcp listener port supports IPv6" {
    if (builtin.os.tag == .windows) return unsupported("IPv6 listener port test requires POSIX");
    const server = tcp.init_server("::1", 0, dummy_accept, null) catch |err| switch (err) {
        error.AddressFamilyNotSupported => return unsupported("TCP listener requires IPv6 support"),
        error.AddressNotAvailable => return unsupported("TCP listener requires IPv6 loopback"),
        else => return err,
    };
    defer tcp.close_socket(@import("xev").tcp_fd(server.listener));
    try std.testing.expect(try tcp.listener_port(&server) != 0);
}

test "core: tcp server init" {
    // bind to ephemeral port 0 to prevent port collisions during tests.
    const server = try tcp.init_server("127.0.0.1", 0, dummy_accept, null);
    defer tcp.close_socket(@import("xev").tcp_fd(server.listener));
}

// dummy callback for timer test.
fn dummy_tick() void {}

// test timer initialization and deinitialization.
test "core: timer init and deinit" {
    var t = try timer.init_timer(100, dummy_tick);
    defer timer.deinit_timer(&t);
}

fn mark_fired(ctx: *anyopaque) void {
    const fired: *bool = @ptrCast(@alignCast(ctx));
    fired.* = true;
}

fn count_wheel_expiration(ctx: *anyopaque) void {
    const count: *u32 = @ptrCast(@alignCast(ctx));
    count.* += 1;
}

test "core: timer wheel dispatches earlier overflow behind a later head" {
    const wheel_mod = support.timer_wheel;
    var wheel = wheel_mod.Wheel.init(0);
    var later_node: wheel_mod.TimerNode = .{};
    var earlier_node: wheel_mod.TimerNode = .{};
    var later_fired: u32 = 0;
    var earlier_fired: u32 = 0;
    const later = wheel_mod.max_exact_delay_ms * 5;
    const earlier = wheel_mod.max_exact_delay_ms * 2;
    wheel.insert(&later_node, later, count_wheel_expiration, &later_fired);
    wheel.insert(&earlier_node, earlier, count_wheel_expiration, &earlier_fired);
    try std.testing.expectEqual(wheel_mod.TimerState.overflow, later_node.state);
    try std.testing.expectEqual(wheel_mod.TimerState.overflow, earlier_node.state);

    // Advancing near the deadline first would hide the missed migration.
    wheel.advance(earlier);
    try std.testing.expectEqual(@as(u32, 1), earlier_fired);
    try std.testing.expectEqual(@as(u32, 0), later_fired);
    try std.testing.expectEqual(@as(usize, 1), wheel.count);
    wheel.advance(later);
    try std.testing.expectEqual(@as(u32, 1), later_fired);
    try std.testing.expectEqual(@as(usize, 0), wheel.count);
}

const StopSchedulerContext = struct {
    scheduler: *timer.Scheduler,
    event_loop: *loop.Loop,
    fired: bool = false,
};

fn stop_scheduler(ctx: *anyopaque) void {
    const state: *StopSchedulerContext = @ptrCast(@alignCast(ctx));
    state.scheduler.stop(state.event_loop);
    state.fired = true;
}

test "core: timer scheduler fires one wheel deadline and drains" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);

    var scheduler = try timer.Scheduler.init(std.testing.io);
    defer scheduler.deinit();
    scheduler.start(&event_loop);

    var fired = false;
    var node: support.timer_wheel.TimerNode = .{};
    timer.sleep(&scheduler, &node, 1, &fired, mark_fired);
    try event_loop.xev_loop.run(.until_done);
    try std.testing.expect(fired);
    try std.testing.expectEqual(@as(usize, 0), scheduler.wheel.count);

    scheduler.stop(&event_loop);
    try event_loop.xev_loop.run(.until_done);
}

test "core: scheduler failure prevents later timer arms" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var scheduler = try timer.Scheduler.init(std.testing.io);
    defer scheduler.deinit();

    scheduler.active = true;
    scheduler.record_tick_error(error.Unexpected);
    try std.testing.expect(scheduler.failed);
    try std.testing.expect(!scheduler.active);
    scheduler.start(&event_loop);
    var node: support.timer_wheel.TimerNode = .{};
    var fired = false;
    timer.sleep(&scheduler, &node, 60_000, &fired, mark_fired);
    const armed_on_schedule = scheduler.active;
    scheduler.stop(&event_loop);
    try loop.run(&event_loop);
    scheduler.start(&event_loop);
    const armed_on_restart = scheduler.active;
    try std.testing.expect(scheduler.cancel(&node));
    scheduler.stop(&event_loop);
    try loop.run(&event_loop);

    try std.testing.expect(!armed_on_schedule);
    try std.testing.expect(!armed_on_restart);
    try std.testing.expect(!fired);
}

test "core: scheduler failure wakes only registered waiters once and preserves deadlines" {
    var scheduler = try timer.Scheduler.init(std.testing.io);
    defer scheduler.deinit();
    var other = try timer.Scheduler.init(std.testing.io);
    defer other.deinit();
    var node: support.timer_wheel.TimerNode = .{};
    var fired = false;
    timer.sleep(&scheduler, &node, 60_000, &fired, mark_fired);

    var waiters: [3]timer.FailureWaiter = @splat(.{});
    var calls: [3]u32 = @splat(0);
    for (&waiters, &calls) |*waiter, *count| {
        try std.testing.expect(scheduler.watch_failure(waiter, count_wheel_expiration, count));
    }
    try std.testing.expect(!scheduler.watch_failure(&waiters[0], mark_fired, &fired));
    try std.testing.expect(!other.watch_failure(&waiters[0], mark_fired, &fired));
    try std.testing.expect(!other.unwatch_failure(&waiters[0]));
    try std.testing.expect(scheduler.unwatch_failure(&waiters[1]));
    try std.testing.expect(!scheduler.unwatch_failure(&waiters[1]));

    scheduler.record_tick_error(error.Unexpected);
    scheduler.record_tick_error(error.Unexpected);
    try std.testing.expectEqualSlices(u32, &.{ 1, 0, 1 }, &calls);
    try std.testing.expect(!scheduler.watch_failure(&waiters[1], mark_fired, &fired));
    try std.testing.expect(scheduler.cancel(&node));
    try std.testing.expect(!fired);
    for (&waiters) |*waiter| {
        try std.testing.expect(other.watch_failure(waiter, mark_fired, &fired));
        try std.testing.expect(other.unwatch_failure(waiter));
    }
}

test "core: scheduler failure callback can remove the next waiter during dispatch" {
    const Probe = struct {
        scheduler: *timer.Scheduler,
        first: timer.FailureWaiter = .{},
        next: timer.FailureWaiter = .{},
        saw_failure: bool = false,
        detached: bool = false,
        removed: bool = false,
        rearmed: bool = false,

        fn callback(ctx: *anyopaque) void {
            const probe: *@This() = @ptrCast(@alignCast(ctx));
            const driver = probe.scheduler;
            probe.saw_failure = driver.failed and !driver.active;
            probe.detached = !driver.unwatch_failure(&probe.first);
            probe.rearmed = driver.watch_failure(&probe.first, mark_fired, &probe.rearmed);
            driver.record_tick_error(error.Unexpected);
            probe.removed = driver.unwatch_failure(&probe.next);
        }
    };

    var scheduler = try timer.Scheduler.init(std.testing.io);
    defer scheduler.deinit();
    var probe = Probe{ .scheduler = &scheduler };
    var last: timer.FailureWaiter = .{};
    var removed_fired = false;
    var calls: u32 = 0;
    try std.testing.expect(scheduler.watch_failure(&probe.first, Probe.callback, &probe));
    try std.testing.expect(scheduler.watch_failure(&probe.next, mark_fired, &removed_fired));
    try std.testing.expect(scheduler.watch_failure(&last, count_wheel_expiration, &calls));

    scheduler.active = true;
    scheduler.record_tick_error(error.Unexpected);
    try std.testing.expect(probe.saw_failure);
    try std.testing.expect(probe.detached);
    try std.testing.expect(!probe.rearmed);
    try std.testing.expect(probe.removed);
    try std.testing.expect(!removed_fired);
    try std.testing.expectEqual(@as(u32, 1), calls);
}

test "core: canceled scheduler tick can be started again" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var scheduler = try timer.Scheduler.init(std.testing.io);
    defer scheduler.deinit();
    var waiter: timer.FailureWaiter = .{};
    var failure_fired = false;
    try std.testing.expect(scheduler.watch_failure(&waiter, mark_fired, &failure_fired));
    scheduler.active = true;
    scheduler.record_tick_error(error.Canceled);
    try std.testing.expect(!scheduler.failed);
    try std.testing.expect(!scheduler.active);

    scheduler.start(&event_loop);
    var node: support.timer_wheel.TimerNode = .{};
    var fired = false;
    timer.sleep(&scheduler, &node, 1, &fired, mark_fired);
    try loop.run(&event_loop);
    try std.testing.expect(fired);
    try std.testing.expect(scheduler.unwatch_failure(&waiter));
    try std.testing.expect(!failure_fired);
}

// Linux timer arms use the loop's cached timespec. Freeze both clocks so
// the scheduler cannot hide a missing carry by arming early.
fn boundary_now(data: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
    const nsec: *const u64 = @ptrCast(@alignCast(data.?));
    return .{ .nanoseconds = 4 * std.time.ns_per_s + nsec.* };
}

fn set_boundary(event_loop: *loop.Loop, nsec: u64) void {
    switch (@import("xev").backend()) {
        inline else => |tag| {
            const native = &@field(event_loop.xev_loop.backend, @tagName(tag));
            native.update_now();
            native.cached_now = .{ .sec = 4, .nsec = @intCast(nsec) };
        },
    }
}

fn expect_boundary(completion: *const @import("xev").Completion, expected_ns: u64) !void {
    switch (completion.value) {
        inline else => |*native| {
            const deadline = native.op.timer.next;
            try std.testing.expectEqual(4 + expected_ns / std.time.ns_per_s, @as(i128, deadline.sec));
            try std.testing.expectEqual(expected_ns % std.time.ns_per_s, @as(i128, deadline.nsec));
        },
    }
}

test "core: scheduler arms a full tick across a second boundary" {
    if (builtin.os.tag != .linux) return unsupported("scheduler tick boundary test requires Linux");
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.now = boundary_now;
    io.vtable = &vtable;
    const ms = std.time.ns_per_ms;
    var offsets = [_]u64{ 0, 994 * ms, 995 * ms, 997 * ms, 998 * ms, 999 * ms, 999_500_000, std.time.ns_per_s - 1 };
    for (&offsets) |*nsec| {
        io.userdata = nsec;
        var scheduler = try timer.Scheduler.init(io);
        defer scheduler.deinit();

        var fired = false;
        var node: support.timer_wheel.TimerNode = .{};
        timer.sleep(&scheduler, &node, 60_000, &fired, mark_fired);
        set_boundary(&event_loop, nsec.*);
        scheduler.start(&event_loop);
        const check = expect_boundary(&scheduler.completion, nsec.* + timer.tick_ms * ms);
        scheduler.stop(&event_loop);
        try event_loop.xev_loop.run(.until_done);
        try check;
        try std.testing.expect(!fired);
    }
}

test "core: scheduler advances at the next timer interval" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);

    var scheduler = try timer.Scheduler.init(std.testing.io);
    defer scheduler.deinit();

    var fired = false;
    var node: support.timer_wheel.TimerNode = .{};
    timer.sleep(&scheduler, &node, 60_000, &fired, mark_fired);
    scheduler.start(&event_loop);

    try event_loop.xev_loop.run(.once);
    const first_tick = std.Io.Clock.now(.awake, std.testing.io).nanoseconds;
    try event_loop.xev_loop.run(.once);
    const second_tick = std.Io.Clock.now(.awake, std.testing.io).nanoseconds;
    // Measure wheel advances, since a submit-only loop turn is not a tick.
    // One full second guarantees a rollover regardless of the start phase.
    const start_ms = scheduler.wheel.now_ms;
    var previous_ms = start_ms;
    var max_gap_ms: u64 = 0;
    var ticks: usize = 0;
    for (0..512) |_| {
        try event_loop.xev_loop.run(.once);
        const now_ms = scheduler.wheel.now_ms;
        if (now_ms == previous_ms) continue;
        max_gap_ms = @max(max_gap_ms, now_ms - previous_ms);
        previous_ms = now_ms;
        ticks += 1;
        if (now_ms - start_ms >= std.time.ms_per_s) break;
    }
    try std.testing.expect(scheduler.active);

    scheduler.stop(&event_loop);
    try event_loop.xev_loop.run(.until_done);
    try std.testing.expect(!scheduler.active);

    const interval_ns = second_tick - first_tick;
    const min_interval_ns = timer.tick_ms * std.time.ns_per_ms / 2;
    const max_interval_ns = std.time.ns_per_s;
    try std.testing.expect(interval_ns >= min_interval_ns);
    try std.testing.expect(interval_ns < max_interval_ns);
    try std.testing.expect(previous_ms - start_ms >= std.time.ms_per_s);
    try std.testing.expect(ticks >= 10);
    // Allow host scheduling jitter while rejecting the one-second stall.
    try std.testing.expect(max_gap_ms <= timer.tick_ms + 100);
    try std.testing.expect(!fired);
}

test "core: scheduler does not rearm after a callback stops it" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);

    var scheduler = try timer.Scheduler.init(std.testing.io);
    defer scheduler.deinit();

    var callback_state = StopSchedulerContext{
        .scheduler = &scheduler,
        .event_loop = &event_loop,
    };
    var due: support.timer_wheel.TimerNode = .{};
    var future: support.timer_wheel.TimerNode = .{};
    var future_fired = false;
    timer.sleep(&scheduler, &due, 1, &callback_state, stop_scheduler);
    timer.sleep(&scheduler, &future, 60_000, &future_fired, mark_fired);
    scheduler.start(&event_loop);

    // epoll's `.once` may only submit a timer queued in the same call, so drain
    // a bounded number of ticks instead of assuming the first call runs the due
    // node.
    var spins: usize = 0;
    while (!callback_state.fired and spins < 16) : (spins += 1) {
        try event_loop.xev_loop.run(.once);
    }
    const active_after_callback = scheduler.active;
    scheduler.stop(&event_loop);
    try event_loop.xev_loop.run(.until_done);

    try std.testing.expect(callback_state.fired);
    try std.testing.expect(!active_after_callback);
    try std.testing.expect(!scheduler.failed);
    try std.testing.expect(!scheduler.active);
    try std.testing.expect(!future_fired);
}

test "core: timer scheduler stop after a reset drains without the old deadline" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);

    var scheduler = try timer.Scheduler.init(std.testing.io);
    defer scheduler.deinit();
    scheduler.start(&event_loop);

    var late_fired = false;
    var early_fired = false;
    var late: support.timer_wheel.TimerNode = .{};
    var early: support.timer_wheel.TimerNode = .{};
    timer.sleep(&scheduler, &late, 60_000, &late_fired, mark_fired);
    // Both nodes enter the wheel while the single driver is already armed.
    timer.sleep(&scheduler, &early, 30_000, &early_fired, mark_fired);
    const started = std.Io.Clock.now(.awake, std.testing.io).nanoseconds;
    scheduler.stop(&event_loop);
    try event_loop.xev_loop.run(.until_done);
    const elapsed = std.Io.Clock.now(.awake, std.testing.io).nanoseconds - started;
    try std.testing.expect(elapsed < 2 * std.time.ns_per_s);
    try std.testing.expect(!late_fired);
    try std.testing.expect(!early_fired);
}

test "core: timer scheduler rearms an earlier deadline" {
    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);

    var scheduler = try timer.Scheduler.init(std.testing.io);
    defer scheduler.deinit();
    scheduler.start(&event_loop);

    var late_fired = false;
    var early_fired = false;
    var late: support.timer_wheel.TimerNode = .{};
    var early: support.timer_wheel.TimerNode = .{};
    timer.sleep(&scheduler, &late, 60_000, &late_fired, mark_fired);
    timer.sleep(&scheduler, &early, 1, &early_fired, mark_fired);

    var spins: usize = 0;
    while (!early_fired and spins < 100) : (spins += 1) {
        try event_loop.xev_loop.run(.once);
    }
    try std.testing.expect(early_fired);
    try std.testing.expect(!late_fired);

    scheduler.stop(&event_loop);
    try event_loop.xev_loop.run(.until_done);
}

test "tcp: accept retry delay backs off to a bounded ceiling" {
    try std.testing.expectEqual(@as(u64, 0), tcp.accept_retry_delay_ms(0));
    try std.testing.expectEqual(@as(u64, 0), tcp.accept_retry_delay_ms(1));
    try std.testing.expectEqual(@as(u64, 1), tcp.accept_retry_delay_ms(2));
    try std.testing.expectEqual(@as(u64, 2), tcp.accept_retry_delay_ms(3));
    try std.testing.expectEqual(@as(u64, 512), tcp.accept_retry_delay_ms(11));
    try std.testing.expectEqual(tcp.accept_retry_max_ms, tcp.accept_retry_delay_ms(12));
    try std.testing.expectEqual(tcp.accept_retry_max_ms, tcp.accept_retry_delay_ms(255));
}

test "core: accept failures arm and drain a bounded retry timer" {
    if (builtin.os.tag == .windows) return unsupported("accept retry test requires socketpair");

    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) {
        return error.SocketPairFailed;
    }
    defer _ = std.posix.system.close(pair[1]);

    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);

    var server = tcp.TcpServer{
        .accept_retry_timer = try @import("xev").Timer.init(),
        .listener = @import("xev").TCP.initFd(pair[0]),
        .on_connection = dummy_accept,
        .user_data = null,
    };

    tcp.accept_start(&server, &event_loop);
    if (std.c.write(pair[1], "x", 1) != 1) return error.WriteFailed;

    // A non-listening socket makes accept fail. The first failure rearms; a
    // second consecutive failure must disarm accept and arm the timer.
    var attempts: usize = 0;
    while (!server.accept_retry_active and attempts < 4) : (attempts += 1) {
        try event_loop.xev_loop.run(.once);
    }
    try std.testing.expect(server.accept_retry_active);
    try std.testing.expect(server.accept_fail_streak >= 2);
    try std.testing.expect(server.accept_completion.state() != .active);

    tcp.close_server(&server, &event_loop);
    try event_loop.xev_loop.run(.until_done);
    try std.testing.expect(server.close_complete);
    try std.testing.expect(!server.accept_retry_active);
    try std.testing.expect(!server.accept_retry_cancel_active);
    tcp.deinit_server(&server);
}

test "tcp: multipart ring writes preserve order across wrap" {
    var buffer = @as([8]u8, @splat(0));
    const tail = tcp.copy_parts_to_ring(&buffer, 6, &.{ "ab", "cde" });

    try std.testing.expectEqual(@as(usize, 3), tail);
    try std.testing.expectEqualStrings("cde", buffer[0..3]);
    try std.testing.expectEqualStrings("ab", buffer[6..8]);
}

test "tcp: ring copy preserves bytes at every valid tail position" {
    const parts = [_][]const u8{ "", "ab", "", "cde", "" };
    for (0..8) |initial_tail| {
        var buffer = @as([8]u8, @splat(0));
        const tail = tcp.copy_parts_to_ring(&buffer, initial_tail, &parts);

        var expected = @as([8]u8, @splat(0));
        var cursor: usize = initial_tail;
        for (parts) |part| {
            for (part) |byte| {
                expected[cursor] = byte;
                cursor = (cursor + 1) % expected.len;
            }
        }
        try std.testing.expectEqual(cursor, tail);
        try std.testing.expectEqualSlices(u8, &expected, &buffer);
    }
}

test "tcp: ring copy wraps a part that fills the ring" {
    var buffer = @as([8]u8, @splat(0));
    const tail = tcp.copy_parts_to_ring(&buffer, 3, &.{"abcdefgh"});

    try std.testing.expectEqual(@as(usize, 3), tail);
    try std.testing.expectEqualStrings("abcde", buffer[3..8]);
    try std.testing.expectEqualStrings("fgh", buffer[0..3]);
}

test "tcp: HTTP/2 frame capacity reserves plaintext and TLS overhead" {
    try std.testing.expectEqual(@as(usize, 0), tcp.http2_frame_payload_capacity(9, false));
    try std.testing.expectEqual(@as(usize, 1), tcp.http2_frame_payload_capacity(10, false));

    const tls_fixed_cost = 9 + 2 * 64;
    try std.testing.expectEqual(
        @as(usize, 0),
        tcp.http2_frame_payload_capacity(tls_fixed_cost, true),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        tcp.http2_frame_payload_capacity(tls_fixed_cost + 1, true),
    );
    try std.testing.expectEqual(
        @as(usize, 16 * 1024),
        tcp.http2_frame_payload_capacity(tls_fixed_cost + 32 * 1024, true),
    );
}

test "tcp: drained write ring normalizes its head" {
    try std.testing.expectEqual(@as(usize, 0), tcp.advance_write_head(65_504, 32, 0, 65_536));
    try std.testing.expectEqual(@as(usize, 0), tcp.advance_write_head(65_504, 32, 57, 65_536));
    try std.testing.expectEqual(@as(usize, 25), tcp.advance_write_head(10, 15, 20, 65_536));
}

test "tcp: suffix ring copy skips bytes a direct send accepted" {
    var buffer = @as([8]u8, @splat(0));
    const tail = tcp.copy_parts_suffix_to_ring(&buffer, 6, &.{ "ab", "cde" }, 3);

    try std.testing.expectEqual(@as(usize, 0), tail);
    try std.testing.expectEqualStrings("de", buffer[6..8]);
}

test "tcp: suffix ring copy resumes at every skip offset" {
    const parts = [_][]const u8{ "", "ab", "", "cde", "" };
    const aggregate = 5;
    for (0..aggregate + 1) |skip| {
        var buffer = @as([8]u8, @splat(0));
        const initial_tail = 6;
        const tail = tcp.copy_parts_suffix_to_ring(&buffer, initial_tail, &parts, skip);

        var expected = @as([8]u8, @splat(0));
        var cursor: usize = initial_tail;
        var to_skip: usize = skip;
        for (parts) |part| {
            for (part) |byte| {
                if (to_skip != 0) {
                    to_skip -= 1;
                    continue;
                }
                expected[cursor] = byte;
                cursor = (cursor + 1) % expected.len;
            }
        }
        try std.testing.expectEqual(@as(usize, 0), to_skip);
        try std.testing.expectEqual(cursor, tail);
        try std.testing.expectEqualSlices(u8, &expected, &buffer);
    }
}

test "tcp: empty-ring write takes the direct sendmsg path" {
    if (builtin.os.tag != .linux) return unsupported("direct sendmsg test requires Linux");

    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) {
        return error.SocketPairFailed;
    }
    defer {
        _ = std.posix.system.close(pair[0]);
        _ = std.posix.system.close(pair[1]);
    }

    var ring: [256]u8 = undefined;
    var conn = tcp.TcpConnection{
        .socket = @import("xev").TCP.initFd(pair[0]),
        .io = std.testing.io,
        .write_queue = &ring,
    };

    const payload = "direct sendmsg payload";
    try conn.write_data(payload);

    // The fast path must leave the ring empty and arm no write completion;
    // a fallback would have queued every byte and started a write.
    try std.testing.expectEqual(@as(usize, 0), conn.write_len);
    try std.testing.expect(!conn.is_writing);

    var received: [payload.len]u8 = undefined;
    var received_len: usize = 0;
    while (received_len < received.len) {
        const read = try std.posix.read(pair[1], received[received_len..]);
        if (read == 0) break;
        received_len += read;
    }
    try std.testing.expectEqualStrings(payload, received[0..received_len]);
}

fn nonblocking_stream_pair() ![2]std.posix.fd_t {
    // Darwin's socketpair does not accept SOCK_NONBLOCK in the socket type.
    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0)
        return error.SocketPairFailed;
    errdefer for (pair) |fd| tcp.close_socket(fd);

    const nonblocking: c_int = 1 << @bitOffsetOf(std.c.O, "NONBLOCK");
    for (pair) |fd| {
        const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
        if (flags < 0) return error.GetFlagsFailed;
        if (std.c.fcntl(fd, std.c.F.SETFL, flags | nonblocking) < 0)
            return error.SetNonblockingFailed;
        try std.testing.expect(zero_copy.is_nonblocking(fd));
    }
    return pair;
}

test "tcp: file response keeps the body pump armed before the head write" {
    if (!zero_copy.kernel_send_supported)
        return unsupported("file response body pump test requires kernel sendfile");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "uWebZockets static body";
    var file = try tmp.dir.createFile(std.testing.io, "asset.bin", .{ .read = true, .truncate = true });
    var file_owned = true;
    defer if (file_owned) file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, payload, 0);

    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    const pair = try nonblocking_stream_pair();
    defer tcp.close_socket(pair[1]);

    var ring: [512]u8 = undefined;
    var conn = tcp.TcpConnection{
        .socket = @import("xev").TCP.initFd(pair[0]),
        .io = std.testing.io,
        .write_queue = &ring,
    };
    conn.loop = event_loop.get_xev_loop();
    errdefer {
        // A failed assertion can leave both the file and a queued write owned by the connection.
        tcp.close_connection(&conn);
        event_loop.xev_loop.run(.until_done) catch @panic("file response failed to drain");
    }

    try conn.begin_file_response("200 OK", "", "", file, 0, payload.len, false);
    file_owned = false;

    // The head must not take a direct-send path that bypasses the completion
    // which drives pump_file_body.
    try std.testing.expect(conn.file_body != null);
    try std.testing.expect(conn.is_writing);

    // This test drives only the file transfer, so do not arm a read after it.
    conn.dispatch_suspended = false;
    try event_loop.xev_loop.run(.until_done);

    var received: [1024]u8 = undefined;
    var received_len: usize = 0;
    while (received_len < received.len) {
        const read = std.posix.read(pair[1], received[received_len..]) catch |err| switch (err) {
            error.WouldBlock => break,
            else => return err,
        };
        if (read == 0) break;
        received_len += read;
    }
    try std.testing.expect(
        std.mem.indexOf(u8, received[0..received_len], "HTTP/1.1 200 OK") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, received[0..received_len], payload) != null,
    );

    tcp.close_connection(&conn);
    try event_loop.xev_loop.run(.until_done);
}

test "tcp: write batch defers and flushes pipelined responses in order" {
    if (builtin.os.tag == .windows) return unsupported("pipelined write test requires socketpair");

    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) {
        return error.SocketPairFailed;
    }
    defer {
        _ = std.posix.system.close(pair[0]);
        _ = std.posix.system.close(pair[1]);
    }

    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);

    var ring: [256]u8 = undefined;
    var conn = tcp.TcpConnection{
        .socket = @import("xev").TCP.initFd(pair[0]),
        .io = std.testing.io,
        .write_queue = &ring,
    };
    conn.loop = event_loop.get_xev_loop();

    conn.begin_write_batch();
    try conn.write_data("one");
    try conn.write_data("two");

    // Both responses sit in the ring and no completion was armed yet.
    try std.testing.expectEqual(@as(usize, 6), conn.write_len);
    try std.testing.expect(!conn.is_writing);
    try std.testing.expectEqualStrings("onetwo", ring[0..6]);

    conn.end_write_batch();
    if (conn.is_writing) {
        try event_loop.xev_loop.run(.until_done);
    }
    try std.testing.expectEqual(@as(usize, 0), conn.write_len);
    try std.testing.expect(!conn.is_writing);

    var received: [6]u8 = undefined;
    var received_len: usize = 0;
    while (received_len < received.len) {
        const read = try std.posix.read(pair[1], received[received_len..]);
        if (read == 0) break;
        received_len += read;
    }
    try std.testing.expectEqualStrings("onetwo", received[0..received_len]);
}

test "tcp: direct batch flush settles websocket backpressure" {
    if (builtin.os.tag != .linux) return unsupported("direct WebSocket batch flush requires Linux");

    const Drain = struct {
        var calls: usize = 0;

        fn on_drain(_: *WebSocket) void {
            calls += 1;
        }
    };
    Drain.calls = 0;

    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) {
        return error.SocketPairFailed;
    }
    defer {
        _ = std.posix.system.close(pair[0]);
        _ = std.posix.system.close(pair[1]);
    }

    var ring: [512]u8 = undefined;
    var conn = tcp.TcpConnection{
        .socket = @import("xev").TCP.initFd(pair[0]),
        .io = std.testing.io,
        .write_queue = &ring,
    };
    conn.ws = WebSocket{
        .conn = &conn,
        .initialized = true,
        .behavior = .{ .drain = Drain.on_drain },
    };

    const payload = @as([300]u8, @splat('x'));
    conn.begin_write_batch();
    try conn.write_data(&payload);
    try std.testing.expect(conn.was_backpressured);

    // The direct flush empties the ring without a write completion; the batch
    // boundary must still resume the paused producer.
    conn.end_write_batch();
    try std.testing.expect(!conn.was_backpressured);
    try std.testing.expectEqual(@as(usize, 1), Drain.calls);
}

test "tcp: write batch drains before a pipelined overflow" {
    if (builtin.os.tag != .linux) return unsupported("write batch overflow test requires Linux");

    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) {
        return error.SocketPairFailed;
    }
    defer {
        _ = std.posix.system.close(pair[0]);
        _ = std.posix.system.close(pair[1]);
    }

    var ring: [64]u8 = undefined;
    var conn = tcp.TcpConnection{
        .socket = @import("xev").TCP.initFd(pair[0]),
        .io = std.testing.io,
        .write_queue = &ring,
    };

    const first = @as([40]u8, @splat('a'));
    const second = @as([40]u8, @splat('b'));
    conn.begin_write_batch();
    try conn.write_data(&first);
    try conn.write_data(&second);

    // The second write could not fit beside the first, so the first 40 bytes
    // were flushed and only the second response remains queued.
    try std.testing.expectEqual(@as(usize, 40), conn.write_len);
    try std.testing.expectEqualStrings(&second, ring[0..40]);

    conn.end_write_batch();
    try std.testing.expectEqual(@as(usize, 0), conn.write_len);

    var received: [80]u8 = undefined;
    var received_len: usize = 0;
    while (received_len < received.len) {
        const read = try std.posix.read(pair[1], received[received_len..]);
        if (read == 0) break;
        received_len += read;
    }
    try std.testing.expectEqualSlices(u8, &first, received[0..40]);
    try std.testing.expectEqualSlices(u8, &second, received[40..80]);
}

test "tcp: set_nodelay enables TCP_NODELAY on a socket" {
    if (builtin.os.tag != .linux) return unsupported("TCP_NODELAY option test requires Linux");

    const fd = std.c.socket(
        std.posix.AF.INET,
        std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC,
        0,
    );
    if (fd < 0) return error.SocketFailed;
    defer _ = std.c.close(fd);

    tcp.set_nodelay(fd);

    var value: c_int = 0;
    var length: std.posix.socklen_t = @sizeOf(c_int);
    const rc = std.c.getsockopt(
        fd,
        std.posix.IPPROTO.TCP,
        std.posix.TCP.NODELAY,
        @ptrCast(&value),
        &length,
    );
    try std.testing.expectEqual(@as(c_int, 0), rc);
    try std.testing.expectEqual(@as(c_int, 1), value);
}

test "tcp: set_nodelay tolerates a reset peer" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux)
        return unsupported("TCP_NODELAY peer reset test requires macOS or Linux");

    const listener_fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    if (listener_fd < 0) return error.SocketFailed;
    defer _ = std.c.close(listener_fd);

    var address: std.posix.sockaddr.in = .{
        .family = std.posix.AF.INET,
        .port = 0,
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
        .zero = @as([8]u8, @splat(0)),
    };
    if (std.c.bind(listener_fd, @ptrCast(&address), @sizeOf(@TypeOf(address))) != 0) {
        return error.BindFailed;
    }
    if (std.c.listen(listener_fd, 1) != 0) return error.ListenFailed;

    var address_length: std.posix.socklen_t = @sizeOf(@TypeOf(address));
    if (std.c.getsockname(listener_fd, @ptrCast(&address), &address_length) != 0) {
        return error.GetSockNameFailed;
    }

    const client_fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    if (client_fd < 0) return error.SocketFailed;
    var client_open = true;
    defer if (client_open) {
        _ = std.c.close(client_fd);
    };
    if (std.c.connect(client_fd, @ptrCast(&address), address_length) != 0) {
        return error.ConnectFailed;
    }

    const accepted_fd = std.c.accept(listener_fd, null, null);
    if (accepted_fd < 0) return error.AcceptFailed;
    defer _ = std.c.close(accepted_fd);

    var linger = std.posix.linger{ .onoff = 1, .linger = 0 };
    try std.posix.setsockopt(
        client_fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.LINGER,
        std.mem.asBytes(&linger),
    );
    try std.testing.expectEqual(@as(c_int, 0), std.c.close(client_fd));
    client_open = false;

    var poll_fds = [_]std.posix.pollfd{
        .{ .fd = accepted_fd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&poll_fds, 1000));
    try std.testing.expect(poll_fds[0].revents &
        (std.posix.POLL.ERR | std.posix.POLL.HUP) != 0);

    // Production requests the option before reading the reset, so poll first
    // to observe the state without consuming it.
    tcp.set_nodelay(accepted_fd);

    var received: [1]u8 = undefined;
    try std.testing.expectError(error.ConnectionResetByPeer, std.posix.read(accepted_fd, &received));
}

test "tcp: set_nodelay tolerates an invalid descriptor" {
    if (builtin.os.tag == .windows)
        return unsupported("TCP_NODELAY invalid descriptor test requires POSIX");

    // std.posix.setsockopt treats EBADF as unreachable, so a vanished peer
    // could trap the accept path. The raw best-effort call must not.
    tcp.set_nodelay(@as(tcp.SocketFd, -1));
}

test "tcp: listener sets TCP_DEFER_ACCEPT" {
    if (builtin.os.tag != .linux) return unsupported("TCP_DEFER_ACCEPT requires Linux");

    const server = try tcp.init_server("127.0.0.1", 0, dummy_accept, null);
    defer tcp.close_socket(@import("xev").tcp_fd(server.listener));

    var value: c_int = 0;
    var length: std.posix.socklen_t = @sizeOf(c_int);
    const rc = std.c.getsockopt(
        @import("xev").tcp_fd(server.listener),
        std.posix.IPPROTO.TCP,
        std.os.linux.TCP.DEFER_ACCEPT,
        @ptrCast(&value),
        &length,
    );
    try std.testing.expectEqual(@as(c_int, 0), rc);
    try std.testing.expect(value > 0);
}

test "tcp: request_quickack sets TCP_QUICKACK" {
    if (builtin.os.tag != .linux) return unsupported("TCP_QUICKACK requires Linux");

    const fd = std.c.socket(
        std.posix.AF.INET,
        std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC,
        0,
    );
    if (fd < 0) return error.SocketFailed;
    defer _ = std.c.close(fd);

    tcp.request_quickack(fd);

    var value: c_int = 0;
    var length: std.posix.socklen_t = @sizeOf(c_int);
    const rc = std.c.getsockopt(
        fd,
        std.posix.IPPROTO.TCP,
        std.os.linux.TCP.QUICKACK,
        @ptrCast(&value),
        &length,
    );
    try std.testing.expectEqual(@as(c_int, 0), rc);
    try std.testing.expectEqual(@as(c_int, 1), value);
}

test "core: kernel sendfile streams a regular file into a socket" {
    if (!zero_copy.kernel_send_supported)
        return unsupported("regular file streaming test requires kernel sendfile");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = "uWebZockets zero-copy payload sent at the kernel boundary";
    var file = try tmp.dir.createFile(std.testing.io, "asset.bin", .{ .read = true, .truncate = true });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, payload, 0);

    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) {
        return error.SocketPairFailed;
    }
    defer {
        _ = std.posix.system.close(pair[0]);
        _ = std.posix.system.close(pair[1]);
    }

    var offset: u64 = 0;
    const sent = try zero_copy.send_file_chunk(pair[0], file.handle, &offset, payload.len);
    try std.testing.expectEqual(@as(usize, payload.len), sent);
    try std.testing.expectEqual(@as(u64, payload.len), offset);

    var received: [payload.len]u8 = undefined;
    var received_len: usize = 0;
    while (received_len < received.len) {
        const read = try std.posix.read(pair[1], received[received_len..]);
        if (read == 0) break;
        received_len += read;
    }
    try std.testing.expectEqualStrings(payload, received[0..received_len]);
}

test "core: kernel sendfile defers instead of blocking a saturated socket" {
    if (!zero_copy.kernel_send_supported)
        return unsupported("saturated socket test requires kernel sendfile");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var payload: [64 * 1024]u8 = undefined;
    for (&payload, 0..) |*byte, index| byte.* = @truncate(index);
    var file = try tmp.dir.createFile(std.testing.io, "large.bin", .{ .read = true, .truncate = true });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, &payload, 0);

    var pair: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0) {
        return error.SocketPairFailed;
    }
    defer {
        _ = std.posix.system.close(pair[0]);
        _ = std.posix.system.close(pair[1]);
    }

    // Shrink the send buffer, then fill it so the next kernel transfer has to
    // report EAGAIN instead of sleeping.
    std.posix.setsockopt(
        pair[0],
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDBUF,
        &std.mem.toBytes(@as(c_int, 4096)),
    ) catch {};
    const fill_window = zero_copy.open_nonblocking_window(pair[0]);
    try std.testing.expectEqual(zero_copy.NonblockingWindow.enabled, fill_window);
    var filler: [4096]u8 = @splat(0);
    while (std.c.write(pair[0], &filler, filler.len) >= 0) {}
    zero_copy.close_nonblocking_window(fill_window, pair[0]);

    const window = zero_copy.open_nonblocking_window(pair[0]);
    try std.testing.expectEqual(zero_copy.NonblockingWindow.enabled, window);
    var offset: u64 = 0;
    try std.testing.expectError(
        error.WouldBlock,
        zero_copy.send_file_chunk(pair[0], file.handle, &offset, payload.len),
    );
    try std.testing.expectEqual(@as(u64, 0), offset);
    zero_copy.close_nonblocking_window(window, pair[0]);

    // Draining the peer gives the kernel path room to make progress again.
    const drain_window = zero_copy.open_nonblocking_window(pair[1]);
    try std.testing.expectEqual(zero_copy.NonblockingWindow.enabled, drain_window);
    var drain: [4096]u8 = undefined;
    while (true) {
        _ = std.posix.read(pair[1], &drain) catch break;
    }
    zero_copy.close_nonblocking_window(drain_window, pair[1]);

    const resumed = zero_copy.open_nonblocking_window(pair[0]);
    try std.testing.expectEqual(zero_copy.NonblockingWindow.enabled, resumed);
    const sent = try zero_copy.send_file_chunk(pair[0], file.handle, &offset, payload.len);
    zero_copy.close_nonblocking_window(resumed, pair[0]);
    try std.testing.expect(sent != 0);
    try std.testing.expectEqual(@as(u64, sent), offset);
}

test "tcp: closed connection waits for active completions" {
    const Release = struct {
        var count: usize = 0;

        fn callback(_: *anyopaque, _: *tcp.TcpConnection) void {
            count += 1;
        }
    };

    var pool_token: u8 = 0;
    var conn = tcp.TcpConnection{
        .socket = undefined,
        .closing = true,
        .close_complete = true,
        .read_active = true,
        .is_writing = true,
        .pool_ptr = &pool_token,
        .on_close_cb = Release.callback,
    };

    Release.count = 0;
    tcp.release_closed_connection(&conn);
    try std.testing.expectEqual(@as(usize, 0), Release.count);

    conn.read_active = false;
    tcp.release_closed_connection(&conn);
    try std.testing.expectEqual(@as(usize, 0), Release.count);

    conn.is_writing = false;
    tcp.release_closed_connection(&conn);
    tcp.release_closed_connection(&conn);
    try std.testing.expectEqual(@as(usize, 1), Release.count);
}

test "tcp: server close drains an outstanding accept" {
    const Accept = struct {
        fn callback(socket: @import("xev").TCP, _: ?*anyopaque) void {
            tcp.close_socket(@import("xev").tcp_fd(socket));
        }
    };

    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var server = try tcp.init_server("127.0.0.1", 0, Accept.callback, null);

    tcp.accept_start(&server, &event_loop);
    tcp.close_server(&server, &event_loop);
    try loop.run(&event_loop);
    try std.testing.expect(server.close_complete);
}

test "timer: stop drains the active completion" {
    const Tick = struct {
        fn callback() void {}
    };

    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var active_timer = try timer.init_timer(60_000, Tick.callback);
    defer timer.deinit_timer(&active_timer);

    timer.start_timer(&active_timer, &event_loop);
    timer.stop_timer(&active_timer, &event_loop);
    try loop.run(&event_loop);
    try std.testing.expect(!active_timer.active);
}

test "timer: stop from inside the tick callback terminates the timer" {
    const Stop = struct {
        var timer_context: ?*timer.TimerContext = null;
        var loop_ptr: ?*loop.Loop = null;
        var ticks: usize = 0;

        fn tick() void {
            ticks += 1;
            timer.stop_timer(timer_context.?, loop_ptr.?);
        }
    };

    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    // Keep the real-clock case and also verify an exact Linux rollover.
    const cases = if (builtin.os.tag == .linux) [_]bool{ false, true } else [_]bool{false};
    inline for (cases) |cross_boundary| {
        var stopping_timer = try timer.init_timer(1, Stop.tick);
        defer timer.deinit_timer(&stopping_timer);
        Stop.timer_context = &stopping_timer;
        Stop.loop_ptr = &event_loop;
        Stop.ticks = 0;

        if (cross_boundary) set_boundary(&event_loop, 999_500_000);
        const start = std.Io.Clock.now(.awake, std.testing.io);
        timer.start_timer(&stopping_timer, &event_loop);
        const check = if (cross_boundary) expect_boundary(&stopping_timer.completion, 1_000_500_000) else {};
        // The callback stops the timer, so an until_done run must return after
        // exactly one tick; a re-arm would hang this test instead of failing it.
        try event_loop.xev_loop.run(.until_done);
        try std.testing.expectEqual(@as(usize, 1), Stop.ticks);
        try std.testing.expect(!stopping_timer.active);
        try std.testing.expect(stopping_timer.stopping);
        if (cross_boundary) try check;
        const elapsed = std.Io.Clock.now(.awake, std.testing.io).nanoseconds - start.nanoseconds;
        try std.testing.expect(elapsed <= (stopping_timer.interval_ms + 100) * std.time.ns_per_ms);
    }
}

test "core: darwin_reset_keeps_unknown_fault_visible" {
    try std.testing.expect(!tcp.should_warn_read_error(error.ConnectionResetByPeer));
    try std.testing.expect(!tcp.should_warn_read_error(error.EOF));
    try std.testing.expect(tcp.should_warn_read_error(error.Unexpected));
    try std.testing.expect(tcp.should_warn_read_error(error.PermissionDenied));
}

test "core: timer_failure_visible_at_shutdown" {
    const TestApp = support.app.app(1);
    var server = try TestApp.init(std.testing.io);
    defer server.deinit();
    server.scheduler = try timer.Scheduler.init(std.testing.io);
    const scheduler = &server.scheduler.?;
    scheduler.start(&server.loop);
    scheduler.active = true;
    scheduler.record_tick_error(error.Unexpected);
    try std.testing.expect(!scheduler.active);
    try std.testing.expectError(error.ShutdownIncomplete, server.shutdown());

    var fired = false;
    var node: support.timer_wheel.TimerNode = .{};
    timer.sleep(scheduler, &node, 1, &fired, mark_fired);
    scheduler.start(&server.loop);
    try std.testing.expect(!scheduler.active);
    try std.testing.expect(scheduler.cancel(&node));
    try std.testing.expectError(error.ShutdownIncomplete, server.shutdown());
}

test "core: timer_failure_visible_at_shutdown cancellation and reinit" {
    const TestApp = support.app.app(1);
    var server = try TestApp.init(std.testing.io);
    defer server.deinit();
    server.scheduler = try timer.Scheduler.init(std.testing.io);
    const scheduler = &server.scheduler.?;
    scheduler.record_tick_error(error.Unexpected);
    try std.testing.expect(scheduler.failed);
    scheduler.deinit();
    server.scheduler = null;
    server.scheduler = try timer.Scheduler.init(std.testing.io);
    scheduler.start(&server.loop);
    var fired = false;
    var node: support.timer_wheel.TimerNode = .{};
    timer.sleep(scheduler, &node, 1, &fired, mark_fired);
    try loop.run(&server.loop);
    try std.testing.expect(fired);
    scheduler.active = true;
    scheduler.record_tick_error(error.Canceled);
    try std.testing.expect(!scheduler.active);
    try server.shutdown();
}

test "core: failed_scheduler_run_reports_shutdown_incomplete" {
    const TestApp = support.app.app(1);
    var server = try TestApp.init(std.testing.io);
    defer server.deinit();
    server.scheduler = try timer.Scheduler.init(std.testing.io);
    server.scheduler.?.record_tick_error(error.Unexpected);
    server.request_shutdown();
    try std.testing.expectError(error.ShutdownIncomplete, server.run());
    try std.testing.expectError(error.ShutdownIncomplete, server.shutdown());
    try std.testing.expectError(error.ShutdownIncomplete, server.shutdown());
    server.deinit();
    try std.testing.expect(server.deinitialized);
}

// Existing consumers can exhaustively handle both inferred error sets.
fn check_shutdown_errors(comptime Result: type) void {
    const Errors = @typeInfo(Result).error_union.error_set;
    for (@typeInfo(Errors).error_set.error_names.?) |name| {
        if (std.mem.eql(u8, name, "TimerFailed")) @compileError("TimerFailed breaks exhaustive catches");
    }
}

test "core: shutdown_error_compatibility shutdown" {
    const server: *support.app.app(1) = undefined;
    comptime check_shutdown_errors(@TypeOf(server.shutdown()));
}

test "core: shutdown_error_compatibility run" {
    const server: *support.app.app(1) = undefined;
    comptime check_shutdown_errors(@TypeOf(server.run()));
}

test "tcp: backend socket retirement policy" {
    var conn = tcp.TcpConnection{ .socket = undefined, .closing = true, .read_active = true, .read_cancel_active = true };
    try std.testing.expectEqual(.submit, tcp.close_action(.eager, &conn, false));
    try std.testing.expectEqual(.wait, tcp.close_action(.kqueue, &conn, false));
    try std.testing.expectEqual(.wait, tcp.close_action(.iocp, &conn, false));
    conn.read_active = false;
    conn.read_cancel_active = false;
    try std.testing.expectEqual(.inline_close, tcp.close_action(.iocp, &conn, false));
    try std.testing.expectEqual(.submit, tcp.close_action(.kqueue, &conn, false));
}

const TcpRetirement = struct {
    count: usize = 0,
    retired: bool = false,

    fn record(ctx: *anyopaque, conn: *tcp.TcpConnection) void {
        const trace: *TcpRetirement = @ptrCast(@alignCast(ctx));
        trace.count += 1;
        trace.retired = conn.close_complete and !conn.read_active and !conn.is_writing and
            !conn.read_cancel_active and !conn.write_cancel_active and
            conn.pool_ptr == null and conn.on_close_cb == null;
    }
};

test "tcp: kqueue nested submit preserves active read and committed write descriptors" {
    const xev = @import("xev");
    if (comptime xev.dynamic or !xev.is_kqueue())
        return unsupported("TCP nested submit requires kqueue");

    var event_loop = try loop.init();
    defer loop.deinit(&event_loop);
    var conn: tcp.TcpConnection = undefined;
    var trace = TcpRetirement{};
    var payload = [_]u8{'x'};
    for (0..2) |generation| {
        var pair: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair) != 0)
            return error.SocketPairFailed;
        defer tcp.close_socket(pair[1]);
        conn = .{
            .socket = xev.TCP.initFd(pair[0]),
            .loop = event_loop.get_xev_loop(),
            .pool_ptr = &trace,
            .on_close_cb = TcpRetirement.record,
            .write_queue = &payload,
        };
        if (generation == 0) {
            tcp.read_start(&conn, &event_loop);
            try xev.submit(conn.loop);
        } else {
            // The pre-cancel submit can commit this write before its callback runs.
            conn.write_len = payload.len;
            conn.arm_write();
        }
        tcp.close_connection(&conn);
        tcp.close_connection(&conn);
        // Another connection's pre-cancel submit drains ordinary closes before
        // the next tick has processed the separate cancellation queue.
        try xev.submit(conn.loop);
        try std.testing.expect(std.c.fcntl(pair[0], std.posix.F.GETFD) >= 0);
        try std.testing.expect(!conn.close_complete);
        try std.testing.expectEqual(generation, trace.count);
        try std.testing.expect(if (generation == 0)
            conn.read_active and conn.read_cancel_active
        else
            conn.is_writing and conn.write_cancel_active);

        try loop.run(&event_loop);
        try std.testing.expectEqual(.BADF, std.c.errno(std.c.fcntl(pair[0], std.posix.F.GETFD)));
        try std.testing.expect(trace.retired);
        tcp.release_closed_connection(&conn);
        try std.testing.expectEqual(generation + 1, trace.count);
        if (generation == 1) {
            var received: [2]u8 = undefined;
            const n = try std.posix.read(pair[1], &received);
            try std.testing.expectEqualSlices(u8, &payload, received[0..n]);
        }
    }
}

test "tcp: kqueue waits for both cancellation orders before submitting one close" {
    var conn: tcp.TcpConnection = undefined;
    var trace = TcpRetirement{};
    var submissions: usize = 0;
    for (0..6) |generation| {
        const read = generation / 2 != 1;
        const write = generation / 2 != 0;
        const cancel_first = generation % 2 == 0;
        conn = .{
            .socket = undefined,
            .closing = true,
            .read_active = read,
            .read_cancel_active = read,
            .is_writing = write,
            .write_cancel_active = write,
            .pool_ptr = &trace,
            .on_close_cb = TcpRetirement.record,
        };
        // Treat each submitted close as immediately drained by a nested submit.
        try std.testing.expectEqual(.wait, tcp.close_action(.kqueue, &conn, false));
        if (cancel_first) {
            conn.read_cancel_active = false;
            conn.write_cancel_active = false;
        } else {
            conn.read_active = false;
            conn.is_writing = false;
        }
        try std.testing.expectEqual(.wait, tcp.close_action(.kqueue, &conn, false));
        conn.read_active = false;
        conn.is_writing = false;
        conn.read_cancel_active = false;
        conn.write_cancel_active = false;
        var close_active = false;
        for (0..2) |_| {
            switch (tcp.close_action(.kqueue, &conn, close_active)) {
                .submit => {
                    submissions += 1;
                    close_active = true;
                },
                .wait => {},
                else => return error.PrematureRelease,
            }
        }
        try std.testing.expectEqual(generation + 1, submissions);
        try std.testing.expectEqual(generation, trace.count);
        conn.close_complete = true;
        tcp.release_closed_connection(&conn);
        tcp.release_closed_connection(&conn);
        try std.testing.expect(trace.retired);
        try std.testing.expectEqual(generation + 1, trace.count);
    }
}
