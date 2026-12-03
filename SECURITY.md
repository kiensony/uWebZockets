# Security Policy

## Supported versions

Security fixes apply to the current development revision and the latest
released minor line. Older snapshots and unsupported raw transport internals
do not receive backports.

| Version | Supported |
| --- | --- |
| Current development revision | Yes |
| Latest released minor line | Yes |
| Older tagged releases | No |
| Earlier snapshots | No |

## Reporting a vulnerability

Do not open a public issue, pull request, discussion, or Autobahn report that
contains an undisclosed vulnerability.

Send a private report to
[trananhquan1009@gmail.com](mailto:trananhquan1009@gmail.com) or
[noah1109.tran@gmail.com](mailto:noah1109.tran@gmail.com). Include:

- the affected revision and target platform;
- a minimal reproducer or packet sequence;
- expected and observed behavior;
- impact and preconditions;
- logs or sanitizer output with secrets removed; and
- any suggested mitigation.

The maintainers will acknowledge the report, reproduce and assess it, prepare a
fix and regression test, and coordinate disclosure. Response time depends on
severity and maintainer availability; no fixed service-level agreement is
offered.

## Security boundaries

The live network surface is HTTP/1.1, bounded HTTP/2, RFC 6455 WebSockets,
RFC 7692 per-message deflate, HTTPS, and bounded HTTP/3 request/response
routing. HTTP/2 accepts plaintext prior knowledge or TLS ALPN and caps each
connection at eight streams. Raw QUIC engine, stream, packet, and QPACK
callbacks under `src/quic` are internal and are not a supported consumer
interface.

The outbound client (`src/client`) is HTTP/1.1 only and is also part of the
security surface: it verifies certificates when `verify` is enabled, requires a
caller-supplied trust store because BoringSSL ships none, applies SNI and
hostname or IP verification per session, and refuses to reuse one client with
different trust rules. `verify = false` is a development-only mode. The client
does not present a certificate, follow redirects, store cookies, use proxies,
or retry; callers own those policies.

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

Optional sessions use AES-256-GCM with authenticated key IDs and a durable
per-key nonce epoch. Stateless cookies copied before logout remain valid up
to their idle or absolute deadline or key retirement. Enable shared PostgreSQL
revocation and require authoritative admission for routes that need immediate
invalidation. Session and CSRF data require TLS in production.
[Session security and deployment](https://github.com/farbenbuilds/uWebZockets/wiki/sessions)

Optional JWT verification requires algorithm-bound keys and an explicit
allowlist. Deployments configure issuer, audience, and required claims for
their application. JWKS refresh contacts the configured numeric peer over
verified HTTPS and uses the configured authority for both Host and TLS.
[JWT verification and JWKS](https://github.com/farbenbuilds/uWebZockets/wiki/jwt)

Mutual TLS (`init_https_mtls`) verifies client chains against the caller's CA
bundle and fails the handshake closed in `required` mode. Authentication and
rate-limiting middleware compare credentials in constant time, fail closed on
malformed or duplicate fields, and rely on caller-owned fixed storage.
`App.catch_shutdown_signals` and `Cluster.catch_shutdown_signals` install one
process-wide watcher; deployments that already manage signals must not install
a second one.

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

Deployments must set connection, WebSocket message, write-queue, and HTTP/3
response capacities appropriate for their traffic, select an appropriate idle
timeout, and apply normal operating-system resource limits. The default idle
timeout is 120 seconds; `ConfiguredAppWithTimeout` can change it or disable
idle sweeping with zero. HTTP/3 additionally bounds decoded headers, request
bodies, packet buffers, connections, and active streams.

Static assets require an operator-controlled filesystem namespace. Untrusted
users must not create or replace entries beneath a mounted root. Publish
regular files as regular files; avoid substituting FIFOs, devices, or other
special types while serving. Confined no-symlink opening and descriptor kind
checks remain enforced. Source and sidecar preflight reject stable special
files before opening, but
the portable synchronous filesystem API does not guarantee progress against
hostile entry replacement or a stalled filesystem.

Parameterized routing stores at most 16 borrowed captures per request and 64
patterns per router. Global middleware is capped at 32 entries. Asynchronous
response tokens are generation-checked and one-shot; they are confined to the
owning event loop, invalidate on transport reuse, and must not be completed
from another thread without first marshalling work to that loop.

Per-message deflate is disabled by default. When enabled, negotiation requires
client and server no-context-takeover, compressed input and output use separate
caller-owned scratch slices, and decompression cannot exceed the configured
message capacity. An 8-bit server compression window is declined because zlib
cannot emit it reliably; incoming 8-bit client streams retain the same
decompression bound.

Request and WebSocket message slices are borrowed from fixed connection
storage. Request and parameter slices remain valid until a synchronous handler
returns or its asynchronous token completes; WebSocket message slices remain
valid only for their callback. The application value itself must remain at a
stable address after `listen` or `listen_udp`.

The C ABI in `include/uWebZockets.h` uses opaque handles and copied route paths,
but returned `uwz_slice` values are still borrowed. Applications must destroy
opaque handles explicitly and handle every nonzero `uwz_error`. Copy request
fields and route parameters into caller-owned storage before a C callback
returns if asynchronous work needs them. Copy async tokens, marshal completion
to the owning event loop, and complete each generation at most once.

The project uses bounded buffers and protocol compliance tests to reduce risk,
but these controls do not guarantee the absence of defects. Consumers should
pin exact source or release hashes, review `THIRD_PARTY_NOTICES.md`, and test
the library under their own workload before production deployment.

Application teardown is completion-driven: stop accepting new work, cancel and
drain registered libxev operations, then release TLS, QUIC, event-loop, and slab
storage. Consumers should call `deinit` through `defer` and must not copy or move
an `App` after `listen` or `listen_udp` has registered callbacks.

CI runs the centralized Zig and C ABI graph with ASan, UBSan, and leak
detection on native Linux while instrumenting the pinned C/C++ dependencies
and local C shim. A separate, mutually exclusive x86_64 Linux
MemorySanitizer job rebuilds those C/C++ components with origin tracking and
executes a focused dependency-boundary smoke. It does not claim MSan
instrumentation of Zig code or full C ABI behavior; the dependency-boundary
smoke is the permanent MSan contract dated 2026-10-19. Google
OSS-Fuzz/libFuzzer entrypoints exercise HTTP
framing, WebSocket masking, and QUIC/WebTransport packet boundaries; local
deterministic smoke seeds are retained. Autobahn, h1spec, and the pinned
curl/ngtcp2 plus aioquic HTTP/3 gate add protocol coverage. Deployments should
still perform workload-specific QUIC load testing.

Cross-platform support covers Linux and macOS on `x86_64` and `aarch64`.
Windows (`x86_64-windows-gnu` / MinGW ABI) has a native job that compiles the
complete Zig 0.17.0 safe-mode test/ABI graph, builds the static libraries, and runs the
test suite; official support follows a green runtime job for the release
commit. No Windows binaries are published. FreeBSD, NetBSD, OpenBSD, and
DragonFlyBSD share the build graph but are not officially supported and have
no dedicated runtime CI coverage. Treat unverified platforms as community
builds and validate them against your own deployment requirements.

## Disclosure

Please allow a reasonable remediation and release window before publication.
Security advisories will credit reporters who request attribution and will
describe affected versions, impact, and upgrade guidance without exposing
unnecessary exploit detail before a fix is available.
