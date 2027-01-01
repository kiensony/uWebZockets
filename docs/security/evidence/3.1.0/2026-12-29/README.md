# 3.1.0 event loop and platform evidence

Verification of `impl/implement-3.1.0` started on 2026-12-29 UTC.
The [3.0.0 baseline](../../3.0.0/2026-12-27/README.md) ends at
`299b31cc632d008fa93ab09edb0c325cc78e281f`. The [input manifest](inputs.sha256)
identifies 369 files at [`b45888b`](https://github.com/kiensony/uWebZockets/commit/b45888b6c078377b9381a7e94e5afe7b88f2493d).
It covers the package, changed runtime tests, build inputs, workflows,
and selected verification scripts. Run the following from the project root.

```sh
sha256sum --quiet -c docs/security/evidence/3.1.0/2026-12-29/inputs.sha256
sh scripts/check_security_boundaries.sh
```

The [register](../../../../security_boundaries.md#sb-06) requires merged,
release-gated evidence to close SB-06 through SB-10. This branch records
candidate results. The [exact mirror check](checks.txt) also blocks a release.
On 2026-12-31 the reviewed lsquic mirror still pointed to `9bb32443`
while upstream had advanced to `c2cec6d1`. No dependency changed.

## Revisions and review

| Revision | Change verified |
| --- | --- |
| `64f485ca41e87d6bca06a2d6ad59c32a2c321c33` | Completion, wakeup, signal, GRO, sanitizer and backend gates |
| `e7588519b028d927f7617b96694165c5ce2ee9b9` | Accepted socket context on Windows, handle probes and named skips |
| `09eeed8e56bcfe65c401772f7372f23b74170b56` | Nonblocking file-response fixture on macOS |
| `4d91b68947966187f4cf3bef6ed84f5e2ad2f408` | Client socket lifetime during nested kqueue submission |
| `b45888b6c078377b9381a7e94e5afe7b88f2493d` | HTTP client and TCP listener close ordering on Linux epoll |

Codex performed the implementation and verification. The project roles
`scope310` (architecture), `runtime_review` and `gates_review` (independent
code review), and `integration310` (integration) reviewed the work.
No human release approval is recorded. [Regression notes](regressions.txt)
describe the failing cases and the fixes. Each result below belongs to
the revision or working tree identified in its record.

## Completion lifecycle

[SB-06](../../../../security_boundaries.md#sb-06) covers submission, cancellation,
callback ownership and reuse. The [lifecycle tests](../../../../../tests/core-test/completion_tests.zig)
use a silent listener to observe queue state before and after submission.
They cancel 32 listeners in each of eight rounds. The soak cycles
through four cancellation points and immediately reuses the server
slot whenever the listener accepted a connection. The
[client test](../../../../../tests/transport-test/client_tests.zig)
also submits work while read, write or connect cancellations are pending.
The [backend matrix](runtime.txt) includes Linux epoll and io_uring,
plus a supplemental FreeBSD 14.4 guest. The native jobs below cover
IOCP and both macOS architectures.

Each [completed Linux soak](soak.txt) passed with zero active slots
and the same file descriptor count before and after the run.

| Backend and build | Tested inputs | Elapsed time (ms) | Cycles |
| --- | --- | ---: | ---: |
| io_uring, safe | `64f485c` with the Windows context fix | 86,400,038 | 6,759,476 |
| epoll, safe | `b45888b` | 86,400,017 | 6,747,156 |
| epoll, instrumented | `b45888b` | 72,000,007 | 5,622,408 |

The first 24-hour epoll attempt crashed while a libxev worker was waking the loop
after publishing a result. On dynamic Linux epoll, `b45888b` keeps
ordinary HTTP client and TCP listener closes on the loop, as already
done for accepted connections. The 24-hour retry binary matched a
rebuild from `b45888b` byte for byte. Both epoll retries finished on
2027-01-01 UTC.

A blocking or unknown linger policy still uses a worker. The SQL,
UDP and file paths are unchanged. The pinned worker still accesses
completion storage after publishing the result. SB-06 requires
separate verification of that lifetime before closure.

## Native platforms

The [workflow history](native.txt) records each revision, test counts,
named skips and the earlier failures. The [Windows job](https://github.com/kiensony/uWebZockets/actions/runs/52952536997/job/163945490870)
on `4d91b68` passed the full suite, 10 IOCP ownership cases, immediate
`AcceptEx` failure, the 15-case matrix and four SQL loopback tests.
[macOS Intel](https://github.com/kiensony/uWebZockets/actions/runs/52952525355/job/163945455880)
passed. The [arm64 job](https://github.com/kiensony/uWebZockets/actions/runs/52952525355/job/163945456230)
was cancelled before acquiring a runner.

For `b45888b` the [Windows build and runtime](https://github.com/kiensony/uWebZockets/actions/runs/52954876817)
passed. The full suite passed 1,437 of 1,512 tests with 75 named skips.
The IOCP retirement, immediate failure, event loop and SQL gates all
passed. [Intel macOS](https://github.com/kiensony/uWebZockets/actions/runs/52954859107/job/163953186091)
passed 1,438 of 1,503 tests with 65 named skips. Its 15-case kqueue
matrix and the short soak passed. GitHub cancelled the first arm64
attempt before assigning a runner. [Apple Silicon](https://github.com/kiensony/uWebZockets/actions/runs/52954859107/job/163962093430)
passed on retry with the same full-suite counts and all 15 kqueue
tests. Both native workflows finished successfully on the same commit.

[Windows](https://github.com/kiensony/uWebZockets/actions/runs/52960024507)
and [both macOS architectures](https://github.com/kiensony/uWebZockets/actions/runs/52960011145)
also passed on the evidence commit `1eeee6d`. All 369 input hashes
remained unchanged.

The [platform policy](../../../../../SECURITY.md#platform-support) keeps
Windows compile-only until the [native windows-2025 workflow](../../../../../.github/workflows/windows.yml)
passes on the release commit. These branch jobs provide [SB-07](../../../../security_boundaries.md#sb-07)
candidate evidence. No release commit or support promotion is recorded.

## UDP receive and GRO

[SB-08](../../../../security_boundaries.md#sb-08) covers ancillary data
and segment delivery to lsquic. The [receive cases](../../../../../tests/quic-test/udp_receive_tests.zig)
and [GRO tests](../../../../../tests/quic-test/udp_gro_tests.zig) cover
missing control data, mixed lengths, destination changes, truncation and
sibling delivery. [Live HTTP/3 results](interop.txt) include a 100 MiB
curl upload and independent aioquic requests with receive GRO enabled.
The server returned the byte count. The gate requires at least one
validated GRO batch to enter dispatch. The sibling tests check delivery
of individual segments.

## Signals and wakeups

[SB-09](../../../../security_boundaries.md#sb-09) covers ownership, delivery,
and drain. [Signal tests](../../../../../tests/core-test/signal_tests.zig)
check a conflicting installation. [Delivery tests](../../../../../tests/core-test/signal_delivery_tests.zig)
synchronize with accept, TLS handshake, HTTP/2 stream, partial WebSocket
frame, QUIC packet and drain checkpoints. Windows invokes the console
handler directly. POSIX uses process signals. [Wakeup tests](../../../../../tests/core-test/wakeup_tests.zig)
check attachment, publication, borrowed handles, registration failure
and late posts. [Runtime output](runtime.txt) identifies the repeated
instrumented runs.

## Linux and toolchain

The host used Linux x86_64 `7.0.0-48-generic` and Zig 0.17.1
(SHA-256 `58959f01285c05a74276f09327b551d42ed6006bf325a78dc661a024e314987b`).
[Linux results](linux.txt) record debug and instrumented tests, skip
reasons, optional modules and checks requiring live services.
[SB-10](../../../../security_boundaries.md#sb-10) covers ASan and UBSan on
the native C/C++ graph, leak checks on intercepted allocations, and
safe-mode Zig with the test allocator. The LLVM 22 MSan check exercises
the [C boundary](../../../../../tests/sanitizers/msan_smoke.c) only.

[ADR 0030](../../../../adr/0030-backend-selection.md) records the
accepted [SB-11](../../../../security_boundaries.md#sb-11) policy. The
[selection traces](runtime.txt) include seccomp, an unavailable syscall,
a failed ring setup and exhausted retries. This kernel allowed io_uring
even with the soft memlock limit set to zero. Backend choice stays
internal and fixed after the first successful loop.

## Dependencies and package

The [libxev audit](libxev.md) covers the archive, the four package views,
36 downstream commits, XEV-001 through XEV-018 and a
[regression replay](libxev_replay.sh). The [SBOM](../../../sbom.json)
and [fork ledger](../../../../dependency_forks.md) identify the active
inputs. [Repository checks](checks.txt) include the failed exact mirror
check. The [package replay](package.txt) records the consumer, package
file list, isolated caches and library hashes.
