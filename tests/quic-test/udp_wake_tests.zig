const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const xev = @import("xev");
const support = @import("test_support");
const unsupported = @import("../skip.zig").unsupported;

const Router = support.radix.Router;
const Hook = *const fn (*anyopaque) void;
const attempts = 4096;

const WakeEngine = struct {
    processes: usize = 0,
    packets: usize = 0,
    cooldowns: usize = 0,
    delay: u64 = 60_000,
    shorten_deadline: bool = false,
    context: ?*anyopaque = null,
    process_hook: ?Hook = null,
    packet_hook: ?Hook = null,

    pub fn init() !WakeEngine {
        return .{};
    }

    pub fn start(_: *WakeEngine, _: *c.SSL_CTX, _: *const Router, _: xev.SocketFd, _: std.Io.net.IpAddress) !void {}
    pub fn deinit(_: *WakeEngine) void {}

    pub fn process(engine: *WakeEngine) void {
        engine.processes += 1;
        if (engine.shorten_deadline) engine.delay = if (engine.processes == 1) 0 else 60_000;
        if (engine.process_hook) |hook| hook(engine.context.?);
    }

    pub fn process_datagram(engine: *WakeEngine, _: []const u8, _: std.Io.net.IpAddress) void {
        engine.packets += 1;
        if (engine.packet_hook) |hook| hook(engine.context.?);
    }

    pub fn next_timeout_ms(engine: *const WakeEngine) u64 {
        return engine.delay;
    }

    pub fn cooldown(engine: *WakeEngine) void {
        engine.cooldowns += 1;
    }
};

const Transport = support.udp.quic_transport(WakeEngine);

const Fixture = struct {
    transport: Transport,
    loop: support.loop.Loop,
    hook_failed: bool = false,
    expired_with_cancel_pending: bool = false,

    fn init(router: *const Router) !Fixture {
        var loop = try init_loop();
        errdefer support.loop.deinit(&loop);
        return .{
            .transport = try Transport.init(@ptrFromInt(1), router, "127.0.0.1", 0),
            .loop = loop,
        };
    }

    fn start(fixture: *Fixture) !void {
        fixture.transport.engine.context = fixture;
        try fixture.transport.start(fixture.loop.get_xev_loop());
    }

    fn tick(fixture: *Fixture, count: usize) !void {
        for (0..count) |_| try fixture.loop.xev_loop.run(.no_wait);
    }

    fn await_processes(fixture: *Fixture, count: usize) !void {
        for (0..attempts) |_| {
            if (fixture.transport.engine.processes >= count) break;
            try fixture.tick(1);
        }
        try std.testing.expectEqual(count, fixture.transport.engine.processes);
    }

    fn drain(fixture: *Fixture) !void {
        fixture.transport.shutdown();
        const deadline = watchdog.toTimestamp(std.testing.io).?;
        while (!fixture.transport.is_drained()) {
            if (deadline.durationFromNow(std.testing.io).raw.nanoseconds <= 0) break;
            try fixture.tick(1);
            // A pooled close needs worker time even if no loop events are ready.
            if (!fixture.transport.is_drained()) try std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake);
        }
        try std.testing.expect(fixture.transport.is_drained());
        try std.testing.expect(!fixture.transport.timer_active);
        try std.testing.expect(!fixture.transport.timer_cancel_active);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.drain() catch @panic("UDP wake fixture did not drain");
        fixture.transport.deinit();
        support.loop.deinit(&fixture.loop);
    }
};

fn init_loop() !support.loop.Loop {
    const requested = std.testing.environ.getAlloc(std.testing.allocator, "UWZ_UDP_WAKE_BACKEND") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return support.loop.init(),
        else => return err,
    };
    defer std.testing.allocator.free(requested);
    if (comptime !xev.dynamic) return error.DynamicBackendRequired;
    const backend: xev.Backend = if (std.mem.eql(u8, requested, "epoll"))
        .epoll
    else if (std.mem.eql(u8, requested, "io_uring"))
        .io_uring
    else
        return error.InvalidRequestedBackend;
    // Forced runs are isolated. Normal loop initialization could re-detect.
    if (!xev.prefer(backend)) return error.RequestedBackendUnavailable;
    try std.testing.expectEqual(backend, xev.backend());

    // support.loop.deinit joins and frees the pool after the fixture moves.
    const pool = if (backend == .epoll) try std.heap.page_allocator.create(xev.ThreadPool) else null;
    if (pool) |worker| worker.* = xev.ThreadPool.init(.{ .max_threads = 1 });
    errdefer if (pool) |worker| {
        worker.shutdown();
        worker.deinit();
        std.heap.page_allocator.destroy(worker);
    };
    return .{
        .xev_loop = try xev.Loop.init(.{ .entries = 256, .thread_pool = pool }),
        .thread_pool = pool,
    };
}

fn request_inside_engine(context: *anyopaque) void {
    const fixture: *Fixture = @ptrCast(@alignCast(context));
    fixture.transport.request_process() catch {
        fixture.hook_failed = true;
    };
}

fn shutdown_inside_engine(context: *anyopaque) void {
    const fixture: *Fixture = @ptrCast(@alignCast(context));
    fixture.transport.shutdown();
}

fn observe_expiration(context: *anyopaque) void {
    const fixture: *Fixture = @ptrCast(@alignCast(context));
    fixture.expired_with_cancel_pending = fixture.transport.timer_cancel_active;
    fixture.transport.engine.delay = 60_000;
}

test "udp wake: queued timer request is deferred and coalesced" {
    var bundle = support.radix.DefaultBundle{};
    var router = try Router.init(bundle.storage());
    var fixture = try Fixture.init(&router);
    defer fixture.deinit();
    try std.testing.expectError(error.NotStarted, fixture.transport.request_process());
    try fixture.start();
    for (0..32) |_| try fixture.transport.request_process();
    try std.testing.expectEqual(@as(usize, 0), fixture.transport.engine.processes);
    try fixture.await_processes(1);
    try fixture.tick(32);
    try std.testing.expectEqual(@as(usize, 1), fixture.transport.engine.processes);
}

test "udp wake: active timer advances without waiting for its old deadline" {
    var bundle = support.radix.DefaultBundle{};
    var router = try Router.init(bundle.storage());
    var fixture = try Fixture.init(&router);
    defer fixture.deinit();
    try fixture.start();
    try fixture.tick(1);
    try fixture.transport.request_process();
    try std.testing.expectEqual(@as(usize, 0), fixture.transport.engine.processes);
    try fixture.await_processes(1);
}

test "udp wake: request during engine processing creates no autonomous pass" {
    var bundle = support.radix.DefaultBundle{};
    var router = try Router.init(bundle.storage());
    var fixture = try Fixture.init(&router);
    defer fixture.deinit();
    fixture.transport.engine.process_hook = request_inside_engine;
    try fixture.start();
    try fixture.transport.request_process();
    try fixture.await_processes(1);
    try fixture.tick(64);
    try std.testing.expect(!fixture.hook_failed);
    try std.testing.expectEqual(@as(usize, 1), fixture.transport.engine.processes);
}

test "udp wake: request during packet dispatch creates no autonomous pass" {
    if (builtin.os.tag != .linux) return unsupported("UDP packet dispatch fixture requires Linux");
    var bundle = support.radix.DefaultBundle{};
    var router = try Router.init(bundle.storage());
    var fixture = try Fixture.init(&router);
    defer fixture.deinit();
    fixture.transport.engine.packet_hook = request_inside_engine;
    try fixture.start();
    const sender = c.socket(c.AF_INET, c.SOCK_DGRAM, 0);
    if (sender < 0) return error.SocketFailed;
    defer _ = std.posix.system.close(sender);
    var address = support.quic_api.Sockaddr.init(fixture.transport.local_address);
    const payload = "wake";
    try std.testing.expectEqual(@as(isize, payload.len), c.sendto(sender, payload.ptr, payload.len, 0, @ptrCast(&address.storage), address.length));
    for (0..attempts) |_| {
        if (fixture.transport.engine.packets != 0) break;
        try fixture.tick(1);
    }
    try std.testing.expectEqual(@as(usize, 1), fixture.transport.engine.packets);
    try fixture.tick(64);
    try std.testing.expect(!fixture.hook_failed);
    try std.testing.expectEqual(@as(usize, 0), fixture.transport.engine.processes);
}

test "udp wake: processing rearms the newly shortened engine deadline" {
    var bundle = support.radix.DefaultBundle{};
    var router = try Router.init(bundle.storage());
    var fixture = try Fixture.init(&router);
    defer fixture.deinit();
    fixture.transport.engine.shorten_deadline = true;
    try fixture.start();
    try fixture.transport.request_process();
    try fixture.await_processes(2);
    try fixture.tick(32);
    try std.testing.expectEqual(@as(usize, 2), fixture.transport.engine.processes);
}

test "iocp-retire: UDP receive" {
    if (builtin.os.tag != .windows)
        return unsupported("UDP receive retirement requires Windows IOCP");
    const iocp = @import("../core-test/iocp_tests.zig");
    var bundle = support.radix.DefaultBundle{};
    var router = try Router.init(bundle.storage());
    var fixture = try Fixture.init(&router);
    defer fixture.deinit();
    try fixture.start();
    const transport = &fixture.transport;
    const fd = xev.udp_fd(transport.socket);
    transport.shutdown();
    transport.shutdown();
    const pending = iocp.expect_pending(fd, transport.close_complete);
    const armed = !transport.is_drained() and
        transport.read_active and transport.read_cancel_active;
    try support.loop.run(&fixture.loop);
    try std.testing.expect(transport.is_drained());
    try pending;
    try std.testing.expect(armed);
    try std.testing.expect(!try iocp.socket_open(fd));
    try std.testing.expect(transport.read_completion.state() == .dead);
    try std.testing.expect(transport.read_cancel_completion.state() == .dead);
    try std.testing.expectEqual(@as(usize, 1), transport.engine.cooldowns);
}

test "udp wake: shutdown drains an outstanding wake cancellation exactly once" {
    var bundle = support.radix.DefaultBundle{};
    var router = try Router.init(bundle.storage());
    var fixture = try Fixture.init(&router);
    defer fixture.deinit();
    try fixture.start();
    try fixture.transport.request_process();
    fixture.transport.shutdown();
    fixture.transport.shutdown();
    try std.testing.expectError(error.ShuttingDown, fixture.transport.request_process());
    try fixture.drain();
    try std.testing.expectEqual(@as(usize, 0), fixture.transport.engine.processes);
    try std.testing.expectEqual(@as(usize, 1), fixture.transport.engine.cooldowns);
}

test "udp wake: shutdown inside processing prevents timer rearm" {
    var bundle = support.radix.DefaultBundle{};
    var router = try Router.init(bundle.storage());
    var fixture = try Fixture.init(&router);
    defer fixture.deinit();
    fixture.transport.engine.process_hook = shutdown_inside_engine;
    try fixture.start();
    try fixture.transport.request_process();
    try fixture.await_processes(1);
    try fixture.drain();
    try std.testing.expectEqual(@as(usize, 1), fixture.transport.engine.cooldowns);
}

test "udp wake: expired io_uring timer retires before its outstanding cancel is reused" {
    if (comptime !xev.dynamic) return unsupported("udp wake requires io_uring");
    var bundle = support.radix.DefaultBundle{};
    var router = try Router.init(bundle.storage());
    var fixture = try Fixture.init(&router);
    defer fixture.deinit();
    if (xev.backend() != .io_uring) return unsupported("udp wake requires io_uring");
    fixture.transport.engine.delay = 0;
    fixture.transport.engine.process_hook = observe_expiration;
    try fixture.start();
    try xev.submit(fixture.loop.get_xev_loop());
    // Let the real kernel deadline complete without dispatching its callback.
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.sleep(io, .fromMilliseconds(2), .awake);
    try fixture.transport.request_process();
    try std.testing.expectEqual(@as(usize, 0), fixture.transport.engine.processes);
    try fixture.await_processes(1);
    try std.testing.expect(fixture.expired_with_cancel_pending);
    try fixture.tick(32);
    try std.testing.expectEqual(@as(usize, 1), fixture.transport.engine.processes);
}

const linux = std.os.linux;

fn descriptor_status(fd: xev.SocketFd) linux.E {
    return linux.errno(linux.fcntl(fd, linux.F.GETFD, 0));
}

test "udp wake: isolated backend closes the started socket" {
    if (builtin.os.tag != .linux) return unsupported("UDP descriptor check requires Linux");
    // Only the filtered backend process can exclude unrelated descriptor reuse.
    if (!try std.testing.environ.contains(std.testing.allocator, "UWZ_UDP_WAKE_BACKEND"))
        return unsupported("UDP descriptor check requires an isolated UWZ_UDP_WAKE_BACKEND run");
    var bundle = support.radix.DefaultBundle{};
    var router = try Router.init(bundle.storage());
    const fd = blk: {
        var fixture = try Fixture.init(&router);
        defer fixture.deinit();
        try fixture.start();
        const fd = xev.udp_fd(fixture.transport.socket);
        try std.testing.expectEqual(linux.E.SUCCESS, descriptor_status(fd));
        break :blk fd;
    };
    try std.testing.expectEqual(linux.E.BADF, descriptor_status(fd));
}

const WorkerGate = struct {
    task: xev.ThreadPool.Task = .{ .callback = hold },
    entered: std.Io.Event = .unset,
    pending: std.Io.Event = .unset,
    abort: std.Io.Event = .unset,
    released: std.Io.Event = .unset,

    fn hold(task: *xev.ThreadPool.Task) void {
        const gate: *WorkerGate = @fieldParentPtr("task", task);
        gate.entered.set(std.testing.io);
        // Only a normal timeout after pending can satisfy the release assertion.
        gate.pending.waitTimeout(std.testing.io, watchdog) catch return;
        // Emulate a busy worker. Release independently even if drain blocks.
        gate.abort.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |err| {
            if (err == error.Timeout) gate.released.set(std.testing.io);
        };
    }
};

const watchdog: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };

test "udp wake: drain waits for a busy epoll close worker" {
    if (comptime builtin.os.tag != .linux or !xev.dynamic)
        return unsupported("udp wake requires epoll");
    if (!try std.testing.environ.contains(std.testing.allocator, "UWZ_UDP_WAKE_BACKEND"))
        return unsupported("UDP close worker requires an isolated UWZ_UDP_WAKE_BACKEND run");
    var bundle = support.radix.DefaultBundle{};
    var router = try Router.init(bundle.storage());
    var gate = WorkerGate{};
    var fixture = try Fixture.init(&router);
    defer fixture.deinit();
    if (xev.backend() != .epoll) return unsupported("udp wake requires epoll");
    const pool = fixture.loop.thread_pool orelse return error.MissingThreadPool;
    try std.testing.expectEqual(1, pool.max_threads);
    defer {
        gate.abort.set(std.testing.io);
        gate.pending.set(std.testing.io);
    }
    pool.schedule(xev.ThreadPool.Batch.from(&gate.task));
    try gate.entered.waitTimeout(std.testing.io, watchdog);
    try fixture.start();
    fixture.transport.shutdown();
    const t = &fixture.transport;
    const deadline = watchdog.toTimestamp(std.testing.io).?;
    while (t.timer_active or t.timer_cancel_active or t.read_cancel_active) {
        if (deadline.durationFromNow(std.testing.io).raw.nanoseconds <= 0) break;
        try fixture.tick(1);
    }
    try std.testing.expect(t.close_started);
    try std.testing.expect(!t.close_complete);
    try std.testing.expect(t.close_completion.state() == .active);
    try std.testing.expect(!t.read_cancel_active);
    try std.testing.expect(!t.is_drained());
    try std.testing.expect(!t.timer_active);
    try std.testing.expect(!t.timer_cancel_active);
    const fd = xev.udp_fd(t.socket);
    try std.testing.expectEqual(linux.E.SUCCESS, descriptor_status(fd));
    gate.pending.set(std.testing.io);
    try fixture.drain();
    try std.testing.expect(gate.released.isSet());
    try std.testing.expectEqual(linux.E.BADF, descriptor_status(fd));
}
