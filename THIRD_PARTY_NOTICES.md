# Third-Party Notices

µWebZockets uses the following third-party software:

| Component | Version or revision | License |
| --- | --- | --- |
| Tachyon | 0.1.6 (87e80489c6bca92c3892c7d834b13c8b35db4c18) | MIT |
| zslay (via Tachyon) | 0.6.1 | MIT |
| libxev | a8090ddf385af40c05c1d24c202646eaeed23ec8 (farbenbuilds fork `uwz/zig-0.17`, base 451a2bc03644c2b70fb28a808313d12989bfa8e3) | MIT |
| BoringSSL | 0.20261020.0 (d3bf4795ad5b79d646cddf2fec687da5b9b502db) | [Apache-2.0](licenses/vendor/boringssl_license.txt) |
| Fiat Crypto (via BoringSSL) | BoringSSL revision above | Apache-2.0 |
| lsquic | 8882961f65a9dfa06f187b54ad85a63ed57ae326 (farbenbuilds fork, base 4.13.0 76b653025b6789f51cea724cd373480ecb5cea94) | MIT and bundled component licenses |
| ls-qpack | 2.7.0 (91567706c41c0d97ab8dc576873ecd472d7869fa) | MIT |
| ls-hpack | fda48e02491d865cce00612be8cc10c2622b8e55 | MIT |
| libdeflate | 1.26 (92e6a0db9fa848d742f9eb286c92afc60f2c3dda) | MIT |
| zlib | 1.3.2 | zlib License |
| Unicode SASLprep data (optional SQL authentication) | Unicode 3.2, RFC 3454/RFC 4013 tables | Unicode License V3 |
| SQLite (optional) | 3.54.1 (amalgamation SHA3-256 92281c86e2957f9b9305890f9ac04204caa7b677cc868dc326d942689df28e30) | Public domain |
| h1spec | 5bb6be495c8e23e990fd9758add91762ce410a68 (farbenbuilds fork, base f0a5650a20c575fbea0f7179a3a9cfa50f20ba6e) | Unverified (test-only) |

The pinned BoringSSL notice also covers Go-licensed TLS test support, which
is absent from the compiled libcrypto and libssl libraries.

The lsquic build uses code covered by the
[Chromium notice](licenses/vendor/lsquic_chrome_license.txt), xxHash and
rapidhash (BSD-2-Clause), Google's minmax code and the FreeBSD queue header
(BSD-3-Clause). The Windows queue header comes from lsquic and the musl
copy comes from ls-hpack. Their [component notices](licenses/vendor/lsquic_components.txt)
are retained alongside the parent licenses.

The pinned h1spec compliance source contains no license notice. Its previous
MIT attribution is unverified. The release owner approved the 2.5.5
test-only exclusion. The `vendor/h1spec` gitlink remains for compliance
tests. GitHub tag archives retain no files under that gitlink. Zig package
`.paths` includes only SQLite under `vendor/`, and Nix filters the exact
`vendor/h1spec` path from package and test derivation sources. The project
server under `tests/h1spec` remains available to Nix checks. The library
and consumer binaries do not link h1spec.
This decision does not establish permission to redistribute h1spec.

The Tachyon, zslay, libxev, and zlib license texts are in the licenses directory, and
the C and C++ license texts are in `licenses/vendor`. Sources are selected by
immutable Zig package hashes or pinned release tags; the repository retains
the `vendor/h1spec` compliance submodule and optional SQLite amalgamation. Releases publish the tagged
source only, with these license texts in-tree, so no binary archive copies
licenses separately.

The optional SQLite backend retains its unmodified, pre-generated source and
header, including their public-domain notices, under `vendor/sqlite/`.
[SQLite provenance](vendor/sqlite/provenance.md) records the immutable archive
and verified checksums. It is compiled with Zig's C toolchain only when both
`-Dsql=true` and `-Dsqlite=true` are enabled.

The maintained downstream forks are
<https://github.com/farbenbuilds/libxev>,
<https://github.com/farbenbuilds/lsquic>, and
<https://github.com/farbenbuilds/h1spec>.
The table gives the full revisions. The Zig manifest pins libxev and
lsquic. The h1spec gitlink and lsquic pin both use their respective
`uwz/main` integration branches.

- libxev carries XEV-001 through XEV-018 for timer normalization, completion
  ownership, cancellation, socket and process handling, compiler compatibility
  and fork CI.
- lsquic retains LSQ-001, LSQ-002 and LSQ-023 for stream-scoped header
  errors, the generated version table and HPACK alignment. Upstream 4.13.0
  supersedes LSQ-024 through LSQ-028. LSQ-029 through LSQ-033 cover QPACK
  storage, unaligned input, empty FIN reads and HTTP/3 isolation tests.
- h1spec carries H1S-001 and H1S-002 for connection cleanup including failed
  writes, timer cleanup and plain PASS or FAIL output.

No local `patches/` directory, `vendor/lsquic_overlay`, or CI `patch` step
remains. `scripts/check_dependency_forks.sh` verifies the three fork pins, the dependency
views, remote reachability, and the fork mirrors. See
[ADR 0005](docs/adr/0005-libxev-fork.md),
[ADR 0006](docs/adr/0006-dependency-forks.md), and
[docs/dependency_forks.md](docs/dependency_forks.md).

SQL SCRAM authentication includes pinned Unicode 3.2 normalization and
SASLprep tables in `src/sql/unicode_3_2.zig`. The original generation used
Python 3.14.4's `unicodedata.ucd_3_2_0` and `stringprep`; the Unicode database
version is asserted separately from the host Unicode version. The data is
covered by [Unicode License V3](licenses/unicode_data.txt), retrieved from
<https://www.unicode.org/license.txt> on 2026-11-11. Its source specification is
[Unicode 3.2](https://www.unicode.org/Public/3.2-Update/UnicodeData-3.2.0.txt),
[composition exclusions](https://www.unicode.org/Public/3.2-Update/CompositionExclusions-3.2.0.txt),
[RFC 3454](https://www.rfc-editor.org/rfc/rfc3454), and
[RFC 4013](https://www.rfc-editor.org/rfc/rfc4013).
`misc/generate_sql_unicode.py` is a deterministic maintenance tool. Generated
inputs are checked in; Python is never invoked by the Zig build or required
by library consumers. The table lookup, normalization, and authentication
paths allocate no storage dynamically.
