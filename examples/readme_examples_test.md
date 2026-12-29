# µWebZockets 3.0.0 Examples

Build the supported examples with Zig 0.17.1:

```sh
zig build -Doptimize=safe
```

The default install contains `hello_world`, `https_server`, `chat_server`,
`rpc_server`, `http3_server`, `basic_microservice`, `custom_builder`,
`shared_nothing_cluster`, `tls_cluster`, `h1spec`, and `autobahn_server` under
`zig-out/bin`.

These examples target the live `App` transports. The bounded HTTP/2/HPACK
components and the C ABI header are library surfaces rather than standalone
example servers.

## Optional module recipes

From a source checkout, choose flags from the [module matrix](../docs/modules.md).
This subset builds two loopback servers and a reservation example. The
second command uses Python 3 and OpenSSL to generate disposable credentials,
exercise the servers and shut them down. The build itself needs only Zig.

```sh
zig build module-examples -Dsql=true -Dsqlite=true -Dcache=true -Dsessions=true -Djwt=true
python3 -B scripts/check_module_recipes.py zig-out/bin
zig-out/bin/cache_idempotency
```

The install step also builds other examples whose requirements are met.
It starts no services. Use `--prefix` to choose an empty output directory
when comparing two feature sets.

## Use as a Zig dependency

µWebZockets is consumed as a normal Zig package. From a new project, fetch a
released tag or a full commit:

```sh
zig fetch --save 'git+https://github.com/farbenbuilds/uWebZockets#<tag-or-commit>'
```

Add the module to `build.zig`:

```zig
const uz = b.dependency("uWebZockets", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("uWebZockets", uz.module("uWebZockets"));
```

A minimal `src/main.zig` is then:

```zig
const std = @import("std");
const uz = @import("uWebZockets");

fn hello(_: *uz.Request, res: *uz.Response) void {
    res.text("hello from a dependency") catch {};
}

pub fn main(init: std.process.Init) !void {
    var app = try uz.App(128).init(init.io);
    defer app.deinit();

    _ = try app.get("/", hello);
    try app.listen("0.0.0.0", 3000);
    try app.run();
}
```

Run `zig build run` and verify with `curl http://127.0.0.1:3000/`. The rest of
the battery is on the same module: `app.ws(...)` for WebSocket, `app.rpc(...)`
for JSON-RPC, `app.static(...)` for assets, `build_cluster` for
thread-per-core workers, and `listen_udp` plus `init_http3` for HTTP/3. Run
`zig build lib` to install `zig-out/include/uWebZockets.h` for C and C++
consumers.

Pin tags or full commits rather than branches so dependency resolution stays
reproducible. The `tests/package_consumer` fixture compiles this snippet in CI.

## HTTP/1.1 server

Start the server:

```sh
./zig-out/bin/hello_world
```

Verify it from another terminal:

```sh
curl -i http://127.0.0.1:3000/
```

The expected result is `HTTP/1.1 200 OK` and the body `Hello from
µWebZockets! Zero allocation achieved.`

The equivalent build-and-run step is:

```sh
zig build hello_world -Doptimize=safe
```

## HTTPS server

`https_server` generates an ECDSA P-256 certificate in memory at startup, so
it needs no certificate files and no `openssl` step:

```sh
zig build https_server -Doptimize=safe
```

In another terminal, disable verification because the generated certificate is
not in any trust store:

```sh
curl -k -i https://127.0.0.1:3443/
```

The expected result is `HTTP/1.1 200 OK` and the body `hello from ephemeral
TLS`. The server speaks TLS 1.3, negotiates HTTP/2 when the client offers
`h2`, and embeds `localhost`, `127.0.0.1`, and `::1` in the certificate.
Generation runs once at startup and nothing touches the disk.
[tls](https://github.com/farbenbuilds/uWebZockets/wiki/tls) covers custom names, production PEM files, and
the C ABI equivalents.

## SQLite CRUD

Run `zig build sql_sqlite -Dsql=true -Dsqlite=true`. The [server](sql_sqlite.zig)
binds `127.0.0.1:3000` and prepares its statements at startup. Use another
terminal to create an item, read its value, increment it and delete it.

```sh
item=http://127.0.0.1:3000/items/42
curl -i -X POST "$item"
curl -i "$item"
curl -i -X PUT "$item"
curl -i -X DELETE "$item"
curl -i "$item"
```

The value changes from 0 to 1. Deletion returns 204 and the final read
returns 404. Stop with Ctrl+C. The default database lives in memory.
Set `UWZ_SQLITE_PATH` for a file or `UWZ_HTTP_PORT` for a different port.

## HTTPS authentication

Build [auth_routes](auth_routes.zig) with both authentication features enabled.

```sh
zig build auth-example -Dsessions=true -Djwt=true
```

Set `UWZ_SESSION_KEY_HEX` to a new 32-byte key encoded as 64 hex digits.
Set `UWZ_SESSION_NONCE_DIR` to an absolute path to a private, persistent
directory shared by all workers issuing cookies with this key. Provision
its nonce record once, before the first server start.

```sh
zig build auth_routes -Dsessions=true -Djwt=true -- --provision-nonce
```

Repeated provisioning fails with `AlreadyProvisioned`. Keep the record
across restarts. If it is lost or rolled back, provision a new key.
See [ADR 0023](../docs/adr/0023-sealed-sessions.md).

For normal startup, also set `UWZ_JWT_KEY_HEX` to an independent 32-byte
hex-encoded key, `UWZ_JWT_ISSUER` and `UWZ_JWT_AUDIENCE` to the expected
claims, and `UWZ_TLS_CERT` and `UWZ_TLS_KEY` to the certificate and private
key PEM paths. Run `./zig-out/bin/auth_routes`. It listens on
`127.0.0.1:8443` unless `UWZ_HTTP_PORT` selects another port.

`POST /login` exchanges an accepted HS256 bearer token for a sealed
session. `GET /session` refreshes its idle time and returns the CSRF
token for `POST /logout` in `X-CSRF-Token`. `GET /bearer` verifies the
local token. `GET /jwks-bearer` requires `UWZ_JWKS_PEER` (numeric address),
`UWZ_JWKS_AUTHORITY`, `UWZ_JWKS_PATH` and `UWZ_JWKS_CA`. The default JWKS
port is 443. Bearer denials use a
[challenge](https://www.rfc-editor.org/rfc/rfc6750.html#section-3)
without exposing token contents.

## WebSocket pub/sub server

Start the server:

```sh
./zig-out/bin/chat_server
```

Connect two clients to the same bounded topic:

```sh
npx wscat -c ws://127.0.0.1:3000/chat
```

Text or binary messages sent by either client are published to the `global`
topic. The example reports subscription failure instead of silently continuing
when fixed pub/sub capacity is exhausted.

Message bytes are borrowed only until the callback returns. Copy into
application-owned bounded storage if work must outlive that callback.

The equivalent build-and-run step is:

```sh
zig build chat_server -Doptimize=safe
```

## JSON-RPC server

Start the typed JSON-RPC example:

```sh
./zig-out/bin/rpc_server
```

Call its `math.add` procedure from another terminal:

```sh
curl http://127.0.0.1:3000/rpc \
  -H 'Content-Type: application/json' \
  --data '{"jsonrpc":"2.0","method":"math.add","params":{"left":2,"right":3},"id":1}'
```

The expected response is
`{"jsonrpc":"2.0","result":{"sum":5},"id":1}`. The equivalent
build-and-run step is:

```sh
zig build rpc_server -Doptimize=safe
```

## Metrics and distributed tracing

```sh
zig build observability -Dtrace=true
```

Open [the worker dashboard](http://127.0.0.1:3000/dashboard). Follow a
sample lookup, then refresh the snapshot. Each lookup records a cache
outcome and a child span. In a second terminal, check readiness, create a
lookup with a known trace ID and inspect both scrape formats.

```sh
curl -i http://127.0.0.1:3000/ready
curl -i -H 'traceparent: 00-11111111111111111111111111111111-2222222222222222-01' http://127.0.0.1:3000/items/greeting
curl -i http://127.0.0.1:3000/metrics
curl -i -H 'Accept: application/openmetrics-text' http://127.0.0.1:3000/metrics
```

The JSON access line and the server and cache spans share the incoming
trace ID. The OpenMetrics body ends in `# EOF`. See the [metrics contract](../docs/metrics.md)
and [collector setup](../docs/tracing.md) for bounds and TLS configuration.

## S3 with local MinIO

Build both examples with `zig build s3-examples -Ds3=true`. For an isolated
run, install a local MinIO server, curl with SigV4 support and OpenSSL.
Run `sh scripts/test_minio.sh`. It creates a temporary CA, server, account
and bucket, checks both examples and cleans up at exit. If `minio` is
outside `PATH`, set `UWZ_MINIO_BIN` to its executable path. The script
reports a skip if no binary is configured or installed.

To use an existing TLS MinIO server on `127.0.0.1` with a certificate for
`localhost`, supply `UWZ_MINIO_CA` (path to the PEM bundle),
`UWZ_MINIO_ACCESS_KEY` and `UWZ_MINIO_SECRET_KEY` through your environment.
An optional `UWZ_MINIO_SESSION_TOKEN` supports temporary credentials.
`UWZ_MINIO_REGION` defaults to `us-east-1` and `UWZ_MINIO_PORT` to `9000`.
Choose a disposable key in an existing bucket. The upload replaces it.

```sh
export UWZ_MINIO_BUCKET=example-bucket UWZ_MINIO_KEY=example.txt
./zig-out/bin/s3_presigned_upload
./zig-out/bin/s3_minio
```

In a second terminal, `curl --fail http://127.0.0.1:3000/object` should
return `Hello from the presigned uploader`. Stop the route with Ctrl+C.
The [uploader](s3_presigned_upload.zig) creates and consumes a 60-second
PUT URL without printing it. The [route](s3_minio.zig) serves only the
configured key and accepts at most 8 KiB per download. Set `UWZ_HTTP_PORT`
to change its loopback port. The inbound example is plain HTTP. The
[S3 connection](../docs/s3.md) always verifies TLS.

## Durable jobs

```sh
zig build jobs-examples -Dsql=true -Djobs=true -Dsqlite=true
zig build jobs_sqlite -Dsql=true -Djobs=true -Dsqlite=true
zig build jobs_scheduled -Dsql=true -Djobs=true -Dsqlite=true
sh scripts/test_sql.sh -Djobs=true -Dtrace=true -Dtest-filter=jobs
```

The [transaction example](jobs_sqlite.zig) verifies a committed order
and receipt. The [interval worker](jobs_scheduled.zig) stops after two
refreshes. Both use in-memory SQLite. The last command uses Docker and
OpenSSL to run the [detached worker](jobs_postgres.zig) and the
[PostgreSQL CRUD transaction](jobs_postgres_transaction.zig) in separate
databases over TLS. A fresh connection checks the committed order, the
completed job and the absence of the rolled-back trial. See the
[jobs contract](../docs/jobs.md) for direct PostgreSQL configuration,
handler lifetimes and duplicate delivery.

## Worker-local memory cache

```sh
zig build cache-examples -Dcache=true -Dsessions=true
zig build cache_fragments -Dcache=true
zig build cache_sessions -Dcache=true -Dsessions=true
zig build cache_idempotency -Dcache=true -Dsql=true -Dsqlite=true
```

The first command builds both examples. The [fragment example](cache_fragments.zig)
checks the ETag after reusing its scratch buffer and renders again when
the entry expires. The [session example](cache_sessions.zig) opens a
freshly issued cookie before each preferences lookup. It checks that an
expired session cannot use a live cache entry. Both examples run once
with simulated time. The [reservation example](cache_idempotency.zig)
adds SQLite. It replays a receipt after expiry and eviction, keeps two
accounts separate and rejects a request ID reused with a different seat
count. See the [cache contract](../docs/cache.md) for storage limits and
per-worker isolation.

## Terminal development log

Examples with the development log enabled show it by default in a terminal.
Start the hello-world server:

```sh
zig build hello_world -Doptimize=safe
```

```sh
curl -i http://127.0.0.1:3000/
```

The server prints the `µWEBZOCKETS` wordmark and a Vite-style ready summary
(`µWebZockets v3.0.0  ready in 0.6 ms`, then the `→ Local:` line, with the
elapsed time scaled from nanoseconds up) before the first accepting listener;
a one-line `µWebZockets` mark fits narrow terminals. Each request then logs
Vite-style as `HH:MM:SS | [METHOD] /path : STATUS` with a dim clock, cyan
method, and status-class color, alongside colored connection, WebSocket, and
metric lines. WebSocket examples add `ws` lines, and `App.log_metrics`
snapshots the Prometheus registry. Each worker thread renders and writes
records through its own `dev_log.Sink` as soon as they are recorded, so the
event loop never allocates. The default stderr sink stays quiet when stderr is
not a terminal, which keeps redirected runs and benchmarks fast;
`App.set_dev_log_file` binds an output that always records, and
`ServerConfig.enable_dev_log = false` silences the log.

## Capacity presets and custom builder

Start the microservice preset server on port 3000:

```sh
zig build basic_microservice -Doptimize=safe
```

```sh
curl -i http://127.0.0.1:3000/health
curl -i -X POST http://127.0.0.1:3000/echo -d '{"ping":true}'
```

The custom builder example on port 3001 reserves a 50 MiB request buffer per
connection inside one contiguous startup slab, prints the slab size, and
answers a body above the configured limit with a structured `413` document:

```sh
zig build custom_builder -Doptimize=safe
head -c 52428801 /dev/zero | curl -i -X POST http://127.0.0.1:3001/upload --data-binary @-
```

## Linux rolling restart

Build the [worker](rolling_server.zig) and exercise two consecutive
replacements on ephemeral loopback ports.

```sh
zig build rolling-example
python3 -B scripts/check_rolling_restart.py zig-out/bin/rolling_server
```

The test uses overlapping `SO_REUSEPORT` listeners and manager-owned
`LISTEN_FDS` sockets. It sends SIGINT and SIGTERM under load and checks
preconnected clients, uploads, HTTP/2 GOAWAY, WebSocket Close 1001,
TLS shutdown and forced close after the grace period. See
[ADR 0027](../docs/adr/0027-graceful-drain.md) for the deployment limits.

## Shared-nothing cluster

Start four workers that share one port through `SO_REUSEPORT`, each with its
own event loop, slabs, and pinned core where the platform allows it:

```sh
zig build shared_nothing_cluster -Doptimize=safe
```

```sh
curl -i http://127.0.0.1:3000/
```

The kernel load-balances accepted connections across the listeners, and every
connection stays inside the accepting worker's slab. See
[architecture](https://github.com/farbenbuilds/uWebZockets/wiki/architecture) for the affinity and tuning
details.

### TLS-enabled cluster

`tls_cluster` gives each active worker its own TLS context and a distinct
self-signed certificate generated at startup:

```sh
zig build tls_cluster -Doptimize=safe
```

In another terminal:

```sh
curl -sk https://127.0.0.1:8443/
```

The body is `hello from a TLS worker group`. The enable call belongs after
`configure` and before `listen`:

```zig
var group = try uz.Server.builder(init.io)
    .with_max_clients(128)
    .build_cluster(std.heap.page_allocator, 4, .{});
defer group.deinit();

const Cluster = @TypeOf(group);
try group.configure(struct {
    fn routes(worker: *Cluster.Worker, index: usize) !void {
        _ = index;
        _ = try worker.get("/", hello);
    }
}.routes);

try group.enable_https_ephemeral();
try group.listen("0.0.0.0", 8443);
try group.run();
```

Use `enable_https("certs/fullchain.pem", "certs/privkey.pem")` in production;
`enable_https_ephemeral` is development-only and generates a different
certificate per worker. HTTP/3/QUIC clustering is not supported, and
`enable_https` does not configure client certificates. See
[tls](https://github.com/farbenbuilds/uWebZockets/wiki/tls#tls-enabled-clusters) for ownership, lifecycle,
and error names.

## Compliance targets

`autobahn_server` listens on port 9001 and accepts a 16 MiB echo message for
the external Autobahn fuzzing client. `h1spec` listens on port 8000 for the
vendored HTTP/1.1 suite. Use the GitHub workflows or the commands documented in
[CI_CD_PIPELINE.md](../CI_CD_PIPELINE.md) so readiness checks and report gates
are applied consistently.

## HTTP/3 server

`http3_server` generates its certificate in memory with
`init_http3_ephemeral`, so it also runs with no certificate files:

```sh
zig build http3_server -Doptimize=safe
./zig-out/bin/http3_server
```

The server listens for QUIC on UDP port 8443 and routes `GET /` through the
same `Request` and `Response` API as HTTP/1.1. A client with HTTP/3 support can
request `https://127.0.0.1:8443/`, for example
`curl --http3 -k https://127.0.0.1:8443/` when the installed curl was built
with HTTP/3 support. The certificate is self-signed, so skip verification or
configure trust for local development.

The example uses a capacity of 128 connections/active streams. QPACK headers,
request bodies, response metadata, response bodies, and outgoing UDP packets
all use fixed startup-allocated pools. The UDP socket, timer, cancellation, and
close completions are owned by `src/core/udp.zig` and drain before application
storage is released.

The live example serves bounded HTTP/3 request/response streams and rejects
extended CONNECT. RFC 9220 and WebTransport draft-16 validators and wire
helpers are Zig library surfaces only; they are not connected to the lsquic
listener. The HTTP/3 compliance gate exercises standard HTTP/3
request/response routing.
