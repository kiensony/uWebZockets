# Security Policy

The [security boundary register](docs/security_boundaries.md) records who
owns each claim and what remains to be verified. The [threat model](docs/security/threat_model.md)
describes the data flows and limits. An open review does not change the
support policy below.
[SB-01](docs/security_boundaries.md#sb-01) [SB-02](docs/security_boundaries.md#sb-02) [SB-03](docs/security_boundaries.md#sb-03)

## Supported versions

Security fixes apply to the current development revision and the latest
released minor line. Older snapshots and unsupported raw transport internals
do not receive backports.
[SB-05](docs/security_boundaries.md#sb-05)

| Version | Supported [SB-05](docs/security_boundaries.md#sb-05) |
| --- | --- |
| Current development revision | Yes |
| Latest released minor line | Yes |
| Older tagged releases | No |
| Earlier snapshots | No |

## Reporting a vulnerability

Do not open a public issue, pull request, discussion, or Autobahn report that
contains an undisclosed vulnerability.
[SB-05](docs/security_boundaries.md#sb-05)

Send a private report to
[trananhquan1009@gmail.com](mailto:trananhquan1009@gmail.com) or
[noah1109.tran@gmail.com](mailto:noah1109.tran@gmail.com).
[SB-05](docs/security_boundaries.md#sb-05)

Include the affected revision and target platform in your
[private report](docs/security/disclosure.md#intake). Provide a minimal
reproducer or packet sequence, expected and observed behavior, impact,
preconditions and any suggested mitigation. Remove secrets from logs and
sanitizer output.
[SB-05](docs/security_boundaries.md#sb-05)

The maintainers will acknowledge the report, reproduce and assess it, prepare a
fix and regression test, and coordinate disclosure. Response time depends on
severity and maintainer availability. No fixed service-level agreement is
offered.
[SB-05](docs/security_boundaries.md#sb-05)

## Security boundaries

### Network protocols

The live TCP surface includes HTTP/1.1, HTTPS and bounded HTTP/2. HTTP/2
accepts plaintext prior knowledge or TLS ALPN. The default is eight concurrent
streams per connection. Native builds can set `-Dh2-max-streams` from 8
through 128.
[SB-12](docs/security_boundaries.md#sb-12) [SB-13](docs/security_boundaries.md#sb-13) [SB-14](docs/security_boundaries.md#sb-14) [SB-28](docs/security_boundaries.md#sb-28)

The live WebSocket surface includes RFC 6455 framing, RFC 7692 per-message
deflate and RFC 8441 tunnels. One HTTP/2 connection admits one active
WebSocket tunnel alongside ordinary request streams.
[SB-15](docs/security_boundaries.md#sb-15) [SB-17](docs/security_boundaries.md#sb-17) [SB-18](docs/security_boundaries.md#sb-18) [SB-19](docs/security_boundaries.md#sb-19) [SB-20](docs/security_boundaries.md#sb-20)

The live UDP surface serves bounded HTTP/3 request/response routing.
On Linux the listener validates receive metadata and passes each GRO segment
separately to the engine. A truncated payload or control message is dropped.
Raw QUIC engine, stream, packet, and QPACK callbacks under `src/quic` are
internal and are not a supported consumer interface.
[SB-08](docs/security_boundaries.md#sb-08) [SB-22](docs/security_boundaries.md#sb-22) [SB-23](docs/security_boundaries.md#sb-23) [SB-24](docs/security_boundaries.md#sb-24)

### Outbound HTTP

The outbound client (`src/client`) is HTTP/1.1 only and is also part of the
security surface: it verifies certificates when `verify` is enabled, requires a
caller-supplied trust store because BoringSSL ships none, applies SNI and
hostname or IP verification per session, and refuses to reuse one client with
different trust rules. `verify = false` is a development-only mode. The client
does not present a certificate, follow redirects, store cookies, use proxies,
or retry; callers own those policies.
[SB-39](docs/security_boundaries.md#sb-39) [SB-40](docs/security_boundaries.md#sb-40) [SB-41](docs/security_boundaries.md#sb-41) [SB-42](docs/security_boundaries.md#sb-42) [SB-43](docs/security_boundaries.md#sb-43)

### Database access

Optional SQL (`-Dsql=true`) adds PostgreSQL peer-message and authentication
boundaries. It verifies TLS chains and peer names, binds parameter data,
checks server SCRAM proofs, bounds message/row/pool storage, and discards unknown
transaction state. Credentials and parameter values are excluded from module
diagnostics. Plaintext is an explicit development opt-in. Startup migrations
validate SHA-256 history under a backend lock. The optional SQLite engine has
an explicit upstream C-allocation exception; see [SQL](https://github.com/farbenbuilds/uWebZockets/wiki/sql) and
[ADR 0013](docs/adr/0013-worker-local-sql.md). These modules do not expand the C ABI.
PostgreSQL TLS currently fails the strict total-allocation release gate because
upstream BoringSSL allocates record buffers during queries. The measured
[audit](benchmarks/results/sql_tls_allocation_v1/2026_11_11/README.md) does not
approve an exception or establish every post-handshake allocation boundary.
[SB-55](docs/security_boundaries.md#sb-55)

### Cookies and identity

`uz.cookie.sign` authenticates a readable cookie value with HMAC-SHA256.
The application supplies its lifetime and any revocation policy.
[SB-32](docs/security_boundaries.md#sb-32)

`uz.sessions` encrypts and authenticates the session identity, deadlines,
CSRF secret, and application payload. It uses AES-256-GCM with authenticated
key IDs and a durable per-key nonce epoch. Stateless cookies copied before
logout remain valid until idle expiry, absolute expiry, or key retirement.
Enable shared PostgreSQL revocation and require authoritative admission for
routes that need immediate invalidation. The PostgreSQL `.refresh` action
requires the session CSRF token and checks the original idle and absolute
deadlines again after admission. Session and CSRF data require TLS in production.
[Session security and deployment](https://github.com/farbenbuilds/uWebZockets/wiki/sessions)
[SB-59](docs/security_boundaries.md#sb-59)

`uz.jwt` verifies signed compact JWTs. Anyone holding the token can read
its claims. Keep secrets out of those claims and keep bearer tokens out
of logs. Verification requires algorithm-bound keys and an explicit
allowlist. Deployments configure issuer, audience, and required claims for
their application. JWKS refresh contacts the configured numeric peer over
verified HTTPS and uses the configured authority for both Host and TLS.
Verification clears scratch on failure. After success, clear the scratch
and any `Claims.keep` copies when their last user finishes.
Clearing a session cookie leaves a separately issued bearer token valid
under its own verification policy.
[JWT verification and JWKS](https://github.com/farbenbuilds/uWebZockets/wiki/jwt)
[SB-60](docs/security_boundaries.md#sb-60)

### Telemetry

The [metrics endpoint](docs/metrics.md) exposes aggregate worker load and
pool capacity. Keep it on a trusted network or protect it with middleware.
The [tracing API](docs/tracing.md) treats incoming W3C context as untrusted
correlation data. A sampled parent can increase recording volume. Use the
bounded queues and monitor their loss counters. Keep credentials out of
paths, names, events, vendor state and custom fields. Only deployment
configuration may select the HTTPS collector, trust bundle and authority.
[SB-62](docs/security_boundaries.md#sb-62) [SB-63](docs/security_boundaries.md#sb-63)

### Client authentication and signals

Mutual TLS (`init_https_mtls`) verifies client chains against the caller's CA
bundle and fails the handshake closed in `required` mode. Authentication and
rate-limiting middleware compare credentials in constant time, fail closed on
malformed or duplicate fields, and rely on caller-owned fixed storage.
`App.catch_shutdown_signals` and `Cluster.catch_shutdown_signals` share one
process-wide watcher slot. A second installation fails with
`error.SignalWatcherAlreadyInstalled`. Deployments that manage signals
themselves can call `request_shutdown` while the application storage is live.
[SB-09](docs/security_boundaries.md#sb-09) [SB-29](docs/security_boundaries.md#sb-29) [SB-32](docs/security_boundaries.md#sb-32)

### HTTP extensions

`http3_extensions` and `webtransport` provide bounded validators and wire
helpers. They are not connected to the live lsquic listener; completed CONNECT
dispatch returns 501, while headers alone do not admit a session. They do not
establish WebTransport, server push, or
application-datagram support. ADR 0001 accepts implementation through the
maintained lsquic fork, but this statement remains true until that work and its
compliance gate land. The [deliberate boundaries](https://github.com/farbenbuilds/uWebZockets/wiki/roadmap#deliberate-boundaries) record
restoration owners and the dated reassessment. RFC 10008 is the
separate HTTP `QUERY` method supported
by the router. Live transports reject QUERY requests without a syntactically
valid `Content-Type` before the route handler runs.
[SB-25](docs/security_boundaries.md#sb-25) [SB-26](docs/security_boundaries.md#sb-26)

### Deployment limits

Deployments must set connection, WebSocket message, write-queue, and HTTP/3
response capacities appropriate for their traffic, select an appropriate idle
timeout, and apply normal operating-system resource limits. The default idle
timeout is 120 seconds; `ConfiguredAppWithTimeout` can change it or disable
idle sweeping with zero. HTTP/3 additionally bounds decoded headers, request
bodies, packet buffers, connections, and active streams.
[SB-22](docs/security_boundaries.md#sb-22) [SB-37](docs/security_boundaries.md#sb-37) [SB-45](docs/security_boundaries.md#sb-45)

### Static files

Static assets require an operator-controlled filesystem namespace. Untrusted
users must not create or replace entries beneath a mounted root. Publish
regular files as regular files; avoid substituting FIFOs, devices, or other
special types while serving. Confined no-symlink opening and descriptor kind
checks remain enforced. Source and sidecar preflight reject stable special
files before opening, but
the portable synchronous filesystem API does not guarantee progress against
hostile entry replacement or a stalled filesystem.
[SB-45](docs/security_boundaries.md#sb-45) [SB-49](docs/security_boundaries.md#sb-49)

### Routing and completion

The default router limits are 16 borrowed captures per request, 64 parameter
patterns and 32 global middleware entries. [ServerConfig](src/router/config.zig)
sets these bounds before startup. Asynchronous response tokens are
generation-checked and one-shot. They belong to the owning event loop and
expire on transport reuse. Marshal work to that loop before completing a
token from another thread.
[SB-33](docs/security_boundaries.md#sb-33) [SB-34](docs/security_boundaries.md#sb-34)

### WebSocket compression

Per-message deflate is disabled by default. When enabled, negotiation requires
client and server no-context-takeover, compressed input and output use separate
caller-owned scratch slices, and decompression cannot exceed the configured
message capacity. An 8-bit server compression window is declined because zlib
cannot emit it reliably; incoming 8-bit client streams retain the same
decompression bound.
[SB-19](docs/security_boundaries.md#sb-19)

### Borrowed storage

Request and WebSocket message slices are borrowed from fixed connection
storage. Request and parameter slices remain valid until a synchronous handler
returns or its asynchronous token completes; WebSocket message slices remain
valid only for their callback. The application value itself must remain at a
stable address after `listen` or `listen_udp`.
[SB-35](docs/security_boundaries.md#sb-35)

### C ABI

The C ABI in `include/uWebZockets.h` uses opaque handles and copied route paths,
but returned `uwz_slice` values are still borrowed. Applications must destroy
opaque handles explicitly and handle every nonzero `uwz_error`. Copy request
fields and route parameters into caller-owned storage before a C callback
returns if asynchronous work needs them. Copy async tokens, marshal completion
to the owning event loop, and complete each generation at most once.
[SB-36](docs/security_boundaries.md#sb-36)

### Consumer verification

The project uses bounded buffers and protocol compliance tests to reduce risk,
but these controls do not guarantee the absence of defects. Consumers should
pin exact source or release hashes, review `THIRD_PARTY_NOTICES.md`, and test
the library under their own workload before production deployment.
[SB-04](docs/security_boundaries.md#sb-04) [SB-47](docs/security_boundaries.md#sb-47) [SB-48](docs/security_boundaries.md#sb-48) [SB-49](docs/security_boundaries.md#sb-49)

### Teardown

The application stops accepting work, waits for outstanding wakeup posts and
drains registered libxev operations before releasing TLS, QUIC, event-loop and
slab storage. Keep the application at a stable address once callbacks are
registered. Join threads that could call it before freeing its storage.
On Linux the [first successful loop](docs/adr/0030-backend-selection.md)
fixes the backend for the lifetime of the process. Only initial selection can
fall back to epoll. A subsequent change returns `error.BackendChanged`.
[SB-06](docs/security_boundaries.md#sb-06) [SB-09](docs/security_boundaries.md#sb-09) [SB-11](docs/security_boundaries.md#sb-11) [SB-46](docs/security_boundaries.md#sb-46)

### Assurance

Native Linux CI runs the centralized tests, C ABI checks and both event-loop
backends with ASan and UBSan instrumentation on the pinned C/C++ dependencies
and local C shim. LeakSanitizer checks intercepted allocations. Zig uses
safe-mode checks and the test allocator. A separate x86_64 Linux
MemorySanitizer job rebuilds C/C++ with origin tracking. Its
[smoke test](tests/sanitizers/msan_smoke.c) calls BoringSSL, libdeflate,
zlib and lsquic directly. Zig 0.17.1 cannot instrument Zig code with MSan.
The smoke excludes full TLS, worker and C ABI execution. The MSan contract
remains limited to the dependency boundary.
[SB-10](docs/security_boundaries.md#sb-10)

Google OSS-Fuzz/libFuzzer entrypoints exercise HTTP framing, WebSocket
masking, and QUIC/WebTransport packet boundaries. Local deterministic smoke
seeds are retained. Autobahn, h1spec, and the pinned
curl/ngtcp2 plus aioquic HTTP/3 gate add protocol coverage. Deployments should
still perform workload-specific QUIC load testing.
[SB-10](docs/security_boundaries.md#sb-10) [SB-16](docs/security_boundaries.md#sb-16) [SB-21](docs/security_boundaries.md#sb-21) [SB-27](docs/security_boundaries.md#sb-27) [SB-38](docs/security_boundaries.md#sb-38) [SB-50](docs/security_boundaries.md#sb-50)

### Platform support

Cross-platform support covers Linux and macOS on `x86_64` and `aarch64`.
Windows (`x86_64-windows-gnu` / MinGW ABI) remains compile-only until the
[native windows-2025 job](.github/workflows/windows.yml) passes for the
release commit. The gate includes the full suite, IOCP retirement,
immediate `AcceptEx` failure and SQL IOCP loopback checks. No Windows
binaries are published. Release tags also require native macOS checks.
FreeBSD, NetBSD, OpenBSD, and
DragonFlyBSD share the build graph but are not officially supported and have
no dedicated runtime CI coverage. Treat unverified platforms as community
builds and validate them against your own deployment requirements.
[SB-07](docs/security_boundaries.md#sb-07) [SB-44](docs/security_boundaries.md#sb-44)

### MCP tools (SB-64)

The [MCP endpoint](docs/mcp.md#authorization-and-trust) requires application
authentication on every request. Bind a distinct public principal to each
identity, verify cookie CSRF tokens, allow exact trusted origins and keep
loopback development mode behind a local listener. Protect the original HTTP
routes independently. Confirm each destructive operation outside model input.
Session IDs, progress tokens and annotations confer no authority.
[SB-64](docs/security_boundaries.md#sb-64)

Publish only reviewed metadata and successful results. The built-in audit
omits arguments, results, credentials and session identifiers. Enforce the
same policy in middleware, exporters and application logs. Treat tool output
as untrusted data. The runtime never fetches icons or embedded resources.
Handlers that fetch URLs own destination and redirect restrictions.
The [conformance check](scripts/check_mcp.py) and
[regression tests](tests/mcp-test) cover the initial tools profile.
[SB-64](docs/security_boundaries.md#sb-64)

## Disclosure

Please allow a reasonable remediation and release window before publication.
Security advisories will credit reporters who request attribution and will
describe affected versions, impact, and upgrade guidance without exposing
unnecessary exploit detail before a fix is available.
The [disclosure policy](docs/security/disclosure.md) assigns responsibility
for CVE requests, embargo changes, fixes, backports and notification. It
includes the [advisory template](docs/security/disclosure.md#advisory-template)
and [release note template](docs/security/disclosure.md#release-note-template).
[SB-05](docs/security_boundaries.md#sb-05) [SB-52](docs/security_boundaries.md#sb-52)
