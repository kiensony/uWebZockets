#!/usr/bin/env sh
# Rebuild the dated regression executables in a fresh directory. No network,
# patching or writes to the supplied archive. The caller owns the output.
set -eu
[ "$#" = 1 ] || { echo "usage: $0 path/to/libxev.git" >&2; exit 1; }
archive=$(CDPATH='' cd "$1" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/libxev-3.1.0.XXXXXX")
cd "$work"
mkdir linux freebsd windows
pin=a8090ddf385af40c05c1d24c202646eaeed23ec8
[ "$(git -C "$archive" rev-parse "$pin^{tree}")" = 2d35a03d0e892468dcfd5bd3b8ed0016a49f762b ]
[ "$(zig version)" = 0.17.1 ]

# All historical selectors must be ancestors of the audited integration commit.
extract()
{
    git -C "$archive" merge-base --is-ancestor "$2" "$pin"
    mkdir "$1"
    git -C "$archive" archive --format=tar "$2" > source.tar
    tar -xf source.tar -C "$1"
}
extract pin "$pin"
extract rearm fdb2db3c1ddc12848d6096e27ef161b13ae4a5c7
extract queue a5625854d8829232ad9bccbbf82c3ed750d41329
extract dispatch dd47124390e621b7b46c6d1ad61e9fadd66d1e8d
extract timer b2b9304825fc8fe3c42a32d5308a554633bc8abf
extract cancel d001949c21eec9c5e3f2124a3325b6b58bbd2040
extract nested 23aa58645ef996727c5e8c8d0d34d3024c4f6edb
extract poll 100c441e4ecff78e18baff40c77467a517a2fe23
extract tcp 8ae09653e5dc3215b3527715f5780c5826fa6466
extract readiness d27641d01c7c77aeae7a9b97c6405925b8b87b2f
extract ipv6 2bc09ff3773371a0ff0faedf001614637f649048
extract process 0125b0510c3c15a8b5b4383249ad59f398cf8c29
extract winsock 24fbdff47af2b0179ad176672a0c7233c4361835
extract udp_win 9efe6b9a474960b63a4389f0334b92303b690286
extract ipv6_win e00e8508a2b54ba2fab9765a1121d45618b014b0
extract poll_win 9465cb82c09f5343600a4b18375eff667de2e14d
extract connect_win 5d04f50b877dc8a6b4d3ab46d814351006651060
extract cancel_win 5dd32c39ba3484198c2f844dbee4b5aa794807a6

# Compile the pinned test bodies outside each untouched historical tree.
# Line ranges are fixed by the checked Git tree above.
imports()
{
    cat > probe.zig <<EOF
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const posix = std.posix;
const xev = @import("$1/src/main.zig").$2;
const xev_posix = @import("$1/src/posix.zig");
const windows = @import("$1/src/windows.zig");
const net = xev_posix.net;
const Loop = xev.Loop;
const Completion = xev.Completion;
const CallbackAction = xev.CallbackAction;
const Result = xev.Result;
const ReadError = xev.ReadError;
const CancelError = xev.CancelError;
const PollError = xev.Sys.PollError;
const noopCallback = xev.noopCallback;
EOF
}

cat > carry.zig <<'EOF'
const std = @import("std");
const xev = @import("xev");
fn verify_carry(comptime api: type) !void {
    var loop = try api.Loop.init(.{});
    defer loop.deinit();
    if (api == xev.IO_Uring) loop.flags.now_outdated = false;
    loop.cached_now = .{ .sec = 4, .nsec = 999_500_000 };
    var timer: api.Completion = .{};
    loop.timer(&timer, 1002, null, api.noopCallback);
    try std.testing.expectEqual(6, timer.op.timer.next.sec);
    try std.testing.expectEqual(1_500_000, timer.op.timer.next.nsec);
}
test "epoll timer" { try verify_carry(xev.Epoll); }
test "io_uring timer" { try verify_carry(xev.IO_Uring); }
EOF
for phase in before after; do
    timer=timer poll=poll
    if [ "$phase" = after ]; then timer=pin poll=pin; fi
    zig test -j3 -lc --test-no-exec --dep xev -Mroot=carry.zig -Mxev="$timer/src/main.zig" \
        -femit-bin="linux/timer-$phase"
    imports "$poll" IO_Uring
    sed -n '1165,1184p;1203,1232p' pin/src/backend/io_uring.zig |
        sed "s|../linux/timerfd.zig|$poll/src/linux/timerfd.zig|" >> probe.zig
    zig test -j3 -lc --test-no-exec probe.zig --test-filter io_uring_poll_cancel_pending_timerfd \
        -femit-bin="linux/poll-$phase"
done

bsd_test()
{
    name=$1
    shift
    zig test -j3 -lc -target x86_64-freebsd --test-no-exec -femit-bin="freebsd/$name" "$@"
}
for tree in rearm queue dispatch pin; do
    imports "$tree" Kqueue
    sed -n '3035,3153p;3266,3486p' pin/src/backend/kqueue.zig >> probe.zig
    case "$tree" in
        rearm) bsd_test rearm probe.zig --test-filter 'cancel after a rearm' ;;
        queue) bsd_test queue probe.zig --test-filter 'a still-readable completion' ;;
        dispatch)
            bsd_test account probe.zig --test-filter EV_ERROR
            bsd_test dispatch probe.zig --test-filter 'nested submit'
            bsd_test reclose probe.zig --test-filter 'rearm from a non-kqueue'
            ;;
        pin) bsd_test after probe.zig --test-filter 'kqueue:' ;;
    esac
done
bsd_test cancel cancel/src/main.zig --test-filter queued_cancel_preserves_io --test-filter canceled_cannot_rearm
bsd_test nested nested/src/main.zig --test-filter 'queued_cancel_preserves_io across nested submit'
imports tcp Kqueue
# The older API keeps done() private. Check its three public state fields.
sed -n '2390,2470p' pin/src/backend/kqueue.zig |
    sed 's/loop.done()/loop.flags.stopped or (loop.active == 0 and loop.submissions.empty() and loop.completions.empty())/' >> probe.zig
bsd_test tcp probe.zig --test-filter kqueue_read_
for tree in poll readiness ipv6; do
    imports "$tree" Kqueue
    printf '%s\n' 'const Self = xev.UDP;' 'const State = Self.State;' >> probe.zig
    # Pre-XEV-013 recvfrom stored a plain sockaddr.
    sed -n '226,399p' pin/src/watcher/udp.zig |
        sed 's/std.mem.zeroes(net.Address)/std.mem.zeroes(posix.sockaddr)/;s/recvfrom.addr = source;/recvfrom.addr = source.any;/' >> probe.zig
    case "$tree" in
        poll) bsd_test udp probe.zig --test-filter kqueue_udp_cancel_without_datagram ;;
        readiness) bsd_test readiness probe.zig --test-filter kqueue_udp_datagram_preserves_peer ;;
        ipv6) bsd_test ipv6 probe.zig --test-filter kqueue_udp_ipv6_datagram_preserves_peer ;;
    esac
done
imports process Kqueue
printf '%s\n' 'const Self = xev.Process;' 'const WaitError = Self.WaitError;' >> probe.zig
sed -n '146,154p;250,363p' pin/src/watcher/process.zig >> probe.zig
bsd_test process probe.zig --test-filter 'process wait registration race'
bsd_test pin pin/src/main.zig --test-filter queued_cancel_preserves_io --test-filter canceled_cannot_rearm \
    --test-filter kqueue_read_ --test-filter kqueue_udp_ --test-filter 'process wait registration' \
    --test-filter 'process wait ignores unrelated' --test-filter timer_carries_second

cat > winsock.zig <<'EOF'
const win = @import("windows");
pub fn main() !void {
    if (win.unexpectedWSAError(.WSAENOTSOCK) != error.Unexpected) return error.NotSocket;
    if (win.unexpectedWSAError(.WSAECONNREFUSED) != error.Unexpected) return error.Refused;
}
EOF
for variant in without with; do
    tree=winsock
    if [ "$variant" = with ]; then tree=pin; fi
    zig build-exe -j3 -target x86_64-windows-gnu --dep windows -Mroot=winsock.zig \
        -Mwindows="$tree/src/windows.zig" -femit-bin="windows/$variant.exe"
done
for name in udp ipv6 poll connect cancel pin; do
    tree="${name}_win"
    source=probe.zig
    if [ "$name" != pin ]; then imports "$tree" IOCP; fi
    case "$name" in
        udp|ipv6)
            printf '%s\n' 'const Self = xev.UDP;' 'const State = Self.State;' 'const initFd = Self.initFd;' >> probe.zig
            sed -n '587,745p' pin/src/watcher/udp.zig >> probe.zig
            selector=iocp_udp_failed_receive_ignores_peer
            if [ "$name" = ipv6 ]; then selector=iocp_udp_ipv6_datagrams; fi
            ;;
        poll)
            sed -n '2511,2607p' pin/src/backend/iocp.zig >> probe.zig
            selector='iocp: no_wait'
            ;;
        connect|cancel)
            sed -n '/^inline fn asSocket(/,/^}/p; /^fn iocpClose(/,/^}/p; /^fn iocpBind(/,/^}/p; /^fn iocpListen(/,/^}/p' \
                "$tree/src/backend/iocp.zig" >> probe.zig
            # Resolve the private handle accessor for the two tested operations.
            sed -n '2608,2742p;2919,$p' pin/src/backend/iocp.zig |
                sed 's/c.handle().?/if (c.op == .send) c.op.send.fd else c.op.accept.socket/' >> probe.zig
            selector='iocp: completed'
            if [ "$name" = connect ]; then selector='iocp: connect rejects'; fi
            ;;
        pin) source=pin/src/main.zig; selector='iocp:' ;;
    esac
    set -- --test-filter "$selector"
    if [ "$name" = pin ]; then set -- "$@" --test-filter iocp_udp; fi
    zig test -j3 -target x86_64-windows-gnu -lc -lws2_32 -lmswsock --test-no-exec \
        -femit-bin="windows/$name.exe" "$source" "$@"
done
printf '%s\n' "$work"
