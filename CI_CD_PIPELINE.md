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
| `macos.yml` | manual, reusable from Test and matching release tags | — | Native arm64 and x86_64 macOS runtime test suites |
| `windows.yml` | manual, reusable from matching release tags | — | Native `x86_64-windows-gnu` safe compilation, static-library build, and runtime test suite |
| `oss_fuzz.yml` | pushes and pull requests to `main`, manual, reusable | `Testing` | OSS-Fuzz-compatible ASan/libFuzzer build and execution |
| `autobahn_compliance.yml` | pushes and pull requests to `main`, manual | `autobahn Compliance` | RFC 6455 server compliance |
| `h1spec_compliance.yml` | pushes and pull requests to `main`, manual | `h1spec Compliance` | HTTP/1.1 compliance |
| `http3_compliance.yml` | pushes and pull requests to `main`, manual | `HTTP3 Compliance` | curl/ngtcp2 and aioquic HTTP/3 interoperability |
| `benchmark.yml` | pull requests to `main`, nightly, manual | `Benchmarking` | HTTP throughput regression |
| `h2_macos.yml` | manual | — | Plaintext and TLS H2 characterization on one native macOS host |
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

## Lint

The lint job installs Zig 0.17.0 directly instead of entering the Nix
development shell, and uses the runner's ripgrep for the convention scan
(installing it only if absent). It runs:

```sh
zig fmt --check build.zig src examples tests fuzz
sh scripts/check_conventions.sh
sh scripts/check_dependency_forks.sh
sh scripts/check_release_version.sh
sh scripts/check_docs.sh
```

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

## Unit and build verification

The Linux jobs in the test workflow run Debug tests, ASan and
UBSan, MemorySanitizer, safe compilation, the downstream package
consumer, the bounded fuzz run, and fast artifacts. Each Linux build checks out
the h1spec submodule and restores the shared build cache before entering the Nix
development shell. The final `Checks & Tests` job requires these jobs and
the native macOS test suites to succeed. The Linux jobs run:

```sh
zig build test --summary all
zig build test -Dsanitize=true -Doptimize=safe --summary all
zig build msan -Dmemory-sanitize=true -Doptimize=safe --summary all
zig build test-compile -Doptimize=safe --summary all
zig build test-compile -Dtarget=aarch64-macos -Doptimize=safe --summary all
zig build fuzz --fuzz=100K -Doptimize=safe
zig build oss-fuzz-objects -Doptimize=safe --summary all
zig build lib -Doptimize=fast --summary all
(cd tests/package_consumer && zig build check -Doptimize=safe)
sh scripts/check_package_paths.sh
```

`scripts/check_package_paths.sh` reconstructs the package from the `.paths`
entries in `build.zig.zon`, fetches that copy with `zig fetch`, and compiles the
same downstream fixture from the fetched package. The path dependency above
exercises the module; the clean-package check also proves the manifest carries
every file the build reads.

The optional SQL workflow runs `scripts/test_sql.sh` with `-Dsql=true` and
`-Dsqlite=true`. The harness creates its own digest-pinned PostgreSQL container,
random credentials, trusted/untrusted test CAs, and Unicode password roles,
then removes those resources. Its safe and ASan/UBSan jobs require live
database tests; missing-service skips in the ordinary suite are not integration
evidence. The runnable SQL examples compile only in the non-sanitized leg because
their command does not enable sanitizers; the job budget is 45 minutes. SQLite C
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
dependency-boundary smoke. It does not instrument Zig code or execute the full
C ABI suite, and MSan cannot be combined with ASan. Full-suite MemorySanitizer
coverage of the TLS and cluster paths stays out of scope while BoringSSL is
built uninstrumented; the dependency-boundary smoke remains the MSan contract.
The in-tree test runs set `use_sigaltstack=0` for sanitizer builds, because
ASan's thread teardown munmaps whichever alternate signal stack it finds and
Zig's thread-local stack is not page aligned; leak detection and halt-on-error
stay enabled.

### MemorySanitizer contract (permanent, 2026-10-19)

The dependency-boundary smoke is the permanent MemorySanitizer contract, not an
interim placeholder. Zig 0.17 emits no MSan instrumentation for Zig code, and
instrumenting BoringSSL would require building and maintaining a second TLS
toolchain whose runtime and allocator behavior differ from the shipped one.
The current gate therefore rebuilds the pinned C/C++ dependencies and the local
C shim with MSan and origin tracking, then runs the focused boundary smoke. It
does not claim full-suite MSan coverage of the TLS or cluster paths.

Changing this contract requires a new milestone and an ADR that supplies a
toolchain emitting Zig MSan instrumentation, a supported instrumented BoringSSL
build, and a full-suite run. The decision is repeated in
[deployment](https://github.com/farbenbuilds/uWebZockets/wiki/deployment#6-platforms) and linked from
[roadmap](https://github.com/farbenbuilds/uWebZockets/wiki/roadmap).

The fuzz job runs Zig's native fuzzer for 100,000 iterations over bounded
HTTP, multipart streaming, HTTP/3 metadata, WebSocket extension, zslay receive-state,
JWT compact, and session envelope targets.
`zig build auth-fuzz --fuzz=100K -Doptimize=safe -j1` runs separate bounded
Smith campaigns for JWT and session envelopes.
Seed corpora include valid, fragmented, malformed, and control-frame inputs.
It separately compiles the eleven sanitizer-coverage libFuzzer objects used by
OSS-Fuzz for HTTP framing, WebSocket masking, QUIC packet boundaries, query
parsing, cookie parsing, incremental multipart parsing, SQL, Protobuf, gRPC,
JWT compact tokens, and session envelopes.

## OSS-Fuzz compatibility

The reusable `oss_fuzz.yml` workflow uses ClusterFuzzLite, so it does not
assume or claim enrollment in the hosted OSS-Fuzz service. Its external-project
Docker build copies the exact revision under test, verifies the Zig 0.17.0
archive checksum, builds all eleven `LLVMFuzzerTestOneInput` entrypoints, links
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
commit `21063a3c9e3094f1595674c26cf01ce10c9dee64` (v1.0.1). Each step starts a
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
no-context-takeover per-message deflate; no case is excluded or suppressed.

## h1spec compliance

The h1spec job builds the HTTP target in safe, waits for port 8000, and
runs the pinned repository submodule with Deno. On failure it uploads the
server log. Deterministic HTTP adversarial cases also remain in the Zig unit
suite so malformed-input coverage does not depend solely on an external tool.

## Cross-target checks

`flake.nix` defines native GNU or macOS packages and Linux musl packages. Its
Nixpkgs input is pinned to the 26.05 release so all four supported host systems,
including x86_64-darwin, remain evaluable. Checks compile tests for both native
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
The reusable macOS workflow runs the full `zig build test --summary all` on
Apple silicon (`macos-latest`) and Intel (`macos-15-intel`) with Zig 0.17.0.

Releases distribute source tags. Consumers use `zig fetch` so their own
toolchain builds the pinned dependencies.

The reusable Windows workflow runs separately on `windows-2025`. It installs
the exact Zig release, compiles the safe test and C ABI graph plus the
fast static libraries, and runs `zig build test --summary all` in a
second native job. Windows remains compile-checked in the support claim until
that runtime job is green for the release commit; no Windows binaries are
published.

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
The gate retains server logs, traces, versions, results, and qlogs. The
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

Dispatch `h2_macos.yml` on the revision to measure after its fork pins reach
their integration branches. Both cluster modes run on the same hosted Mac with
a loopback CA and four workers. The workflow retains raw samples, RSS, backend,
fork revisions and a completion status for each mode for 30 days. Compare
measurements only within the same host and backend cohort.
`http-throughput-v1` remains the CI-enforced performance guarantee.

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
   reusable macOS runtime and Windows compile and runtime checks and build the
   default native Nix package with the committed lock file. Release creation
   requires all verification jobs to pass.
3. The release job enters the `Publish` environment, extracts the matching
   changelog section, and creates or updates the GitHub release through `gh`
   with the title `uWebZockets v<version>`. Versions containing a hyphen are
   marked as prereleases; stable versions are marked latest.
4. Releases carry no binary assets: the tagged source is the distribution, and
   consumers fetch it with `zig fetch` so the package manager builds the
   pinned dependencies.

Release notes are idempotent: rerunning a tag workflow refreshes the notes for
the same tag.

## Release checklist

- Update all release surfaces and run `sh scripts/check_release_version.sh`.
- Run formatting, convention, and documentation link checks.
- Run Debug tests and safe/fast build checks.
- Run the native Linux ASan/UBSan/LeakSanitizer and MSan passes.
- Run the ClusterFuzzLite bad-build check and bounded batch for all eleven
  OSS-Fuzz targets.
- Run Autobahn and h1spec compliance.
- Verify third-party revisions and licenses. For a libxev fork pin, resolve the
  pinned commit from a second machine and against the retained archive.
- Create and push `v<version>` only after the release commit is final.
- Confirm the release notes render the changelog and the public source-tag
  verification passed.

The benchmark workflow is advisory for release tags because it runs on pull
requests and nightly rather than on `publish.yml`. Performance claims must cite
the retained configuration and raw results.
