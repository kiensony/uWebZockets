const std = @import("std");
const unsupported = @import("../skip.zig").unsupported;
const builtin = @import("builtin");
const xev = @import("xev");
const activation = @import("test_support").activation;
const linux = std.os.linux;
const testing = std.testing;
const IpAddress = std.Io.net.IpAddress;

test "activation: a rolling pair can bind before either worker drains" {
    const support = @import("test_support");
    const TestApp = support.app.configured_app_with_timeout(1, 1024, 4096, 0);
    var old = try TestApp.init(testing.io);
    defer old.deinit();
    if (builtin.os.tag != .linux) {
        try testing.expectError(error.UnsupportedPlatform, old.listen_rolling("127.0.0.1", 0));
        try testing.expectEqual(0, old.listener_count);
        try testing.expect(!old.routes_locked);
        return;
    }
    try old.listen_rolling("127.0.0.1", 0);
    const port = try support.tcp.listener_port(&old.listeners[0]);
    var successor = try TestApp.init(testing.io);
    defer successor.deinit();
    try successor.listen_rolling("127.0.0.1", port);
    try testing.expectEqual(port, try support.tcp.listener_port(&successor.listeners[0]));
    try testing.expectError(error.AlreadyListening, successor.listen_rolling("127.0.0.1", port));
    try old.shutdown();
    try testing.expect(old.listeners[0].is_drained());
    try testing.expect(!successor.listeners[0].is_drained());
}

test "activation: invalid systemd metadata leaves the app free to bind normally" {
    const TestApp = @import("test_support").app.configured_app_with_timeout(1, 1024, 4096, 0);
    var app = try TestApp.init(testing.io);
    defer app.deinit();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    if (builtin.os.tag != .linux) {
        try testing.expectError(error.UnsupportedPlatform, app.listen_systemd(&env));
        return;
    }
    try testing.expectError(error.MissingActivation, app.listen_systemd(&env));
    var buffer: [16]u8 = undefined;
    try env.put("LISTEN_PID", try std.fmt.bufPrint(&buffer, "{d}", .{linux.getpid()}));
    try env.put("LISTEN_FDS", "5");
    try testing.expectError(error.TooManyListeners, app.listen_systemd(&env));
    try testing.expectEqual(0, app.listener_count);
    try testing.expect(!app.routes_locked);
    try app.listen_reuse_port("127.0.0.1", 0);
    try testing.expectEqual(1, app.listener_count);
    try testing.expectError(error.AlreadyListening, app.listen_systemd(&env));
    try app.shutdown();
    try testing.expectError(error.ApplicationUnavailable, app.listen_systemd(&env));
}

test "activation: inherited descriptors require this process and an explicit count" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    if (builtin.os.tag != .linux) {
        try testing.expectError(error.UnsupportedPlatform, activation.count(&env, 2));
        try testing.expectError(error.UnsupportedPlatform, activation.inspect(3));
        try testing.expectError(error.UnsupportedPlatform, activation.adopt(3));
        return;
    }
    try testing.expectEqual(3, activation.first_fd);
    try testing.expectError(error.MissingActivation, activation.count(&env, 2));
    try env.put("LISTEN_FDS", "2");
    try testing.expectError(error.InvalidActivation, activation.count(&env, 2));
    var buf: [16]u8 = undefined;
    const pid = linux.getpid();
    try env.put("LISTEN_PID", try std.fmt.bufPrint(&buf, "{d}", .{pid + 1}));
    try testing.expectError(error.ActivationPidMismatch, activation.count(&env, 2));
    try env.put("LISTEN_PID", try std.fmt.bufPrint(&buf, "{d}", .{pid}));
    try testing.expectEqual(2, try activation.count(&env, 2));
    try testing.expectError(error.TooManyListeners, activation.count(&env, 1));
    try testing.expectError(error.TooManyListeners, activation.count(&env, 0));
}

test "activation: metadata accepts only bounded positive decimal fields" {
    if (builtin.os.tag != .linux) return unsupported("systemd activation metadata requires Linux");
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    var buf: [16]u8 = undefined;
    const pid = try std.fmt.bufPrint(&buf, "{d}", .{linux.getpid()});
    try env.put("LISTEN_PID", pid);
    try testing.expectError(error.InvalidActivation, activation.count(&env, 1));
    const invalid = [_][]const u8{ "", "0", "-1", "+1", "1_2", " 1", "1 ", "1x", "0x1", "4294967296", "999999999999999999999999" };
    for (invalid) |field| {
        try env.put("LISTEN_FDS", field);
        try testing.expectError(error.InvalidActivation, activation.count(&env, 1));
    }
    try env.put("LISTEN_FDS", "2147483646");
    try testing.expectError(error.InvalidActivation, activation.count(&env, std.math.maxInt(usize)));
    try env.put("LISTEN_FDS", "1");
    for (invalid) |field| {
        try env.put("LISTEN_PID", field);
        try testing.expectError(error.InvalidActivation, activation.count(&env, 1));
    }
}

fn socket_flags(fd: i32, command: i32) !usize {
    const result = linux.fcntl(fd, command, 0);
    if (linux.errno(result) != .SUCCESS) return error.DescriptorNotOpen;
    return result;
}

test "activation: invalid descriptors remain caller-owned and unchanged" {
    if (builtin.os.tag != .linux) return unsupported("activation descriptor checks require Linux");
    try testing.expectError(error.InvalidActivationSocket, activation.inspect(-1));
    const file = linux.openat(linux.AT.FDCWD, "/dev/null", .{}, 0);
    if (linux.errno(file) != .SUCCESS) return error.OpenFailed;
    defer _ = linux.close(@intCast(file));
    try testing.expectError(error.InvalidActivationSocket, activation.adopt(@intCast(file)));
    try testing.expectEqual(0, try socket_flags(@intCast(file), linux.F.GETFD));

    for ([_]u32{ linux.SOCK.DGRAM, linux.SOCK.STREAM }) |kind| {
        const result = linux.socket(linux.AF.INET, kind, 0);
        if (linux.errno(result) != .SUCCESS) return error.SocketFailed;
        const fd: i32 = @intCast(result);
        defer _ = linux.close(fd);
        const initial = try socket_flags(fd, linux.F.GETFL);
        try testing.expectError(error.InvalidActivationSocket, activation.inspect(fd));
        try testing.expectError(error.InvalidActivationSocket, activation.adopt(fd));
        try testing.expectEqual(initial, try socket_flags(fd, linux.F.GETFL));
        try testing.expectEqual(0, try socket_flags(fd, linux.F.GETFD));
    }
}

test "activation: a listening Unix stream is not an IP listener" {
    if (builtin.os.tag != .linux) return unsupported("abstract Unix socket fixture requires Linux");
    const raw = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM, 0);
    if (linux.errno(raw) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(raw);
    defer _ = linux.close(fd);
    // A family-only bind creates an ephemeral abstract address on Linux.
    const address: linux.sockaddr.un = .{ .path = @splat(0) };
    if (linux.errno(linux.bind(fd, @ptrCast(&address), @sizeOf(linux.sa_family_t))) != .SUCCESS)
        return error.BindFailed;
    if (linux.errno(linux.listen(fd, 8)) != .SUCCESS) return error.ListenFailed;
    try testing.expectError(error.InvalidActivationSocket, activation.adopt(fd));
    try testing.expectEqual(0, try socket_flags(fd, linux.F.GETFD));
}

fn exercise_listener(address: IpAddress, flags: u32) !void {
    const family = std.Io.Threaded.posixAddressFamily(&address);
    const raw = linux.socket(family, linux.SOCK.STREAM | flags, linux.IPPROTO.TCP);
    if (linux.errno(raw) == .AFNOSUPPORT and family == linux.AF.INET6)
        return unsupported("activation requires IPv6 socket support");
    if (linux.errno(raw) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(raw);
    defer _ = linux.close(fd);
    var storage: std.Io.Threaded.PosixAddress = undefined;
    const length = std.Io.Threaded.addressToPosix(&address, &storage);
    const bound = linux.bind(fd, &storage.any, length);
    if (linux.errno(bound) == .ADDRNOTAVAIL and family == linux.AF.INET6)
        return unsupported("activation requires the IPv6 loopback address");
    if (linux.errno(bound) != .SUCCESS) return error.BindFailed;
    try testing.expectError(error.InvalidActivationSocket, activation.inspect(fd));
    if (linux.errno(linux.listen(fd, 8)) != .SUCCESS) return error.ListenFailed;
    const before = try socket_flags(fd, linux.F.GETFL);
    const descriptor_flags = try socket_flags(fd, linux.F.GETFD);
    const observed = try activation.inspect(fd);
    try testing.expect(observed.getPort() != 0);
    var bound_size = length;
    if (linux.errno(linux.getsockname(fd, &storage.any, &bound_size)) != .SUCCESS)
        return error.GetAddressFailed;
    var expected = address;
    const network_port = if (family == linux.AF.INET) storage.in.port else storage.in6.port;
    expected.setPort(std.mem.bigToNative(u16, network_port));
    try testing.expect(expected.eql(&observed));
    try testing.expectEqual(before, try socket_flags(fd, linux.F.GETFL));
    try testing.expectEqual(descriptor_flags, try socket_flags(fd, linux.F.GETFD));
    const listener = try activation.adopt(fd);
    try testing.expectEqual(fd, xev.tcp_fd(listener));
    const nonblocking: usize = 1 << @bitOffsetOf(linux.O, "NONBLOCK");
    const expected_flags = if (xev.backend() == .epoll) before | nonblocking else before;
    try testing.expectEqual(expected_flags, try socket_flags(fd, linux.F.GETFL));
    try testing.expectEqual(linux.FD_CLOEXEC, try socket_flags(fd, linux.F.GETFD));
    const after = try activation.inspect(fd);
    try testing.expect(observed.eql(&after));
}

fn exercise_ipv4(backend: xev.Backend) !void {
    const previous = xev.backend();
    if (!xev.prefer(backend)) {
        if (backend != .io_uring) return error.RequestedBackendUnavailable;
        return unsupported("io_uring activation requires a successful ring probe");
    }
    defer std.debug.assert(xev.prefer(previous));
    try exercise_listener(.{ .ip4 = .loopback(0) }, 0);
    try exercise_listener(.{ .ip4 = .loopback(0) }, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
}

test "activation: epoll adopts the listening IPv4 descriptor in place" {
    if (builtin.os.tag != .linux) return unsupported("epoll activation requires Linux");
    try exercise_ipv4(.epoll);
}

test "activation: io_uring preserves the inherited IPv4 file status flags" {
    if (builtin.os.tag != .linux) return unsupported("io_uring activation requires Linux");
    try exercise_ipv4(.io_uring);
}

test "activation: adopt the listening IPv6 descriptor in place" {
    if (builtin.os.tag != .linux) return unsupported("IPv6 socket activation requires Linux");
    try exercise_listener(.{ .ip6 = .loopback(0) }, 0);
}
