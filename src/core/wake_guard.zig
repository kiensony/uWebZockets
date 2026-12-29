//! A single loop publishes a wakeup target to concurrent senders. Retirement
//! prevents new borrows and waits for posts already in progress. The guard
//! itself must outlive all potential senders.

const std = @import("std");

const published: usize = 1;
const borrow: usize = 2;

/// The low bit is the publication flag. Each sender owns one count above it.
pub const Guard = struct {
    state: std.atomic.Value(usize) = .init(0),
};

/// Called by the owner after initializing the target. Publication and the
/// subsequent pending-flag check share a total order with the sender's flag
/// store and acquire, so both sides cannot miss each other.
pub fn publish(guard: *Guard) void {
    std.debug.assert(guard.state.load(.monotonic) == 0);
    guard.state.store(published, .seq_cst);
}

/// Signal handlers must never wait for the interrupted thread to make progress.
pub fn acquire(guard: *Guard) bool {
    var state = guard.state.load(.seq_cst);
    while (state & published != 0) {
        if (state > std.math.maxInt(usize) - borrow) return false;
        state = guard.state.cmpxchgWeak(state, state + borrow, .seq_cst, .seq_cst) orelse return true;
    }
    return false;
}

/// End the borrow after the final access to the notifier.
pub fn release(guard: *Guard) void {
    const previous = guard.state.fetchSub(borrow, .release);
    std.debug.assert(previous >= borrow);
}

/// Owner only. Each borrowed operation is a nonblocking wakeup.
pub fn retire(guard: *Guard) void {
    _ = guard.state.fetchAnd(~published, .acq_rel);
    while (guard.state.load(.acquire) != 0) std.atomic.spinLoopHint();
}
