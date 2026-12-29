# µWebZockets Codebase

## Scope

µWebZockets 3.1.0 is a Zig 0.17.1 server framework with optional application
modules. It supports HTTP/1.1, HTTP/2, WebSocket and HTTP/3 with bounded
HPACK protocol storage. It combines an
event-driven cross-platform transport (POSIX and Windows IOCP), fixed-capacity
protocol state, a data-oriented router, and C libraries for TLS, compression, and QUIC.

The current design makes bounded resource use explicit. Startup allocates one
contiguous slab that holds the connection pool, per-connection HTTP/1.1 request
buffers, WebSocket message regions, response write queues, and optional
compression scratch. `ServerConfig` presets and `Server.builder` compute that
slab from named limits before allocating it once. The `max_body_size` limit
sizes the HTTP/1.1 request buffers; HTTP/2 stream bodies and HTTP/3 request
bodies keep their compiled 16 KiB transport slabs. Network callbacks then reuse
those regions without general-purpose allocation. WebSocket compression and
HTTP/3 allocate their fixed slabs when the feature is configured, before
listening begins. Route arrays are immutable after either listener starts, so
callbacks never observe a structural mutation.

Thread-per-core cluster workers each own one such slab, run one libxev loop,
and coordinate only through lock-free sequence rings. `ClusterState`,
`WorkerFailure`, `FailurePhase`, and `PublishReport` make lifecycle, failure,
and delivery outcomes explicit; `src/router/worker_group.zig` owns lifecycle
transitions, release claiming, borrowed thread start/join, and first-failure
capture. Physical-core affinity, `SO_REUSEPORT`,
`TCP_DEFER_ACCEPT`, and `TCP_QUICKACK` are applied during startup and accept;
no mutex or spinlock remains on the steady-state I/O path.
On Linux the first successful loop fixes libxev dispatch for the process.
The initial io_uring probe and loop setup can fall back to epoll.
[ADR 0030](docs/adr/0030-backend-selection.md) covers selection, retry
bounds and the internal backend interface.

`src/router/cluster_runtime.zig` owns worker construction and supervision.
`src/core/connection_parking.zig` owns bounded pending delays; TCP owns timer
effects and clears parking before application callbacks. HTTP/2 storage layout
and carving live in `src/http2/session_storage.zig`; generation-checked response
completion lives in `src/http/async_response.zig`. QUIC decoded field sections
and one-shot release live in `src/quic/header_set.zig`. Existing public names
remain direct aliases to these owners.

## Design rules

Optional SQL lives under `src/sql/` and is enabled with `-Dsql=true`.
Pure PostgreSQL protocol/authentication/row codecs are separate from the
worker-owned asynchronous pool, transactions, and migration runners.
`src/modules/service.zig` owns fixed-capacity lifecycle hooks; the core has no
SQL dependency. The optional SQLite amalgamation links only with
`-Dsqlite=true`. See [SQL](https://github.com/farbenbuilds/uWebZockets/wiki/sql), [module lifecycle](https://github.com/farbenbuilds/uWebZockets/wiki/modules),
and [ADR 0013](docs/adr/0013-worker-local-sql.md) for ownership and acceptance limits.

`src/sessions/` owns the sealed-cookie format, keyring, durable nonce source,
bounded JSON codec, and optional PostgreSQL revocation adapter. `src/jwt/`
owns prepared verification keys, compact parsing, claims policy and HTTPS
key refresh. Both modules use the worker lifecycle in `src/modules/service.zig`.
See [ADR 0023](docs/adr/0023-sealed-sessions.md) and
[ADR 0024](docs/adr/0024-jwt-verification.md).

`src/template/` validates HTML templates at compile time and performs
allocation-free HTML escaping at render time; it writes escaped text to a
caller-owned `std.Io.Writer`.

`uz.proto` is a standalone package module, enabled with `-Dproto=true`.
`uz.grpc` imports it and uses the generic HTTP/2 profile in `src/http2/`.
`-Dgrpc=true` enables both modules. Per-call buffers are carved from an opt-in
startup slab, and flow control and terminal output use the connection's write
queue. [ADR 0025](docs/adr/0025-standalone-protobuf-and-grpc.md)

1. Data is grouped by access pattern. The pool's activity bitmap and the
   router's parallel node arrays are scanned independently from cold fields.
2. Parsing and transforms are expressed as small functions with explicit input
   and output state. Stateful I/O remains localized at transport boundaries.
3. Hot paths have fixed capacity. Exhaustion returns an error or closes the
   offending peer instead of allocating.
4. Non-blocking I/O (epoll, io_uring, kqueue, and IOCP via libxev) drive callbacks.
   Zig's C and C++ toolchain compiles the vendored libraries from pinned sources.
5. WebSocket masking operates on native SIMD vectors before handling the scalar
   tail.

## Type readability

Type surfaces are named, explicit, and flat. Union payloads, callback fields,
and partial-configuration records are declared once with a one-line doc comment
instead of appearing inline: the HTTP/2 `Event` union uses `HeadersEvent`,
`DataEvent`, `GoAwayEvent`, `StreamResetEvent`, `WindowUpdateEvent`, and
`DiscardedDataEvent`; `Response` fields use `Http2EndFn`, `Http3WriteFn`, and
`AsyncCompleteFn`; `WsBehavior` uses the named `Ws*Callback` aliases;
`ServerConfig.with` takes the explicit `ServerConfig.Overrides` record instead
of reflection over `anytype`; transport callback fields use `CloseCallback` and
`TickCallback`. Aliases are zero-cost and additive: exported names, field
order, defaults, wire behavior, and capacities are unchanged. Comptime
factories remain for capacity and platform specialization only.

## Layout

```text
uWebZockets/
├── build.zig                 # thin versioned graph injector
├── build.zig.zon             # Zig 0.17 package manifest
├── builds/
│   ├── orchestrator.zig        # target selection and aggregate steps
│   ├── vendor/
│   │   ├── root.zig            # artifact wiring and the translated C module
│   │   ├── boringssl.zig       # BoringSSL source lists, defines, and C++ flags
│   │   ├── lsquic.zig          # assembled lsquic tree and sources
│   │   ├── libdeflate.zig      # libdeflate sources
│   │   └── zlib.zig            # bundled zlib sources
│   ├── sanitizers.zig          # ASan/MSan runtime configuration
│   ├── testing.zig             # unit, C ABI, h1spec, and Autobahn steps
│   ├── fuzzing.zig             # deterministic and OSS-Fuzz targets
│   ├── examples.zig            # example executables and run steps
│   ├── template_bench.zig      # SIMD HTML escaping benchmark wiring
│   └── targets/
│       ├── native.zig         # TCP, io_uring/IOCP, TLS, and QUIC graph
│       ├── wasm.zig           # freestanding and WASI edge graph
│       └── ebpf.zig           # XDP redirect and latency histogram objects
├── flake.nix                 # native GNU/musl and macOS packages
├── docs/                     # decision records and dependency-fork policy
├── include/uWebZockets.h     # versioned C ABI declarations
├── src/
│   ├── root.zig              # supported public API
│   ├── version.zig           # single Zig source of truth for the release version
│   ├── c_api.zig             # exported C ABI facade (handlers in c_api/)
│   ├── client/               # bounded HTTP/1.1 client (request builder, parser, transport)
│   ├── core/                 # libxev I/O plus transport-neutral protocol core
│   │   ├── activation.zig    # Linux socket activation and rolling listener selection
│   │   ├── affinity.zig      # physical-core selection and thread pinning
│   │   ├── drain.zig         # pure graceful shutdown deadline transitions
│   │   ├── ktls.zig          # Linux kTLS and zero-copy file transfer
│   │   ├── signal.zig        # graceful-shutdown signal watcher
│   │   └── udp.zig           # completion-owned UDP/QUIC transport
│   ├── crypto/               # bounded BoringSSL TLS, ephemeral certificates, Web Crypto
│   ├── edge/                 # WinterCG-compatible edge surface
│   ├── ffi/                  # bounded generation-checked shared memory
│   ├── http/                 # strict HTTP/1.1 parser, response writer, and request helpers
│   ├── http2/                # bounded frames, slab-carved session storage, and HPACK
│   ├── modules/              # fixed-capacity worker lifecycle hooks
│   ├── router/               # slab-carved radix router, App API, config, builder, worker group
│   ├── rpc/                  # bounded JSON-RPC registry and dispatcher
│   ├── s3/                   # optional SigV4, XML and worker-owned object storage
│   ├── jobs/                 # optional SQL-backed queues, leases and intervals
│   ├── cache/                # worker-local records and copied bytes
│   ├── sql/                  # optional worker-local PostgreSQL/SQLite codecs, pool, and migrations
│   ├── template/             # compile-time HTML validation and allocation-free escaping
│   ├── ws/                   # streams, pure backpressure, framing, pub/sub
│   ├── observability/        # metrics, access logs, request spans, W3C context, eBPF
│   ├── trace/                # OTLP/HTTP codec and background export
│   ├── xdp/                  # AF_XDP UMEM rings, TX path, and bypass policy
│   ├── quic/                 # lsquic HTTP/3, WebTransport, and datagram ring
│   └── tests/                # centralized ordinary Zig unit tests
├── fuzz/                     # libFuzzer ABI targets and local smoke drivers
├── oss-fuzz/                 # Google OSS-Fuzz build and corpus metadata
├── tests/
│   ├── main.zig              # aggregation root for `zig build test`
│   ├── core-test/            # loop, xev backend, signals, helpers, parking
│   ├── http-test/            # HTTP/1.1, request bodies, templates, static files
│   ├── http2-test/           # frames, HPACK, HTTP/2 server and file streaming
│   ├── ws-test/              # RFC 6455 framing and integration suites
│   ├── quic-test/            # QUIC, UDP, HTTP/3, and WebTransport suites
│   ├── sql-test/             # PostgreSQL, SQLite, wire codecs, migrations
│   ├── s3-test/              # SigV4, XML, HTTPS peer and MinIO fixtures
│   ├── jobs-test/            # durable worker, migration, lease and recovery fixtures
│   ├── cache-test/           # storage, eviction, expiry and worker isolation
│   ├── observability-test/   # scrapes, access logs, trace chains, OTLP, dev log
│   ├── app-test/             # framework, router, RPC, config, module services
│   ├── transport-test/       # client, TLS, and TLS echo suites
│   ├── ffi-test/             # C ABI and C consumer suites
│   ├── protocol-test/        # optional Protobuf and gRPC suites
│   ├── fuzz-test/            # Smith corpus harness and fuzz-step root
│   ├── support/              # shared suite helpers
│   ├── autobahn/             # RFC 6455 target, baseline, and Zig report verifier
│   └── h1spec/               # HTTP/1.1 compliance target
├── examples/                 # HTTP, HTTPS, WebSocket, JSON-RPC, builder, and cluster examples
└── vendor/                   # h1spec compliance submodule
```

## Runtime data flow

```text
libxev accept/read
      |
      v
fixed connection slot ----> optional bounded TLS BIO pair
      |
      v
HTTP request accumulator --> strict parser --> middleware --> radix route
                                      |                       |
                                      |                       +--> bounded HTTP writer
                                      |                       +--> one-shot async token
                                      v
                             WebSocket upgrade
                                      |
                                      v
                       Tachyon frame and message handling
                                      |
                     SIMD unmask + streaming UTF-8
                                      |
                                      v
                         callback / bounded pub-sub

UDP read/timer --> lsquic engine --> bounded QPACK header set --> same router
                                   |                           |
                                   v                           v
                            bounded body slab          structured H3 response
```

The connection pool owns a contiguous `TcpConnection` slab and a separate
activity bitmap. `src/router/config.zig` sizes one larger contiguous region:
pool state, request buffers, WebSocket message storage, write queues, and
optional compression scratch. `ConfiguredApp` and the `Server.builder` carve
per-connection slices from that region. This avoids one allocation per accepted
socket and makes cleanup deterministic. A closed slot is not returned to the
freelist until its close, read, and write completions have all drained,
preventing an old completion from observing a reused connection.

Shutdown reverses that ownership graph. The application first rejects new
work, stops recurring timers, requests cancellation of accept, read, write and
UDP operations, and runs the loop until every callback is disarmed. On Windows,
the transport submits queued IOCP operations before requesting cancellation
as described in [ADR 0004](docs/adr/0004-windows-iocp-accept-and-queued-close.md).
Both the target and its cancellation need a live socket. Whichever callback
retires last closes it once. Idle sockets close immediately. A late successful
accept releases the new socket without dispatching it. TCP slots remain owned
until any read or write handler on the stack returns.

`src/core/udp.zig` owns its fixed receive buffer, QUIC engine, read, timer,
cancellation, and close completions as one unit. Only after both transports
drain are TLS state, QUIC state, the loop, and contiguous slabs released.

A scheduler timer failure stops rearming. After the drain, `run()` and
`shutdown()` report `error.ShutdownIncomplete` even on repeated checks.
Intentional cancellation leaves the scheduler healthy.

The registration-to-handler map for native callbacks is in
[callback_lifecycle](https://github.com/farbenbuilds/uWebZockets/wiki/callback_lifecycle).

## HTTP/1.1

The TCP connection accumulates a bounded request until the parser can prove it
is complete. The parser rejects conflicting or malformed framing, excessive
request lines, headers, bodies, and unsupported expectations. Pipelined bytes
are retained and parsed again after a response completes.

The router is a fixed-capacity runtime radix tree represented by parallel
arrays for segments, child/sibling/parent links, route bits, method handlers,
and WebSocket behaviors. An open-addressed static-route index (one FNV-1a hash
plus node slot per entry, sized to twice `max_nodes`) resolves exact routes
before the radix walk; a slot is accepted only after its node's stored segments
are compared byte for byte, so a hash collision falls through to the walk.
Pattern routes are unchanged. Up to 64 pattern
routes accept `:name` for one nonempty segment and a terminal `*name` for the
remaining path, including an empty remainder. A request owns 16 borrowed
capture slots and exposes them
through `Request.get_param`. Static specificity wins over parameter and
wildcard matches; malformed patterns and duplicate names fail registration.

Up to 32 global middleware callbacks execute in registration order and stop
explicitly or when a response starts. Routes can use the original synchronous
callback, an explicit context pointer, or a generation-checked asynchronous
token. A pending token prevents request-buffer or HTTP/3 stream reuse and can
complete exactly once on its owning event loop. The router also supports HEAD
fallback, OPTIONS, `Allow`, and an `any` fallback. Route strings and callback
contexts have different ownership: route strings are copied during
registration, while callback contexts remain borrowed and must outlive the
application.

Response metadata is validated against control-character injection and
ambiguous `Content-Length` or `Transfer-Encoding`. Writes enter a bounded ring
queue and handle partial kernel writes. A fully drained ring normalizes its head
to keep the next logical write contiguous instead of creating a delayed-ACK
wrap split. Producers observe `error.WouldBlock` instead of causing unbounded
memory growth. Chunk headers, bodies, and terminators are copied into that ring
as parts, so no per-connection chunk scratch allocation or fixed 8 KiB chunk
ceiling is needed.

`src/http/middleware.zig` carries the built-in `Auth` handler and re-exports
the rate-limit surface from `src/http/rate_limit.zig`. `Auth` compares Basic
and Bearer credentials in constant time after decoding Basic into bounded stack
storage, and fails closed on missing, duplicate, or malformed fields.
`RateLimit` is a fixed-state token bucket over caller-owned storage: refill math
is pure and clamped, a full table evicts the oldest key and starts it empty so
key rotation cannot reset a budget, and the handler reads the monotonic clock at
the middleware boundary. The dedicated module owns the bucket table, index, and
LRU. `middleware.RateLimitWorker(capacity)` combines this storage for a single
worker. Initialize each instance in place before registering the middleware.

2.2.0 adds the streaming and static-asset modules. `src/http/body_decoder.zig`
is the pure HTTP/1 head/body framing state machine; `src/http/streaming_request.zig`
and `src/http/request_body.zig` define the metadata-only request view, sink
callbacks, admission limits, and generation-checked `BodyControl`.
`src/http/multipart_streaming.zig` and `src/http/multipart_sink.zig` provide the
incremental RFC 7578 parser and part-sink adapter. `src/http/file_transfer.zig`
owns one bounded file window per transport; `src/http/negotiate.zig` selects
identity, gzip, or br from every `Accept-Encoding` field; and
`src/http/static_files.zig` combines validators, ranges, freshness checks, and
sidecar selection. The request-streaming types are bound live on HTTP/1.1, TLS HTTP/1.1,
HTTP/2, and HTTP/3 through `App.post_stream`, `put_stream`, and
`patch_stream`. Every transport supports pause/resume; H2 withholds stream
credit and H3 stops reading with a bounded suffix. Live 100 MB uploads pass on
plaintext, TLS, HTTP/2, and HTTP/3 socket pairs.

## Client

`src/client/` is a bounded HTTP/1.1 client: `request.zig` builds the head,
`http1.zig` is a pure response parser (content-length, chunked with trailers,
close-delimited, 1xx handling), and `connection.zig` owns the libxev connect,
read, write, timer, and cancel lifecycle per slot. `src/crypto/tls_client.zig`
provides the BoringSSL client context with SNI and hostname verification.
Storage lives entirely in the `client(N)` slab; the plaintext steady state
allocates nothing, and a TLS fetch allocates its session once per connection.
A terminal loop failure abandons in-flight slots so `deinit` stays valid.

`Request.source` reuses the request head after the header write drains.
`FetchOptions.sink` consumes decoded HTTP 200 prefixes before the parser
compacts the response buffer. The client enforces phase deadlines and an
optional total deadline. Canceled timers drain before a slot can be reused.

## S3

`-Ds3=true` exposes [`uz.s3`](docs/s3.md) on native builds.
`src/s3/service.zig` binds one client slot and retry timer to a worker.
`request.zig` and `response.zig` translate the ten typed operations.
`signing.zig` and `canonical.zig` produce the exact signed target and
headers. `xml.zig` and `xml_reader.zig` handle bounded response shapes
and multipart completion. Configuration, endpoint policy and retry
eligibility are checked independently of I/O. Each attempt opens a
verified TLS connection. [ADR 0020](docs/adr/0020-s3-worker-storage.md)
records ownership and BoringSSL allocations.

## Durable jobs

`-Djobs=true -Dsql=true` exposes [`uz.jobs`](docs/jobs.md). PostgreSQL
and the optional SQLite store each own their embedded schema and atomic
transitions. `src/jobs/types.zig` bounds the borrowed inputs and owned
rows. `policy.zig` resolves retry delays and missed intervals.
`control.zig` rotates maintenance work and `execution.zig` owns each
handler's completion and cancellation lifetime. `service.zig` schedules
the worker on one timer and uses the optional service drain hooks to
release leases before SQL stops. [ADR 0021](docs/adr/0021-durable-jobs.md)
records the at-least-once contract.

## Worker-local memory cache

`-Dcache=true` exposes [`uz.memory_cache`](docs/cache.md). The HTTP
validator API remains `uz.cache`. `src/cache/memory.zig` keeps slot metadata
separate from keys and payloads, probes a bounded window and selects victims
with CLOCK. `values.zig` checks fixed records for pointers. `arena.zig`
copies byte values into chains of fixed-size blocks. The caller supplies
monotonic time, storage and optional worker diagnostics.
[ADR 0022](docs/adr/0022-memory-cache.md) explains the isolation and
eviction tradeoffs.

## MCP tools

`-Dmcp=true` enables the [native tools profile](docs/mcp.md). The radix
route record borrows one immutable OpenAPI declaration. The worker builds a
fixed `src/mcp/registry.zig` catalog before `app.mcp` mounts the endpoint.
`schema.zig` validates declarations and actual JSON values. `wire.zig`
reuses the JSON-RPC parser. `security.zig` handles credential callbacks
and browser policy. `sessions.zig` owns fixed windows and generation checks.

`server.zig` drives one timer for the worker. `invocation.zig` matches a
synthetic request back to its declared route, runs middleware and owns a
deferred token until retirement. `capture.zig` translates handler output.
`reply.zig` checks the event pool and HTTP transport before opening SSE.
`observation.zig` borrows the worker registry and HTTP trace parent.
The [lifetime decision](docs/adr/0029-mcp-tools.md) covers teardown.

On 64-bit Linux the default 320 route records and nine request slots per
connection add 76,288 bytes at 1,024 connections. The caller supplies a
separate `uz.mcp.Server` per worker. An off build omits both bindings.

## Shutdown signals and listener takeover

`src/core/signal.zig` installs a process-wide graceful-shutdown watcher. On
POSIX a self-pipe is written by an async-signal-safe handler and watched through
a libxev file poll; on Windows a console-control handler sets an atomic and
wakes the loop through a libxev async. The self-pipe write descriptor and the
Windows handler state are documented OS singletons, since signal handlers
cannot capture context. `App.catch_shutdown_signals` and
`Cluster.catch_shutdown_signals` bridge the watcher into the normal shutdown
path. `App.request_shutdown` wakes the owning loop from another thread.
`src/core/wake_guard.zig` counts in-flight posts. The owner stops new posts
and waits for that count to reach zero before retiring the target. The
application must outlive all threads that may still request shutdown.

`src/core/drain.zig` computes a single monotonic grace window per running
TCP worker. The worker stops listeners before draining its active pool.
Parked responses and timers stay live until the worker is quiet or the
deadline expires. The HTTP/1 writer filters persistence fields on drain.
HTTP/2 freezes admission, retries GOAWAY and retains up to eight blocked
acknowledgements. WebSockets retain pending control state through peer
Close. Each loop waits for outstanding cancellation callbacks before
returning storage to the pool.

`src/core/activation.zig` validates Linux service-manager descriptors and
installs the two-worker selector for `App.listen_rolling`. Cluster mode
continues to distribute new connections across its workers. See
[ADR 0027](docs/adr/0027-graceful-drain.md) for limits and failure behavior.

## JSON-RPC

`src/rpc/json_rpc.zig` implements transport-independent JSON-RPC 2.0 single
requests, notifications, and batches. `src/rpc/http.zig` adapts it to the
existing POST router. Procedure metadata is stored in
parallel fixed-capacity arrays, method bytes are copied into contiguous owned
storage, and an open-addressed index avoids allocation and pointer chasing on
dispatch. Registration is sealed at mount time so event-loop callbacks only
read the registry.

The protocol scanner borrows method parameters and IDs from the bounded HTTP
request body, while escaped member and method names use fixed local scratch.
Batches take a bounded syntax-only pass before dispatch so a malformed tail
cannot follow an already-committed procedure side effect. The pure dispatcher
accepts caller-owned output storage; the HTTP adapter uses one service-owned
bounded buffer and copies the final response into the connection's existing
write queue. Procedure handlers may parse parameters with an explicit
allocator, emit typed JSON results, or return standard and application-defined
faults. Each mounted service instance belongs to one event loop, so cluster
workers keep independent response buffers.

## WebSocket

Tachyon 0.1.6 provides handshake helpers, frame encoding, close validation
and message policy. HTTP/1.1 upgrades and HTTP/2 extended CONNECT share the
same bounded server setup. The socket uses Tachyon's transitive
`tachyon.zslay.Conn` for staged header and payload reads so it can process
partial frames without blocking. There is no direct zslay dependency.
`tachyon.stream.ReaderState` tracks fragments and validates message events.
µWebZockets unmasks chunks in place, carries incomplete UTF-8 between reads
and buffers control frames separately in 125 bytes. Application message
slices remain valid only during the callback.

HTTP/1.1 routes opt into permessage-deflate with `WsBehavior.compression`.
Both peers use no context takeover. Only the first data frame may set RSV1.
Each worker resets a preinitialized raw zlib stream for every nonempty
send. All server windows use compression level 6. Windows 9–14 keep
memLevel 8. The default 15-bit window uses memLevel 5 to reduce the hash
table cleared on reset from 64 KiB to 8 KiB. Smaller blocks can increase
overhead on large, incompressible messages. Empty messages use the single
byte `00` left after stripping the sync flush tail.

Tachyon supplies the sync tail and the send scratch bound. For nonempty
input of size `n`, the bound of `n + floor(n/4) + 1024` covers zlib's
worst-case block expansion and the final sync flush. On x86_64 Linux,
replacing the Tachyon encoder storage with the seventh zlib stream reduced
measured heap requests for one codec context from 1,328,184 to 1,186,040
bytes, excluding allocator overhead and per-connection buffers.

Tachyon inflates 8-15 bit client windows. For the BFINAL form in RFC 7692
section 7.2.3.4, a bounded libdeflate decoder checks exact consumption
before the stripped empty block header. The socket validates text after
inflation. Separate receive, send and message buffers bound expansion and
let callbacks send without overwriting input. Workers allocate codec state
at startup, with no per-message allocation.

Pub/sub copies topic names into fixed internal storage, caps subscriptions, and
removes connection references during close. Published message bytes are never
retained after the callback returns.

## HTTP/2 and HPACK

`src/http2/connection.zig` provides a server-side frame state machine with a
fixed-capacity structure-of-arrays stream slab. It validates the client
preface, frame sizes and stream identifiers, CONTINUATION sequencing, padding,
SETTINGS, connection and stream flow-control windows, resets, ping, and GOAWAY.
Unknown extension frames are ignored according to HTTP/2 rules, while illegal
client push and state transitions fail closed.

`src/http2/hpack.zig` decodes HPACK requests and encodes responses into
caller-owned header, byte, entry, and dynamic-table storage. Integer and
Huffman decoding, table-size changes, pseudo-header ordering, field names,
connection-specific metadata, and header-list limits are checked before
dispatch. No HTTP/2 parser input is retained after its caller storage is
reused.

`src/core/tcp.zig` embeds one eight-stream server session per connection and
routes decoded requests through the same middleware and sync/async handlers as
HTTP/1.1. Plaintext sockets recognize the prior-knowledge preface; TLS prefers
ALPN `h2` and falls back to `http/1.1`. Peer resets invalidate retained async
tokens. RFC 8441 WebSocket tunneling is supported via extended CONNECT. The
parser and message buffers are connection-owned, so one HTTP/2 connection may
carry one active WebSocket tunnel alongside ordinary request streams.

## TLS, UDP, and HTTP/3

HTTPS uses BoringSSL TLS 1.3 with an in-memory BIO pair sized to match the
bounded output policy. The adapter validates context creation, propagates
backpressure, performs shutdown, and prefers HTTP/2 through ALPN.

`init_http3` creates transport-isolated TLS 1.3 contexts: the TCP context
advertises `h2` and `http/1.1`, and the QUIC context advertises only `h3`.
`listen_udp` constructs the completion-driven UDP transport and lsquic engine
in place only after the `App` has a stable address. The engine uses contiguous
freelist pools for streams, header sets, and outgoing packets, plus parallel
byte regions for decoded QPACK data, request bodies, response headers, and
response bodies. Pool capacity is the configured connection count; packet
capacity is
`max(16, connections * 4)`.

The header decoder validates pseudo-header ordering and uniqueness, lowercase
HTTP/3 names, URI targets, authority/Host agreement, connection-specific
fields, and content-length. It fills the existing `Request` directly rather
than producing temporary HTTP/1.1 text. Responses reuse the public `Response`
API and emit structured QPACK headers while preserving partial stream writes.
The QUIC TLS context explicitly disables 0-RTT, so replayable application data
is rejected before route dispatch.
QUIC global initialization is reference-counted under a small atomic lock. The
pinned curl/ngtcp2 and aioquic gate verifies a successful request, a valid
trailing field section, and `H3_MESSAGE_ERROR` rejection of malformed headers
while a healthy sibling stream completes on the same connection. Server push
and WebTransport are deliberately excluded.

`http3_extensions` exposes pure validators and bounded bookkeeping for RFC
9220 WebSocket extended CONNECT, server push IDs, and replay-aware early-data
policy. `webtransport` exposes draft-16 settings, CONNECT/origin checks,
sessions, stream and datagram association, capsules, flow control, and error
mapping. The pinned lsquic backend advertises only raw datagrams from the
required capability set, so these helpers are not connected to the live
HTTP/3 listener. The WebTransport constants model
draft-ietf-webtrans-http3-16 and do not claim live interoperability. RFC 10008
is the separate HTTP `QUERY` method supported by the router. All live
transports reject QUERY requests without a syntactically valid `Content-Type`;
the selected route enforces resource-specific media-type and content rules.

Windows QUIC datagrams are received through libxev IOCP UDP completions and
sent with the Winsock `WSASendTo` adapter. The native Windows workflow compiles
this path and runs the test suite. The fork carries XEV-001 for the accept
and queued-close contract in
[ADR 0004](docs/adr/0004-windows-iocp-accept-and-queued-close.md).
Support remains compile-only until the native runtime job passes on the
release commit.

## Worker observability

`src/observability/http.zig` owns one exchange per live HTTP request. HTTP/1
dispatch, HTTP/2 streams and HTTP/3 streams supply the peer, matched template
and body progress. Completion consumes the exchange once, including aborts.
`App.metrics_snapshot` reads worker registries into independent storage.
`src/observability/logging.zig` copies redacted lines into a bounded ring.
`src/observability/trace.zig` owns active slots and a queue of completed spans.
`src/trace/codec.zig` maps those records to `uz.proto`. The exporter in
`src/trace/otlp.zig` drives its own client loop on a service-owned thread.

The native build defaults to `-Dmetrics=true -Dtrace=false`. A registry is
allocated only with `.observability = true`. Logging and tracing each require
explicit worker bindings. See [metrics](docs/metrics.md),
[tracing](docs/tracing.md) and [ADR 0026](docs/adr/0026-observability.md).

## Development log

`src/observability/dev_log.zig` renders terminal diagnostics without
allocating. A `Sink` owns a fixed 4096-byte buffer and one bound output file;
`render` is pure and writes one `Record` through `std.Io.Writer.fixed` using
comptime format strings and ANSI colors. HTTP requests render Vite-style as
`HH:MM:SS | [METHOD] /path : STATUS` with a dim clock, cyan method, and
status-class color; connection, WebSocket, and metric events carry a colored
direction badge. Each record names the wall clock, severity, and an explicit
`Direction` (`data_in` or `data_out`) beside a named event payload. No ambient
logger state exists.

`thread_sink` returns the sink owned by the calling thread. Every worker owns
exactly one, so recording and writing need no lock or atomic, and the transport
reaches its sink without threading a logger pointer through every callback.
`Sink.record` writes the record immediately and drops oversized or failed lines
with a counter; `Sink.record_metrics` writes the whole snapshot as one batch.
`Sink.flush` issues at most one bounded `writeStreaming` per pending batch and
never retries a short write. `Sink.record_banner` writes the startup wordmark
once, followed by a blank padding line, and `Sink.record_ready` renders the
Vite-style summary: version, elapsed startup time, and local URL.
`src/observability/terminal.zig`
probes the terminal width so narrow outputs get a one-line `µWebZockets` mark
and redirected outputs keep the full block art. `ServerConfig.enable_dev_log`
defaults on; the app enables the worker sink unless the default stderr sink is
not a terminal, and in `listen`/`listen_udp` it writes
the summary in place of the `server listening` std.log line (`run` covers apps
that never listen); any pending bytes are drained when the loop exits.
`App.set_dev_log_file` binds an output that always records and
`App.log_metrics` records the Prometheus registry in slot order. With the
toggle false, the development log emits nothing at all.

`src/observability/file_watch.zig` streams `file_changed` records. Linux uses
inotify: the descriptor is read through the event loop and decoded against a
bounded directory table (64 watches, 4 KiB of paths). Other targets use a
portable scan backend driven by a 500 ms loop timer that diffs modification
time and size over a bounded file table (256 files, 16 KiB of paths) and
compacts its arena. Both skip `.git`, `.zig-cache`, `zig-out`, `zig-pkg`,
`node_modules`, and `.cache`; `ServerConfig.watch_paths` with
`builder.with_watch_paths` enables them and requires `enable_dev_log`.

## Build graph

The [module matrix](docs/modules.md) maps native feature switches to their
Zig packages, prerequisites and worker storage. `builds/targets/native.zig`
creates `module-examples` when the checkout includes examples.
`builds/examples.zig` and `builds/protocol_modules.zig` attach the enabled
install steps without running any server. The filtered downstream package
omits examples. [ADR 0028](docs/adr/0028-module-integration.md) records the
combined consumer and ABI checks.

`src/version.zig` is the single Zig source of truth for the release version;
the root `build.zig` derives its `std.SemanticVersion` from it and delegates
directly to `builds/orchestrator.zig`. `scripts/bump_version.sh` rewrites the
package manifest, the C ABI macros, the C/C++ tests, the documentation
headers, and the changelog skeleton, and `scripts/check_release_version.sh`
fails the lint workflow if any copy drifts. `builds/vendor/boringssl.zig`,
`builds/vendor/lsquic.zig`, `builds/vendor/libdeflate.zig`, and
`builds/vendor/zlib.zig` compile the
pinned C and C++ sources with Zig's own toolchain: BoringSSL reads the
generated source lists in `gen/sources.json`, lsquic imports the maintained
fork tree directly, and libdeflate and zlib use fixed source lists. No CMake,
Ninja, Go, Perl, Python, `patch`, or system zlib runs during the build. Sanitizer mode changes the compile flags on
the same graph, instruments BoringSSL, lsquic, libdeflate, zlib, and the local
C shim with ASan/UBSan, enables Zig's full C-UB checks, and preserves frame
pointers. A mutually exclusive x86_64 Linux MemorySanitizer mode rebuilds the
pinned C/C++ graph and local C shim with origin tracking, disables BoringSSL
assembly as upstream does, then runs a focused C dependency-boundary smoke. It
does not instrument Zig code or execute the complete C ABI test graph.

The Nix flake pins Nixpkgs 26.11 (26.05 on Intel macOS), seeds Zig dependencies
deterministically, and defines native and musl compile checks. `build.zig.zon`
pins Tachyon, libxev, BoringSSL, lsquic, ls-qpack, ls-hpack, libdeflate, and zlib
by immutable URL or commit plus Zig package hash.

The [fork policy](docs/dependency_forks.md) records the current libxev, lsquic,
and h1spec pins, integration branches, and patch ledger.
`patches/` and `vendor/lsquic_overlay` are deleted.
`scripts/check_dependency_forks.sh` checks all pins, dependency views, remote
commits, and the reviewed mirror records in `scripts/dependency_mirrors.env`.
`--exact-mirrors` additionally requires live upstream equality and runs on
release tags and the weekly drift workflow. See
[ADR 0005](docs/adr/0005-libxev-fork.md) and
[ADR 0006](docs/adr/0006-dependency-forks.md).

A downstream project can pin
an exact checkout at a local path without fetching the repository's
`vendor/h1spec` compliance submodule. Releases are source tags: the repository
publishes no per-platform binary archives, and consumers use `zig fetch` so the
package manager resolves and builds the pinned dependency sources.
`tests/package_consumer` imports the public module from a pinned local
path in CI. That module carries native link metadata and a clean static-library
edge that orders vendor builds without nesting dependency archives. The fixture
catches package-root and exported-name drift.
The build rejects any non-object member in the µWebZockets static archive.

Unit tests live under `tests/`, grouped by subsystem in `*-test/` directories.
`zig build test` runs the core suite from `main.zig` and the independent
Protobuf and gRPC test roots. The core suite's
`tests/fuzz-test/fuzz_main.zig` Smith corpus also serves as the root for
extended `zig build fuzz` runs. Sixteen
`LLVMFuzzerTestOneInput` targets cover HTTP framing, WebSocket masking,
QUIC/WebTransport packet boundaries, query parsing, cookie parsing,
incremental multipart parsing, PostgreSQL framing, Protobuf wire decoding,
gRPC framing, JWT compact tokens, session envelopes, W3C trace context,
OTLP span encoding and response decoding, S3 canonicalization, S3 XML
and MCP requests.
`oss-fuzz/build.sh` links them with the
Google-provided fuzzing engine, while `zig build oss-fuzz-smoke` exercises
fixed local seeds. The reusable ClusterFuzzLite gate runs the OSS-Fuzz builder,
bad-build validation, and bounded execution for all sixteen targets without
assuming hosted-service enrollment. It advertises address builds only: Zig
objects carry sanitizer coverage and `safe` checks, while the separate
library sanitizer matrix instruments the C/C++ graph with ASan/UBSan/MSan.

## Supported and internal API

The Zig surface exported from `src/root.zig` includes `App`, `ConfiguredApp`,
`ConfiguredAppWithTimeout`, `Request`, `Response`, `WebSocket`, `WsBehavior`,
`Opcode`, TLS configuration, chunked HTTP helpers, zero-allocation query and
form parsing, canonical status and typed JSON error helpers, `Accept`
negotiation, ETag helpers, CORS, security-header, authentication, and
rate-limit middleware, comptime schema validation, zero-copy cookie parsing
and signing helpers, and WebSocket masking. The
surface also includes `WsCompression`, fixed-capacity `json_rpc`,
completion-driven `udp`, bounded
`http2`, `http2_hpack`, `http3_extensions`, `webtransport`, `webtransport_stream`, `http3_available`,
`WebSocketStream`, BYOB and compression streams, abort controllers, Web Crypto,
shared memory, kTLS, AF_XDP, the allocation-free terminal `dev_log` sink, and
the transport-independent protocol core.
It also exposes `init_http3` and `listen_udp` through the application type. Live lsquic
engine, stream, packet, and QPACK callbacks remain internal.

`-Dsessions=true` exposes `uz.sessions`, `App.sessions` and `Request.session`.
Only the active dispatch borrows the request handle. The PostgreSQL
`RouteOperation` retains authenticated session data through admission and
checks the original expiry before refreshing idle time on its worker.
`-Djwt=true` independently exposes `uz.jwt.verify` and `uz.jwt.jwks.Cache`.
Both verifiers clear caller-owned scratch on failure. Successful views
borrow that scratch. `Claims.keep` copies registered claims into separate
caller buffers before the scratch is reused.

`webtransport_stream` names the App-affine child/session handles and borrowed
receive callbacks. Stream and datagram registration share sixteen endpoint
paths; stream-only startup retains bounded terminal IDs without datagram
queues. The published backend still returns `Unsupported` for child handle
operations. Peer-BIDI writes transfer only the returned prefix, with one-shot
writable events and deferred timer service. Candidate STOP and RESET controls
retain independent immutable codes, preserve the opposite half and retry
native blocking without a payload queue. Candidate local UNI/BIDI creation
reserves a stream slot before native construction and defers admission to the
ordinary open callback. CONNECT slots own session records, with a worker-wide
startup-sized index for connection-generation/full-ID association and direct
generation-checked parent lookup. Native high-water observers retain used and
reclaimed receive totals in bounded early-SID buckets until CONNECT ownership;
typed publication precedes child admission, including full-pool NULL-context
classification. Datagram exhaustion and lost receive debt have distinct
admission policies. Positive/multi-session flow remains unfinished.

The C ABI is declared by `include/uWebZockets.h` and implemented by
`src/c_api.zig`. It provides versioned opaque handles, versioned integer error
codes, explicit create/shutdown/destroy, synchronous and one-shot asynchronous
HTTP, ordered middleware, borrowed route parameters, bounded response,
WebSocket, TLS, HTTP/3, and publish operations. The ABI uses fixed capacities
of 1,024 connections, 64 copied route paths, and 32 middleware callbacks.
Async response tokens carry a generation and can complete exactly once on the
owning event loop.
This is a high-level server ABI rather than a one-to-one projection of the Zig
surface. Compile-time application configuration and the low-level `udp`,
HTTP/2, HPACK, HTTP/3-extension, and WebTransport helpers remain Zig-only.
