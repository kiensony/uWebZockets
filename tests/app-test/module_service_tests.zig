const std = @import("std");
const unsupported = @import("../skip.zig").unsupported;
const support = @import("test_support");
const service = support.public_api.modules;

const Probe = struct {
    events: *[32]u8,
    event_count: *usize,
    id: u8,
    starts: usize = 0,
    stops: usize = 0,
    deinits: usize = 0,
    ready: bool = false,
    fail: bool = false,
    worker_index: usize = 0,

    fn hooks(self: *Probe, name: []const u8) service.ServiceHooks {
        return .{ .name = name, .context = self, .start = start, .stop = stop, .ready = readiness, .deinit = deinit };
    }

    fn start(context: *anyopaque, worker: *const service.WorkerContext) service.ServiceError!void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.starts += 1;
        self.worker_index = worker.worker_index;
        self.record(self.id);
        if (self.fail) return error.Unexpected;
    }

    fn stop(context: *anyopaque, _: *const service.WorkerContext) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.stops += 1;
        self.record(self.id + 10);
    }

    fn quiesce(context: *anyopaque, deadline_ms: u64) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        std.debug.assert(deadline_ms == 100);
        self.record(self.id + 30);
    }

    fn readiness(context: *anyopaque) ?[]const u8 {
        const self: *Probe = @ptrCast(@alignCast(context));
        return if (self.ready) null else "connection pending";
    }

    fn deinit(context: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.deinits += 1;
        self.record(self.id + 20);
    }

    fn record(self: *Probe, event: u8) void {
        self.events[self.event_count.*] = event;
        self.event_count.* += 1;
    }
};

fn worker_context(marker: *u8) service.WorkerContext {
    return .{ .worker_index = 3, .io = std.testing.io, .loop = marker, .config = marker };
}

test "modules: lifecycle preserves registration and reverse shutdown ordering" {
    var events: [32]u8 = undefined;
    var count: usize = 0;
    var first = Probe{ .events = &events, .event_count = &count, .id = 1 };
    var second = Probe{ .events = &events, .event_count = &count, .id = 2 };
    var registry = service.Registry{};
    var marker: u8 = 0;
    const worker = worker_context(&marker);
    try registry.provide(first.hooks("first"));
    try registry.provide(second.hooks("second"));
    try registry.start(&worker);
    try std.testing.expectEqual(@as(usize, 3), first.worker_index);
    try std.testing.expectEqualStrings("first", registry.readiness().?.name);
    first.ready = true;
    try std.testing.expectEqualStrings("second", registry.readiness().?.name);
    second.ready = true;
    try std.testing.expect(registry.readiness() == null);
    registry.stop(&worker);
    registry.stop(&worker);
    registry.deinit();
    registry.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 12, 11, 22, 21 }, events[0..count]);
    try std.testing.expectEqual(@as(usize, 1), first.starts);
    try std.testing.expectEqual(@as(usize, 1), first.stops);
    try std.testing.expectEqual(@as(usize, 1), first.deinits);
}

test "modules: quiesce notifies dependents first and never extends the deadline" {
    var events: [32]u8 = undefined;
    var count: usize = 0;
    var provider = Probe{ .events = &events, .event_count = &count, .id = 1 };
    var owner = Probe{ .events = &events, .event_count = &count, .id = 2 };
    var registry = service.Registry{};
    var marker: u8 = 0;
    const worker = worker_context(&marker);
    var provider_hooks = provider.hooks("provider");
    provider_hooks.quiesce = Probe.quiesce;
    var owner_hooks = owner.hooks("owner");
    owner_hooks.quiesce = Probe.quiesce;
    try registry.provide(provider_hooks);
    try registry.provide(owner_hooks);
    try registry.start(&worker);
    registry.quiesce(100);
    registry.quiesce(200);
    try std.testing.expect(registry.drained());
    registry.stop(&worker);
    registry.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 32, 31, 12, 11, 22, 21 }, events[0..count]);
}

test "modules: start failure rolls back partial start and preserves first failure" {
    var events: [32]u8 = undefined;
    var count: usize = 0;
    var first = Probe{ .events = &events, .event_count = &count, .id = 1 };
    var second = Probe{ .events = &events, .event_count = &count, .id = 2, .fail = true };
    var registry = service.Registry{};
    var marker: u8 = 0;
    const worker = worker_context(&marker);
    try registry.provide(first.hooks("first"));
    try registry.provide(second.hooks("database"));
    try std.testing.expectError(error.Unexpected, registry.start(&worker));
    try std.testing.expectEqualStrings("database", registry.failure.?.name);
    try std.testing.expectEqual(error.Unexpected, registry.failure.?.err);
    registry.stop(&worker);
    registry.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 12, 11, 22, 21 }, events[0..count]);
}

test "modules: registration has fixed capacity and rejects late changes" {
    var events: [32]u8 = undefined;
    var count: usize = 0;
    var probe = Probe{ .events = &events, .event_count = &count, .id = 1 };
    var registry = service.Registry{};
    try registry.provide(probe.hooks("database"));
    try std.testing.expectError(error.DuplicateService, registry.provide(probe.hooks("database")));
    try std.testing.expectError(error.InvalidServiceName, registry.provide(probe.hooks("")));
    try std.testing.expectError(error.InvalidServiceName, registry.provide(probe.hooks("user:password")));
    var marker: u8 = 0;
    const worker = worker_context(&marker);
    try registry.start(&worker);
    try std.testing.expectError(error.ServiceRegistrationClosed, registry.provide(probe.hooks("late")));
    try std.testing.expectError(error.ServiceAlreadyStarted, registry.start(&worker));
    registry.stop(&worker);
    registry.deinit();
}

test "modules: capacity and readiness limits are enforced without allocation" {
    var events: [32]u8 = undefined;
    var count: usize = 0;
    var probe = Probe{ .events = &events, .event_count = &count, .id = 1 };
    var registry = service.Registry{};
    var names: [service.max_services][16]u8 = undefined;
    for (&names, 0..) |*buffer, index| {
        const name = try std.fmt.bufPrint(buffer, "resource_{d}", .{index});
        var hooks = probe.hooks(name);
        hooks.deinit = null;
        try registry.provide(hooks);
    }
    try std.testing.expectError(error.ServiceCapacityReached, registry.provide(probe.hooks("overflow")));
    var marker: u8 = 0;
    const worker = worker_context(&marker);
    registry.hooks[0].ready = long_readiness;
    try registry.start(&worker);
    const status = registry.readiness().?;
    try std.testing.expect(status.reason.len <= service.max_reason_bytes);
    try std.testing.expectEqualStrings("service readiness reason exceeds limit", status.reason);
    registry.stop(&worker);
    registry.deinit();
}

fn long_readiness(_: *anyopaque) ?[]const u8 {
    return @import("test_support").repeat_fixture("x", (service.max_reason_bytes + 1));
}

const TestApp = support.app.configured_app_with_timeout(1, 1024, 4096, 0);
const xev = @import("xev");

const PollOutcome = enum { canceled, expired };

const LoopProbe = struct {
    app: *TestApp,
    wakeup: ?xev.Async = null,
    completion: xev.Completion = .{},
    starts: usize = 0,
    stops: usize = 0,
    deinits: usize = 0,
    active: bool = false,
    stopping: bool = false,
    start_bound: bool = false,
    stop_drained_http: bool = false,
    fail: bool = false,
    request_stop: bool = true,
    direct_shutdown: bool = false,
    observed_worker_index: usize = 0,
    start_thread: ?std.Thread.Id = null,
    stop_thread: ?std.Thread.Id = null,
    poll_outcome: ?PollOutcome = null,
    poll_ticks: usize = 0,
    poll_drained_at_stop: bool = false,
    poll_cancel_requested: bool = false,
    canceled_ticks: usize = 0,
    removal_callbacks: usize = 0,
    removal_result: xev.CancelError!void = {},
    disarmed_poll: xev.Completion = .{},
    cancel_completion: xev.Completion = .{},
    complete_readiness: bool = false,
    startup_completed: bool = false,
    readiness_observed: bool = false,
    asynchronous_failure: bool = false,
    startup_failed: bool = false,

    fn hooks(self: *LoopProbe, name: []const u8) service.ServiceHooks {
        return .{ .name = name, .context = self, .start = start, .stop = stop, .ready = readiness, .failed = failure, .deinit = deinit };
    }

    fn start(context: *anyopaque, worker: *const service.WorkerContext) service.ServiceError!void {
        const self: *LoopProbe = @ptrCast(@alignCast(context));
        self.starts += 1;
        self.observed_worker_index = worker.worker_index;
        self.start_thread = std.Thread.getCurrentId();
        self.start_bound = self.app.listener_count != 0 and worker.loop == @as(*anyopaque, &self.app.loop) and worker.scheduler != null;
        if (self.fail) return error.AuthenticationFailed;
        self.wakeup = xev.Async.init() catch return error.Unexpected;
        self.active = true;
        self.wakeup.?.wait(self.app.loop.get_xev_loop(), &self.completion, LoopProbe, self, on_wakeup);
        if (self.complete_readiness or self.asynchronous_failure) self.wakeup.?.notify() catch return error.Unexpected;
        if (self.direct_shutdown) {
            self.app.shutdown() catch return error.Unexpected;
            return;
        }
        if (self.request_stop) self.app.request_shutdown();
    }

    fn stop(context: *anyopaque, _: *const service.WorkerContext) void {
        const self: *LoopProbe = @ptrCast(@alignCast(context));
        self.stops += 1;
        self.stop_thread = std.Thread.getCurrentId();
        self.stopping = true;
        self.poll_drained_at_stop = !self.app.service_timer_active and self.app.service_completion.state() == .dead;
        self.stop_drained_http = self.app.pool.count_active() == 0;
        if (self.app.scheduler) |*scheduler| self.stop_drained_http = self.stop_drained_http and !scheduler.active;
        for (self.app.listeners[0..self.app.listener_count]) |*listener| {
            self.stop_drained_http = self.stop_drained_http and listener.close_complete;
        }
        if (self.wakeup) |*wakeup| wakeup.notify() catch @panic("test module wakeup failed");
    }

    fn on_wakeup(
        user_data: ?*LoopProbe,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Async.WaitError!void,
    ) xev.CallbackAction {
        const self = user_data.?;
        result catch @panic("test module wakeup completion failed");
        if (!self.stopping) {
            if (self.complete_readiness) self.startup_completed = true;
            if (self.asynchronous_failure) self.startup_failed = true;
            if (self.poll_outcome) |outcome| {
                if (self.poll_cancel_requested) self.deliver_cancellation() else self.remove_poll(outcome);
            }
            return .rearm;
        }
        self.active = false;
        return .disarm;
    }

    fn remove_poll(self: *LoopProbe, outcome: PollOutcome) void {
        const loop = self.app.loop.get_xev_loop();
        const timer = self.app.service_timer.?;
        std.debug.assert(!self.poll_cancel_requested);
        std.debug.assert(!self.app.service_timer_active);
        std.debug.assert(self.app.service_completion.state() == .dead);
        self.poll_cancel_requested = true;
        const target = &self.app.service_completion;
        if (outcome == .canceled) {
            // Save the first tick's callback while disarmed. Park the actual poll
            // for removal so scheduling cannot race the 1 ms service deadline.
            self.disarmed_poll = target.*;
            self.app.service_timer_active = true;
            timer.run(loop, target, std.time.ms_per_day, LoopProbe, self, on_timer_canceled);
            xev.submit(loop) catch |err| @panic(@errorName(err));
            std.debug.assert(target.state() == .active);
        }
        timer.cancel(loop, target, &self.cancel_completion, LoopProbe, self, on_poll_canceled);
    }

    fn on_timer_canceled(
        user_data: ?*LoopProbe,
        _: *xev.Loop,
        target: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const self = user_data.?;
        if (result) @panic("expected canceled timer") else |err| {
            if (err != error.Canceled) @panic(@errorName(err));
        }
        std.debug.assert(target == &self.app.service_completion);
        std.debug.assert(self.app.service_timer_active);
        self.canceled_ticks += 1;
        self.notify_when_settled();
        return .disarm;
    }

    fn notify_when_settled(self: *LoopProbe) void {
        // Either callback can arrive first. Reuse the poll only on a later wakeup.
        if (self.canceled_ticks == 0 or self.removal_callbacks == 0) return;
        self.wakeup.?.notify() catch @panic("test module wakeup failed");
    }

    fn deliver_cancellation(self: *LoopProbe) void {
        const loop = self.app.loop.get_xev_loop();
        const poll = &self.app.service_completion;
        std.debug.assert(poll.state() == .dead);
        std.debug.assert(self.cancel_completion.state() == .dead);
        std.debug.assert(self.app.service_timer_active);
        std.debug.assert(!self.app.shutting_down);
        const saved = &self.disarmed_poll;
        const action = if (comptime xev.dynamic) switch (saved.value) {
            inline else => |*inner, tag| inner.callback(
                inner.userdata,
                &@field(loop.backend, @tagName(tag)),
                &@field(poll.value, @tagName(tag)),
                .{ .timer = .cancel },
            ),
        } else saved.callback(saved.userdata, loop, poll, .{ .timer = .cancel });
        std.debug.assert(action == .disarm);
        std.debug.assert(self.app.shutting_down);
        // arm_service_poll refuses to enqueue while the old active flag is set.
        // A fresh live completion proves that cancellation cleared it first.
        std.debug.assert(poll.state() == .active);
        std.debug.assert(self.app.service_timer_active);
    }

    fn on_poll_canceled(
        user_data: ?*LoopProbe,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.CancelError!void,
    ) xev.CallbackAction {
        const self = user_data.?;
        self.removal_callbacks += 1;
        self.removal_result = result;
        if (self.poll_outcome == .expired) {
            // An expired timer cannot deliver cancellation to start shutdown.
            self.app.request_shutdown();
            return .disarm;
        }
        result catch |err| @panic(@errorName(err));
        self.notify_when_settled();
        return .disarm;
    }

    fn readiness(context: *anyopaque) ?[]const u8 {
        const self: *LoopProbe = @ptrCast(@alignCast(context));
        if (self.asynchronous_failure) return "resource authentication pending";
        if (self.complete_readiness) {
            if (!self.startup_completed) return "resource startup pending";
            self.readiness_observed = true;
            self.app.request_shutdown();
        }
        // Leave the first poll disarmed before the wakeup submits removal.
        if (self.poll_outcome != null) {
            self.poll_ticks += 1;
            self.wakeup.?.notify() catch @panic("test module wakeup failed");
        }
        return null;
    }

    fn failure(context: *anyopaque) ?service.ServiceError {
        const self: *LoopProbe = @ptrCast(@alignCast(context));
        return if (self.startup_failed) error.AuthenticationFailed else null;
    }

    fn fail_after_tcp_drain(context: *anyopaque) ?service.ServiceError {
        const self: *LoopProbe = @ptrCast(@alignCast(context));
        return if (self.app.listeners[0].is_drained()) error.AuthenticationFailed else null;
    }

    fn deinit(context: *anyopaque) void {
        const self: *LoopProbe = @ptrCast(@alignCast(context));
        std.debug.assert(!self.active);
        self.deinits += 1;
        if (self.wakeup) |*wakeup| wakeup.deinit();
        self.wakeup = null;
    }
};

test "modules: App starts bound owners and drains their tasks before deinit" {
    var app = try TestApp.init(std.testing.io);
    var probe = LoopProbe{ .app = &app };
    defer app.deinit();
    try app.provide(probe.hooks("loop_resource"));
    try std.testing.expect(app.service_readiness() != null);
    try app.listen("127.0.0.1", 0);
    try app.run();
    try std.testing.expect(probe.start_bound);
    try std.testing.expect(probe.stop_drained_http);
    try std.testing.expect(!probe.active);
    try std.testing.expectEqual(@as(usize, 1), probe.starts);
    try std.testing.expectEqual(@as(usize, 1), probe.stops);
    try std.testing.expectEqual(@as(usize, 0), probe.deinits);
    app.deinit();
    try std.testing.expectEqual(@as(usize, 1), probe.deinits);
    app.deinit();
    try std.testing.expectEqual(@as(usize, 1), probe.deinits);
}

test "modules: direct shutdown in a start hook does not arm a late wakeup" {
    var app = try TestApp.init(std.testing.io);
    var probe = LoopProbe{ .app = &app, .direct_shutdown = true };
    defer app.deinit();
    try app.provide(probe.hooks("stop_on_start"));
    try app.listen("127.0.0.1", 0);
    try app.run();
    try std.testing.expect(probe.stop_drained_http);
    try std.testing.expect(!probe.active);
    try std.testing.expectEqual(1, probe.starts);
    try std.testing.expectEqual(1, probe.stops);
}

/// A dependent service releases its work asynchronously through the worker wheel.
const DrainProbe = struct {
    sql: *LoopProbe,
    release_timer: support.timer_wheel.TimerNode = .{},
    release: bool = true,
    direct_shutdown: bool = false,
    started: bool = false,
    quiesced: usize = 0,
    checks: usize = 0,
    deadline_ms: u64 = 0,
    released: bool = false,
    stopped_ms: u64 = 0,

    fn hooks(self: *DrainProbe) service.ServiceHooks {
        return .{
            .name = "dependent",
            .context = self,
            .start = start,
            .quiesce = quiesce,
            .drained = drained,
            .stop = stop,
        };
    }

    fn start(context: *anyopaque, _: *const service.WorkerContext) service.ServiceError!void {
        const self: *DrainProbe = @ptrCast(@alignCast(context));
        if (self.direct_shutdown) self.sql.app.shutdown() catch return error.Unexpected;
        self.started = true;
    }

    fn quiesce(context: *anyopaque, deadline_ms: u64) void {
        const self: *DrainProbe = @ptrCast(@alignCast(context));
        const app = self.sql.app;
        std.debug.assert(self.started);
        std.debug.assert(app.shutting_down);
        std.debug.assert(!app.scheduler.?.stopping);
        self.quiesced += 1;
        self.deadline_ms = deadline_ms;
        if (app.drain_window) |window| std.debug.assert(window.deadline_ms == deadline_ms);
        app.shutdown() catch @panic("repeated shutdown failed");
        if (self.release) app.scheduler.?.schedule_after(&self.release_timer, 25, on_release, self);
    }

    fn on_release(context: *anyopaque) void {
        const self: *DrainProbe = @ptrCast(@alignCast(context));
        std.debug.assert(self.sql.active);
        std.debug.assert(!self.sql.stopping);
        std.debug.assert(self.stopped_ms == 0);
        self.released = true;
    }

    fn drained(context: *anyopaque) bool {
        const self: *DrainProbe = @ptrCast(@alignCast(context));
        std.debug.assert(self.quiesced == 1);
        self.checks += 1;
        return self.released;
    }

    fn stop(context: *anyopaque, _: *const service.WorkerContext) void {
        const self: *DrainProbe = @ptrCast(@alignCast(context));
        const scheduler = &self.sql.app.scheduler.?;
        std.debug.assert(!self.sql.stopping);
        self.stopped_ms = scheduler.current_time_ms();
        _ = scheduler.cancel(&self.release_timer);
    }
};

test "modules: service drain keeps the wheel and SQL owner alive after TCP work ends" {
    for ([_]bool{ false, true }) |direct_shutdown| {
        var app = try TestApp.init(std.testing.io);
        var sql = LoopProbe{
            .app = &app,
            .request_stop = false,
            .complete_readiness = !direct_shutdown,
        };
        var probe = DrainProbe{ .sql = &sql, .direct_shutdown = direct_shutdown };
        defer app.deinit();
        try app.provide(sql.hooks("sql"));
        try app.provide(probe.hooks());
        try app.listen("127.0.0.1", 0);
        const before = app.scheduler.?.current_time_ms();
        try app.run();
        try std.testing.expectEqual(!direct_shutdown, sql.readiness_observed);
        try std.testing.expectEqual(1, probe.quiesced);
        try std.testing.expect(probe.checks > 0);
        try std.testing.expect(probe.deadline_ms >= before + app.worker_config.drain_grace_ms);
        try std.testing.expect(probe.released);
        try std.testing.expect(probe.stopped_ms < probe.deadline_ms);
        try std.testing.expect(sql.stop_drained_http and !sql.active);
    }
}

test "modules: service drain runs on a QUIC worker without a TCP listener" {
    var app = try TestApp.init_http3_ephemeral(std.testing.io);
    var sql = LoopProbe{ .app = &app };
    var probe = DrainProbe{ .sql = &sql };
    defer app.deinit();
    try app.provide(sql.hooks("sql"));
    try app.provide(probe.hooks());
    try std.testing.expectError(error.ServiceListenerRequired, app.run());
    try app.listen_udp("127.0.0.1", 0);
    try app.run();
    try std.testing.expectEqual(1, probe.quiesced);
    try std.testing.expect(probe.released);
    try std.testing.expect(app.quic_transport.?.is_drained());
    try std.testing.expect(sql.stop_drained_http and !sql.active);
}

test "modules: service drain forces cancellation at the original deadline including zero grace" {
    for ([_]u64{ 0, 25 }) |grace_ms| {
        var app = try TestApp.init(std.testing.io);
        app.worker_config.drain_grace_ms = grace_ms;
        var sql = LoopProbe{ .app = &app };
        var probe = DrainProbe{ .sql = &sql, .release = false };
        defer app.deinit();
        try app.provide(sql.hooks("sql"));
        try app.provide(probe.hooks());
        try app.listen("127.0.0.1", 0);
        const before = app.scheduler.?.current_time_ms();
        try app.run();
        try std.testing.expectEqual(1, probe.quiesced);
        try std.testing.expect(probe.deadline_ms >= before + grace_ms);
        try std.testing.expect(probe.stopped_ms >= probe.deadline_ms);
        if (grace_ms == 0) try std.testing.expectEqual(0, probe.checks);
        try std.testing.expect(!probe.released);
        try std.testing.expect(sql.stop_drained_http and !sql.active);
    }
}

test "modules: a startup failure during service drain cancels the wait before stopping owners" {
    var app = try TestApp.init(std.testing.io);
    var sql = LoopProbe{ .app = &app };
    var probe = DrainProbe{ .sql = &sql, .release = false };
    defer app.deinit();
    var hooks = sql.hooks("sql");
    hooks.failed = LoopProbe.fail_after_tcp_drain;
    try app.provide(hooks);
    try app.provide(probe.hooks());
    try app.listen("127.0.0.1", 0);
    try std.testing.expectError(error.AuthenticationFailed, app.run());
    try std.testing.expectEqual(1, probe.quiesced);
    try std.testing.expect(probe.stopped_ms < probe.deadline_ms);
    try std.testing.expect(sql.poll_drained_at_stop);
    try std.testing.expect(sql.stop_drained_http and !sql.active);
    try std.testing.expectEqual(1, sql.stops);
}

// Independent of the wheel under test, so a missed notification cannot hang run().
const DriverFailure = struct {
    service_probe: *LoopProbe,
    timer: xev.Timer,
    completion: xev.Completion = .{},
    injected: bool = false,
    watchdog: bool = false,
    ticks: usize = 0,

    fn arm(self: *DriverFailure) void {
        const loop = self.service_probe.app.loop.get_xev_loop();
        self.timer.run(loop, &self.completion, 5, DriverFailure, self, tick);
    }

    fn tick(
        user_data: ?*DriverFailure,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        result catch @panic("driver failure watchdog timer failed");
        const self = user_data.?;
        const app = self.service_probe.app;
        if (app.shutting_down) return .disarm;
        self.ticks += 1;
        if (self.ticks == 100) {
            self.watchdog = true;
            app.request_shutdown();
            return .disarm;
        }
        if (!self.injected and !app.service_timer_active) {
            std.debug.assert(!app.scheduler.?.active);
            self.injected = true;
            self.service_probe.startup_failed = true;
            app.scheduler.?.record_tick_error(error.Unexpected);
        }
        self.arm();
        return .disarm;
    }
};

test "modules: terminal wheel failure wakes a worker after readiness polling stops" {
    var app = try TestApp.init(std.testing.io);
    var probe = LoopProbe{ .app = &app, .request_stop = false };
    var failure = DriverFailure{ .service_probe = &probe, .timer = try xev.Timer.init() };
    defer failure.timer.deinit();
    defer app.deinit();
    try app.provide(probe.hooks("wheel_owner"));
    try app.listen("127.0.0.1", 0);
    failure.arm();
    try std.testing.expectError(error.ShutdownIncomplete, app.run());
    try std.testing.expect(failure.injected and !failure.watchdog);
    try std.testing.expectEqualStrings("wheel_owner", app.service_failure().?.name);
    try std.testing.expectEqual(1, probe.stops);
    try std.testing.expect(probe.stop_drained_http and !probe.active);
    try std.testing.expect(!app.service_timer_active);
}

test "modules: shutdown reports scheduler failure after the active service drains" {
    var app = try TestApp.init(std.testing.io);
    var probe = LoopProbe{ .app = &app };
    defer app.deinit();
    try app.provide(probe.hooks("loop_resource"));
    try app.listen("127.0.0.1", 0);
    try std.testing.expect(!app.scheduler.?.active);
    app.scheduler.?.record_tick_error(error.Unexpected);

    try std.testing.expectError(error.ShutdownIncomplete, app.run());
    try std.testing.expectError(error.ShutdownIncomplete, app.shutdown());
    try std.testing.expect(probe.stop_drained_http);
    try std.testing.expect(!app.service_timer_active and !probe.active);
    try std.testing.expectEqual(@as(usize, 1), probe.stops);
    try app.deinit_checked();
    try std.testing.expectEqual(@as(usize, 1), probe.deinits);
}

test "modules: deinit drains an active service after scheduler failure" {
    var app = try TestApp.init(std.testing.io);
    var probe = LoopProbe{ .app = &app, .request_stop = false };
    defer app.deinit();
    try app.provide(probe.hooks("loop_resource"));
    try app.listen("127.0.0.1", 0);
    app.service_timer = try xev.Timer.init();
    const worker = service.WorkerContext{
        .worker_index = 0,
        .io = app.io,
        .loop = &app.loop,
        .config = &app.worker_config,
        .scheduler = &app.scheduler.?,
    };
    try app.services.start(&worker);
    try std.testing.expect(probe.active);
    try std.testing.expect(!app.scheduler.?.active);
    app.scheduler.?.record_tick_error(error.Unexpected);

    app.deinit();
    try std.testing.expect(app.deinitialized);
    try std.testing.expect(probe.stop_drained_http and !probe.active);
    try std.testing.expectEqual(@as(usize, 1), probe.stops);
    try std.testing.expectEqual(@as(usize, 1), probe.deinits);
}

test "modules: App startup rollback drains pending tasks and preserves the owner" {
    var app = try TestApp.init(std.testing.io);
    var first = LoopProbe{ .app = &app, .request_stop = false };
    var dependent = DrainProbe{ .sql = &first };
    var failed = LoopProbe{ .app = &app, .fail = true };
    defer app.deinit();
    try app.provide(first.hooks("first"));
    try app.provide(dependent.hooks());
    try app.provide(failed.hooks("database"));
    try app.listen("127.0.0.1", 0);
    try std.testing.expectError(error.AuthenticationFailed, app.run());
    try std.testing.expectEqualStrings("database", app.service_failure().?.name);
    try std.testing.expectEqual(error.AuthenticationFailed, app.service_failure().?.err);
    try std.testing.expect(!first.active);
    try std.testing.expectEqual(0, dependent.quiesced);
    try std.testing.expectEqual(@as(usize, 1), first.stops);
    try std.testing.expectEqual(@as(usize, 1), failed.stops);
    app.deinit();
    try std.testing.expectEqual(@as(usize, 1), first.deinits);
    try std.testing.expectEqual(@as(usize, 1), failed.deinits);
}

test "modules: lifecycle_expiry_before_cancel_drains" {
    // kqueue and IOCP can enqueue a second timer callback for a dead target.
    if (@import("builtin").os.tag != .linux)
        return unsupported("lifecycle timer expiry before cancellation requires Linux");
    try check_lifecycle_drain(.expired);
}

test "modules: canceled lifecycle poll still drains core completions before module stop" {
    try check_lifecycle_drain(.canceled);
}

fn check_lifecycle_drain(outcome: PollOutcome) !void {
    var app = try TestApp.init(std.testing.io);
    var probe = LoopProbe{ .app = &app, .request_stop = false, .poll_outcome = outcome };
    defer app.deinit();
    try app.provide(probe.hooks("poll_failure"));
    try app.listen("127.0.0.1", 0);
    try app.run();
    try std.testing.expect(probe.poll_cancel_requested);
    try std.testing.expectEqual(1, probe.poll_ticks);
    try std.testing.expectEqual(1, probe.removal_callbacks);
    try std.testing.expectEqual(@intFromBool(outcome == .canceled), probe.canceled_ticks);
    if (outcome == .expired and std.mem.eql(u8, @tagName(xev.backend()), "io_uring")) {
        try std.testing.expectError(error.NotFound, probe.removal_result);
    } else {
        try probe.removal_result;
    }
    try std.testing.expect(app.shutting_down);
    try std.testing.expect(probe.poll_drained_at_stop);
    try std.testing.expect(!app.service_timer_active);
    try std.testing.expect(app.service_completion.state() == .dead);
    try std.testing.expect(probe.disarmed_poll.state() == .dead);
    try std.testing.expect(probe.cancel_completion.state() == .dead);
    try std.testing.expect(probe.start_bound);
    try std.testing.expect(probe.stop_drained_http);
    try std.testing.expect(!probe.active);
    try std.testing.expectEqual(1, probe.starts);
    try std.testing.expectEqual(1, probe.stops);
    try std.testing.expectEqual(0, probe.deinits);
    app.deinit();
    try std.testing.expectEqual(1, probe.deinits);
}

test "modules: asynchronous readiness defers ready output and owns listener address" {
    var app = try TestApp.init(std.testing.io);
    var probe = LoopProbe{ .app = &app, .request_stop = false, .complete_readiness = true };
    defer app.deinit();
    try app.provide(probe.hooks("asynchronous_resource"));
    var address = "127.0.0.1".*;
    try app.listen(&address, 0);
    try std.testing.expectEqual(@as(usize, 1), app.pending_ready_count);
    @memset(&address, 'x');
    try std.testing.expectEqualStrings("127.0.0.1", app.pending_ready[0].address[0..app.pending_ready[0].address_len]);
    try app.run();
    try std.testing.expect(probe.startup_completed);
    try std.testing.expect(probe.readiness_observed);
    try std.testing.expectEqual(@as(usize, 0), app.pending_ready_count);
    try std.testing.expect(probe.stop_drained_http);
}

test "modules: a never-run application releases registered startup storage once" {
    var events: [32]u8 = undefined;
    var count: usize = 0;
    var probe = Probe{ .events = &events, .event_count = &count, .id = 1 };
    var app = try TestApp.init(std.testing.io);
    defer app.deinit();
    try app.provide(probe.hooks("unstarted"));
    app.deinit();
    try std.testing.expectEqual(@as(usize, 0), probe.starts);
    try std.testing.expectEqual(@as(usize, 0), probe.stops);
    try std.testing.expectEqual(@as(usize, 1), probe.deinits);
    try std.testing.expectEqualSlices(u8, &.{21}, events[0..count]);
}

test "modules: asynchronous startup failure preserves owner and drains every started resource" {
    var app = try TestApp.init(std.testing.io);
    var first = LoopProbe{ .app = &app, .request_stop = false };
    var dependent = DrainProbe{ .sql = &first };
    var failed = LoopProbe{ .app = &app, .request_stop = false, .asynchronous_failure = true };
    defer app.deinit();
    try app.provide(first.hooks("first"));
    try app.provide(dependent.hooks());
    try app.provide(failed.hooks("database"));
    try app.listen("127.0.0.1", 0);
    try std.testing.expectError(error.AuthenticationFailed, app.run());
    try std.testing.expectEqualStrings("database", app.service_failure().?.name);
    try std.testing.expectEqual(error.AuthenticationFailed, app.service_failure().?.err);
    try std.testing.expect(first.stop_drained_http and failed.stop_drained_http);
    try std.testing.expect(!first.active and !failed.active);
    try std.testing.expectEqual(0, dependent.quiesced);
    try std.testing.expectEqual(@as(usize, 1), first.stops);
    try std.testing.expectEqual(@as(usize, 1), failed.stops);
}

test "modules: cluster starts and stops independent contexts on their owning workers" {
    var group = try TestApp.cluster(2).init_with_options(
        std.testing.allocator,
        std.testing.io,
        .{
            .max_connections = 1,
            .max_ws_message_size = 1024,
            .write_queue_size = 4096,
            .idle_timeout_ms = 0,
            .max_route_nodes = 8,
            .max_pattern_routes = 4,
            .max_middleware = 2,
        },
        .{ .cpu_affinity = false },
    );
    var probes = [_]LoopProbe{ .{ .app = group.worker(0).? }, .{ .app = group.worker(1).? } };
    defer group.deinit();
    for (&probes) |*probe| try probe.app.provide(probe.hooks("resource"));
    try group.listen("127.0.0.1", 0);
    try group.run();
    const configuring_thread = std.Thread.getCurrentId();
    for (&probes, 0..) |*probe, index| {
        try std.testing.expectEqual(index, probe.observed_worker_index);
        try std.testing.expect(probe.start_thread.? != configuring_thread);
        try std.testing.expectEqual(probe.start_thread.?, probe.stop_thread.?);
        try std.testing.expectEqual(@as(usize, 1), probe.starts);
        try std.testing.expectEqual(@as(usize, 1), probe.stops);
        try std.testing.expect(!probe.active);
    }
    group.deinit();
    for (probes) |probe| try std.testing.expectEqual(@as(usize, 1), probe.deinits);
}
