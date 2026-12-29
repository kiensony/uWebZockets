# 3.0.0 security baseline evidence

Verification started 2026-12-27 UTC and resumed 2026-12-29 UTC on
`impl/implement-3.0.0`, based on `a18945eceb24d947f6450ff52ee6a2b11b624365`.
The initial checks ran on the working tree. Code, tests and CI are recorded
at `5a8104f5637a71832102e1725ba690e0d135a665`. The [input checksums](inputs.sha256)
identify the package and affected native tests at
**`a314864a5d211c74e7efde3ec62bb7188c38a5b3`**. Only `SECURITY.md` changed
in the package between those commits. The [candidate checks](candidate.txt)
record both Zig package identities. The subsequent [gate checks](gate_changes.txt)
ran at `7e93c928db0f04417e2db8057cab5969fecdcf2d`. Only the boundary validator
and its tests changed in that commit. This is a local candidate audit.

**Disposition** Review remains open. Linux and supplemental Windows results
are recorded below. Native Windows, macOS, independent review and the exact
lsquic mirror check remain outstanding. A final release record must name the
release commit, reviewers and corresponding hosted runs.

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
* For SB-14 the [storage check](../../../../../tests/app-test/config_tests.zig)
  passed with 8 and 128 HTTP/2 streams. The build rejected 7 and 129.
  The policy now distinguishes the default from the configurable limit.
* For SB-03 an in-memory check cleared each field in turn for all 64 rows,
  removed each row, duplicated it, substituted SB-99 and linked a missing
  file. It also removed the ID links from each of 31 policy blocks in turn.
  The [shell gate trial](gate_changes.txt) repeated these 799 edits and
  added an unknown ID in a heading plus duplicate and unknown IDs in
  compact release map rows. The command rejected all 802 edits and accepted
  the original files. Reviewers still need to check that each link supports
  the meaning of the claim.
* The safe test graph cross-compiled on Linux for both macOS architectures,
  ARM64 Linux with glibc and musl, x86_64 Linux with musl and x86_64 MinGW.
  All 54 steps passed per target, including the C++ header check. MinGW
  also passed all 54 steps in the default debug mode. Native macOS and
  Windows runtime jobs remain due for SB-44.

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

The [local Nix check](candidate.txt) supplied nine verified trees in
place of the fetchers and ran the generated `runCommand` body in Bash.
All nine output directories matched the Zig inputs recursively.

The [locked Nix evaluation](nix_sources.txt) then used the original
`flake.lock` in a temporary store. All three x86_64 Linux derivations
selected the same source. Its 1,189 files matched the candidate checkout
apart from the excluded h1spec gitlink. The evaluated URLs, revisions,
tree hashes and Zig compiler archive digest agreed with the retained
inputs. An offline builder check reported that the host lacked the kernel
namespaces required for sandboxing. A full Nix build remains outstanding.

A [separate command check](nix_builds.txt) used a writable copy of the
evaluated source, the local Zig 0.17.1 compiler and the nine verified
package directories. It ran the Zig commands from all three build phases
without the Nix environment hooks. The library and both test compilation
commands passed. Compared with the fixed-path parallel build, all 517
object names matched in order and all 8,000 executable sections agreed.
The objects still differed. BoringSSL embedded absolute paths in 176
read-only string sections. Other changes included relocation addends pointing
into those strings, debug data and symbols. This comparison leaves the
raw archive requirements below intact.

The filtered package test first detected extra directory layers in the two
temporary release-archive cache entries. Recreating the cache from the
verified source directories produced the expected identities. The downstream
fixture then passed, retained the component notices and excluded h1spec and
test sources. No hash was relaxed.

The second candidate's Git archive had the usual outer directory. A direct
local `zig fetch` of the tarball returned the expected identity but warned
about temporary directory cleanup and retained the outer directory in its
cache. The consumer used a separate cache with only the nine dependencies
preloaded. Its `file://` dependency build passed. The 305 received files
matched the tracked manifest paths and their [combined checksum](package.sha256).
The recipe selects tracked files explicitly so an extra local file inside
a package directory cannot enter the replay. To compare, sort
the relative filenames in the C locale, run `sha256sum` on each list from
its own root and compare the resulting lists byte for byte.

Zig rejected a local `.bundle` file. To check the documented Git path,
the consumer ran `zig fetch --save` against a temporary read-only Git
server on loopback at the full revision. It saved the same package identity
and passed the build with the generated dependency name `uWebZockets`.
The first check for an absent `vendor/h1spec` directory failed. That
directory was an empty gitlink placeholder. All 305 file hashes agreed,
the cached package had no h1spec entry and a second offline extraction
contained no placeholder.

Use the retained `zig-pkg/<key>` trees in the checkout, the six bare
repositories listed in the Git record at `$archives/<name>.git`, and the
compiler tarball under `$downloads`. Set both variables to absolute paths.
Check the download digests separately in the directory holding
`zlib.tar.gz` and `zslay.tar.gz`. Run the following commands in an
isolated Linux environment with an unused `/tmp/uwz-3.0.0` directory name.
Zig records absolute object paths in these archives. Use the same compiler,
cache, package and source locations to compare raw archive bytes. For this
audit, use `taskset` with one available CPU and one build job to control
input ordering. Set `cpu` to a permitted CPU number if 0 is unavailable.

```sh
set -eu
export LC_ALL=C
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
git ls-files -z -- $paths > "$work/files"
sort -z "$work/files" | xargs -0 sha256sum > "$work/manifest-package.sha256"
(cd "$work" && sha256sum -c "$ev/package.sha256")
tar -cf "$work/source.tar" --null --no-recursion -T "$work/files"
tar -xf "$work/source.tar" -C "$work/source"
(cd "$work/source" && sha256sum --quiet -c "$work/manifest-package.sha256")
cd "$work/source"
export ZIG_GLOBAL_CACHE_DIR="$work/global" ZIG_LOCAL_CACHE_DIR="$work/cache"
for pass in 1 2; do
  echo "Offline build $pass"
  taskset -c "${cpu:-0}" zig build lib -Doptimize=fast -Dtarget=x86_64-linux-gnu \
    --system "$work/pkg" --prefix "$work/out" --summary line -j1
  : > "$work/objects-$pass"
  for lib in "$work"/out/lib/*.a; do
    zig ar t "$lib" > "$work/list"
    count=$(awk '!/\.o$/ {bad=1} END {if (!NR || bad) exit 1; print NR}' "$work/list")
    zig ar p "$lib" > "$work/objects"
    test -s "$work/objects"
    digest=$(sha256sum < "$work/objects")
    printf '%s %s %s\n' "${lib##*/}" "$count" "${digest%% *}" >> "$work/objects-$pass"
  done
  (cd "$work/out" && sha256sum lib/*.a) > "$work/hashes-$pass"
  cat "$work/hashes-$pass"
  mv "$work/out" "$work/out-$pass"
  mv "$work/cache" "$work/cache-$pass"
  mv "$work/global" "$work/global-$pass"
done
cmp "$work/objects-1" "$work/objects-2"
cmp "$ev/serial_objects.txt" "$work/objects-1"
cmp "$work/hashes-1" "$work/hashes-2"
cmp "$ev/serial_libraries.sha256" "$work/hashes-1"
for lib in "$work"/out-1/lib/*.a; do
  cmp "$lib" "$work/out-2/lib/${lib##*/}"
done
```

The [initial parallel runs](builds.txt) matched all
[six archive hashes](libraries.sha256). An [alternate-path comparison](build_paths.txt)
found different hashes across roots. A [later parallel pair](cache_order.txt)
at the same paths failed the raw comparison for `libuWebZockets.a`.
Both builds read the same 979 inputs. The compiler cache recorded a group
of 150 C inputs at different positions. Only 30 bytes differed, all within
the cache directory name of the Zig object in the archive. `cmp` confirmed
that the Zig object and the C shim were each byte-identical.

The [parallel member record](object_streams.txt) gives the count and SHA-256
of `zig ar p` output in archive order. Switching to one available CPU and
one job changed the Zig object's symbol and string tables. Its other 34
sections and 40 defined external symbols matched. Compare builds with the
same worker settings.

The [two single-worker controls and two fresh replays](serial_builds.txt)
matched byte for byte on all [six archives](serial_libraries.sha256).
The [counts and digests](serial_objects.txt) cover all 517 members in
archive order. These observations apply to the default feature set on
one host. Independent-host testing, full Nix builds and path-independent
reproduction remain open.

The normal reachability and reviewed-sync checks passed for all three forks.
`sh scripts/check_dependency_forks.sh --exact-mirrors` failed because
lsquic upstream advanced to `db692e8581d4a63a534a80bf8834648b2c6ee57d`
while the reviewed mirror was `9bb324434ca2a1c3d48501ee9549404b2dfbcf37`.
libxev matched upstream. The separate h1spec exact check passed after the
combined script stopped. No fork, reviewed tip or dependency pin was changed.
