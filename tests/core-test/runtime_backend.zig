//! Select a real backend before the first loop in an isolated matrix process.
//! Ordinary tests always use the library's unchanged platform policy.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const testing = std.testing;
const core_loop = @import("test_support").loop;
const xev = @import("xev");

pub fn init_loop() !core_loop.Loop {
    const requested = try requested_backend();
    var loop = try core_loop.init();
    errdefer core_loop.deinit(&loop);
    if (requested) |backend| {
        try testing.expectEqual(backend, xev.backend());
        std.debug.print("runtime backend={s}\n", .{@tagName(backend)});
    }
    return loop;
}

/// App creates its own loop. Pin and check the process-wide policy first.
pub fn before_app() !void {
    if (!try testing.environ.contains(testing.allocator, "UWZ_RUNTIME_BACKEND")) return;
    var loop = try init_loop();
    core_loop.deinit(&loop);
}

fn requested_backend() !?xev.Backend {
    const value = testing.environ.getAlloc(testing.allocator, "UWZ_RUNTIME_BACKEND") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return null,
        else => return err,
    };
    defer testing.allocator.free(value);
    const backend = std.meta.stringToEnum(xev.Backend, value) orelse return error.UnknownBackend;
    if (comptime builtin.os.tag == .linux and xev.dynamic) {
        if (backend == .epoll) {
            // Restrict only a dedicated child process. The filter cannot be
            // removed, so installing it in the full suite would taint later tests.
            for (builtin.test_functions) |t| {
                if (!is_matrix_test(t.name)) return error.RequireRuntimeMatrixFilter;
            }
            try deny_setup(.PERM, 0);
        }
    }
    return backend;
}

fn is_matrix_test(name: []const u8) bool {
    for ([_][]const u8{
        "event loop:",
        "completion soak:",
        "signal pipe:",
    }) |prefix| {
        if (std.mem.indexOf(u8, name, prefix) != null) return true;
    }
    return false;
}

/// Linux seccomp accepts classic BPF instructions, distinct from linux.BPF.Insn.
const Filter = extern struct {
    code: u16,
    jt: u8 = 0,
    jf: u8 = 0,
    k: u32,
};

/// Kernel sock_fprog pointing into the caller's filter for the duration of seccomp.
const Program = extern struct {
    len: u16,
    filter: [*]const Filter,
};

pub fn deny_setup(errno: linux.E, minimum_entries: u32) !void {
    const bpf = linux.BPF;
    const seccomp = linux.SECCOMP;
    const low_word = if (comptime builtin.target.cpu.arch.endian() == .little) 0 else @sizeOf(u32);
    const entries = @offsetOf(seccomp.data, "arg0") + low_word;
    const setup = @backingInt(linux.SYS.io_uring_setup);
    const deny = seccomp.RET.ERRNO | @as(u32, @backingInt(errno));
    const filter = [_]Filter{
        .{ .code = bpf.LD | bpf.W | bpf.ABS, .k = @offsetOf(seccomp.data, "nr") },
        .{ .code = bpf.JMP | bpf.JEQ | bpf.K, .k = setup, .jf = 3 },
        .{ .code = bpf.LD | bpf.W | bpf.ABS, .k = entries },
        .{ .code = bpf.JMP | bpf.JGE | bpf.K, .k = minimum_entries, .jf = 1 },
        .{ .code = bpf.RET | bpf.K, .k = deny },
        .{ .code = bpf.RET | bpf.K, .k = seccomp.RET.ALLOW },
    };
    const program = Program{ .len = filter.len, .filter = &filter };
    const restricted = linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(restricted));
    const installed = linux.seccomp(seccomp.SET_MODE_FILTER, 0, &program);
    try testing.expectEqual(.SUCCESS, linux.errno(installed));
}
