# µWebZockets CI/CD Pipeline

The pipeline verifies formatting, bounded protocol behavior, multiple
optimization modes, standards compliance, cross-target compilation, and
release metadata. A passing pipeline is evidence for the tested configurations;
it is not a proof that all memory or security defects are absent.

## Workflows

| Workflow | Trigger | Environment | Purpose |
| --- | --- | --- | --- |
| `lint.yml` | pushes and pull requests to `main`, manual | `Linting` | Zig formatting and repository conventions |
| `test.yml` | pushes and pull requests to `main`, manual | `Testing` | Debug, sanitizer, gRPC interop, fuzz, safe, and fast verification |
| `sql.yml` | pushes and pull requests to `main`, manual | `Testing` | PostgreSQL TLS/SCRAM, SQLite, migrations, filtered consumers, and feature exclusion in safe and ASan/UBSan modes |
| `windows.yml` | pull requests, manual, reusable from matching release tags | — | Native `windows-2025` safe compilation, fast static-library build, and full runtime suite |
| `macos.yml` | pull requests, manual, reusable from Test and matching release tags | — | Full native runtime suite on `macos-latest` and `macos-15-intel` |
| `oss_fuzz.yml` | pushes and pull requests to `main`, manual, reusable | `Testing` | OSS-Fuzz-compatible ASan/libFuzzer build and execution |
| `autobahn_compliance.yml` | pushes and pull requests to `main`, manual | `autobahn Compliance` | RFC 6455 server compliance |
| `h1spec_compliance.yml` | pushes and pull requests to `main`, manual | `h1spec Compliance` | HTTP/1.1 compliance |
| `http3_compliance.yml` | pushes and pull requests to `main`, manual | `HTTP3 Compliance` | curl/ngtcp2 and aioquic HTTP/3 interoperability |
| `benchmark.yml` | pull requests to `main`, nightly, manual | `Benchmarking` | HTTP throughput regression |
| `h2_matrix.yml` | manual | — | Validate paired plaintext and TLS cohorts on Linux and macOS |
| `h2_macos.yml` | manual | — | Collect diagnostics for both macOS cluster modes even if one fails |
| `dependency_mirrors.yml` | weekly, manual | `Linting` | Exact live equality of every maintained fork mirror |
| `publish.yml` | `v*` tag push | `Publish` | Exact-tag verification and source-only release |

The listed environments keep deployments and their protection rules visible
in GitHub.

`test.yml`, `autobahn_compliance.yml`, and `h1spec_compliance.yml` share the
`.github/actions/setup-build` composite action. It caches the Zig global package
cache and the content-addressed local build cache under a
per-optimization-mode key, so a cache hit reuses the compiled BoringSSL,
lsquic, libdeflate, and zlib objects instead of rebuilding them. `benchmark.yml`
uses the same approach for its candidate and baseline checkouts.

## Dependency updates

[Dependabot](.github/dependabot.yml) checks workflows, the setup-build
composite, both fuzzing Dockerfiles, both Nix flakes and pre-commit hooks
weekly. New pull requests go to `Coder-Blue` with the `enhancement` label.
Keep submodules and maintained Zig dependencies under the
[fork review policy](docs/dependency_forks.md).

Pin external actions to the full commit SHA and annotate each with its
exact release tag. ClusterFuzzLite publishes only `v1` for both Docker
actions. Verify each tag against its upstream commit during review.
The offline lint check validates coverage and pin format.

## Lint

The lint job installs Zig 0.17.1 directly instead of entering the Nix
development shell and ensures ripgrep, jq and PyYAML are installed. It runs
the following checks.

```sh
zig fmt --check build.zig build.zig.zon builds src examples tests fuzz
/usr/bin/python3 scripts/actions_inventory_complete.py
sh scripts/check_conventions.sh
sh scripts/check_protocol_imports.sh
sh scripts/check_dependency_forks.sh
sh scripts/check_release_version.sh
sh scripts/check_docs.sh
sh scripts/check_security_boundaries.sh
/usr/bin/python3 -B scripts/test_security_boundaries.py
sh scripts/test_libxev_fork.sh
bash scripts/test_event_loop.sh
bash scripts/http3_compliance/test_qlog.sh
```

Lint also installs Nix and verifies that the native package and both Linux
compile checks exclude the test-only `vendor/h1spec` submodule from their
sources while retaining SQLite and the `tests/h1spec` server.

The convention scanner checks project source filenames, Zig function and
variable names, and text files for prohibited emoji code points. Vendored
sources are excluded because their upstream conventions are preserved. The
dependency-fork check resolves the libxev and lsquic commits, verifies the
h1spec submodule gitlink, and rejects branches, tags, short SHAs, local
patches, and stale overlays. The release metadata check keeps the Zig package,
Nix package, C ABI, tests, changelog, and versioned documentation synchronized.
The documentation link check resolves every relative Markdown target in the
top-level documents and the `docs/`, `benchmarks/`, `examples/`, and `oss-fuzz/`
trees against the checkout, ignoring external URLs, anchor-only targets, and
fenced code blocks. Narrative guides live in the GitHub wiki; decision records
and the dependency-fork policy remain repository files.

Lint and Publish run the [security boundary register](docs/security_boundaries.md)
check offline. It verifies policy references, owners, classification, targets,
proof files, review conditions and the [SBOM](docs/security/sbom.json).
Lint also exercises invalid edits. The checks use Python 3 for repository
verification only. The native Windows job gives the `iocp-retire` subset a
fresh build ID per attempt and requires at least ten passes with no skips.

## Unit and build verification

The test workflow fans the checks out into parallel jobs: Debug tests, ASan and
UBSan, MemorySanitizer, safe compilation, the downstream package
consumer, the bounded fuzz run, and fast artifacts. Each job checks out
the h1spec submodule and restores the shared build cache before entering the Nix
development shell. A final `Checks & Tests` job aggregates the parallel results,
including the native macOS suites on pushes and manual runs. Pull requests
trigger the macOS workflow separately. The Linux jobs run:

```sh
zig build test --summary all
bash scripts/check_event_loop.sh linux
zig build test -Dsanitize=true -Doptimize=safe --summary all
bash scripts/check_event_loop.sh sanitize
zig build msan -Dmemory-sanitize=true -Doptimize=safe --summary all
zig build test-compile -Doptimize=safe --summary all
zig build test-compile -Dtarget=aarch64-macos -Doptimize=safe --summary all
zig build fuzz --fuzz=100K -Doptimize=safe
zig build oss-fuzz-objects -Doptimize=safe --summary all
zig build lib -Doptimize=fast --summary all
(cd tests/package_consumer && zig build check -Doptimize=safe)
sh scripts/check_package_paths.sh
```

The [event-loop gate](scripts/check_event_loop.sh) starts a fresh process
per backend and policy. On Linux it tests epoll and io_uring, six selection
scenarios, cancellation storms, file I/O, signal delivery, cross-thread
wakeups and UDP. It rejects missing test counts, stale runs, unexpected
skips and a backend mismatch. Each UDP wake run allows just the named
opposite-backend case to skip. The sanitizer pass runs the combined
shutdown and completion cases ten times per backend. The kqueue and IOCP
workflows run the shared cases natively.

The short CI soak runs for three seconds per backend. For the release
record, use `bash scripts/check_event_loop.sh soak BACKEND` on a long-lived
runner, with `epoll`, `io_uring`, `kqueue` or `iocp` as appropriate.
Keep the command, revision and output from each run. The check requires
86,400 seconds on the monotonic clock, complete four-phase cycles and no
active slots. Parallel or partial run times cannot be added together.

`scripts/check_package_paths.sh` reconstructs the package from the `.paths`
entries in `build.zig.zon`, fetches that copy with `zig fetch`, and compiles the
same downstream fixture from the fetched package. The path dependency above
exercises the module; the clean-package check also proves the manifest carries
every file the build reads.

The SQL workflow runs `scripts/test_sql.sh` with all native modules
enabled. The harness supplies `-Dsql=true -Dsqlite=true` and creates its
own digest-pinned PostgreSQL container,
random credentials, trusted/untrusted test CAs, and Unicode password roles,
then removes those resources. Its safe and ASan/UBSan jobs require live
database tests; missing-service skips in the ordinary suite are not integration
evidence. Both legs run each PostgreSQL jobs example in a fresh database.
The non-sanitized leg also builds the standalone SQL examples. Each leg has a
45-minute budget. SQLite C
allocation exception SQL-ALLOC-001 is documented in
[ADR 0013](docs/adr/0013-worker-local-sql.md); Zig allocation checks and SQLite
result/VM bounds remain strict. The separate
[TLS C-allocation audit](benchmarks/results/sql_tls_allocation_v1/2026_11_11/README.md)
records a failed strict total-allocation gate and a pending policy decision;
passing the ordinary suite does not satisfy that gate.

`scripts/check_sql_feature_gates.sh` builds downstream consumers and inspects
symbols for disabled SQL, PostgreSQL-only, SQLite-enabled, and enabled-but-unused
module configurations. `scripts/check_package_paths.sh -Dsql=true -Dsqlite=true`
also verifies the filtered optional-backend package. Dedicated `sql-fuzz` and
`sqlite-fuzz` targets select the new boundary fuzz tests explicitly:

```sh
zig build sql-fuzz --fuzz=100K -Doptimize=safe
zig build sqlite-fuzz -Dsql=true -Dsqlite=true --fuzz=100K -Doptimize=safe
```

The SQL workflow runs both selectors explicitly. The general fuzz workflow
also runs `zig build udp-fuzz --fuzz=100K -Doptimize=safe`, so ancillary
metadata receives its own coverage run rather than only seed execution in
the combined test binary.

### Module matrix

The downstream consumer job in `test.yml` and the release verification job
in `publish.yml` run the [combined gate](scripts/check_module_matrix.sh).
Run it on native Linux with Zig 0.17.1, `nm`, Git, tar, OpenSSL, Python 3
and `prometheus-client`. The validation shell supplies the fixture tools.

```sh
nix develop "path:.#observability" -c sh scripts/check_module_matrix.sh -j4
```

1. Disable all optional modules, including metrics. Require an empty recipe
   installation and a non-stripped server consumer. Reject SQLite without SQL.
2. Enable every native module in the [matrix](docs/modules.md). Require
   gRPC to bring in the public Proto codec. Build all 18 examples, run the
   centralized tests and check the cache, S3 and MCP objects for allocations.
3. Check each module's symbols in the enabled and disabled consumers.
   Rebuild the enabled consumer with the SQL, jobs, cache, S3, MCP and auth
   exercises disabled. Confirm that its executable omits those probes.
   Compare the defined `uwz_` names from both libraries with
   [the header](include/uWebZockets.h). Run the combined consumer and
   compile it again from the manifest-filtered archive.
4. Exercise the Proto codec, SQLite and interval workers, cache examples,
   HTTP CRUD, HTTPS login and authenticated MCP tools. Verify CSRF
   enforcement, logout, redaction and clean shutdown. Check both scrape
   formats, the worker dashboard, service readiness and log correlation.

The combined gate runs without an external database or object store.
Retain the individual feature checks, live PostgreSQL and MinIO fixtures,
verified OTLP loopback, sanitizer jobs and parser fuzz gates. Record an
unavailable service as a skip with its reason. A skipped fixture leaves
its live integration unverified.

### Authentication gates

`zig build test-unit -Dsessions=true -Djwt=true` runs the authentication
fixtures. The sanitizer job runs the full suite with both flags enabled.
`scripts/test_sql.sh -Dsessions=true -Dtrace=true` covers PostgreSQL-backed
logout, rotation, idle refresh and query tracing across workers.

`sh scripts/check_auth_feature_gates.sh` checks disabled, unused, session-only,
JWT-only, combined and PostgreSQL session consumers. It also provisions a
temporary nonce record, checks repeat provisioning and invalid arguments,
then starts the installed example. A certificate-verified loopback request
checks the bearer challenge and verifies that synthetic credentials stay
out of the rejection and server logs.

### Observability gates

Both tracing builds run the centralized tests with metrics enabled and
disabled. The sanitizer leg enables tracing, sessions, JWT, S3, cache and
MCP. SQL CI runs the [seven-span trace](tests/observability-test/chain_tests.zig) with a
TLS PostgreSQL service, a loopback PutObject fixture and a one-slot job queue.
The exporter tests use a certificate-verified local OTLP receiver.

`sh scripts/check_observability_feature_gates.sh` builds the exporter from
the manifest-filtered source archive and inspects real consumer
and server symbol tables, including disabled, unused and no-op builds.
The [live validation](scripts/check_observability.py) starts the installed
example, parses both scrape formats, checks every series for finite values
and duplicate labels, and correlates access logs with exported spans.
It verifies the six numeric dashboard counters and checks that no query
or trace identifier enters the page. Add `--s3` for a build with S3 to
require the exact operation names, response classes and latency buckets.
Add `--mcp` to exercise an authenticated tool, check the session and tool
spans and validate the seven fixed event counters.

```sh
nix develop "path:." -c zig build observability-example -Dtrace=true
nix develop "path:.#observability" -c python3 -B scripts/check_observability.py zig-out/bin/observability
```

The extra development shell supplies the independent Python parser.
The native build and consumer packages require only the Zig toolchain.

### Jobs gates

The SQL workflow runs [durable jobs](docs/jobs.md) on PostgreSQL and
SQLite in safe mode with and without ASan/UBSan. With `-Djobs=true`
the disposable fixture also runs two PostgreSQL workers over TLS. One
submits a detached job. The [other](examples/jobs_postgres_transaction.zig)
rolls back an order with a duplicate enqueue and then commits a new order
with its receipt job. Separate connections check the surviving rows,
completion state and released leases. The worker test rejects further allocations through the
supplied SQL allocator and confirms shutdown releases a pending lease.
Live fixtures bypass the test result cache so offline skips cannot
stand in for a database run.

```sh
sh scripts/test_sql.sh -Djobs=true -Dtrace=true -Dtest-filter=jobs --summary all
zig build test-unit -Dsql=true -Dsqlite=true -Djobs=true -Dmetrics=false -Dtest-filter=jobs
zig build jobs-examples jobs_sqlite jobs_scheduled -Dsql=true -Dsqlite=true -Djobs=true
sh scripts/check_jobs_feature_gates.sh
sh scripts/check_package_paths.sh -Dsql=true -Dsqlite=true -Djobs=true
```

The package gate checks the disabled, unused, SQL-only, PostgreSQL and
SQLite variants, including rejection of jobs without SQL. It also compiles
the Zig snippets from the jobs guide against the public package. The Windows and
macOS runtime workflows exercise SQLite on IOCP and kqueue. Their live
PostgreSQL tests skip with a named reason outside the Docker fixture.

### Worker cache gates

The Linux test and publish workflows exercise the [memory cache](docs/cache.md)
with all four combinations of metrics and tracing. Windows and both macOS
workflows run the traced suite natively. The Linux ASan/UBSan suite also
includes the cache. Run the following checks from the repository root.

```sh
zig build test-unit -Dcache=true -Dtest-filter='memory cache:' --summary all
zig build test-unit -Dcache=true -Dtrace=true -Dtest-filter='memory cache:' --summary all
zig build test-unit -Dcache=true -Dmetrics=false -Dtest-filter='memory cache:' --summary all
zig build test-unit -Dcache=true -Dmetrics=false -Dtrace=true -Dtest-filter='memory cache:' --summary all
zig build cache-allocations cache-examples cache_fragments cache_sessions -Dcache=true -Dsessions=true -Dtrace=true
sh scripts/check_cache_feature_gates.sh
sh scripts/check_package_paths.sh -Dcache=true
```

The tests exercise collisions, CLOCK eviction, TTL, memory limits, allocation
and redaction. `cache-allocations` checks the optimized record, byte read,
byte write and removal paths for allocator symbols and unexpected imports.
The consumer gate inspects default, disabled, unused and enabled
binaries, runs the HTTP validator in each, verifies compile-time rejection of
pointer-bearing records and compiles the guide. The package gate uses the
filtered source archive. No external service is needed.

### MCP gates

Test and publish run [MCP tools](docs/mcp.md) with all four combinations
of tracing and metrics. The traced build also enables cookie sessions.
The native Windows and macOS jobs run the traced tests. The server fixture
uses loopback and disposable credentials. It verifies both protocol versions,
approval, streaming, cancellation, expiry, drain and log redaction.

```sh
zig build test-unit -Dmcp=true -Dtest-filter='MCP ' --summary all
zig build test-unit -Dmcp=true -Dtrace=true -Dsessions=true -Dtest-filter='MCP ' --summary all
zig build test-unit -Dmcp=true -Dmetrics=false -Dtest-filter='MCP ' --summary all
zig build test-unit -Dmcp=true -Dmetrics=false -Dtrace=true -Dtest-filter='MCP ' --summary all
zig build mcp-example mcp-allocations -Dmcp=true
python3 -B scripts/check_mcp.py
sh scripts/check_mcp_feature_gates.sh
sh scripts/check_package_paths.sh -Dmcp=true
```

The allocation probe inspects an optimized object containing request
parsing, argument validation, discovery, result serialization and session
lookup. The feature gate runs default, disabled, unused and enabled
consumers. It compiles the guide as a downstream application and verifies
authentication, discovery, equivalent HTTP and MCP results, and deletion.

### S3 gates

The test and publish workflows exercise [S3](docs/s3.md) with a verified
loopback TLS server. The suite checks SigV4 and presigning vectors, streaming
limits, retries, cancellation, multipart responses and redaction. It runs
with tracing and with metrics disabled. The sanitizer suite also enables S3.
Windows and both macOS jobs run the S3 tests with tracing on their native
event loops after the default suite.

```sh
zig build test-unit -Ds3=true -Dtrace=true -Dtest-filter=s3 --summary all
zig build test-unit -Ds3=true -Dmetrics=false -Dtest-filter=s3 --summary all
zig build s3-allocations s3-examples -Ds3=true --summary all
sh scripts/check_s3_feature_gates.sh
sh scripts/check_package_paths.sh -Ds3=true
sh scripts/test_minio.sh
```

The allocation check inspects the isolated codec object's symbols and
external calls. The worker test exhausts caller storage before submitting
four chained requests. BoringSSL allocates TLS state for each connection,
outside the codec check. The consumer gate inspects enabled, disabled and
enabled-but-unused binaries. A separate build uses the manifest-filtered
package to exercise the public module from a clean checkout.

The optional MinIO script reports a skip when no local `minio` binary
is installed. Set `UWZ_MINIO_BIN` to require a particular binary. With
MinIO, curl and OpenSSL available, it creates a disposable HTTPS store,
checks all ten operations and both presigned methods, runs both examples,
and checks that credentials and signatures stayed out of their output.
It needs no cloud account.

### Protobuf and gRPC gates

`zig build test-proto test-grpc` runs canonical wire vectors, bounded parser
tests, and gRPC lifecycle checks. The fuzz job also runs both test targets with
Smith. The OSS-Fuzz build exports separate Protobuf wire and gRPC frame targets.
`scripts/check_protocol_feature_gates.sh` checks symbols in disabled and
Protobuf-only consumers, and the lint job verifies the allowed import direction.
The h2c allocation test allows one startup slab allocation and verifies that
serving a unary request makes no further calls to the application allocator.

The Linux workflow builds the optional gRPC benchmark server and runs
`scripts/test_grpc.sh` with tools pinned by the repository's Nix lock. The
loopback test checks unary, client-streaming, server-streaming, bidirectional
calls, trailers-only errors, and terminal errors after streaming replies over
h2c and TLS. It checks that synthetic
authorization and cookie values stay out of responses and server logs. The
service uses a compiled Zig schema. Only grpcurl reads the `.proto` fixture.
[Application and reproduction guide](https://github.com/farbenbuilds/uWebZockets/wiki/grpc)

Debug tests cover parser limits, malformed framing, partial reads and writes,
pool ownership, router method behavior, handshake validation, close codes,
fragmentation, streaming UTF-8, SIMD masking, pub/sub cleanup, and large
WebSocket messages. Code that allocates in tests uses leak-detecting test
allocators where applicable. Most hot-path tests use caller-provided fixed
storage and therefore allocate nothing to begin with.

The Linux debug job also builds the [rolling worker](examples/rolling_server.zig)
and runs the [process test](scripts/check_rolling_restart.py) with Python's
standard library. The test overlaps three generations in pairs, sends SIGTERM
or SIGINT under load and checks every response without retries. It keeps
preconnected clients, uploads, HTTP/2 streams and WebSockets open at the
handoff, exercises two manager-owned descriptors and verifies TLS shutdown
and the grace deadline. The two listener modes have different
[startup and capacity limits](docs/adr/0027-graceful-drain.md).

```sh
zig build rolling-example
python3 -B scripts/check_rolling_restart.py zig-out/bin/rolling_server
```

safe compiles the same test graph with safety checks and optimization.
fast proves the production static-library graph and all pinned C/C++
dependencies compile at the speed-oriented mode. The downstream fixture proves
that the published Zig package can be consumed through `b.dependency` without
repository-relative vendor paths.

The sanitizer pass is native Linux only. The Nix shell supplies matching LLVM
sanitizer, glibc, and dynamic-linker paths. `build.zig` sets coherent RPATHs
and launches sanitizer executables through that matching loader, instruments
BoringSSL, lsquic, libdeflate, zlib, and the local C ABI shim with ASan/UBSan, enables
Zig's full C-UB checks, preserves frame pointers, and isolates the vendor cache.
CI enables ASan leak detection and makes both ASan and UBSan fail fast. A
separate x86_64 Linux pass rebuilds the pinned C/C++ dependencies and local C
shim with MemorySanitizer and origin tracking, then runs a focused C
dependency-boundary smoke. The ASan and MSan modes are mutually exclusive.
The in-tree test runs set `use_sigaltstack=0` for sanitizer builds, because
ASan's thread teardown munmaps whichever alternate signal stack it finds and
Zig's thread-local stack is not page aligned; leak detection and halt-on-error
stay enabled.

### MemorySanitizer contract (permanent, 2026-10-19)

Zig 0.17.1 emits no MSan instrumentation for Zig code. The MSan build
instruments the pinned C and C++ sources with origin tracking and disables
untracked BoringSSL assembly. The [C smoke](tests/sanitizers/msan_smoke.c)
exercises BoringSSL SHA-256, a libdeflate round trip, zlib decoding of the
same bytes and lsquic settings. The library and shim build as prerequisites.
The smoke does not execute the Zig runtime, TLS handshake, cluster or
full C ABI suite.

Changing this contract requires a new milestone and an ADR that supplies a
toolchain emitting Zig MSan instrumentation, a supported instrumented BoringSSL
build, and a full-suite run. The decision is repeated in
[deployment](https://github.com/farbenbuilds/uWebZockets/wiki/deployment#6-platforms) and linked from
[roadmap](https://github.com/farbenbuilds/uWebZockets/wiki/roadmap).

The fuzz job runs Zig's native fuzzer for 100,000 iterations over bounded
HTTP, multipart streaming, HTTP/3 metadata, WebSocket extension and
incremental frame inputs. The WebSocket receive target drives Tachyon's
transitive `tachyon.zslay.Conn` parser through staged reads.
`zig build auth-fuzz --fuzz=100K -Doptimize=safe -j1` runs separate bounded
Smith campaigns for JWT and session envelopes.
`zig build s3-fuzz --fuzz=100K -Doptimize=safe -j1` gives S3 request
canonicalization and response parsing independent budgets. The second
target exercises bounded XML, compares fragmented HTTP responses up to
4,096 bytes with buffered decoding and checks `Retry-After`. Parser tests
cover split delimiters at the 1,024-byte chunk extension and 8 KiB trailer
limits.
`zig build observability-fuzz -Dtrace=true --fuzz=100K -Doptimize=safe -j1`
gives W3C context and span attribute encoding a separate iteration budget
from OTLP response decoding.
`zig build mcp-fuzz --fuzz=100K -Doptimize=safe -j1` exercises single
JSON-RPC messages, bounded tool arguments and schema validation.
Seed corpora include valid, fragmented, malformed, and control-frame inputs.
The workflow compiles the sixteen sanitizer-coverage libFuzzer objects used by
OSS-Fuzz for HTTP framing, WebSocket masking, QUIC packet boundaries, query
parsing, cookie parsing, incremental multipart parsing, SQL, Protobuf, gRPC,
JWT compact tokens, session envelopes, W3C trace context, OTLP traces,
S3 canonicalization, S3 response parsing and MCP requests.

## OSS-Fuzz compatibility

The reusable `oss_fuzz.yml` workflow uses ClusterFuzzLite, so it does not
assume or claim enrollment in the hosted OSS-Fuzz service. Its external-project
Docker build copies the exact revision under test, verifies the Zig 0.17.1
archive checksum, builds all sixteen `LLVMFuzzerTestOneInput` entrypoints, links
them with the OSS-Fuzz-provided Clang flags and libFuzzer engine, and retains
all targets for the bad-build check. A bounded batch then executes every target
in the OSS-Fuzz runner environment.

The fuzz-target metadata enables address builds only. Zig 0.17 emits sanitizer
coverage for these objects and `safe` keeps Zig safety checks, but
Clang's flags do not instrument Zig-generated loads and stores. The workflow
therefore does not claim standalone UBSan or MSan instrumentation; those names
refer only to the separate C/C++ dependency checks described above.

## Autobahn WebSockets compliance

The Autobahn job builds `autobahn_server` in `safe` mode and runs the base
protocol cases plus twelve compression batches sequentially through the pinned
[`farbenbuilds/autobahn-action`](https://github.com/farbenbuilds/autobahn-action)
commit `234f2675ac7b8cc94e78e1503965e5013639ee37` (v1.0.2). Each step starts a
fresh server, waits for a WebSocket handshake on port 9001, and runs the
digest-pinned
`crossbario/autobahn-testsuite:0.8.2@sha256:519915fb568b04c9383f70a1c405ae3ff44ab9e35835b085239c258b6fac3074`
container with `fail-on: non-strict`. There is no matrix and no local
JavaScript runner.

The Zig verifier in `tests/autobahn/verify_report.zig`, built as
`zig build autobahn-verify`, embeds `tests/autobahn/baseline.json`, merges the
thirteen report indexes, rejects duplicate, missing, or extra cases, and
requires the exact baseline: all 517 cases, with 514 `OK` and 3
`INFORMATIONAL` results for both protocol and close behavior. It writes the
merged index to `tests/autobahn/reports/servers/index.json`; any failed,
`NON-STRICT`, invalid, or reclassified result fails the job.

The workflow uploads `tests/autobahn/reports/` even when a batch or the
baseline check fails. The configuration selects groups 1-7 and 9-13 with no
exclusions. RFC 7692 groups 12 and 13 pass through negotiated
permessage-deflate with no context takeover in either direction. Unit
tests also cover bounded raw zlib sends for 9–15 bit server windows,
empty messages, Tachyon inflation and exact libdeflate consumption of
the RFC 7692 BFINAL example.

## h1spec compliance

The h1spec job builds the HTTP target in safe, waits for port 8000, and
runs the pinned repository submodule with Deno. On failure it uploads the
server log. Deterministic HTTP adversarial cases also remain in the Zig unit
suite so malformed-input coverage does not depend solely on an external tool.

## Cross-target checks

`flake.nix` defines native GNU or macOS packages and Linux musl packages. Its
Nixpkgs input tracks 26.11 except on x86_64-darwin, which uses a separate
26.05 pin because 26.11 dropped that host. Checks compile tests for both native
and musl targets without attempting to execute foreign binaries. The native
targets are:

- x86_64-linux-gnu
- x86_64-linux-musl (compile check)
- aarch64-linux-gnu (compile check)
- aarch64-linux-musl (compile check)
- x86_64-macos
- aarch64-macos

The Test artifacts job and matching release verification cross-compile the
ARM64 macOS safe test graph on Linux, including the Protobuf and gRPC suites.

Releases distribute source tags. Consumers use `zig fetch` so their own
toolchain builds the pinned dependencies.

The native workflows install the pinned Zig release. macOS runs the full
suite with `zig build test --summary all`. On `windows-2025`, the runtime job
first runs `zig build test-compile --summary all` in the default mode, then
`zig build test --summary all --test-timeout 120s`. The job repeats
`iocp-retire` with a fresh build ID and checks the summary for at least ten
passes and zero skips. `zig build iocp-accept-error` runs the synchronous
Winsock error case separately. It expects the logged error 10038 and
verifies that the handle is invalid, the callback ran once and the loop
drained. The default build omits SQL, so the job also runs
`zig build test-unit -Dsql=true -Dtest-filter=sql-iocp --summary all --test-timeout 120s`.
The four IOCP cancellation tests use loopback sockets without a database
service. The timeout applies to each Zig test. The job retains its 120-minute limit.
A separate Windows job compiles the safe test and C ABI graph and builds
the fast static libraries. Both workflows run on pull requests to any
branch and support manual dispatch. Publish calls them for matching release
tags. Platform support claims still require successful native runs on the
release commit. Windows binaries are not published.

The 1.9.0 work removes both runtime blockers. The pinned libxev fork carries
XEV-001, which clears `internal_accept_socket` on the success and error paths,
so a re-armed accept allocates a fresh socket instead of calling `AcceptEx` on
a connected one. The transport submits queued IOCP
completions before canceling them, so a connection closed in the callback that
queued its read or write reaches `CancelIoEx` and its target callback clears
`read_active`/`is_writing`. The decision and rollback path are in
[ADR 0004](docs/adr/0004-windows-iocp-accept-and-queued-close.md); the blocker
history is in
[roadmap](https://github.com/farbenbuilds/uWebZockets/wiki/roadmap#windows-runtime-blocker-details). The cluster
TLS tests read the bound port through `ws2_32.getsockname` and bound one client
read with `SO_RCVTIMEO`, so they execute on the native job rather than skip.

The default build also compiles the bounded `http3_server` example. The HTTP/3
gate drives it independently with pinned curl/ngtcp2/nghttp3 and aioquic,
checks valid requests and trailers plus duplicate pseudo-header, pseudo-header
ordering, and connection-specific header rejection cases. Each malformed
request must receive `H3_MESSAGE_ERROR` while a concurrent sibling succeeds on
the same connection; a final health request then verifies continued service.
The server must enable Linux receive GRO and report at least one validated
batch on clean shutdown. The gate retains `gro.log`, server logs, traces,
versions, results and qlogs. The
runner generates a one-run localhost certificate in a private temporary
directory and deletes its key during cleanup, so clean checkouts do not depend
on ignored developer certificates.

## Maintained dependency provenance

`build.zig.zon` pins the maintained libxev and lsquic forks to full commits.
`.gitmodules` identifies the maintained h1spec fork, and the submodule gitlink
pins its commit. The current commits, integration branches, and patch ledger
are recorded in the [maintained-fork policy](docs/dependency_forks.md). The
branch model is defined in [ADR 0005](docs/adr/0005-libxev-fork.md) and
[ADR 0006](docs/adr/0006-dependency-forks.md). `patches/` and
`vendor/lsquic_overlay` are deleted.

CI verifies every pin with `scripts/check_dependency_forks.sh`, including the
libxev and lsquic URL, revision, Zig hash, and Nix hash across all four views,
the h1spec `.gitmodules` URL and gitlink, remote resolution of every full
commit, integration-branch ancestry, and the reviewed mirror record in
`scripts/dependency_mirrors.env`. Branches, tags, and short SHAs are rejected.
Exact live upstream equality runs in the release workflow and the weekly
`Dependency Mirrors` workflow via `--exact-mirrors`. Regeneration alone is not
proof because `scripts/update_zon_files.sh` can skip when zon2nix or nix is
absent. Lint also
runs the stale-phrase grep. Before release, resolve every pinned commit from a
second machine and against the retained archive or local bare mirror. Release
and benchmark provenance record the fork commits and their upstream bases;
tags are never authoritative. Every mirror and integration branch requires
branch protection; mirrors are exact read-only mirrors and integration
branches are append-only. The normative procedure and patch ledger are in
[docs/dependency_forks.md](docs/dependency_forks.md).

## Performance regression

The benchmark workflow checks the pull request and its `main` base out into
separate directories, then builds each checkout from its own working directory
with fast on the same Ubuntu runner. Both checkouts restore the shared
benchmark build cache, and the pull-request trigger is limited to
build-relevant paths so documentation-only changes do not spend a runner on the
comparison. Candidate and baseline builds use
three bounded attempts with 10- and 20-second backoff so a transient immutable
dependency fetch does not discard the comparison.

The versioned [`http-throughput-v1`](benchmarks/http_throughput_guarantee.md)
contract runs three 10-second `wrk` samples against each `hello_world` server,
compares median requests per second, and fails when the candidate falls below
90 percent of the baseline. Pull-request raw reports remain available as
30-day workflow artifacts. Scheduled and manual mainline runs additionally
append the canonical JSON record and raw evidence to the durable
`benchmark-data` branch. Records include runner, toolchain, source, flake-lock,
and contract provenance and are described by the published v1 schema.

The tolerance accounts for shared-runner variance. This is an explicit relative
regression guarantee, not a portable absolute-capacity claim; absolute history
must only be compared within matching runner and toolchain cohorts.

The separate [`h2-tls-scaling-v1`](benchmarks/h2_tls_scaling_guarantee.md)
contract characterizes HTTP/2-over-TLS at 64 through 2,048 connections against
the single-application, plaintext-cluster, and TLS-cluster controls. It ships
with `scripts/benchmark_h2_tls.sh`. The 1.9.0 characterization ran the full
sweep on the repository host and stored raw artifacts, host metadata, and the
filled hypothesis table under
[`benchmarks/results/h2_tls_scaling_v1/2026_10_19/`](benchmarks/results/h2_tls_scaling_v1/2026_10_19/README.md).

Use [H2 matrix](.github/workflows/h2_matrix.yml) for validated paired
measurements on the same host and backend. The manual
[macOS diagnostics](.github/workflows/h2_macos.yml) run both modes even if
one fails and retain the raw output and per-mode status for 30 days.
Only `http-throughput-v1` gates performance in CI.

## Publishing

A `v*` tag that matches the manifest triggers four release phases. A
mismatched plain version tag fails metadata validation. Other nonmatching
tags run the five standard verification jobs.

1. Metadata validation requires a valid Semantic Versioning tag that matches
   the Zig package, centralized Nix version, C ABI macros/string, C/C++ smoke
   tests, changelog, and versioned documentation.
2. A native verification job checks formatting, conventions, and documentation
   links, runs the centralized Debug and ASan/UBSan suite plus the MSan
   dependency-boundary smoke, compiles safe tests and all OSS-Fuzz objects, and
   builds the downstream package consumer from the exact tagged source. The
   reusable Autobahn, h1spec, HTTP/3, and OSS-Fuzz compatibility workflows run
   in parallel against that same tag. A matching release tag also checks the
   pinned Zig version, cross-compiles ARM64 macOS tests, runs the live gRPC
   loopback matrix, and verifies the optional-protocol symbols and clean
   standalone Protobuf consumer. It runs bounded Smith fuzzing for the protocol
   parsers, UDP metadata and GRO boundaries, and Protobuf and gRPC framing. It
   fetches the public tag through Zig and compares the resolved commit and
   filtered package hash with the release checkout. Separate jobs run the
   reusable Windows compile and runtime checks, run the native macOS suite,
   and build the default native Nix package with the committed lock file.
   Release creation requires every dependency to pass, including both
   native workflows.
3. The release job enters the `Publish` environment, extracts the matching
   changelog section, and checks the live tag through the GitHub Git API.
   The ref must resolve to an annotated tag with the same name and object ID,
   a signature GitHub reports as verified, and a direct commit target matching
   both the push SHA and checkout HEAD. The job reads the ref again immediately
   before creating or updating the GitHub release through `gh`
   with the title `uWebZockets v<version>`. Versions containing a hyphen are
   marked as prereleases; stable versions are marked latest.
4. Releases carry no binary assets: the tagged source is the distribution, and
   consumers fetch it with `zig fetch` so the package manager builds the
   pinned dependencies.

Reruns of this workflow repeat the checks before refreshing release notes.
Existing releases need no retagging. Downstream verification tags skip this job.

## Release checklist

- Update all release surfaces and run `sh scripts/check_release_version.sh`.
- Regenerate the [source SBOM](docs/security/supply_chain.md) with
  `python3 -B scripts/security_inventory.py --write` after updating the
  version or pins. Check the diff against the notices and retained hashes.
- Run `sh scripts/check_security_boundaries.sh` on the candidate. Review
  each changed boundary, the [dated evidence](docs/security_boundaries.md#evidence-contract)
  and the [security section](docs/security/disclosure.md#release-note-template).
  Confirm native results match the candidate revision before closing a platform claim.
- Run formatting, convention, and documentation link checks.
- Run Debug tests and safe/fast build checks.
- Run the [module matrix](#module-matrix) and each feature gate. Confirm
  that both C export sets match the header. Review the live PostgreSQL,
  MinIO and OTLP results, skipped fixtures and outstanding allocation
  decisions in [the module contract](docs/modules.md#release-boundary).
- Run the native Linux ASan/UBSan/LeakSanitizer and MSan passes.
- Review the event-loop matrix, native platform jobs, 24-hour soak and
  HTTP/3 receive GRO count alongside the corresponding qlog.
- Run the ClusterFuzzLite bad-build check and bounded batch for all sixteen
  OSS-Fuzz targets.
- Run Autobahn and h1spec compliance.
- Verify third-party revisions and licenses. For a libxev fork pin, resolve the
  pinned commit from a second machine and against the retained archive.
- Sign and push an annotated `v<version>` tag on the final release commit.
- Confirm the release notes render the changelog and the public source-tag
  verification passed.

The benchmark workflow is advisory for release tags because it runs on pull
requests and nightly rather than on `publish.yml`. Performance claims must cite
the retained configuration and raw results.
