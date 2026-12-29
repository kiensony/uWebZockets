# Threat model for the 3.0.0 baseline

[SB-02](../security_boundaries.md#sb-02) covers the supported surface in
[SECURITY.md](../../SECURITY.md). Follow each ID to the
[register](../security_boundaries.md) for ownership, regression files and
review triggers. The [review record](evidence/3.0.0/2026-12-27/README.md)
distinguishes design limits from results observed on this revision.

## Trust and accounting

A peer can choose bytes, order, timing, concurrency and when to disconnect.
The network can delay, duplicate or lose traffic. A valid TLS session does
not authorize a route. Treat headers, credentials, trace context, uploaded
content and responses from remote services as untrusted after decryption.
A tenant may hold genuine credentials with limited privileges.

Operators control configuration, key material, file trees, listener
descriptors, worker placement and destinations. In-process Zig and C code
must supply valid memory, respect lifetimes, authorize operations and avoid
blocking the event loop. The library cannot isolate arbitrary native code.
A malicious build input could alter any of these checks.

Work limits below apply per worker, connection, stream or call as stated.
They describe storage and admission, never a CPU-time guarantee for an
unlimited sequence of valid messages. External libraries, kernel queues,
callbacks and filesystem waits have separate costs. Size OS limits and
timeouts for the deployment. A disabled timer supplies no deadline.

## Data flow

```mermaid
flowchart TD
    peer[Remote peer] -->|TCP| tcp[Accept and reserve slot]
    tcp -->|TLS records| tls[TLS 1.3 and ALPN]
    tcp -->|Plaintext| detect[Protocol detection]
    tls --> detect
    detect --> h1[HTTP/1.1 parser]
    detect --> h2[HTTP/2 frames and HPACK]
    h1 -->|Upgrade| upgrade[WebSocket admission]
    h2 -->|Extended CONNECT| upgrade
    upgrade --> ws[Frames, fragments and message limits]
    ws --> callback[Borrowed application callback]
    peer -->|UDP| udp[Ancillary checks and GRO split]
    udp --> quic[QUIC and isolated TLS 1.3]
    quic --> h3[HTTP/3 streams and QPACK]
    h1 --> router[Route selection and middleware]
    h2 --> router
    h3 --> router
    operator[Operator] -->|Limits and credentials| worker[Stable worker storage]
    worker --> tcp
    worker --> udp
    ffi[C caller] -->|Handles, routes and callbacks| router
    router --> callback
    callback -->|Deferred| token[One pending generation]
    token -->|Owning loop| output[Bounded response or send queue]
    ffi -->|Copied token on owning loop| token
    callback -->|Immediate| output
    output -->|TCP or QUIC| peer
    callback -->|Explicit integrations| services[Worker services and remote peers]
    callback --> telemetry[Bounded logs, metrics and traces]
    operator -->|Signal or shutdown request| stop[Stop admission and quiesce]
    stop --> drain[Drain or cancel I/O and invalidate tokens]
    drain --> retire[Retire callbacks and release worker storage]
```

## Admission and wire protocols

Values are defaults from [ServerConfig](../../src/router/config.zig),
[HTTP/1 limits](../../src/http/parser.zig) and
[request storage](../../src/http/request.zig) unless stated otherwise.
Configuration may change these values before the worker starts. Each row
names the relevant wire clause and any stricter local rule.

| Boundary and asset | Attacker capability, entry point and trust transition | Maximum work | Failure mode and detection | Contract |
| --- | --- | --- | --- | --- |
| SB-06, SB-07, SB-11, SB-37, SB-45 · sockets and slot ownership | A slow or disconnecting TCP peer reaches `App.listen`. Accept transfers a socket from the kernel to one loop and one pool slot. | 1,024 connections, 64 KiB pending output per connection, idle timeout 120 s. Zero disables idle sweeping. | Exhaustion refuses admission. Close waits for callback ownership before reuse. Check pool counts and [completion tests](../../tests/core-test/xev_tests.zig) plus [IOCP retirement](../../tests/core-test/iocp_tests.zig). | [RFC 9293 §3.5](https://www.rfc-editor.org/rfc/rfc9293.html#section-3.5), [cluster lifecycle](../adr/0007-cluster-lifecycle-and-failures.md#decision) |
| SB-28 to SB-31 · credentials, identity and replay-sensitive state | A peer proposes an identity, protocol and possibly replayed early data. `init_https` and `init_https_mtls` pass accepted plaintext to dispatch. | One TLS 1.3 session per socket, bounded BIO queues, ALPN `h2` or `http/1.1`. Requesting a client certificate disables early data. Plain HTTPS early dispatch permits only GET, HEAD, OPTIONS and TRACE. Handlers must make these replay-safe. | Missing required identity or invalid chain fails the handshake. Unsafe early dispatch returns 425. Observe [TLS tests](../../tests/transport-test/tls_tests.zig) and handshake errors. Rotate by restart. No automatic kTLS handoff. | [RFC 8446 §§4.4, 8](https://www.rfc-editor.org/rfc/rfc8446#section-4.4), [replay](https://www.rfc-editor.org/rfc/rfc8446#section-8), [RFC 8470 §5.2](https://www.rfc-editor.org/rfc/rfc8470#section-5.2), [context policy](../../src/crypto/tls.zig) |
| SB-12, SB-13, SB-16 · request boundaries and pipelined bytes | A peer fragments or pipelines input at HTTP/1.1 `consume`. Only a valid request head and its framed body enter a handler or admitted stream sink. | 8 KiB request line, 16 KiB fields, 64 fields, 16 KiB decoded buffered body, 30 s incomplete-request deadline. | Reject invalid framing, over-limit input or incomplete messages. Never treat an ambiguous suffix as a new request. Check [framing tests](../../tests/http-test/http_body_decoder_tests.zig) and h1spec. | [RFC 9112 §§6.3, 7.1, 9.3](https://www.rfc-editor.org/rfc/rfc9112.html#section-6.3), [chunked coding](https://www.rfc-editor.org/rfc/rfc9112.html#section-7.1), [persistence](https://www.rfc-editor.org/rfc/rfc9112.html#section-9.3) |
| SB-14, SB-15 · stream identity, header state and credit | A peer interleaves HTTP/2 frames after prior knowledge or ALPN. Preface, stream state, HPACK and window accounting precede dispatch. | Eight streams per connection by default. [Native builds](../../builds/targets/native.zig) can set `-Dh2-max-streams` from 8 through 128. Per-stream storage scales with this limit. Default 16 KiB encoded header block, shared HTTP field limits, 16 KiB buffered body per stream, 4 KiB and 32 response fields. | Reject invalid streams or terminate on connection-wide errors. Check [frame and flow tests](../../tests/http2-test/http2_tests.zig) and [HPACK vectors](../../tests/http2-test/http2_hpack_tests.zig). | [RFC 9113 §§4–5](https://www.rfc-editor.org/rfc/rfc9113.html#section-4), [stream state](https://www.rfc-editor.org/rfc/rfc9113.html#section-5), [RFC 7541 §4](https://www.rfc-editor.org/rfc/rfc7541#section-4) |
| SB-17, SB-15 · upgrade authority | A browser or client proposes an upgrade or extended CONNECT. The selected route and application origin, authentication and subprotocol checks precede message callbacks. | One WebSocket protocol per upgraded socket or one active tunnel per HTTP/2 connection, with ordinary sibling streams. | Decline a failed upgrade or extra tunnel. A protocol handshake alone grants no application access. Check [handshakes](../../tests/ws-test/ws_tests.zig) and [HTTP/2 server cases](../../tests/http2-test/http2_server_tests.zig). | [RFC 6455 §4.2](https://www.rfc-editor.org/rfc/rfc6455#section-4.2), [RFC 8441 §5](https://www.rfc-editor.org/rfc/rfc8441#section-5) |
| SB-18 to SB-21, SB-35 · message bytes, compression state and queues | A peer supplies masked fragments, control frames or negotiated compressed messages. Frame and UTF-8 validation precede a borrowed message callback. A slow subscriber can stall its own writes. | 125-byte control payload, 16 KiB message, separate bounded compression scratch, no context takeover. Deflate defaults off. Only HTTP/1.1 routes opt in. Queue limits apply per recipient. | Decline unsupported settings and 8-bit server compression. Reject malformed or oversized messages, apply send backpressure and count accepted publications. Check [message cases](../../tests/ws-test/ws_tests.zig) and [Autobahn](../../.github/workflows/autobahn_compliance.yml). | [RFC 6455 §5](https://www.rfc-editor.org/rfc/rfc6455#section-5), [§8.1](https://www.rfc-editor.org/rfc/rfc6455#section-8.1), [RFC 7692 §7.1](https://www.rfc-editor.org/rfc/rfc7692#section-7.1) |
| SB-08, SB-24 · datagram identity and address metadata | A remote sender supplies UDP packets. The OS provides control data to `listen_udp`. Split validated GRO aggregates into individual datagrams before handing them to lsquic. | At most 64 Linux segments of up to 2,048 bytes each. Other receive paths use one datagram. | Drop invalid, truncated or ambiguous aggregates. Keep sibling datagrams distinct. Check [ancillary cases](../../tests/quic-test/udp_receive_tests.zig), [GRO tests](../../tests/quic-test/udp_gro_tests.zig) and backend wakeups. | [RFC 9000 §12.2](https://www.rfc-editor.org/rfc/rfc9000.html#section-12.2), [receive contract](../../src/core/udp_receive.zig) |
| SB-22, SB-23, SB-25, SB-27 · QUIC state, field storage and stream isolation | An HTTP/3 peer controls stream timing, fields and bodies. Isolated `h3` TLS disables 0-RTT. lsquic passes decoded fields through request validation before routing. | For capacity C, C connection and C stream slots, 2C header sets and max(16, 4C) output packets. QPACK decoder dynamic capacity and blocked streams both zero. Default 16 KiB buffered request body, 4 KiB and 64 response fields, 64 KiB response body. | Invalid messages fail the affected stream. Exhaustion refuses new work. Completed CONNECT returns 501. No live WebTransport, push or application datagrams. Check [stream tests](../../tests/quic-test/quic_tests.zig) and [interop](../../.github/workflows/http3_compliance.yml). | [RFC 9114 §4.1.2](https://www.rfc-editor.org/rfc/rfc9114.html#section-4.1.2), [RFC 9204 §2.1.2](https://www.rfc-editor.org/rfc/rfc9204.html#section-2.1.2), [engine settings](../../src/quic/engine.zig), [ADR 0001](../adr/0001-http3-datagram-and-webtransport.md) |

## Application and foreign callers

| Boundary and asset | Attacker capability, entry point and trust transition | Maximum work | Failure mode and detection | Contract |
| --- | --- | --- | --- | --- |
| SB-26, SB-32, SB-33, SB-37 · route and principal | A caller selects method, target, fields and credentials. `Router.match_request` selects a route. Middleware and the handler decide authority. QUERY requires valid Content-Type syntax on every transport. The handler checks content against the media type. | Defaults of 256 radix nodes, 64 parameter patterns, 16 borrowed captures and 32 middleware entries. Caller-owned rate buckets. | Refuse invalid registration or capacity overflow. Reject duplicate credentials, invalid headers and missing QUERY type. Check [routing tests](../../tests/app-test/router_tests.zig) and [middleware tests](../../tests/http-test/middleware_tests.zig). | [RFC 10008 §2](https://www.rfc-editor.org/rfc/rfc10008.html#section-2), [RFC 9110 §8.3](https://www.rfc-editor.org/rfc/rfc9110.html#section-8.3), [router capacities](../../src/router/config.zig) |
| SB-12, SB-14, SB-22, SB-35 · streaming ownership | A peer can send a long upload and pause or disconnect. An admitted `BodyRoute` delivers borrowed chunks to a sink. | The route sets `max_body_bytes` and `max_active`. Pausing withholds reads or credit and retains a bounded suffix. The buffered body ceiling does not set the streaming limit. | Decline excess work, cancel on failure or disconnect and never reuse a borrowed slice after its callback. Check [body decoder tests](../../tests/http-test/http_body_decoder_tests.zig) and transport cases. | [ADR 0008 public contract](../adr/0008-request-body-streaming.md), [multipart decision](../adr/0011-incremental-multipart.md) |
| SB-34, SB-35 · response authority and request storage | The client disconnects or resets while application work is pending. A copied `AsyncResponse` returns to the owning loop. It may complete only a live matching generation. | One pending generation per connection or request stream, a 64-bit generation counter and bounded response storage. Request views last through synchronous return or deferred completion while live. | Reject stale or repeated completion. A failed bounded writer can leave work pending for retry. Cancel before reuse and never dereference after destruction. Check [token tests](../../tests/app-test/router_tests.zig) and [reset cases](../../tests/http2-test/http2_server_tests.zig). | [Async state and completion contract](../../src/http/async_response.zig), [RFC 9113 §6.4](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.4) |
| SB-36, SB-38 · C handles and callback pointers | A native caller passes lengths, paths and callbacks to `uwz_app_route` or completes through `uwz_async_response_end`. Registration copies the path. The caller retains user data and copies borrowed values needed later. | 64 routes, 2,048 bytes per path, 16 captures, 32 middleware entries and one completion per generation. Native pointer validity remains the caller's obligation. | Check every nonzero `uwz_error`. Duplicate tokens or destruction inside callbacks fail with invalid state. Destroy after the loop drains. Run [ABI cases](../../tests/ffi-test/c_api_tests.zig) and [C and C++ probes](../../tests/c_api). | [C header, slice, token and destruction contracts](../../include/uWebZockets.h) |
| SB-45, SB-49 · static namespace and worker progress | Clients choose paths and encodings. The operator controls roots, sources and compressed sidecars. Confined opening and descriptor checks mediate access. | Fixed path and delivery buffers. Files may span many sends. Synchronous filesystem latency has no hard bound. | Reject symlinks and stable special files. Hostile entry replacement or a stalled mount can block progress. Check [static cases](../../tests/http-test/static_files_tests.zig) and [sidecars](../../tests/http-test/static_sidecar_tests.zig). | [ADR 0009](../adr/0009-static-content-coding.md), [ADR 0010](../adr/0010-bounded-file-streaming.md) |

## Outbound, optional and administrative boundaries

| Boundary and asset | Attacker capability, entry point and trust transition | Maximum work | Failure mode and detection | Contract |
| --- | --- | --- | --- | --- |
| SB-39 to SB-43 · peer identity and response bytes | A remote HTTP/1.1 server controls responses. The client connects with configured trust roots, SNI and DNS or IP checks when verification is enabled. Unverified mode is for development. | One fetch per active slot, 16 KiB response head, 64 fields, 8 KiB trailers, eight interim responses and caller body budget. No implicit redirect, cookie jar, proxy or retry. | Reject a trust change, invalid identity or conflicting framing. Check [client tests](../../tests/transport-test/client_tests.zig). | [RFC 9525 §§6.3–6.4](https://www.rfc-editor.org/rfc/rfc9525.html#section-6.3), [RFC 9112 §6.3](https://www.rfc-editor.org/rfc/rfc9112.html#section-6.3), [parser](../../src/client/http1.zig) |
| SB-55, SB-56 · database and object credentials | Untrusted records, path inputs and service responses cross a configured TLS endpoint into SQL or S3. Bind query data and keep destination choice under operator control. | SQL pool and row storage fixed at startup. One logical S3 operation per worker-owned instance, with an absolute retry deadline. SQLite may allocate in C. Total TLS allocation proof remains open. | Discard uncertain transactions, fail authentication or reject a busy slot. Never follow S3 redirects. Check [SQL tests](../../tests/sql-test/sql_runtime_tests.zig) and [S3 policy](../../tests/s3-test/endpoint_tests.zig). | [ADR 0013](../adr/0013-worker-local-sql.md#decision), [ADR 0020](../adr/0020-s3-worker-storage.md#decision) |
| SB-57, SB-58 · job ownership and cached data | An application may retry after a crash or read from a different worker. A database lease governs settlement. Local cache hits convey no authority. | Configured slots, attempt limit, lease expiry, fixed cache table and byte pool. A write may scan the entire table. | Reject stale settlement and oversized values. Handlers own idempotency. Expect eviction and lost cache contents. Check [lease tests](../../tests/jobs-test/postgres_worker_tests.zig) and [cache tests](../../tests/cache-test/memory_tests.zig). | [ADR 0021](../adr/0021-durable-jobs.md#decision), [ADR 0022](../adr/0022-memory-cache.md#decision) |
| SB-32, SB-59, SB-60 · session, token and CSRF identity | A caller can retain a previously valid credential. A signed cookie remains readable. Sessions bind the audience and key. JWTs require explicit algorithms, issuer, audience and claim policy. | 512-byte session payload, key-specific epoch and counter, bounded verification scratch and rate-limited JWKS refresh. | Refuse bad signatures, expired sessions or unavailable authoritative admission. Stateless logout alone cannot revoke copies or separate JWTs. Check [session tests](../../tests/app-test/sessions_tests.zig) and [JWT tests](../../tests/app-test/jwt_tests.zig). | [ADR 0023](../adr/0023-sealed-sessions.md#decision), [ADR 0024](../adr/0024-jwt-verification.md#decision), [RFC 8725 §3](https://www.rfc-editor.org/rfc/rfc8725.html#section-3) |
| SB-61, SB-64 · RPC messages and tool authority | Untrusted callers choose RPC data and request tools. Authenticate each MCP call, bind the principal, check origin and CSRF and obtain separate approval for destructive work. Treat results as untrusted. | Bounded per-call codec scratch and depth. One queued gRPC output. MCP defaults to 16 sessions per worker and one invocation per session. | Reject invalid lengths, unauthorized calls or capacity excess. Check [gRPC](../../tests/protocol-test/grpc_tests.zig) and [MCP](../../tests/mcp-test/server_tests.zig) cases. | [ADR 0025](../adr/0025-standalone-protobuf-and-grpc.md#decision), [MCP trust](../mcp.md#authorization-and-trust) and [bounds](../mcp.md#bounds-and-lifetime) |
| SB-62, SB-63 · admin metrics, logs and spans | A scraper can learn worker occupancy. A peer can supply trace state and increase sampling. Restrict the metrics route. Only deployment configuration selects the verified collector. | Fixed labels, worker-local span slots and caller-sized rings. No request waits for exporter capacity. | Drop excess records, monitor loss and keep credentials out of labels and custom data. Check [metrics](../../tests/observability-test/metrics_tests.zig) and [export](../../tests/observability-test/otlp_tests.zig) cases. | [ADR 0026](../adr/0026-observability.md#decision) |
| SB-06, SB-09, SB-46 · listeners, work in flight and memory lifetime | A supervisor supplies descriptors or requests shutdown while peers hold connections. `request_shutdown` stops new work, drains, cancels and then retires callbacks. Keep the app stationary after listen. | One process signal watcher, 1–4 activated Linux sockets or a dedicated rolling pair. One TCP grace deadline, default 5 s, zero for immediate cancellation. Up to eight blocked HTTP/2 acknowledgements. QUIC has separate cooldown. | Freeze GOAWAY admission, send WebSocket Close 1001, cancel overdue work and wait for completions before freeing storage. A blocking callback can delay exit. Check [process handoff](../../scripts/check_rolling_restart.py) and [drain cases](../../tests/http2-test/drain_tests.zig). | [ADR 0027](../adr/0027-graceful-drain.md#protocol-boundaries), [service lifecycle](../adr/0012-worker-module-lifecycle.md#decision), [RFC 9113 §6.8](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.8), [RFC 6455 §7.4.1](https://www.rfc-editor.org/rfc/rfc6455#section-7.4.1) |

## Assurance and release authority

| Boundary and asset | Capability, entry and transition | Maximum work | Failure mode and detection | Contract |
| --- | --- | --- | --- | --- |
| SB-04, SB-47, SB-48 · source identity | An upstream or build change can substitute a component. Versioned manifests and a reviewed source tag select consumer input. | Only the enumerated inputs and locked versions enter the build. Exclude test-only h1spec from distribution. | Stop on pin, digest, mirror, license or tag disagreement. Inspect [source records](supply_chain.md) and [publish checks](../../.github/workflows/publish.yml). | [Fork policy](../dependency_forks.md), [release checklist](../../CI_CD_PIPELINE.md#release-checklist) |
| SB-01 to SB-03, SB-05, SB-10, SB-44, SB-50 to SB-54 · evidence and private reports | A change can overstate support or expose an unannounced issue. Private intake enters restricted review. Approved evidence accompanies the release. | Check the complete register, each changed claim and each affected supported line. Bound access to named participants. | Reject incomplete rows, withhold unverified claims and record missing native or independent review. Check [gate tests](../../scripts/test_security_boundaries.py) and [tabletop](evidence/3.0.0/2026-12-27/tabletop.md). | [Evidence contract](../security_boundaries.md#evidence-contract), [disclosure procedure](disclosure.md#cve-and-approval) |
