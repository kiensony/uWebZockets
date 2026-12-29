# 3.0.0 security baseline evidence

Verification started 2026-12-27 UTC and resumed 2026-12-29 UTC. This record
covers the working tree on `impl/implement-3.0.0` based on
`a18945eceb24d947f6450ff52ee6a2b11b624365`, including the 3.0.0 metadata
and IOCP regression. [Input checksums](inputs.sha256) identify the package
and affected native tests. No tag or publication is implied.

**Disposition** Review remains open. Linux and supplemental Windows results
are recorded below. Native Windows, macOS, independent review and the exact
lsquic mirror check remain outstanding. A final release record must name the
actual candidate commit, reviewers and corresponding hosted runs.

## Scope and review

| IDs | Result and proof |
| --- | --- |
| SB-01 | The [policy](../../../../../SECURITY.md) links claims, including intake, support and disclosure, to the [64-row register](../../../../security_boundaries.md). |
| SB-02 | The [threat model](../../../threat_model.md) covers entry points, assets, transitions, bounds, failure, detection and references. Specialist review remains open. |
| SB-03 | [Negative tests](../../../../../scripts/test_security_boundaries.py) exercise the gate and check required steps in lint, publish and Windows CI. [Local gate output](checks.txt) covers the checkout and mutations. |
| SB-04, SB-47, SB-48 | [Source and toolchain manifest](../../../supply_chain.md), [SBOM](../../../sbom.json) and offline replay below. Exact mirror drift blocks release verification. |
| SB-05, SB-52 | The [tabletop](tabletop.md) exercises the [response procedure](../../../disclosure.md). No mailbox, CVE request or public advisory was sent. |

Codex performed the local author review and ran these checks. No independent
reviewer has signed off. The [role directory](../../../../../AGENT_DIRECTORY.md)
identifies responsibilities. The following reviews remain due before sign-off.

| Reviewers needed | Review focus |
| --- | --- |
| `crypto_tls`, `http_protocol`, `ws_protocol` | Trust roots, TLS admission, parser and framing limits, ownership at upgrade |
| `quic_h3`, `transport_io` | Stream and packet isolation, completion retirement, backend evidence and shutdown |
| `ffi_edge`, `verification` | Borrowed handles, bounds, CI failures and correspondence between tests and claims |
| `reviewer`, `integrator` | Combined change, evidence, remaining release conditions and revision identity |

## Test record

The host was x86_64 Linux `7.0.0-48-generic`. Zig 0.17.1 reported
`x86_64-linux.7.0...7.0-gnu.2.43`. The local Zig executable SHA-256 was
`58959f01285c05a74276f09327b551d42ed6006bf325a78dc661a024e314987b`.
The [official x86_64 Linux archive](https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz)
matched the [SHA-256](toolchain.sha256) from the
[distribution index](https://ziglang.org/download/index.json). Its executable
matched the installed one byte for byte.
The instrumented builds used the LLVM 22 Linux compiler-rt directory through
`UWEBZOCKETS_SANITIZER_LIB_DIR`.

* [Build results](tests.txt) retain invocations and summary lines. The full
  debug and safe ASan, UBSan and leak runs each passed 1,466 of 1,484 with
  18 skips. The bounded accept retry case deliberately exercises a failing
  accept and emits a warning. Safe test compilation passed. MSan covers the
  C boundary only.
* [Smith output](fuzz.txt) is from
  `zig build fuzz --fuzz=100K -Doptimize=safe -j3 --summary line`.
  All 11 tests passed. OSS-Fuzz smoke and object checks found 16 instrumented
  objects. These bounded runs make no coverage guarantee.
* [Gate excerpts](gate_results.txt) retain the first failures, backend
  selections, fork checks and downstream builds. Commands and group labels
  separate verbatim result lines. Build summaries omit per-step timing,
  absolute paths and stack traces. A green compile with zero selected tests
  does not count as a successful test run.
* The native CI command also rejected a cached IOCP step without an execution
  count. A separate build ID per workflow attempt forced execution. The
  [workflow](../../../../../.github/workflows/windows.yml) checks for nine
  or more passes with zero skips. The local exercise added the cross target,
  safe mode and Wine and passed all nine.

## Inherited closures

| IDs | Replay and remaining limits |
| --- | --- |
| SB-04, SB-06, SB-11 | The [libxev ledger](xev_ledger.txt) records 36 commits under XEV-001 to XEV-018. Each and the upstream base passed `git merge-base --is-ancestor` against the integration pin. No local overlays. In an export of that commit, `zig build test -j4 --summary line` and its `-Doptimize=safe` variant each passed 148/152 with four skips. The library's xev, timer scheduler and TCP retirement checks passed. Native kqueue coverage remains due. |
| SB-07, SB-44, SB-55 | The MinGW safe test graph and fast libraries cross-compiled. The [IOCP run](iocp.txt) passed all nine retirement cases under Wine 10.0, including the new two-peer XEV-001 accept rearm case. Ten further runs passed. All four SQL cancellation tests passed. The fork filter passed 36/36, comprising 27 named IOCP cases and nine module tests. Require [native Windows CI](../../../../../.github/workflows/windows.yml) on the candidate. A [prior Windows run](https://github.com/farbenbuilds/uWebZockets/actions/runs/51973890683) belongs to a different revision. |
| SB-08, SB-09, SB-24 | Both Linux backends passed 10/10 GRO cases and 9/10 wake tests. Each skipped the case specific to the other backend. Receive decoding passed 9/9 and signal tests passed 7/7. Live HTTP/3 interop remains a separate check. |
| SB-10 | Linux ASan, UBSan, leaks, C MSan, Smith and OSS-Fuzz results are scoped to the tested configurations above. |
| SB-11, SB-46 | Drain, HTTP/2 graceful shutdown, WebSocket drain and activation tests passed. The rolling process check passed on io_uring and on epoll fallback with both SO_REUSEPORT and LISTEN_FDS. It exercised 64 startup and 216 handoff requests, 8 preconnected clients, 24 uploads, 2 HTTP/2 streams, 16 WebSockets and a silent peer deadline per run. No cross-platform takeover or QUIC cooldown claim follows. |

To reproduce the backend selection, use a distinct build ID per test run to
prevent cached results from hiding environment changes.

```sh
for backend in epoll io_uring; do
  for group in 'udp GRO:' 'udp wake:'; do
    UWZ_GRO_BACKEND="$backend" UWZ_UDP_WAKE_BACKEND="$backend" \
      zig build test-unit -Dtest-filter="$group" -j4 --summary all \
      --build-id="0x$(tr -d '-' </proc/sys/kernel/random/uuid)"
  done
done
zig build rolling-example -j6 --summary all
strace -f -e trace=io_uring_setup,epoll_create1 -o default.trace \
  /usr/bin/python3 -B scripts/check_rolling_restart.py zig-out/bin/rolling_server
strace -f -e trace=io_uring_setup,epoll_create1 \
  -e inject=io_uring_setup:error=ENOSYS -o fallback.trace \
  /usr/bin/python3 -B scripts/check_rolling_restart.py zig-out/bin/rolling_server
zig build test-unit -Dtest-filter=iocp-retire -Dtarget=x86_64-windows-gnu \
  -Doptimize=safe -fwine -j4 --summary line --test-timeout 120s
zig build test-unit -Dsql=true -Dtest-filter=sql-iocp -Dtarget=x86_64-windows-gnu \
  -Doptimize=safe -fwine -j4 --summary all --test-timeout 120s
# In a clean export of the pinned libxev commit
zig build test -Dtarget=x86_64-windows-gnu -Doptimize=safe \
  -Dtest-filter=iocp: -fwine -j4 --summary all --test-timeout 45s
```

The trace confirmed the default backend used io_uring. Lowering the memory
lock limit still selected io_uring. The second trace restricted the ENOSYS
simulation to the test process tree and confirmed epoll creation.

## Inherited decisions

The following decisions remain binding within their original scope. An
accepted design does not establish that its implementation has passed the
v3.x checks. The register retains the owner and reassessment condition.

| IDs | Decision and limits |
| --- | --- |
| SB-25 | [0001](../../../../adr/0001-http3-datagram-and-webtransport.md) and [0006](../../../../adr/0006-dependency-forks.md) permit work on WebTransport in the maintained fork. Live activation remains deferred. |
| SB-11, SB-28 to SB-31 | [0002](../../../../adr/0002-tls-cluster-lifecycle.md) and [0003](../../../../adr/0003-tls-cluster-operational-boundaries.md) govern per-worker contexts, rolling rotation, session reuse and sticky backend choice. They confer no live kTLS guarantee. |
| SB-04, SB-06, SB-07, SB-47 | [0004](../../../../adr/0004-windows-iocp-accept-and-queued-close.md) is historical. [0005](../../../../adr/0005-libxev-fork.md), [0006](../../../../adr/0006-dependency-forks.md) and [0015](../../../../adr/0015-zig-0-17-toolchain.md) govern the fork, pins and toolchain. |
| SB-06, SB-09, SB-46 | [0007](../../../../adr/0007-cluster-lifecycle-and-failures.md) exposes cluster lifecycle and failure reporting. [0027](../../../../adr/0027-graceful-drain.md) bounds drain and limits listener takeover to Linux. |
| SB-12 to SB-14, SB-22, SB-35 | [0008](../../../../adr/0008-request-body-streaming.md), [0009](../../../../adr/0009-static-content-coding.md), [0010](../../../../adr/0010-bounded-file-streaming.md) and [0011](../../../../adr/0011-incremental-multipart.md) cover bounded body, asset, file and multipart delivery. |
| SB-37, SB-55, SB-56 | [0012](../../../../adr/0012-worker-module-lifecycle.md) and [0013](../../../../adr/0013-worker-local-sql.md) govern worker ownership and the SQLite C allocation exception. SQL release evidence remains open. The request-time S3 TLS allocation exception in [0020](../../../../adr/0020-s3-worker-storage.md) remains proposed. |
| SB-57 to SB-60 | [0021](../../../../adr/0021-durable-jobs.md), [0022](../../../../adr/0022-memory-cache.md), [0023](../../../../adr/0023-sealed-sessions.md) and [0024](../../../../adr/0024-jwt-verification.md) record implementation scope for job delivery, local caching, sealed sessions and JWT keys. Implementation alone does not settle the security review. |
| SB-61 to SB-64 | [0025](../../../../adr/0025-standalone-protobuf-and-grpc.md), [0026](../../../../adr/0026-observability.md), [0028](../../../../adr/0028-module-integration.md) and [0029](../../../../adr/0029-mcp-tools.md) govern gRPC over HTTP/2, bounded telemetry, module composition and explicit MCP tool exposure. |

## Offline replay

[Zig identities](packages.txt) match all nine installed packages. The
[license comparisons](licenses.txt) include the primary notices, Fiat,
Chromium and the SQLite checksums. [External hashes](external.sha256) cover
the selected bundled sources, generated inputs and license originals.
[Download hashes](downloads.sha256) use the local names `zlib.tar.gz` and
`zslay.tar.gz`. Both archives produced the pinned Zig package identities.
The [Git record](archives.txt) gives six repository names, commit and tree
IDs followed by SHA-256 of the six lines including newlines. It contains no
h1spec source.

The [source tree comparison](source_trees.txt) also records Git trees for
BoringSSL and libdeflate. All nine `nix hash path` results matched the Nix
view and `zig fetch` on the same directories matched all nine Zig keys.
Use the complete Git trees at the pinned commits without `.git` metadata,
submodule contents or checkout filters, as in
[fetchZigGit](../../../../../build.zig.zon.nix). For zlib and zslay remove
the outer directory on extraction. The Zig package cache can omit files
present in those full trees. Nix 2.34.3 also parsed `flake.nix` and
`build.zig.zon.nix` with `nix-instantiate --parse`.

The filtered package test first detected extra directory layers in the two
temporary release-archive cache entries. Recreating the cache from the
verified source directories produced the expected identities. The downstream
fixture then passed, retained the component notices and excluded h1spec and
test sources. No hash was relaxed.

Use the retained `zig-pkg/<key>` trees in the checkout, the six bare
repositories named in the Git record under `$archives`, and the compiler
tarball under `$downloads`. Set both variables to absolute paths. Run in an
isolated Linux environment with an unused `/tmp/uwz-3.0.0` directory name.
Zig records absolute object paths in these archives. Use the same compiler,
cache, package and source locations to compare raw archive bytes.

```sh
set -eu
ev=$PWD/docs/security/evidence/3.0.0/2026-12-27
work=/tmp/uwz-3.0.0
mkdir -m 700 "$work"
(cd "$downloads" && sha256sum -c "$ev/toolchain.sha256")
tar -xJf "$downloads/zig-x86_64-linux-0.17.1.tar.xz" -C "$work"
export PATH="$work/zig-x86_64-linux-0.17.1:$PATH"
test "$(zig version)" = 0.17.1
sha256sum -c "$ev/inputs.sha256"
sha256sum -c "$ev/external.sha256"
bash scripts/check_dependency_archives.sh --local "$archives" > "$work/observed.txt"
cmp "$ev/archives.txt" "$work/observed.txt"
mkdir "$work/pkg" "$work/source"
export ZIG_GLOBAL_CACHE_DIR="$work/seed" ZIG_LOCAL_CACHE_DIR="$work/seed-local"
for key in $(jq -r 'keys[]' build.zig.zon.json); do
  test "$(zig fetch "$PWD/zig-pkg/$key")" = "$key"
  tar -xzf "$ZIG_GLOBAL_CACHE_DIR/p/$key.tar.gz" -C "$work/pkg"
done
paths=$(sed -n '/^    \.paths = \.{/,/^    },/s/^        "\([^"]*\)",/\1/p' build.zig.zon)
tar -cf - $paths | tar -xf - -C "$work/source"
cd "$work/source"
export ZIG_GLOBAL_CACHE_DIR="$work/global" ZIG_LOCAL_CACHE_DIR="$work/cache"
for pass in 1 2; do
  echo "Offline build $pass"
  zig build lib -Doptimize=fast -Dtarget=x86_64-linux-gnu \
    --system "$work/pkg" --prefix "$work/out" --summary line -j6
  for lib in "$work"/out/lib/*.a; do
    zig ar t "$lib" | awk '!/\.o$/ {bad=1} END{exit !NR || bad}'
  done
  (cd "$work/out" && sha256sum lib/*.a) > "$work/hashes-$pass"
  cat "$work/hashes-$pass"
  mv "$work/out" "$work/out-$pass"
  mv "$work/cache" "$work/cache-$pass"
  mv "$work/global" "$work/global-$pass"
done
cmp "$work/hashes-1" "$work/hashes-2"
cmp "$ev/libraries.sha256" "$work/hashes-1"
```

[Both passes](builds.txt) succeeded with empty build caches at the same paths.
All [six archive hashes](libraries.sha256) matched and `zig ar t` showed
nonempty object archives. An [alternate-path comparison](build_paths.txt)
found matching bytes within each pair and different hashes across roots.
Object member paths in the archives included the working directory. This
replay tested the default feature set on one host. Independent-host, full
Nix builds and path-independent reproduction remain open.

The normal reachability and reviewed-sync checks passed for all three forks.
`sh scripts/check_dependency_forks.sh --exact-mirrors` failed because
lsquic upstream advanced to `db692e8581d4a63a534a80bf8834648b2c6ee57d`
while the reviewed mirror was `9bb324434ca2a1c3d48501ee9549404b2dfbcf37`.
libxev matched upstream. The separate h1spec exact check passed after the
combined script stopped. No fork, reviewed tip or dependency pin was changed.
