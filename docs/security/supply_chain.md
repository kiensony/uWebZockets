# Source inventory and build manifest

[SB-04](../security_boundaries.md#sb-04) covers source selection, notices,
toolchain inputs and reproduction. The [3.0.0 audit](evidence/3.0.0/2026-12-27/README.md)
records the tested revision, hashes, results and outstanding release checks.

## Inventory

The [CycloneDX 1.6 source SBOM](sbom.json) records the component graph, full
source URLs, immutable revisions, package keys and hashes. Its scope is the
library source tree, including optional code and the excluded test submodule.
The [notices](../../THIRD_PARTY_NOTICES.md) identify versions, attribution and
retained license texts. The build host, CI tools and test environments are
separate inputs to verification.

| Input | Selection and use | License |
| --- | --- | --- |
| Tachyon and its zslay dependency | Tachyon 0.1.6 at the pinned commit, zslay 0.6.1 from its package manifest, WebSocket parsing | MIT for both |
| libxev | Integration commit in the fork table below, event loop | MIT |
| BoringSSL | 0.20261020.0 at the pinned commit, TLS, crypto and bundled Fiat Crypto | Apache-2.0 including Fiat |
| lsquic | Integration commit below, QUIC and HTTP/3 | MIT with Chromium BSD-3-Clause notice |
| ls-qpack and ls-hpack | Separate commits matching the two lsquic gitlinks, including ls-qpack 2.7.0 | MIT for both |
| lsquic and ls-hpack bundled files | The containing commit pins xxHash, rapidhash, minmax, Windows and musl queue headers | BSD-2-Clause for the first two, BSD-3-Clause for the rest. See [component notices](../../licenses/vendor/lsquic_components.txt) |
| libdeflate and zlib | 1.26 at the pinned commit and 1.3.2 release archive, compression | MIT and Zlib respectively |
| SQLite | Optional 3.54.1 amalgamation. [Provenance](../../vendor/sqlite/provenance.md) gives archive SHA3-256 and file SHA-256 digests | Public domain |
| Unicode data | SQL SASLprep and normalization, [frozen 3.2 tables](../../src/sql/unicode_3_2.zig) generated using Python 3.14.4 | [Unicode-3.0](../../licenses/unicode_data.txt) |
| h1spec | Compliance tests only. Record the gitlink without distributing submodule files | Unverified |

The current Zig graph has eight direct pins in [build.zig.zon](../../build.zig.zon).
The [JSON](../../build.zig.zon.json), [URL list](../../build.zig.zon.txt) and
[Nix expression](../../build.zig.zon.nix) include transitive zslay as well.
`uwz:zig:package` is the Zig package identity after source filtering.
`uwz:zon2nix:hash` and `uwz:nix:hash` preserve the respective SHA-256 SRI
values. For zlib the JSON digest covers the compressed archive and Nix
`fetchzip` checks the unpacked tree. For both release downloads compare
the compressed bytes separately against the [audit digests](evidence/3.0.0/2026-12-27/downloads.sha256).
Git commits, tree IDs, Zig hashes, Nix hashes and download hashes have
different inputs. Compare each with its own verifier.

## Maintained forks

| Fork and integration branch | Pinned commit | Upstream base | Ledger |
| --- | --- | --- | --- |
| libxev `uwz/zig-0.17` | `a8090ddf385af40c05c1d24c202646eaeed23ec8` | `451a2bc03644c2b70fb28a808313d12989bfa8e3` | XEV-001 through XEV-018 |
| lsquic `uwz/main` | `8882961f65a9dfa06f187b54ad85a63ed57ae326` | `76b653025b6789f51cea724cd373480ecb5cea94` (4.13.0) | LSQ-001, LSQ-002, LSQ-023, LSQ-029 through LSQ-033 |
| h1spec `uwz/main` | `5bb6be495c8e23e990fd9758add91762ce410a68` | `f0a5650a20c575fbea0f7179a3a9cfa50f20ba6e` | H1S-001 and H1S-002 |

The [patch ledger](../dependency_forks.md#patch-ledger) and
[reviewed mirror tips](../../scripts/dependency_mirrors.env) serve different
purposes. Integration commits carry the downstream changes. No local fork
patch, vendor overlay or CI patch step is applied. Follow
[ADR 0005](../adr/0005-libxev-fork.md) and [ADR 0006](../adr/0006-dependency-forks.md)
for updates. The h1spec gitlink and [.gitmodules](../../.gitmodules) identify
the test source. Zig includes only SQLite under `vendor/` and Nix filters
out `vendor/h1spec`. Keep that source out of the release and hash archive.

## Build inputs

Use Zig 0.17.1 with its bundled standard library, compiler, linker, C and C++
toolchains. [build.zig](../../build.zig) and [builds/](../../builds/) select the
target, optimization, feature flags, modules, C macros and source lists.

* [Vendor linking](../../builds/vendor/root.zig) translates [src/c.h](../../src/c.h)
  and sets include paths and runtime libraries. Windows adds ws2_32, mswsock,
  crypt32 and advapi32.
* [BoringSSL](../../builds/vendor/boringssl.zig) selects crypto, BCM and SSL
  from the pinned `gen/sources.json`. Assembly depends on the target and is
  disabled for Windows and MSan.
* [lsquic](../../builds/vendor/lsquic.zig) selects the codecs, platform headers
  and generated version table. [libdeflate](../../builds/vendor/libdeflate.zig)
  and [zlib](../../builds/vendor/zlib.zig) compile the pinned sources with Zig,
  including zlib's existing `zconf.h` and `crc32.h`.
* SQLite requires both `-Dsql=true` and `-Dsqlite=true`. The library build
  uses the checked-in amalgamation and Unicode tables. Regeneration tools
  are maintenance inputs only.
* For Nix, [flake.nix](../../flake.nix) and [flake.lock](../../flake.lock)
  pin the build environment, including nixpkgs, the Zig overlay and zon2nix.
  Preserve their revisions and NAR hashes. Record the resolved target,
  runtime and sanitizer libraries for each run.

## Verification and refresh

Run from a Git checkout with its index. The inventory and boundary checks use
Python 3 and Git. They read the h1spec gitlink without checking out its files.
Consumers building the Zig package do not run these scripts.

```sh
python3 -B scripts/security_inventory.py --check
sh scripts/check_security_boundaries.sh
```

The separate `sh scripts/check_dependency_forks.sh --offline` check compares
the checked-out h1spec HEAD with the gitlink. Initialize the test submodule
at its recorded commit first, using the retained mirror for an offline audit.
The flag skips remote lookups.

Review changes to every dependency, its license and its dependency edges
before regenerating with `python3 -B scripts/security_inventory.py --write`.
Check the [CycloneDX JSON format](https://cyclonedx.org/docs/1.6/json/) and
the diff. Refresh all four dependency views together and retain a **new**
dated evidence set for changed inputs. Keep prior evidence immutable.

For release verification also run `sh scripts/check_dependency_forks.sh` and
`sh scripts/check_dependency_forks.sh --exact-mirrors`. Compare
`bash scripts/check_dependency_archives.sh --local "$archives"` with the
independent Dependency Mirrors check. The [offline replay](evidence/3.0.0/2026-12-27/README.md#offline-replay)
records the package identities, source checksums, build recipe and output
comparison. Hashes permit checking retained sources offline. Rebuilding still
requires the compiler and the actual source trees.
