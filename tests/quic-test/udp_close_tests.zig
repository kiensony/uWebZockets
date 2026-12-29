const std = @import("std");
const builtin = @import("builtin");
const xev = @import("xev");
const uwz = @import("test_support").public_api;
const unsupported = @import("../skip.zig").unsupported;
const linux = std.os.linux;

const App = uwz.App(1);
const RawLoop = @FieldType(@FieldType(App, "loop"), "xev_loop");
const Router = @FieldType(App, "router");
const Transport = uwz.udp.quic_transport(Engine);
const StartError = error{ TransportAlreadyStarted, TransportShuttingDown };
const Shutdown = enum { queued, armed, ready, processing };

const Engine = struct {
    starts: usize = 0,
    cooldowns: usize = 0,
    stop_inside: bool = false,
    stopped_inside: bool = false,

    pub fn init() !Engine {
        return .{};
    }

    pub fn start(engine: *Engine, _: *@import("c").SSL_CTX, _: *const Router, _: xev.SocketFd, _: std.Io.net.IpAddress) !void {
        engine.starts += 1;
    }

    pub fn process(engine: *Engine) void {
        if (!engine.stop_inside) return;
        const transport: *Transport = @fieldParentPtr("engine", engine);
        transport.shutdown();
        transport.shutdown();
        engine.stopped_inside = transport.engine_processing and !transport.is_drained();
    }

    pub fn next_timeout_ms(engine: *const Engine) u64 {
        return if (engine.stop_inside) 0 else 60_000;
    }

    pub fn cooldown(engine: *Engine) void {
        engine.cooldowns += 1;
    }

    pub fn process_datagram(_: *Engine, _: []const u8, _: std.Io.net.IpAddress) void {}
    pub fn deinit(_: *Engine) void {}
};

fn fd_status(fd: std.posix.fd_t) linux.E {
    return linux.errno(linux.fcntl(fd, linux.F.GETFD, 0));
}

fn cancel_ready(
    transport: ?*Transport,
    _: *RawLoop,
    _: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    result catch @panic("datagram shutdown timer failed");
    transport.?.shutdown();
    return .disarm;
}

fn shutdown_with_datagram(loop: *RawLoop, transport: *Transport) !void {
    const c = @import("c");
    try loop.run(.no_wait);
    const sender = c.socket(c.AF_INET, c.SOCK_DGRAM, 0);
    if (sender < 0) return error.SocketFailed;
    defer _ = linux.close(sender);
    var address = @import("test_support").quic_api.Sockaddr.init(transport.local_address);
    try std.testing.expectEqual(1, c.sendto(sender, "x", 1, 0, @ptrCast(&address.storage), address.length));
    // The timer queues a cancellation before epoll dispatches this datagram.
    var timer = try xev.Timer.init();
    defer timer.deinit();
    var tick: xev.Completion = .{};
    timer.run(loop, &tick, 0, Transport, transport, cancel_ready);
    try loop.run(.no_wait);
    try std.testing.expect(transport.shutting_down);
}

fn exercise_close(pool: ?*xev.ThreadPool, phase: Shutdown) !void {
    var loop = try RawLoop.init(.{ .entries = 256, .thread_pool = pool });
    defer loop.deinit();
    const router = Router{};
    var transport = try Transport.init(@ptrFromInt(1), &router, "127.0.0.1", 0);
    const fd = xev.udp_fd(transport.socket);
    transport.engine.stop_inside = phase == .processing;
    const result: StartError!void = transport.start(&loop);
    try result;

    if (phase == .armed) try loop.run(.no_wait);
    if (phase == .ready) {
        try shutdown_with_datagram(&loop, &transport);
    } else if (phase != .processing) {
        transport.shutdown();
        transport.shutdown();
    }
    const io = std.testing.io;
    const start = std.Io.Timestamp.now(io, .awake);
    while (!transport.is_drained()) {
        try loop.run(.no_wait);
        if (transport.is_drained()) break;
        if (start.durationTo(.now(io, .awake)).toMilliseconds() >= 5000) return error.DrainTimeout;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(1, transport.engine.starts);
    try std.testing.expectEqual(1, transport.engine.cooldowns);
    try std.testing.expectEqual(phase == .processing, transport.engine.stopped_inside);
    try std.testing.expect(transport.close_started);
    try std.testing.expect(transport.close_complete);

    if (pool == null and xev.backend() == .epoll) {
        try std.testing.expectEqual(linux.E.SUCCESS, fd_status(fd));
        transport.deinit();
        try std.testing.expectEqual(linux.E.BADF, fd_status(fd));
        return;
    }

    // Reuse only a free descriptor so a second close would invalidate the sentinel.
    try std.testing.expectEqual(linux.E.BADF, fd_status(fd));
    const sentinel = std.c.socket(std.posix.AF.INET, std.posix.SOCK.DGRAM, 0);
    if (sentinel < 0) return error.SentinelFailed;
    defer _ = linux.close(sentinel);
    try std.testing.expectEqual(fd, sentinel);
    transport.deinit();
    try std.testing.expectEqual(linux.E.SUCCESS, fd_status(sentinel));
}

fn exercise_epoll(pool: ?*xev.ThreadPool) !void {
    // Restore the process backend after all raw loops have retired.
    const previous = xev.backend();
    try std.testing.expect(xev.prefer(.epoll));
    const result = exercise_phases(pool);
    if (previous != .epoll) try std.testing.expect(xev.prefer(previous));
    try result;
}

fn exercise_phases(pool: ?*xev.ThreadPool) !void {
    for (std.enums.values(Shutdown)) |phase| try exercise_close(pool, phase);
}

test "udp close: borrowed raw loop releases the socket exactly once" {
    if (builtin.os.tag != .linux) return unsupported("UDP raw loop close requires Linux epoll");
    try exercise_epoll(null);
    if (xev.backend() != .epoll) try exercise_close(null, .armed);
}

test "udp close: pooled epoll leaves the reused descriptor intact" {
    if (builtin.os.tag != .linux) return unsupported("UDP pooled close requires Linux epoll");
    var pool = xev.ThreadPool.init(.{ .max_threads = 1 });
    defer {
        pool.shutdown();
        pool.deinit();
    }
    try exercise_epoll(&pool);
}
