//! A synchronous Winsock error makes libxev log at error level. Run this
//! regression separately so the Zig test runner can still reject error logs.
const std = @import("std");
const xev = @import("xev");
const windows = std.os.windows;

pub const std_options: std.Options = .{ .log_level = .info };

/// Kernel event used as a non-socket listening handle.
const CreateEventFn = *const fn (
    attributes: ?*anyopaque,
    manual_reset: c_int,
    initial_state: c_int,
    name: ?[*:0]const u16,
) callconv(.winapi) ?windows.HANDLE;
const create_event = @extern(CreateEventFn, .{
    .name = "CreateEventW",
    .library_name = "kernel32",
});

/// The handle remains queryable until the fork actually closes it.
const GetHandleInformationFn = *const fn (
    handle: windows.HANDLE,
    flags: *u32,
) callconv(.winapi) windows.BOOL;
const get_handle_information = @extern(GetHandleInformationFn, .{
    .name = "GetHandleInformation",
    .library_name = "kernel32",
});
extern "ws2_32" fn closesocket(socket: usize) callconv(.winapi) c_int;

/// Observe the ownership boundary before the loop returns to the caller.
const Probe = struct {
    calls: usize = 0,
    winsock_failure: bool = false,
    cleared: bool = false,

    fn record(
        context: ?*Probe,
        _: *xev.Loop,
        completion: *xev.Completion,
        result: xev.AcceptError!xev.TCP,
    ) xev.CallbackAction {
        const probe = context.?;
        probe.calls += 1;
        probe.cleared = completion.op.accept.internal_accept_socket == null;
        if (result) |_| return .disarm else |err| {
            probe.winsock_failure = err == error.Unexpected;
        }
        return .disarm;
    }
};

pub fn main() !void {
    var backend = try xev.Loop.init(.{});
    defer backend.deinit();

    // A valid event handle cannot accept a connection. Supplying the real
    // accept socket avoids querying this deliberate non-socket for its family.
    const event = create_event(null, 0, 0, null) orelse return error.EventCreationFailed;
    defer windows.CloseHandle(event);
    const listener = xev.TCP.initFd(event);
    const socket = try xev.TCP.init(try std.Io.net.IpAddress.parse("127.0.0.1", 0));
    const fd = xev.tcp_fd(socket);
    var probe = Probe{};
    var completion = xev.Completion{};
    listener.accept(&backend, &completion, Probe, &probe, Probe.record);
    completion.op.accept.internal_accept_socket = fd;
    try xev.submit(&backend);

    // Even an immediate rejection must deliver its callback on the next tick.
    const immediate = completion.result != null;
    const cleared = completion.op.accept.internal_accept_socket == null;
    const early = probe.calls != 0;
    try backend.run(.until_done);

    var flags: u32 = undefined;
    if (get_handle_information(fd, &flags) != .FALSE) {
        if (closesocket(@intFromPtr(fd)) != 0) return error.CleanupFailed;
        return error.AcceptSocketLeaked;
    }
    if (windows.GetLastError() != .INVALID_HANDLE) return error.HandleProbeFailed;
    if (!immediate) return error.ExpectedImmediateFailure;
    if (early or probe.calls != 1) return error.InvalidCallbackDelivery;
    if (!probe.winsock_failure) return error.ExpectedWinsockFailure;
    if (!cleared or !probe.cleared) return error.AcceptSocketRetained;
    if (completion.state() != .dead or backend.active != 0) return error.NotDrained;
    std.log.info("AcceptEx immediate failure cleared and closed the socket, one callback", .{});
}
