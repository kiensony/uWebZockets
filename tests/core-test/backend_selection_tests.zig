//! Run each Linux policy in a fresh process. The first successful loop fixes
//! libxev's dispatch even after every loop has been destroyed.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const deny_setup = @import("runtime_backend.zig").deny_setup;
const testing = std.testing;
const core_loop = @import("test_support").loop;
const xev = @import("xev");

const Policy = enum { native, seccomp, unsupported, setup, resources, memlock };

test "backend selection: first success fixes all subsequent loops" {
    if (comptime builtin.os.tag == .linux and xev.dynamic) {
        try check_retry_bound();
        if (testing.environ.getPosix("UWZ_RUNTIME_POLICY")) |value| {
            // A seccomp filter lasts for the remainder of the test process.
            if (builtin.test_functions.len != 1) return error.RequireBackendSelectionFilter;
            const policy = std.meta.stringToEnum(Policy, value) orelse return error.UnknownPolicy;
            return check_linux_policy(policy);
        }
    }
    try check_repeated_init(null);
}

fn check_retry_bound() !void {
    try testing.expectEqual(32, core_loop.ring_init_attempts);
    for (0..256) |index| {
        const attempt: u8 = @intCast(index);
        const decision: core_loop.RingRetryDecision = if (attempt < 31) .retry else .give_up;
        try testing.expectEqual(decision, core_loop.ring_retry_decision(
            attempt,
            error.SystemResources,
            .io_uring,
        ));
        try testing.expectEqual(.give_up, core_loop.ring_retry_decision(
            attempt,
            error.PermissionDenied,
            .io_uring,
        ));
        try testing.expectEqual(.give_up, core_loop.ring_retry_decision(
            attempt,
            error.SystemResources,
            .epoll,
        ));
    }
}

fn check_repeated_init(expected: ?xev.Backend) !void {
    var selected = expected;
    for (0..4) |_| {
        var loop = try core_loop.init();
        defer core_loop.deinit(&loop);
        if (selected == null) selected = xev.backend();
        try testing.expectEqual(selected.?, xev.backend());
        try testing.expectEqual(selected.? != .io_uring, loop.thread_pool != null);
        try core_loop.run(&loop);
    }
}

fn check_linux_policy(policy: Policy) !void {
    switch (policy) {
        .native => {
            try check_repeated_init(.io_uring);
            try check_backend_changed(.io_uring, .epoll);
        },
        .seccomp, .unsupported => {
            const denied = policy == .seccomp;
            try deny_setup(if (denied) .PERM else .NOSYS, 0);
            const expected = if (denied) error.PermissionDenied else error.SystemOutdated;
            try testing.expectError(expected, probe_ring(256));
            try check_repeated_init(.epoll);
        },
        .setup => {
            try deny_setup(.NOMEM, 4096);
            try probe_ring(256);
            try testing.expectError(error.SystemResources, probe_ring(4096));
            try check_repeated_init(.epoll);
            try check_backend_changed(.epoll, .io_uring);
        },
        .resources => {
            try check_repeated_init(.io_uring);
            try deny_setup(.NOMEM, 0);
            try testing.expectError(error.SystemResources, init_once());
            try testing.expectEqual(.io_uring, xev.backend());
        },
        .memlock => try check_memlock(),
    }
    std.debug.print("runtime policy={s} backend={s}\n", .{
        @tagName(policy), @tagName(xev.backend()),
    });
}

fn probe_ring(entries: u16) !void {
    var ring = try linux.IoUring.init(entries, 0);
    ring.deinit();
}

fn init_once() !void {
    var loop = try core_loop.init();
    core_loop.deinit(&loop);
}

fn check_backend_changed(selected: xev.Backend, alternate: xev.Backend) !void {
    try testing.expect(xev.prefer(alternate));
    const changed = testing.expectError(error.BackendChanged, init_once());
    try testing.expect(xev.prefer(selected));
    try changed;
    try check_repeated_init(selected);
}

fn check_memlock() !void {
    // Establish that the host permits a normal ring before lowering the soft limit.
    try probe_ring(4096);
    const limits = try std.posix.getrlimit(.MEMLOCK);
    try std.posix.setrlimit(.MEMLOCK, .{ .cur = 0, .max = limits.max });
    const selected = check_zero_memlock();
    try std.posix.setrlimit(.MEMLOCK, limits);
    try check_repeated_init(try selected);
}

fn check_zero_memlock() !xev.Backend {
    try testing.expectEqual(0, (try std.posix.getrlimit(.MEMLOCK)).cur);
    // Some kernels permit these rings even at a zero locked-memory limit.
    const expected: xev.Backend = if (probe_ring(4096)) .io_uring else |err| switch (err) {
        error.SystemResources, error.PermissionDenied => .epoll,
        else => return err,
    };
    try check_repeated_init(expected);
    return expected;
}
