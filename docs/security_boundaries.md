# Security boundary register

Start with the [security policy](../SECURITY.md) for the supported surface and
[private reporting instructions](../SECURITY.md#reporting-a-vulnerability).
The [threat model](security/threat_model.md) describes the trust transitions.
The [3.0.0 baseline](security/evidence/3.0.0/2026-12-27/README.md) and
[3.1.0 runtime checks](security/evidence/3.1.0/2026-12-29/README.md)
record what actually ran. A test link describes a check. Only a recorded
run establishes its outcome for a revision.

## Reading the register

Each policy paragraph links to its rows. The owner is accountable for the
whole claim, including caller responsibilities and documented exceptions.
The [release map](../TODO.md#162-boundary-register-and-release-map) assigns
the earliest target. Class records the planned disposition. **Fix** requires
a failing regression followed by a passing one. **Harden** requires a
measurable bound or other repeatable evidence. **Accept** requires a
decision record. **Defer** requires a dated restoration condition.

Status describes the evidence today. **Open** includes incomplete verification
even when a feature exists. **Defer** identifies a deliberately postponed
capability. **Accept** applies only within the scope of a cited ADR, with a
review date. **Closed** requires merged, release-gated evidence. The baseline
keeps work awaiting review or a native run open. The implementation dates for
sessions and JWT do not certify their broader security review.

## Evidence contract

1. Keep IDs stable. Add a policy link for each new claim and a register row
   with an owner, proof links and a concrete review trigger. Keep each row on
   one line. The anchor in the boundary cell is the permanent link target.
2. Run `sh scripts/check_security_boundaries.sh` at the repository root.
   Record the candidate commit, working-tree changes, compiler, platform,
   dependency pins, affected IDs, exact commands, outcomes including skips,
   reviewer names and artifact checksums in
   `docs/security/evidence/<version>/<UTC-date>/`. Keep originals private
   where necessary and link to a redacted, reproducible record here.
3. Use the [release checklist](../CI_CD_PIPELINE.md#release-checklist).
   Closed rows link directly to the regression or repeatable check, CI
   workflow and dated evidence. Reopen if a proof disappears, a condition
   changes or a required result cannot be obtained. Review dates below are
   UTC checkpoints, not promises to ship a feature.

## Baseline

| ID | Boundary | Class | Target | Owner | Required proof | Status | Review trigger |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SB-01 | <a name="sb-01"></a>Policy coverage, including support, intake and disclosure | Fix | v3.0.0 | verification | [Policy](../SECURITY.md), [coverage tests](../scripts/test_security_boundaries.py), [lint](../.github/workflows/lint.yml), [baseline](security/evidence/3.0.0/2026-12-27/README.md) | Open | Reconcile every policy edit against the register before merge. |
| SB-02 | <a name="sb-02"></a>Assets and trust transitions from admission to teardown | Fix | v3.0.0 | architect, reviewer | [Threat model](security/threat_model.md), [review record](security/evidence/3.0.0/2026-12-27/README.md) | Open | Obtain domain review and repeat it when an entry point or bound moves. |
| SB-03 | <a name="sb-03"></a>Evidence rules in lint and tag verification | Fix | v3.0.0 | verification, build_vendor | [Gate](../scripts/check_security_boundaries.sh), [negative tests](../scripts/test_security_boundaries.py), [Publish](../.github/workflows/publish.yml), [results](security/evidence/3.0.0/2026-12-27/README.md) | Open | Confirm both workflows reject a broken row on the candidate. |
| SB-04 | <a name="sb-04"></a>Source inputs, licenses, fork provenance and offline hashes | Harden | v3.0.0 | build_vendor | [Inventory](security/supply_chain.md), [SBOM](security/sbom.json), [fork ledger](dependency_forks.md), [audit](security/evidence/3.0.0/2026-12-27/README.md) | Open | Reconcile upstream mirror drift before tagging. Regenerate on input changes. |
| SB-05 | <a name="sb-05"></a>Current development and latest minor fixes, exclusions, private mail, acknowledgement without SLA, advisory and credit | Harden | v3.0.0 | maintainer, verification | [Response policy and templates](security/disclosure.md), [tabletop](security/evidence/3.0.0/2026-12-27/tabletop.md) | Open | Confirm contacts, CVE coordination and backport owners before each release. |

## Event loop and platform

| ID | Boundary | Class | Target | Owner | Required proof | Status | Review trigger |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SB-06 | <a name="sb-06"></a>Cancel, drain and retire callbacks before releasing worker storage | Fix | v3.1.0 | transport_io | [Completion tests](../tests/core-test/completion_tests.zig), [client close](../tests/transport-test/client_tests.zig), [Linux CI](../.github/workflows/test.yml), [kqueue CI](../.github/workflows/macos.yml), [matrix and soaks](security/evidence/3.1.0/2026-12-29/README.md#completion-lifecycle) | Open | Verify the merged revision against the platform matrix and 24-hour soak. Repeat after changes to submit, cancellation or slot release. |
| SB-07 | <a name="sb-07"></a>Windows IOCP accept ownership, queued close and slot reuse | Fix | v3.1.0 | transport_io, build_vendor | [IOCP retirement](../tests/core-test/iocp_tests.zig), [immediate error](../tests/core-test/iocp_accept_error.zig), [native job](../.github/workflows/windows.yml), [candidate jobs](security/evidence/3.1.0/2026-12-29/README.md#native-platforms) | Open | Require a green native windows-2025 run on the release commit. |
| SB-08 | <a name="sb-08"></a>UDP ancillary metadata, segment lengths and sibling delivery | Fix | v3.1.0 | transport_io, quic_h3 | [Receive](../tests/quic-test/udp_receive_tests.zig), [GRO](../tests/quic-test/udp_gro_tests.zig), [HTTP/3 CI](../.github/workflows/http3_compliance.yml), [live batches](security/evidence/3.1.0/2026-12-29/interop.txt) | Open | Require live HTTP/3 interop on the release commit and after kernel or backend changes. |
| SB-09 | <a name="sb-09"></a>One process signal watcher and loop wakeups | Fix | v3.1.0 | transport_io, dx_router | [Signal tests](../tests/core-test/signal_tests.zig), [delivery](../tests/core-test/signal_delivery_tests.zig), [wakeups](../tests/core-test/wakeup_tests.zig), [CI](../.github/workflows/test.yml), [replay](security/evidence/3.1.0/2026-12-29/README.md#signals-and-wakeups) | Open | Require the shutdown matrix on each supported OS at release and after watcher changes. |
| SB-10 | <a name="sb-10"></a>Linux ASan, UBSan and leaks on the native graph. MSan covers the C boundary only | Harden | v3.1.0 | verification | [CI modes](../.github/workflows/test.yml), [MSan scope](../tests/sanitizers/msan_smoke.c), [Linux results](security/evidence/3.1.0/2026-12-29/linux.txt), [matrix](security/evidence/3.1.0/2026-12-29/runtime.txt) | Open | Require instrumented release checks. Repeat on compiler or vendor changes. |
| SB-11 | <a name="sb-11"></a>Process-sticky backend selection, fallback and introspection | Accept | v3.1.0 | transport_io | [ADR 0030](adr/0030-backend-selection.md), [selection tests](../tests/core-test/backend_selection_tests.zig), [backend traces](security/evidence/3.1.0/2026-12-29/runtime.txt) | Accept | 2027-03-29 Review earlier if libxev dispatch, probing, fallback, retry bounds or introspection requirements change. |

## HTTP

| ID | Boundary | Class | Target | Owner | Required proof | Status | Review trigger |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SB-12 | <a name="sb-12"></a>HTTP/1.1 framing, field and body limits | Fix | v3.2.0 | http_protocol | [Parser](../tests/http-test/http_tests.zig), [body framing](../tests/http-test/http_body_decoder_tests.zig) | Open | Run the framing matrix and h1spec on parser changes. |
| SB-13 | <a name="sb-13"></a>HTTP/1.1 persistence, pipelining and slow clients | Fix | v3.2.0 | http_protocol | [Transport](../tests/core-test/core_tests.zig), [ownership](../tests/http-test/http_ownership_tests.zig) | Open | Verify timeouts, half-close and pipeline reuse across plaintext and TLS. |
| SB-14 | <a name="sb-14"></a>HTTP/2 prior knowledge and ALPN, eight streams by default (`-Dh2-max-streams` from 8 to 128), frames, HPACK and credit | Fix | v3.2.0 | http_protocol | [Capacity](../tests/app-test/config_tests.zig), [native options](../builds/targets/native.zig), [Frames](../tests/http2-test/http2_tests.zig), [HPACK](../tests/http2-test/http2_hpack_tests.zig), [ALPN](../tests/transport-test/tls_tests.zig) | Open | Rerun stream state, SETTINGS, header and flow-control matrices. |
| SB-15 | <a name="sb-15"></a>One RFC 8441 tunnel per HTTP/2 connection | Harden | v3.2.0 | http_protocol, ws_protocol | [Server and tunnel cases](../tests/http2-test/http2_server_tests.zig), [tunnel drain](../tests/ws-test/drain_tests.zig) | Open | Confirm exhaustion preserves ordinary sibling streams. |
| SB-16 | <a name="sb-16"></a>HTTP compliance and differential coverage | Harden | v3.2.0 | verification | [h1spec](../.github/workflows/h1spec_compliance.yml), [framing harness](../fuzz/http_framing.zig) | Open | Archive differential results and an exclusion-free compliance report. |

## WebSocket

| ID | Boundary | Class | Target | Owner | Required proof | Status | Review trigger |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SB-17 | <a name="sb-17"></a>WebSocket upgrade, subprotocol, origin and extension policy | Fix | v3.3.0 | ws_protocol | [Handshake](../tests/ws-test/ws_tests.zig), [middleware](../tests/http-test/middleware_tests.zig) | Open | Recheck admission, including application origin policy, on upgrade changes. |
| SB-18 | <a name="sb-18"></a>RFC 6455 framing, masking, fragmentation, UTF-8, control and close | Fix | v3.3.0 | ws_protocol | [Frames](../tests/ws-test/ws_tests.zig), [Close](../tests/ws-test/drain_tests.zig) | Open | Exercise fragmented and control traffic with the full compliance suite. |
| SB-19 | <a name="sb-19"></a>Deflate off by default, no takeover, separate scratch and bounded inflation. Decline 8-bit server windows and bound incoming 8-bit client streams | Fix | v3.3.0 | ws_protocol | [Negotiation and bounds](../tests/ws-test/ws_tests.zig), [zlib build](../builds/vendor/zlib.zig) | Open | Repeat window, expansion and truncation cases on codec changes. |
| SB-20 | <a name="sb-20"></a>WebSocket queue pressure, slow consumers and bounded publication | Fix | v3.3.0 | ws_protocol, dx_router | [Send and publication](../tests/ws-test/ws_tests.zig), [worker isolation](../tests/app-test/shared_nothing_tests.zig) | Open | Verify saturation and reentrant fan-out accounting. |
| SB-21 | <a name="sb-21"></a>WebSocket regression corpus and Autobahn baseline | Harden | v3.3.0 | verification, ws_protocol | [Masking harness](../fuzz/ws_masking.zig), [Autobahn](../.github/workflows/autobahn_compliance.yml) | Open | Require all 517 cases and the bounded fuzz results. |

## QUIC and HTTP/3

| ID | Boundary | Class | Target | Owner | Required proof | Status | Review trigger |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SB-22 | <a name="sb-22"></a>Internal QUIC callbacks, bounded HTTP/3 streams, fields, bodies, packets and replies | Fix | v3.4.0 | quic_h3 | [Connection](../tests/quic-test/quic_connection_tests.zig), [streams](../tests/quic-test/quic_tests.zig) | Open | Recheck per-stream and aggregate limits before changing the engine. |
| SB-23 | <a name="sb-23"></a>QPACK dynamic table, blocked streams and decoded field budget | Fix | v3.4.0 | quic_h3 | [Settings](../src/quic/engine.zig), [field checks](../tests/quic-test/quic_tests.zig) | Open | Exercise table, blocking and decoded-size bounds against the pinned backend. |
| SB-24 | <a name="sb-24"></a>QUIC datagram identity across GRO and GSO | Fix | v3.4.0 | quic_h3, transport_io | [Segments](../tests/quic-test/udp_gro_tests.zig), [backend replay](security/evidence/3.0.0/2026-12-27/README.md) | Open | Require segmented packet and sibling-stream interop on each supported path. |
| SB-25 | <a name="sb-25"></a>WebTransport and push helpers remain disconnected. Completed CONNECT returns 501, with no live application datagrams | Fix | v3.4.0 | quic_h3, ffi_edge | [ADR 0001](adr/0001-http3-datagram-and-webtransport.md), [admission](../tests/quic-test/webtransport_admission_tests.zig) | Defer | 2027-03-31 or next lsquic review. Require the missing server capabilities and live client gate before activation. |
| SB-26 | <a name="sb-26"></a>QUERY media type validation before dispatch | Fix | v3.4.0 | http_protocol, quic_h3 | [H1](../tests/http-test/http_tests.zig), [H2](../tests/http2-test/http2_server_tests.zig), [H3](../tests/quic-test/quic_tests.zig) | Open | Rerun all three transports on method or content-type changes. |
| SB-27 | <a name="sb-27"></a>HTTP/3 cross-implementation, qlog and packet coverage | Harden | v3.4.0 | verification, quic_h3 | [Pinned clients](../.github/workflows/http3_compliance.yml), [packet harness](../fuzz/quic_packets.zig) | Open | Archive fresh curl/ngtcp2 and aioquic results plus qlogs on a fork change. |

## TLS and identity

| ID | Boundary | Class | Target | Owner | Required proof | Status | Review trigger |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SB-28 | <a name="sb-28"></a>TLS 1.3 contexts, trust roots, SNI, DNS and IP verification | Harden | v3.5.0 | crypto_tls | [Handshake](../tests/transport-test/tls_tests.zig), [client](../tests/transport-test/client_tests.zig) | Open | Verify the expiry, name, chain and trust-store matrix on policy changes. |
| SB-29 | <a name="sb-29"></a>mTLS disabled, optional and required modes with caller CA bundle | Fix | v3.5.0 | crypto_tls | [Client-chain tests](../tests/transport-test/tls_tests.zig) | Open | Recheck anonymous, trusted and untrusted peers per mode. |
| SB-30 | <a name="sb-30"></a>Early data, rolling credential rotation and worker-local tickets | Accept | v3.5.0 | crypto_tls | [Rotation decision](adr/0003-tls-cluster-operational-boundaries.md), [early data](../tests/transport-test/tls_tests.zig) | Open | Check replay policy separately. Reopen ticket sharing on measured reconnect cost. |
| SB-31 | <a name="sb-31"></a>Standalone Linux kTLS helpers and key handoff | Defer | v3.5.0 | crypto_tls, transport_io | [Helper scope](../src/core/ktls.zig), [context boundary](../src/crypto/handshake.zig) | Defer | 2027-03-31 or BoringSSL key export change. Require a reviewed KeyUpdate and handoff contract. |
| SB-32 | <a name="sb-32"></a>Readable signed cookies, application expiry and revocation, constant-time auth, duplicate rejection and fixed rate buckets | Fix | v3.5.0 | crypto_tls, dx_router | [Signing](../tests/http-test/schema_cookie_tests.zig), [middleware](../tests/http-test/middleware_tests.zig) | Open | Recheck malformed fields, timing discipline, exhaustion and secret clearing. |

## Ownership and C ABI

| ID | Boundary | Class | Target | Owner | Required proof | Status | Review trigger |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SB-33 | <a name="sb-33"></a>Immutable routes and configurable defaults of 16 borrowed captures, 64 parameter patterns and 32 middleware entries | Fix | v3.6.0 | dx_router | [Router](../tests/app-test/router_tests.zig), [middleware](../tests/http-test/middleware_tests.zig) | Open | Verify registration rejects overflow and post-listen edits. |
| SB-34 | <a name="sb-34"></a>One-shot, generation-checked async tokens on the owning loop | Fix | v3.6.0 | dx_router | [Token lifecycle](../tests/app-test/router_tests.zig), [reset handling](../tests/http2-test/http2_server_tests.zig) | Open | Recheck stale, repeated, disconnected and cross-thread completions. |
| SB-35 | <a name="sb-35"></a>Request borrows through completion, message borrows through callbacks, stable App after binding | Fix | v3.6.0 | dx_router, ffi_edge | [Request lifetime](../tests/http-test/http_ownership_tests.zig), [WebSocket callbacks](../tests/ws-test/ws_tests.zig) | Open | Recheck lifetimes on buffer recycling and listener changes. |
| SB-36 | <a name="sb-36"></a>C opaque handles, copied routes, borrowed slices, destruction, errors and marshalled tokens | Fix | v3.6.0 | ffi_edge | [ABI](../include/uWebZockets.h), [tokens](../tests/ffi-test/c_api_tests.zig), [C](../tests/c_api/smoke.c), [C++](../tests/c_api/header_cpp.cc) | Open | Run layout, failure and lifetime cases on ABI changes. |
| SB-37 | <a name="sb-37"></a>Fixed worker slabs and explicit exhaustion without dynamic overflow | Accept | v3.6.0 | dx_router, transport_io | [Configuration](../tests/app-test/config_tests.zig), [resource ownership](adr/0012-worker-module-lifecycle.md) | Open | Verify capacity accounting and refusal under saturation before acceptance. |
| SB-38 | <a name="sb-38"></a>Ownership checks at native, C and fuzz boundaries | Harden | v3.6.0 | verification | [C cases](../tests/ffi-test/c_tests.zig), [sanitizer jobs](../.github/workflows/test.yml) | Open | Collect leak, sanitizer and lifetime results for every ownership change. |

## Outbound client

| ID | Boundary | Class | Target | Owner | Required proof | Status | Review trigger |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SB-39 | <a name="sb-39"></a>Outbound TLS needs explicit roots, SNI and DNS or IP verification. Unverified mode is development only | Fix | v3.7.0 | crypto_tls, transport_io | [Client checks](../tests/transport-test/client_tests.zig), [TLS context](../src/crypto/tls_client.zig) | Open | Verify name, identity, missing roots and mode changes against loopback peers. |
| SB-40 | <a name="sb-40"></a>HTTP/1.1 client delegates redirects, cookies, proxies and retries. No client certificate | Accept | v3.7.0 | transport_io, dx_router | [Client policy](../tests/transport-test/client_tests.zig), [request builder](../src/client/request.zig) | Open | Require a per-feature ADR or bounded policy tests before changing defaults. |
| SB-41 | <a name="sb-41"></a>HTTP/1.1 client response framing and limits | Fix | v3.7.0 | http_protocol, transport_io | [Parser](../src/client/http1.zig), [framing cases](../tests/transport-test/client_tests.zig) | Open | Replay malformed server and boundary-length cases on framing changes. |
| SB-42 | <a name="sb-42"></a>Client reuse must preserve origin and trust policy | Fix | v3.7.0 | transport_io | [Lifecycle](../tests/transport-test/client_tests.zig), [connection state](../src/client/connection.zig) | Open | Recheck trust changes, stale connections and isolation across slots. |
| SB-43 | <a name="sb-43"></a>Client loopback and malformed response assurance | Harden | v3.7.0 | verification | [Loopback cases](../tests/transport-test/client_tests.zig) | Open | Retain server fixture and fuzz results before closure. |

## Operations and supply chain

| ID | Boundary | Class | Target | Owner | Required proof | Status | Review trigger |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SB-44 | <a name="sb-44"></a>Linux and macOS x86_64 and aarch64, conditional MinGW support, community BSDs, no Windows binaries | Harden | v3.8.0 | build_vendor, verification | [Linux](../.github/workflows/test.yml), [macOS](../.github/workflows/macos.yml), [Windows](../.github/workflows/windows.yml), [audit](security/evidence/3.0.0/2026-12-27/README.md) | Open | Compare native results, cross builds and support wording on each release. |
| SB-45 | <a name="sb-45"></a>Operator-set connections, messages, queues, HTTP/3 and OS limits. Idle default 120 s, zero disables sweeping | Accept | v3.8.0 | dx_router, transport_io | [Timeout](../tests/app-test/router_tests.zig), [capacities](../tests/app-test/config_tests.zig) | Open | Review default limits and refusal behavior with each deployment change. |
| SB-46 | <a name="sb-46"></a>Shutdown, listener handoff, GOAWAY, Close 1001 and completion drain | Fix | v3.8.0 | transport_io, dx_router | [ADR 0027](adr/0027-graceful-drain.md), [process test](../scripts/check_rolling_restart.py), [replay](security/evidence/3.0.0/2026-12-27/README.md) | Open | Collect native drain and QUIC cooldown results alongside Linux takeover. |
| SB-47 | <a name="sb-47"></a>Dependency pinning, notices, archive and build reproducibility | Harden | v3.8.0 | build_vendor | [Notices](../THIRD_PARTY_NOTICES.md), [input inventory](security/supply_chain.md), [independent check](../scripts/check_dependency_archives.sh), [replay](security/evidence/3.0.0/2026-12-27/README.md#offline-replay) | Open | Verify retained sources, licenses and reproducibility from an independent host. |
| SB-48 | <a name="sb-48"></a>Exact source hashes, annotated tag and source-only release | Fix | v3.8.0 | build_vendor, integrator | [Tag policy](../scripts/test_publish_requires_verified_annotated_tag.py), [package probe](../scripts/check_package_paths.sh), [release](../.github/workflows/publish.yml) | Open | Compare the tag, source package and release commit before publication. |
| SB-49 | <a name="sb-49"></a>Consumer workload tests and operator-controlled static roots. Reject symlinks and special files. No progress guarantee on replacement or stalls | Harden | v3.8.0 | documentation, dx_router | [Static files](../tests/http-test/static_files_tests.zig), [sidecars](../tests/http-test/static_sidecar_tests.zig), [policy](../SECURITY.md) | Open | Review filesystem assumptions and operational guidance on serving changes. |

## Assurance

| ID | Boundary | Class | Target | Owner | Required proof | Status | Review trigger |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SB-50 | <a name="sb-50"></a>Bounded buffers, protocol gates, fuzz and soak evidence have limited scope | Harden | v3.9.0 | verification | [OSS-Fuzz](../.github/workflows/oss_fuzz.yml), [central tests](../.github/workflows/test.yml) | Open | Archive full sanitizer, compliance, fuzz and sustained workload results. |
| SB-51 | <a name="sb-51"></a>Independent assessment and disposition of findings | Harden | v3.9.0 | maintainer, reviewer | [Required review scope](../TODO.md#task-v39-2-commission-the-external-review) | Open | Require an independent report and retest record before final closure. |
| SB-52 | <a name="sb-52"></a>Coordinated advisory and CVE drill | Harden | v3.9.0 | maintainer, verification | [Baseline tabletop](security/evidence/3.0.0/2026-12-27/tabletop.md), [intake](security/disclosure.md) | Open | Repeat with maintainers and verify contact, delivery and CVE paths. |
| SB-53 | <a name="sb-53"></a>Final disposition and v3.9 release evidence | Fix | v3.9.0 | integrator | [Final checklist](../TODO.md#1616-definition-of-done-for-v390), [tag verification](../.github/workflows/publish.yml) | Open | Require all rows Closed or Accept and a complete release manifest. |
| SB-54 | <a name="sb-54"></a>Post-release intake, ownership and periodic review | Accept | v3.9.0 | maintainer, verification | [Intake and follow-up](security/disclosure.md), [review plan](../TODO.md#task-v39-6-post-release-review) | Open | Set a dated monitoring window and approved review policy before v3.9. |

## Optional modules

| ID | Boundary | Class | Target | Owner | Required proof | Status | Review trigger |
| --- | --- | --- | --- | --- | --- | --- | --- |
| SB-55 | <a name="sb-55"></a>SQL binding, SCRAM, TLS names, bounds, state discard, redaction, migrations, SQLite exception and unresolved PostgreSQL TLS allocations | Fix | v3.5.0 | crypto_tls, dx_router | [Wire](../tests/sql-test/sql_wire_tests.zig), [runtime](../tests/sql-test/sql_runtime_tests.zig), [TLS](../scripts/test_sql.sh), [allocation audit](../benchmarks/results/sql_tls_allocation_v1/2026_11_11/README.md), [ADR 0013](adr/0013-worker-local-sql.md), [IOCP replay](security/evidence/3.0.0/2026-12-27/iocp.txt) | Open | Recheck native TLS allocations, transaction handling, migration locks and module exclusion. |
| SB-56 | <a name="sb-56"></a>S3 signing, configured destinations, redirects and credentials | Fix | v3.7.0 | crypto_tls, http_protocol | [Signing](../tests/s3-test/signing_tests.zig), [endpoint](../tests/s3-test/endpoint_tests.zig), [MinIO](../scripts/test_minio.sh) | Open | Recheck canonicalization, endpoint isolation and redaction on client changes. |
| SB-57 | <a name="sb-57"></a>Jobs leases, at-least-once delivery, bounds, idempotency and shutdown | Fix | v3.6.0 | dx_router, verification | [PostgreSQL](../tests/jobs-test/postgres_worker_tests.zig), [SQLite](../tests/jobs-test/sqlite_tests.zig), [contract](adr/0021-durable-jobs.md) | Open | Verify crash recovery, duplicate handling and rollback with both stores. |
| SB-58 | <a name="sb-58"></a>Worker-local cache TTL, eviction, secrecy and capacity | Fix | v3.6.0 | dx_router, verification | [Lifetime](../tests/cache-test/memory_tests.zig), [allocation](../tests/cache-test/allocation_tests.zig), [ADR 0022](adr/0022-memory-cache.md) | Open | Retest worker isolation, expiry and eviction before widening scope. |
| SB-59 | <a name="sb-59"></a>Session AEAD, durable nonce epoch, rotation, expiry, stateless replay, PostgreSQL revocation and CSRF on refresh | Harden | v2.7.0 | crypto_tls, dx_router | [Cookies](../tests/app-test/sessions_tests.zig), [database](../tests/sql-test/session_postgres_tests.zig), [ADR 0023](adr/0023-sealed-sessions.md) | Open | Repeat expiry, revocation and CSRF checks with the live backend and production TLS. |
| SB-60 | <a name="sb-60"></a>Readable JWTs, algorithm allowlist, issuer and claims, verified JWKS peer, scratch clearing and independent bearer lifetime | Harden | v2.7.0 | crypto_tls, verification | [Vectors](../tests/app-test/jwt_tests.zig), [issuer](../tests/transport-test/client_tests.zig), [ADR 0024](adr/0024-jwt-verification.md) | Open | Recheck issuer rotation, token lifetimes and caller cleanup on trust changes. |
| SB-61 | <a name="sb-61"></a>Protobuf and gRPC lengths, depth, unknown fields and storage | Fix | v3.2.0 | http_protocol, verification | [Wire vectors](../tests/protocol-test/proto_tests.zig), [framing](../tests/protocol-test/grpc_tests.zig) | Open | Recheck quotas, truncation and feature isolation on codec changes. |
| SB-62 | <a name="sb-62"></a>Restricted metrics endpoint, aggregate worker load, capacity, bounded labels and secrecy | Fix | v3.8.0 | verification, dx_router | [Registry](../tests/observability-test/metrics_tests.zig), [live output](../scripts/check_observability.py) | Open | Review endpoint protection and label cardinality on every new metric. |
| SB-63 | <a name="sb-63"></a>Untrusted trace parents, sampling, bounded queue loss, sensitive fields and deployment-controlled HTTPS export | Fix | v3.8.0 | verification, transport_io | [Trace](../tests/observability-test/trace_tests.zig), [export](../tests/observability-test/otlp_tests.zig) | Open | Verify queue pressure, sampling, redaction, destination policy and shutdown. |
| SB-64 | <a name="sb-64"></a>MCP tools require authentication, principal binding, CSRF, origin checks, independent route policy, destructive approval, redaction and URL policy | Fix | v3.8.0 | dx_router, crypto_tls, verification | [Server](../tests/mcp-test/server_tests.zig), [sessions](../tests/mcp-test/session_tests.zig), [conformance](../scripts/check_mcp.py), [profile](mcp.md) | Open | Reassess metadata, result trust, destination restrictions and audit fields on profile changes. |
