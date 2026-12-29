# 0030. Keep the first successful event-loop backend for the process

Accepted policy for 3.1.0, recorded on 2026-12-29. This documents the
existing runtime contract in [ADR 0003](0003-tls-cluster-operational-boundaries.md).
The [SB-11 register](../security_boundaries.md#sb-11) tracks review and evidence.

## Context

Workers own separate loops, but the dynamic libxev API uses one global
backend to dispatch operations on loops, watchers and completions. Switching
it for a new worker could make another worker interpret live storage as the
wrong backend. A successful Linux availability probe also gives no guarantee
that the kernel will accept a larger ring.

## Decision

[Loop initialization](../../src/core/loop.zig) serializes the first selection.
On dynamic Linux builds the [libxev adapter](../../src/core/xev.zig) probes
io_uring with 256 entries. If the probe fails, detection selects epoll.
If the probe succeeds but creating the 4096-entry loop fails, initialization
may still select epoll and create its worker pool. Publish the backend only
after a loop exists. If initialization fails, return the error and leave
selection pending for a later call.

Every subsequent initialization uses that backend, even after the last
loop has been destroyed. A mismatch with libxev's global selection returns
`error.BackendChanged` before creating another loop. Callers must leave the
selection alone. This check cannot protect operations already in flight
against a concurrent change. Single-backend targets use their static API.

On an established io_uring backend, rapid loop churn can exhaust resources
while the kernel releases a closed ring. Only `error.SystemResources` permits
a retry. Allow **32 attempts total**, with a best-effort one-millisecond
sleep between attempts. If a signal interrupts a sleep, proceed directly
to the next attempt. Return the final error on exhaustion and every other
error immediately. There is no fallback after selection.

## Consequences

Changing backend requires a fresh process. Backend selection and
introspection remain internal. A public getter would couple applications
to libxev's candidate list and imply a stable choice before initialization.

The [selection tests](../../tests/core-test/backend_selection_tests.zig)
run each Linux policy in a separate filtered process. Seccomp supplies
`EPERM`, emulates an absent syscall with `ENOSYS`, and can reject only
large rings with `ENOMEM`. A separate case lowers the soft `RLIMIT_MEMLOCK`
to zero, checks what the kernel permits and verifies the choice again
after restoring the limit. It demonstrates fallback only when the kernel
rejects setup.
The [loop tests](../../tests/core-test/xev_tests.zig) also exercise several
live loops, a timer and a wakeup under the shared selection.

`transport_io` reviews this decision on 2027-03-29 UTC or earlier if libxev
changes probing or dispatch, the runtime changes fallback or retry bounds,
or an application needs public backend introspection.
