//! Controls the handoff between worker startup, cross-thread posts and teardown.

const std = @import("std");
const support = @import("test_support");
const wake_guard = support.wake_guard;
const runtime = @import("runtime_backend.zig");
const xev = @import("xev");
const testing = std.testing;

const TestApp = support.app.configured_app_with_timeout(1, 1024, 4096, 0);
const Inbox = support.cluster.message_queue(1024);

const Runner = struct {
    ready: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn tick(
        runner: ?*Runner,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        result catch @panic("startup timer failed");
        runner.?.ready.store(true, .release);
        return .disarm;
    }

    fn run(runner: *Runner, app: *TestApp) void {
        defer runner.done.store(true, .release);
        app.run() catch |err| {
            runner.failure = err;
        };
    }
};

test "event loop: wake matrix: request before arm is observed and late requests cannot post" {
    try runtime.before_app();
    var server = try TestApp.init(testing.io);
    defer server.deinit();
    try testing.expectEqual(0, server.wakeup_guard.state.load(.acquire));
    server.request_shutdown();
    try server.run();
    try testing.expect(server.shutting_down);
    try testing.expect(!server.cluster_wakeup_active);
    try testing.expectEqual(0, server.wakeup_guard.state.load(.acquire));
    var inbox = Inbox{};
    try testing.expectError(error.ApplicationUnavailable, server.attach_cluster_inbox(&inbox));
    try server.deinit_checked();
    try testing.expectError(error.ApplicationUnavailable, server.attach_cluster_inbox(&inbox));
    server.request_shutdown();
    try testing.expect(!server.notify_cluster_delivery());

    var worker = try TestApp.init(testing.io);
    defer worker.deinit();
    worker.cluster_wakeup = try xev.Async.init();
    const original = worker.cluster_wakeup.?;
    try worker.attach_cluster_inbox(&inbox);
    if (comptime xev.dynamic) {
        switch (xev.backend()) {
            inline else => |tag| try testing.expectEqual(
                @field(original.backend, @tagName(tag)).fd,
                @field(worker.cluster_wakeup.?.backend, @tagName(tag)).fd,
            ),
        }
    }
    try testing.expectError(error.ClusterAlreadyAttached, worker.attach_cluster_inbox(&inbox));
    worker.request_shutdown();
    try worker.run();
    try testing.expect(!worker.cluster_wakeup_active);
}

const Prearmed = struct {
    server: *TestApp,
    posted: bool = false,
    inbox: Inbox = .{},

    fn tick(
        context: ?*Prearmed,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        result catch @panic("wakeup probe timer failed");
        const probe = context.?;
        testing.expectError(error.ApplicationUnavailable, probe.server.attach_cluster_inbox(&probe.inbox)) catch
            @panic("a running app cannot replace its published notifier");
        probe.posted = probe.server.notify_cluster_delivery();
        // Drive shutdown from the owner even if the post was lost.
        probe.server.shutdown() catch @panic("wakeup probe failed to shut down");
        return .disarm;
    }
};

test "event loop: wake matrix: standalone apps publish a preallocated notifier" {
    try runtime.before_app();
    var server = try TestApp.init(testing.io);
    defer server.deinit();
    server.cluster_wakeup = try xev.Async.init();
    var probe = Prearmed{ .server = &server };
    var timer = try xev.Timer.init();
    defer timer.deinit();
    var completion: xev.Completion = .{};
    timer.run(server.loop.get_xev_loop(), &completion, 0, Prearmed, &probe, Prearmed.tick);
    try server.run();
    try testing.expect(probe.posted);
    try testing.expect(!server.cluster_wakeup_active);
    if (comptime xev.dynamic and @import("builtin").os.tag == .linux) {
        if (xev.backend() == .epoll) {
            try reject_duplicate_wait(true);
            try reject_duplicate_wait(false);
        }
    }
}

// Force EPOLL_CTL_ADD to fail inline while libxev is submitting the wait.
// With an earlier accept in the batch this also cancels during submission.
fn reject_duplicate_wait(listen: bool) !void {
    const linux = std.os.linux;
    var server = try TestApp.init(testing.io);
    defer server.deinit();
    if (listen) try server.listen("127.0.0.1", 0);
    server.cluster_wakeup = try xev.Async.init();
    const epfd = server.loop.xev_loop.backend.epoll.fd;
    const fd = server.cluster_wakeup.?.backend.epoll.fd;
    var event = linux.epoll_event{ .events = 0, .data = .{ .fd = fd } };
    try testing.expectEqual(.SUCCESS, linux.errno(linux.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, fd, &event)));
    try testing.expectError(error.FileDescriptorAlreadyPresentInSet, server.run());
    try testing.expect(server.shutting_down);
    try testing.expect(!server.cluster_wakeup_active);
    try testing.expectEqual(0, server.wakeup_guard.state.load(.acquire));
    if (listen) try testing.expect(server.listeners[0].is_drained());
    try testing.expectError(error.ApplicationUnavailable, server.run());
    try server.deinit_checked();
}

test "event loop: wake matrix: a worker waits for the last posting thread before retirement" {
    try runtime.before_app();
    var server = try TestApp.init(testing.io);
    defer server.deinit();
    var runner = Runner{};
    var timer = try xev.Timer.init();
    defer timer.deinit();
    var completion: xev.Completion = .{};
    timer.run(server.loop.get_xev_loop(), &completion, 0, Runner, &runner, Runner.tick);
    const thread = try std.Thread.spawn(.{}, Runner.run, .{ &runner, &server });
    const handoff = check_last_post(&server, &runner);
    server.request_shutdown();
    thread.join();
    try handoff;
    if (runner.failure) |err| return err;
    try testing.expect(runner.done.load(.acquire));
    try testing.expect(!server.cluster_wakeup_active);
    try testing.expect(!server.notify_cluster_delivery());
}

fn check_last_post(server: *TestApp, runner: *Runner) !void {
    const start = std.Io.Timestamp.now(testing.io, .awake);
    while (!runner.ready.load(.acquire)) {
        if (runner.done.load(.acquire)) return error.LoopExitedBeforeArm;
        if (start.durationTo(.now(testing.io, .awake)).toSeconds() >= 10) return error.StartupTimeout;
        std.atomic.spinLoopHint();
    }
    // A held borrow models the point between acquiring the notifier and
    // posting to it. Teardown must exclude new senders without invalidating it.
    if (!wake_guard.acquire(&server.wakeup_guard)) return error.NotifierMissing;
    defer wake_guard.release(&server.wakeup_guard);
    server.request_shutdown();
    while (wake_guard.acquire(&server.wakeup_guard)) {
        wake_guard.release(&server.wakeup_guard);
        if (runner.done.load(.acquire)) return error.WakeupStillPublished;
        if (start.durationTo(.now(testing.io, .awake)).toSeconds() >= 20) return error.ShutdownTimeout;
        std.atomic.spinLoopHint();
    }
    try testing.expect(!runner.done.load(.acquire));
    try server.cluster_wakeup.?.notify();
    try testing.expect(!server.notify_cluster_delivery());
}
