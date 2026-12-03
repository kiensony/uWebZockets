# OSS-Fuzz-compatible integration

The integration builds eleven independent libFuzzer entrypoints:

- `http_framing` exercises fragmented HTTP/1 framing and parser bounds.
- `multipart_streaming` exercises arbitrary input splits, payload acknowledgement,
  bounded carry and headers, terminal errors, and strict part metadata.
- `ws_masking` compares whole-buffer and fragmented masking and checks reversibility.
- `quic_packets` exercises QUIC varints plus WebTransport stream, datagram, and capsule boundaries.
- `query_parse` exercises query slicing, percent/form decoding, and `Accept` negotiation, and asserts every borrowed slice stays inside the parsed input.
- `cookie_parse` exercises Cookie-field slicing, asserts borrowed slices stay inside the parsed input, and cross-checks the vectorized jar against the scalar iterator.
- `sql_parse` exercises PostgreSQL framing and bounded field decoding.
- `proto_wire` checks bounded Protobuf field scans and borrowed byte ranges.
- `grpc_frame` checks split gRPC envelopes and bounded message reassembly.
- `jwt_compact` checks compact serialization and authenticated claims parsing.
- `session_envelope` checks sealed-cookie framing and canonical base64url.

Compile the sanitizer-coverage objects and run deterministic smoke inputs
inside the repository Nix environment:

```sh
nix develop -c zig build oss-fuzz-objects -Doptimize=safe
nix develop -c zig build oss-fuzz-smoke -Doptimize=safe
```

`build.sh` follows the Google OSS-Fuzz builder contract. It links each Zig
object with `$CXXFLAGS` and `$LIB_FUZZING_ENGINE`, then installs matching seed
corpora, dictionaries, and runtime options under `$OUT`.

The external helper path builds the repository's default branch because
`oss-fuzz/Dockerfile` clones it. Use the ClusterFuzzLite workflow when the
checked-out revision under test must be used.

The repository is not assumed to be enrolled in the hosted OSS-Fuzz service.
`.clusterfuzzlite/` uses the same builder against the exact checked-out revision
in CI. ClusterFuzzLite's bad-build check verifies that all eleven targets link
and start in the OSS-Fuzz runner, then a bounded batch run exercises each
target.

The target metadata advertises AddressSanitizer compatibility only. Zig 0.17
emits sanitizer coverage for these objects and `safe` retains Zig safety
checks, but Clang's sanitizer flags do not instrument Zig-generated loads and
stores. The separate library test matrix instruments the C/C++ dependency
graph with ASan/UBSan and, on x86_64 Linux, MSan. These fuzz targets therefore
do not claim standalone UBSan or MSan instrumentation.

For a manual end-to-end check without hosted OSS-Fuzz enrollment, use the
official external-project helper:

```sh
git clone --depth 1 https://github.com/google/oss-fuzz.git /tmp/oss-fuzz
python3 /tmp/oss-fuzz/infra/helper.py build_fuzzers \
    --external "$PWD" --sanitizer address
python3 /tmp/oss-fuzz/infra/helper.py check_build \
    --external "$PWD" --sanitizer address
```
