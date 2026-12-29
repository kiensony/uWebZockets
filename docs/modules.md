# Optional application modules

This is the native module matrix for 3.0.0. In this table `uz` means
`@import("uWebZockets")`. The two quoted names are separate package modules.
A downstream `b.dependency` accepts the same options as the command line,
for example `.sql = true, .sqlite = true`. Enable only the features you use.

## Build and ownership matrix

| Zig surface | Build switch | Dependency and storage owner | Runnable coverage |
| --- | --- | --- | --- |
| `uz.modules`, `App.provide` | Core | Inline registry per worker, caller owns contexts | [Service order and failures](../tests/app-test/module_service_tests.zig), `observability` |
| `uz.sql` | `-Dsql=true` | Worker PostgreSQL pool, bounded queries and leases | [Order and receipt](../examples/jobs_postgres_transaction.zig) with jobs |
| `uz.sql.sqlite` | `-Dsqlite=true` | Requires SQL. One connection, prepared statements and lookaside per owner | [SQLite CRUD](../examples/sql_sqlite.zig) |
| [`uz.jobs`](jobs.md) | `-Djobs=true` | Requires `-Dsql=true`. One queue per worker | [Detached](../examples/jobs_postgres.zig) and [transactional](../examples/jobs_postgres_transaction.zig) PostgreSQL jobs. Add `-Dsqlite=true` for [intervals](../examples/jobs_scheduled.zig) and [SQLite jobs](../examples/jobs_sqlite.zig) |
| [`uz.s3`](s3.md) | `-Ds3=true` | One active operation per service, one TLS connection per attempt | [Presigned PUT](../examples/s3_presigned_upload.zig), [download](../examples/s3_minio.zig) |
| [`uz.memory_cache`](cache.md) | `-Dcache=true` | Worker-owned records or byte blocks. Core `uz.cache` still handles HTTP validators | [Fragments](../examples/cache_fragments.zig). Add `-Dsessions=true` for [preferences](../examples/cache_sessions.zig) or `-Dsql=true -Dsqlite=true` for [retries](../examples/cache_idempotency.zig) |
| [`uz.sessions`](adr/0023-sealed-sessions.md) | `-Dsessions=true` | Worker keys, caller-owned nonce source. Shared revocation needs SQL | [Login and CSRF](../examples/auth_routes.zig) with JWT |
| [`uz.jwt`](adr/0024-jwt-verification.md) | `-Djwt=true` | Caller's verification scratch, optional HTTPS JWKS cache per worker | [Local and remote bearer routes](../examples/auth_routes.zig) with sessions |
| [`uz.mcp`](mcp.md) | `-Dmcp=true` | Worker-owned tool catalog, session table and deferred calls. Uses the app's SSE pool. Cookie sessions and JWT remain optional | [Authenticated tools](../examples/mcp_server.zig) |
| [`"uz.proto"`](proto.md) | `-Dproto=true` | Standalone codec, caller supplies buffers and limits | [GetSum codec](../examples/grpc_codec_bench.zig) |
| [`"uz.grpc"`](grpc.md) | `-Dgrpc=true` | Enables public `"uz.proto"`. Native HTTP/2 stream storage per worker | [GetSum server](../examples/grpc_httparena.zig) |
| [`uz.metrics`](metrics.md) | `-Dmetrics=true` (default) | Opt into the registry and scrape route on the app | [Dashboard and scrapes](../examples/observability.zig) with tracing |
| [`uz.trace`, `uz.otlp`](tracing.md) | `-Dtrace=true` | Worker slots, bounded queue, optional exporter. OTLP uses a private Proto import unless exported separately | [Dashboard and spans](../examples/observability.zig) with metrics |

All switches except metrics default to false. `-Dmetrics=false` removes
collection and permits trace-only builds. The dashboard requires both.
JWKS has its own two bounded key snapshots and refresh policy. It never
uses the general-purpose cache as its trust store.

## Worker contract

- Register a provider before its dependents and before binding. Keep names,
  contexts, buffers and callback data stable through deinitialization.
  Each worker accepts up to 16 unique names of 1–48 bytes.
- `start` receives the module context and the owning `WorkerContext` after
  binding. `ready` returns null or a static, credential-free reason of at
  most 128 bytes. `app.service_readiness()` reports the first unready owner.
  `failed` reports a terminal startup error. `app.service_failure()` retains
  its name and bounded error, including after rollback.
- On normal shutdown `quiesce` closes admission in reverse order. `drained`
  reports when a service can release its dependencies. The original worker
  deadline bounds cooperative drain. `stop` initiates reverse cancellation
  and must tolerate a partially started owner. Startup rollback skips the
  cooperative wait. Completions must return before `deinit` frees storage.
- Each worker owns its mutable resources. Use an external store for
  cross-worker coordination. Compute startup storage per worker, including
  pool slots, queues, scratch and driver overhead, before multiplying by
  the worker count. See the [memory model](https://github.com/farbenbuilds/uWebZockets/wiki/memory_model)
  and [lifecycle](https://github.com/farbenbuilds/uWebZockets/wiki/modules).

## Reproduce the matrix

Run from a source checkout. This installs the enabled binaries into
`zig-out/bin` without opening listeners, starting workers or using credentials.

```sh
zig build module-examples -Dsql=true -Dsqlite=true -Djobs=true \
  -Ds3=true -Dcache=true -Dsessions=true -Djwt=true -Dgrpc=true \
  -Dmetrics=true -Dtrace=true -Dmcp=true
```

For a smaller build, `zig build module-examples -Dcache=true` installs only
`cache_fragments`. Use a fresh `--prefix` to avoid older installed files.
The following checks use isolated fixtures. The first one starts and stops
two loopback servers, creates temporary keys and a certificate, and exercises
SQLite CRUD and HTTPS login with session-bound CSRF.

```sh
python3 -B scripts/check_module_recipes.py zig-out/bin
zig-out/bin/cache_fragments
zig-out/bin/cache_sessions
zig-out/bin/cache_idempotency
zig-out/bin/jobs_sqlite
zig-out/bin/jobs_scheduled
zig-out/bin/grpc_codec_bench 1000
```

- For interactive [SQLite CRUD](../examples/readme_examples_test.md#sqlite-crud),
  authentication and observability, start one example at a time. The
  [authentication instructions](../examples/readme_examples_test.md#https-authentication)
  include persistent nonce provisioning and optional JWKS configuration.
  `zig build test-unit -Djwt=true -Dsessions=true -Dtest-filter=JWKS`
  exercises a local TLS issuer and the cached bearer route.
- `sql_postgres` and `sql_transactions` use the [World seed](../examples/sql/world.sql).
  Configure the [World routes](https://github.com/farbenbuilds/uWebZockets/wiki/sql#world-routes)
  with the PostgreSQL connection variables and TLS trust.
- For `sql_httparena` load [the HttpArena seed](../examples/sql/httparena.sql)
  into an empty database. Set `DATABASE_URL` for that database and
  `DATABASE_MAX_CONN=8` for one worker. See the [HttpArena routes](https://github.com/farbenbuilds/uWebZockets/wiki/sql#httparena-routes)
  for the URL format, TLS settings and sample requests on port 8080.
- `sh scripts/test_sql.sh -Djobs=true -Dtrace=true` runs PostgreSQL in Docker
  with verified TLS. Separate databases isolate the detached worker and
  the order transaction. The latter rolls back an order and its job on a
  duplicate, commits a second order, then acknowledges its receipt job.
  Effects remain subject to at-least-once delivery.
- `sh scripts/test_minio.sh` uses a local MinIO binary for HTTPS PUT, GET
  and presigning. Set `UWZ_MINIO_BIN` if it is outside `PATH`. A missing
  server produces a skip, which supplies no live evidence.
- `zig-out/bin/grpc_httparena 127.0.0.1 50051` starts the HTTP/2 example.
  See the [interop gate](../CI_CD_PIPELINE.md#protobuf-and-grpc-gates).
- `python3 -B scripts/check_mcp.py` runs the installed MCP server on
  loopback with disposable credentials. For interactive use, follow the
  [tool and approval contract](mcp.md#audit-and-verification).
- `zig-out/bin/observability` serves [the dashboard](http://127.0.0.1:3000/dashboard),
  `/ready` and `/metrics` on loopback. The page shows a single worker.
  See [metrics and tracing](../examples/readme_examples_test.md#metrics-and-distributed-tracing).

## Release boundary

The [matrix check](../scripts/check_module_matrix.sh) compares real consumer
binaries, the installed recipes and the C symbols in both archives with
[the header](../include/uWebZockets.h). ABI 1.0 exposes the core server only.
Module handles, service hooks and protocol packages stay Zig-only. See
[ADR 0028](adr/0028-module-integration.md) and the
[release checklist](../CI_CD_PIPELINE.md#release-checklist).

No recipe adds a Zig request-path allocator. The existing
[SQLite and PostgreSQL TLS allocation limits](adr/0013-worker-local-sql.md)
and [S3 TLS limitation](adr/0020-s3-worker-storage.md) still apply.
Symbol checks cover the cache, S3 codec and MCP data paths. Driver and TLS
allocations are outside those probes.
