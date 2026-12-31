# Maintained Dependency Fork Policy

- Status: normative, 2026-10-24
- Decisions: [ADR 0005](adr/0005-libxev-fork.md) for libxev,
  [ADR 0006](adr/0006-dependency-forks.md) for lsquic and h1spec
- Scope: humans and agents changing dependency pins, downstream patches,
  compliance submodules, or the build/vendor graph

This page is the canonical rule for maintaining downstream forks of libxev,
lsquic, and h1spec. It replaces local patch overlays and the assumption that a
downstream fix must wait for an upstream release.

## Dependency pins

| Dependency | Upstream | Maintained fork | Mirror branch | Integration branch | Upstream base | Pinned commit |
| --- | --- | --- | --- | --- | --- | --- |
| libxev | `mitchellh/libxev` | `farbenbuilds/libxev` | `main` | `uwz/zig-0.17` | `451a2bc03644c2b70fb28a808313d12989bfa8e3` | `a8090ddf385af40c05c1d24c202646eaeed23ec8` |
| lsquic | `litespeedtech/lsquic` | `farbenbuilds/lsquic` | `master` | `uwz/main` | `76b653025b6789f51cea724cd373480ecb5cea94` | `8882961f65a9dfa06f187b54ad85a63ed57ae326` |
| h1spec | `uNetworking/h1spec` | `farbenbuilds/h1spec` | `main` | `uwz/main` | `f0a5650a20c575fbea0f7179a3a9cfa50f20ba6e` | `5bb6be495c8e23e990fd9758add91762ce410a68` |

The lsquic base is 4.13.0. Tachyon is a separate Zig dependency outside
the three-fork ledger. See [third-party notices](../THIRD_PARTY_NOTICES.md)
for licenses and the Tachyon revision.

| Package | Zig hash | Nix source hash |
| --- | --- | --- |
| tachyon | `tachyon-0.1.6-YdCJDqpCBQAdLMd__87m-joNY_bQbNKB_HSfY_kRLBQL` | `sha256-To4BfHkk+qg5EOBO6nFURbXNDsXgQ9Ctv0+J12R814c=` |
| lsquic | `N-V-__8AAM6TdAA3jJueByCGZu8PsHHydVIad496J2Fhc--L` | `sha256-lCLPZ8DC3An5EeHRzLOeYyWb87Nqr6KAB8UNDzW7DMo=` |
| libxev | `libxev-0.0.0-86vtc4xnFQBJRXrobncsVSvXd3lPil3HKqXrFoI-J5Qa` | `sha256-taFF4AJarS1o+hRLgSNIXe19NSHL6Eqfd8uQTaJ9yyU=` |

- `build.zig.zon` pins the libxev and lsquic fork commits. All four dependency
  views must agree on URL, revision, Zig package hash, and Nix hash.
- `vendor/h1spec` is a git submodule. `.gitmodules` and the gitlink must both
  point at the maintained fork commit.
- `patches/` and `vendor/lsquic_overlay` are deleted. No build or CI step runs
  `patch` or Perl.
- `scripts/check_dependency_forks.sh` runs the libxev, lsquic, and h1spec
  provenance checks in lint and release gates.
- ADR 0001 remains accepted. 2.2.0 re-declares live WebTransport activation
  until the maintained fork publishes the complete draft-16 server surface and
  a compatible client gate passes; `SECURITY.md` keeps the "not live"
  statement until then.
- The release owner approved keeping the h1spec gitlink for tests and
  excluding its source from 2.5.5 distribution. The tree lacks a license
  notice and its former MIT attribution is unverified. The
  [third-party notices](../THIRD_PARTY_NOTICES.md) describe the GitHub,
  Zig and Nix exclusions. The approval covers only this test-only exclusion.
- Earlier releases pinned XEV-003, XEV-004, and XEV-005 on `uwz/zig-0.16`
  at `c49f6dfb83038c146232472c063e4b2681d098d8`. They repair the kqueue rearm
  state, duplicate completion queueing, nested-submit dispatch, pending-delete
  flush, and active-count accounting. The 2.1.6 scheduler shortened ticks near a
  second boundary. XEV-006 now normalizes deadlines in the fork.
  See [libxev_kqueue_findings.md](https://github.com/farbenbuilds/uWebZockets/wiki/libxev_kqueue_findings).

## Mirror validation in CI

`scripts/dependency_mirrors.env` records the reviewed commit of every mirror
branch. Pull-request and `main` lint verify that the fork branch still equals
that record. This keeps a code PR green when upstream advances; it does not
hide a fork-only commit or a rewritten mirror. The libxev mirror `main` is
recorded at `451a2bc03644c2b70fb28a808313d12989bfa8e3`, which equals the
`mitchellh/libxev` default branch; the fork mirror was restored to that exact
upstream commit and the `uwz/zig-0.17` integration branch is based directly on
it. The lsquic mirror was
fast-forwarded to `413ca7c1acb443b0f9f7aa28611ca723c6738844` for 2.1.6, to
`cd23e526e53387ad7a2fada9a4479d2353ee2b42` after the 2.2.0 release, to
`9efd3898b0342860d2e97d87cdf955de5f61acea` after the 2.3.0 tag, and to
`09c914f499f7e926ae06276e3b0785cc4bb5a37c` for the 2.4.0 release. The 2.4.x releases
used integration pin `85bd081c9103c077a7cc98271d09334d0f1043d4`. The
`413ca7c..cd23e52` review covers upstream v4.11.0/v4.11.1, BBRv3 and
BBR-Copilot, ACK range-merge and ACK-frame capacity fixes, and send-controller
accounting. The `cd23e52..9efd389` review covers upstream v4.12.0: rejection
of RETIRE_CONNECTION_ID in 0-RTT packets, Initial-packet resize after Retry,
first preferred-address probe padding, RTT metadata on loss-chain
acknowledgements, validated-path preservation when the path table is full, and
QPACK-blocked HTTP/3 stream handling, with their tests. The
`9efd389..09c914f` review covers upstream v4.12.1: bounded ACK-range merges in
the compact receive history (GHSA-q722-vjxp-8wwg), QUIC v2 transport-parameter
version information, Retry-token Initial-packet resize, preferred-address
first-probe MTU validation padding, anti-amplification enforcement for queued
path probes and PATH_RESPONSE padding (GHSA-hgqg-pxfp-29g6), expired candidate
path reclamation and stale path-slot validation state (GHSA-453c-qxm5-97cv),
RETIRE_CONNECTION_ID rejection in 0-RTT packets, encrypted-packet write and
retry frame preservation, STOP_SENDING reset ordering when a queued FIN is
elided, connection receive-credit return after read discard, and ATTQ
rescheduling suppression during connection destruction, with regression tests.
These reviews change no workflow, submodule gitlink, license, checked-in
binary, process-execution, TLS, or production build-script surface, and no
source file leaves or joins the Zig source list. The only build-system edit is
one `tests/CMakeLists.txt` registration for the new ATTQ regression test, which
the Zig build does not read; source list changes join only when `uwz/main`
advances.

The reviewed lsquic `master` mirror advances from 4.12.1 to 4.13.0 at
`76b653025b6789f51cea724cd373480ecb5cea94`. The six commits in
`09c914f..76b6530` correct the QUIC v2 Retry packet type, remove draft ID-27
(including its TLS context and transport parameters), bound HTTP/3 control
varints to the frame payload, preserve ECN reductions in BBRv3's saved window,
start CUBIC epochs at the current window, and release 4.13.0. Review covered
enum changes and engine cleanup on context generation failure.

The library build list, GitHub workflows, submodules, binaries, licenses and
platform backends are unchanged. Windows examples add bcrypt. AppVeyor builds
only ssl and crypto from BoringSSL, propagates failures and fetches getopt-win32
from a pinned vcpkg commit without a separate archive digest. The inherited
`docs/draft-ietf-ccwg-bbr-06.txt` matches its recorded SHA-256 only after
excluding the first copyright line. The mirror update alone left the Zig build,
integration pin and patch ledger unchanged. The subsequent integration merge
`fa05c7606725b2acac3269f78fd0fc212747c70d` refreshed the generated
version table without draft 27. The Zig source list replaces
`lsquic_adaptive_cc.c` with `lsquic_bbr3.c`. The engine selects
`LSQUIC_CC_BBR` (BBRv1) with pacing and retains the default BBRv3 loss mode.

The reviewed lsquic `master` mirror advances to
`9bb324434ca2a1c3d48501ee9549404b2dfbcf37`. The single commit in
`76b6530..9bb3244` handles overlapping CRYPTO frames in IETF mini connections:
it selects a stashed frame when its range contains the TLS read offset instead
of requiring an exact offset match, sets the frame read offset to the unread
suffix before delivery, and drops fully consumed stashed frames and their packet
references after a short read. RFC 9000 permits retransmitted CRYPTO data to use
different frame boundaries, so the previous exact-offset requirement could
return `EWOULDBLOCK` and close the connection with `INTERNAL_ERROR`; the repair
addresses that remote-triggerable handshake abort. The commit also adds a
split-ClientHello regression covering short reads, gaps, stash accounting,
packet reference counts, and Initial/Handshake isolation, and exports
`lsquic_mini_crypto_stream_if` only when `NDEBUG` is absent for the test,
with no symbol removed.

The mirror sync changes no build script, workflow, submodule gitlink,
checked-in binary, license, platform backend, TLS provider or flags,
process-execution surface, or Zig source list. `lsquic_mini_conn_ietf.c` is
already listed in `builds/vendor/lsquic.zig`, and the new C test is outside the
Zig build. The commit centralizes stashed-frame release, its packet references,
and stash accounting in one helper and makes no allocation size, layout, or
ownership-transfer change. This is a mirror-only sync: the `uwz/main`
integration pin `8882961f65a9dfa06f187b54ad85a63ed57ae326`, its upstream base
`76b653025b6789f51cea724cd373480ecb5cea94`, the pin table, all four manifest
views, and the patch ledger are unchanged, and no downstream patch or ledger row
is added. The upstream commit touches none of the files changed by the
integration range, so merging it into `uwz/main` remains a separate upstream
integration sync rather than a hand-written backport.

Exact live equality is required at release and by the weekly
`Dependency Mirrors` workflow:

```sh
sh scripts/check_dependency_forks.sh --exact-mirrors
```

Both forms use `scripts/check_mirror_state.sh`. After a reviewed sync, update
the matching value in `scripts/dependency_mirrors.env` in the same change that
advances the fork mirror. Never update the record to match an unreviewed fork
head.

## Upstream relationship

Upstream repositories are fetch-only:

- Never push to `mitchellh/libxev`, `litespeedtech/lsquic`, or
  `uNetworking/h1spec`.
- Never open issues, pull requests, comments, or discussions there.
- Never submit a downstream patch upstream, even when it looks generally
  useful. The patch and its rationale stay in the fork ledger.
- Fetch upstream only to synchronize the read-only mirror and review
  compatible changes.

The maintained forks exist to keep downstream behavior reproducible. A private
or unrecorded fork is prohibited.

## Branch model

| Ref | Role | Mutation rules | Build or pin |
| --- | --- | --- | --- |
| Fork mirror branch | Exact read-only mirror of the upstream default branch. | Fast-forward only. No downstream commits, merges, or tags. Repairs use the documented mirror repair. | Never build or pin. |
| `uwz/zig-0.16` (libxev) | Downstream integration branch based on the newest upstream commit compatible with Zig 0.16.0. | Append-only from first push. Merge compatible upstream commits with `git merge --no-ff`; never force-push or rewrite history. | Pin a full 40-hex commit only. |
| `uwz/main` (lsquic, h1spec) | Downstream integration branch based on the newest upstream commit compatible with the project. | Append-only from first push. Merge compatible upstream commits with `git merge --no-ff`; never force-push or rewrite history. | Pin a full 40-hex commit only. |
| `uwz/zig-0.17` (libxev) | Downstream integration branch based on upstream Zig 0.17-compatible source. | Append-only from first push. Do not merge Zig 0.17-only commits into `uwz/zig-0.16`. | Pin a full 40-hex commit only. |

All mirror and integration branches require protection. Only maintainers may
push to a mirror branch; fork write access is limited to build/vendor
maintainers. A mirror blocks deletion and non-fast-forward updates except the
recorded maintainer repair; an integration branch requires review and blocks
force-push and deletion.

Optional annotated tags may mark tested integration commits for humans. Tags
are never authoritative in `build.zig.zon` or `.gitmodules`; the full commit is
what CI, releases, and benchmark provenance record.

## Pinning rules

### Zig package dependencies

- Pin only a full 40-hex commit in `build.zig.zon`. A branch, tag, short SHA,
  or local path is not valid.
- Update all four manifest views in the same change:
  `build.zig.zon`, `build.zig.zon.json`, `build.zig.zon.nix`, and
  `build.zig.zon.txt`. Regeneration with `sh scripts/update_zon_files.sh` is
  not proof because it can skip when zon2nix or nix is absent.
- Record the fork commit, upstream base commit, Zig package hash, Nix hash,
  license, and ledger IDs in the update or release notes.
- Rebuild from an empty Zig and vendor cache so a stale artifact cannot hide a
  dependency problem.
- Never edit a fetched package under `zig-pkg` or any global cache.

### h1spec submodule

- `.gitmodules` must use `https://github.com/farbenbuilds/h1spec`.
- The gitlink recorded in the parent tree must be a full 40-hex commit.
- The checked-out submodule HEAD must match the gitlink.
- No workflow may apply a local patch to the submodule.

## Mirror synchronization

Run these commands in a fork clone where `origin` is the maintained fork and
`upstream` is the read-only upstream. Replace the branch names for the target
dependency.

```sh
git fetch origin main
git fetch upstream main
git switch main
git merge --ff-only upstream/main
git push origin main
git fetch origin main
test "$(git rev-parse origin/main)" = "$(git rev-parse upstream/main)"
```

For lsquic, replace `main` with `master` on both sides. Synchronize the mirror
at least weekly, before every integration pin, and within 24 hours of an
upstream security advisory or release. Update `scripts/dependency_mirrors.env`
in the same reviewed change.

A failed fast-forward means the mirror is no longer exact. Repair is sanctioned
only as a recorded incident: after fresh fetches, run
`git push --force-with-lease origin upstream/main:main` (or
`upstream/master:master` for lsquic), record the incident, confirm the remote
equality again, and confirm branch protection is active. That is the sole
permitted force-push.

Every sync is a security review:

1. Prove the fork mirror and upstream default branch resolve to the same
   commit.
2. Review the mirror-to-integration range for every downstream patch and
   conflict resolution.
3. Review upstream changes to build scripts, workflows, submodules, checked-in
   binaries, licenses, networking, TLS, memory ownership, and platform
   backends.
4. Route the review through build/vendor and the owning domain specialist.
   Verification owns the test and benchmark gates.
5. Backport a compatible security fix even when upstream has moved to a newer
   toolchain or release. A security fix is not deferred because the mirror head
   is unbuildable here.

## Integration synchronization

After migration, start from a clean fork clone and choose the newest upstream
commit that still supports the project. Use a scratch branch and a pull
request; never push directly to an integration branch.

```sh
git fetch origin main
git fetch upstream main
git fetch origin uwz/main
test "$(git rev-parse origin/main)" = "$(git rev-parse upstream/main)"
git log --oneline origin/main..origin/uwz/main
git switch --create sync/main-YYYYMMDD origin/uwz/main
git merge --no-ff <compatible-upstream-commit>
```

Resolve conflicts in favor of the patch ledger invariants, rebuild and test,
then push the scratch branch, open a PR to `uwz/main`, merge after gates, and
fetch the resulting integration commit. For libxev on this release line, use
`uwz/zig-0.17` and choose only commits compatible with Zig 0.17.1.

Integration sync runs before every dependency-changing release and within
7 days of a compatible upstream fix that touches the event loop, QUIC/HTTP3,
HTTP/1.1, or the toolchain. If the fix needs a new downstream patch, add a
ledger row and a `uwz` commit; do not fold it into an unrelated merge.

## Patch ledger

The rows map each active ID to its published patch and follow-up commits
in the fork named by the prefix (XEV for libxev, LSQ for lsquic and H1S for
h1spec). Test references identify fork regressions or required downstream
checks. Historical counts apply only to the cited trees. Combined release
validation remains separate.

For libxev, the upstream base is the full `mitchellh/libxev` revision in
the pin table. A downstream reference identifies a change against that
base with no upstream patch. The two test observations in each XEV row
describe the regression and the corresponding check with the fix. See the
[3.1.0 libxev audit](security/evidence/3.1.0/2026-12-29/libxev.md) for
commands, source identities, hosted runs and remaining gaps.

| ID | Published commits | Area | Upstream reference | Invariant | Test evidence | Retirement criterion |
| --- | --- | --- | --- | --- | --- | --- |
| XEV-001 | `24fbdff47af2b0179ad176672a0c7233c4361835` | Windows IOCP accept | [mitchellh/libxev#252](https://github.com/mitchellh/libxev/issues/252) | `AcceptEx` transfers ownership of the connected socket. Clear `internal_accept_socket` on success and error so the next re-arm allocates a fresh socket. | Without the ownership transfer, the Windows accept rearm test returned WSAEINVAL 10022.<br>With the pin, `iocp-retire: rearm accepts a second peer` passes under Wine and in the [native 3.1.0 candidate](security/evidence/3.1.0/2026-12-29/README.md#native-platforms). Repeat on the release commit. | Upstream or fork base contains an equivalent fix. |
| XEV-002 | `fdb2db3c1ddc12848d6096e27ef161b13ae4a5c7` | Winsock error mapping | Base `451a2bc` (downstream) | Unmapped Winsock errors return a stable error instead of panicking. | Without the guard, `unexpectedWSAError(.WSAENOTSOCK)` panicked on 10038.<br>With the pin, the Wine probe returns `error.Unexpected` for 10038 and 10061. | Upstream error mapping covers every returned Winsock code. |
| XEV-003 | `a5625854d8829232ad9bccbbf82c3ed750d41329` | kqueue rearm state | [mitchellh/libxev#245](https://github.com/mitchellh/libxev/pull/245) | A completion reported by `submit()` and returning `.rearm` stays registered and active instead of becoming dead. | Without the state fix, `cancel after a rearm of a completion reported at submit` failed and 12/28 downstream starts logged invalid state.<br>With the fix, the macOS test passed and 0/29 starts logged it. | Upstream or fork base contains the equivalent rearm state fix. |
| XEV-004 | `dd47124390e621b7b46c6d1ad61e9fadd66d1e8d` | kqueue duplicate queueing | Base `451a2bc` (downstream, related issues #169 and #122) | A level-triggered readiness event for a completion already in the completion queue is skipped before `perform()`. | Without deduplication, `a still-readable completion is queued once across submits` observed one read instead of two.<br>With the fix, both reads arrive on macOS. | Upstream or fork base de-duplicates level-triggered events inside `submit()`. |
| XEV-005 | `c2ea6fd7cf6f165e82b43abce1d06656499d7086` | kqueue dispatch accounting | Base `451a2bc` (downstream, related to #169, #122, and #224) | A completion is performed and called back at most once per dispatch, pending deletes flush before `no_wait` returns, and `EV_ERROR`/non-kqueue rearm keep the active count balanced. | Without the guards, `nested submit does not requeue the current completion` panicked and the non-kqueue rearm closed one descriptor instead of two.<br>With the pin, FreeBSD passes both nested-submit cases, `EV_ERROR` and non-kqueue rearm. | Upstream or fork base contains equivalent dispatch and accounting guards. |
| XEV-006 | `e74e938af11bf139e3e40872cb1c1e7456180a0d`<br>`8efe17d5b77a7ab9afc76f5ac9da722d63e53718`<br>`41d2be8b7a67a6fb07c78d3c9fc6734d68d2ff94` | Timer carry | Base `451a2bc` (downstream) | Normalize absolute deadlines across seconds. | Without normalization, `timer_carries_second` found 5 instead of 6 seconds on epoll, io_uring and kqueue.<br>With the pin, Linux and macOS pass the carry and dispatch tests. | Base normalizes deadlines and covers cross-second dispatch. |
| XEV-007 | `d001949c21eec9c5e3f2124a3325b6b58bbd2040`<br>`f2594529eda9c185e6ee48688c0f6344adde98cb`<br>`bcdabb38c442ad59e1e3c0332ac74b3e8c774c8b`<br>`0c2bbc7ba95352b31df9bd09cc4a2f9a0026598e`<br>`23aa58645ef996727c5e8c8d0d34d3024c4f6edb`<br>`8ae09653e5dc3215b3527715f5780c5826fa6466`<br>`100c441e4ecff78e18baff40c77467a517a2fe23` | kqueue cancellation | Base `451a2bc` (downstream) | Committed I/O reports `TooLate` to cancel and delivers once even across nested submits. Successful cancellation prevents rearm. | Without the dispatch snapshot, `queued_cancel_preserves_io across nested submit` returned null instead of `TooLate` on FreeBSD.<br>With the fix, the nested case and `canceled_cannot_rearm` pass. | Base preserves result ownership and terminal cancellation under nested dispatch. |
| XEV-008 | `c668be018482678f4d8e4c64bd244d530f1a3062` | io_uring poll | Base `451a2bc` (downstream) | Report `Canceled` and disarm both completions once. | Without the poll mapping, `io_uring_poll_ecanceled_is_typed` and `io_uring_poll_cancel_pending_timerfd` returned `Unexpected`.<br>With the pin, both report `Canceled` and pass in Linux debug and safe. | Base covers typed poll cancellation and lifecycle. |
| XEV-009 | `b2b9304825fc8fe3c42a32d5308a554633bc8abf`<br>`e7f7e04132c0eee3579951958be266f8ea8f9cee`<br>`73eead62d81049d150c0b5b70709c79074fd8127` | Zig compatibility | [mitchellh/libxev#249](https://github.com/mitchellh/libxev/pull/249) and downstream migrations | Declare the 0.17.0 floor and preserve errno and job message values through 0.17.1 builtin migrations. | Without the migrations, the minimum was 0.16.0 and Zig 0.17.1 `fmt --check` rejected the io_uring and IOCP files.<br>With the pin, the manifest declares 0.17.0 and both files pass formatting and compile. | Base supports the compiler floor and both conversions. |
| XEV-010 | `c3d7ab69c53a1eb2443d06398285affe3b2af36e` | Fork CI | Base `451a2bc` (downstream) | Run the hosted matrix with Zig 0.17.1 and read-only permissions. | Without the matrix update, `hosted_matrix_uses_project_zig` rejected Zig 0.16.0.<br>With the pin, all 12 jobs pass with Zig 0.17.1 and read-only contents access. | Base provides equivalent native and cross coverage. |
| XEV-011 | `90cd510e081c94913f92654e93a625247625853f`<br>`147bb3a646ecbf073d8aef864e63b2fe0dbb6540` | kqueue TCP | Base `451a2bc` (downstream) | Distinguish reset from EOF and drain once. | Without the reset mapping, `kqueue_read_maps_peer_reset` and `kqueue_read_pending_peer_reset` returned `Unexpected` on FreeBSD.<br>With the mapping, reset and FIN tests pass at both timings. | Base preserves typed results at both timings. |
| XEV-012 | `d27641d01c7c77aeae7a9b97c6405925b8b87b2f`<br>`2bc09ff3773371a0ff0faedf001614637f649048` | kqueue UDP | Base `451a2bc` (downstream) | Decode a peer only after successful receive into a nonempty buffer. | Without the guards, `kqueue_udp_cancel_without_datagram` panicked and the readiness probe reported a stale peer.<br>With the fix, cancellation and readiness use the unspecified peer and `kqueue_udp_datagram_preserves_peer` retains the sender. | Base guards peer decoding in all three cases. |
| XEV-013 | `9efe6b9a474960b63a4389f0334b92303b690286` | kqueue IPv6 | Base `451a2bc` (downstream) | Reserve full peer storage on every receive. | Without full storage, `kqueue_udp_ipv6_datagram_preserves_peer` failed at byte 8 on FreeBSD.<br>With the fix, both buffer orders preserve `::1`, sender port and payload across rearm. | Base restores full address capacity on rearm. |
| XEV-014 | `e00e8508a2b54ba2fab9765a1121d45618b014b0`<br>`9465cb82c09f5343600a4b18375eff667de2e14d`<br>`03b3805df2dea71fe4b956368c392673872123e1` | IOCP UDP | Base `451a2bc` (downstream) | Skip failed peer decoding and retain complete senders across empty datagrams and rearm. | Without the peer guards, `iocp_udp_failed_receive_ignores_peer` and `iocp_udp_ipv6_datagrams` panicked under Wine.<br>With the fix, error, empty datagram and rearm probes pass. The raw x64 payload is 96 bytes. | Base covers failed receives, full peers and layout migration. |
| XEV-015 | `5dd32c39ba3484198c2f844dbee4b5aa794807a6` | IOCP no_wait | Base `451a2bc` (downstream) | Poll one nonblocking batch after local work unless idle or stopped. | Without polling, `iocp: no_wait` observed no callback for a preposted packet and left a null wake queued.<br>With the fix, both cases pass under Wine with bounded repost and idle/stop checks. | Base provides bounded progress with the same guards. |
| XEV-016 | `5d04f50b877dc8a6b4d3ab46d814351006651060`<br>`896792f7a7a7f4563735387a0727538a7775e120`<br>`e61d47c508285318d9b5b7cfc2cfdfbfbcc141e7` | IOCP ConnectEx | Base `451a2bc` (downstream) | Check port ownership before submission and retire submitted connects via their own packets. | Without port validation, `connect rejects a socket owned by another loop before submission` failed with `ConnectDeliveredToWrongLoop` under Wine.<br>With the pin, the Wine cross-port rejection, prebound, refusal, deadline and cancellation tests pass. | Base preserves port ownership and documents queued and submitted lifetimes. |
| XEV-017 | `4c1ebbca556610f9fc6d3e5a38d2797d257ab2b3`<br>`52333bf3f37125ec680402e5571e10593e6304a0`<br>`0125b0510c3c15a8b5b4383249ad59f398cf8c29` | IOCP cancellation | Base `451a2bc` (downstream) | Map only ERROR_NOT_FOUND to `NotFound` and preserve the original result. | Without typed cancellation misses, `iocp: completed` send and accept cases returned `Unexpected` for 1168.<br>With the fix, Wine tests preserve the completed result, report `NotFound` and close the accepted test socket on failure. | Base covers both races, real errors and accepted socket cleanup. |
| XEV-018 | `afc5a65ba1e3076428cf8e1ad37069ad0b9f67e3` | kqueue process | Base `451a2bc` (downstream) | On missed registration reap only the watched child without blocking. | Without recovery, `process wait registration race` failed for exits 0, 42 and signal on FreeBSD.<br>With the fix, these cases pass in debug and safe with running and unrelated child controls. | Base handles missed registration with the same ownership checks. |
| LSQ-001 | `85bd081c9103c077a7cc98271d09334d0f1043d4` | QPACK header errors | None (downstream QPACK policy) | Positive header-callback results and ambiguous content lengths reset only the request stream with `H3_MESSAGE_ERROR`; resource shortages use `H3_REQUEST_REJECTED`. | `scripts/http3_compliance/run.sh` `oversized_qpack` and sibling request case. | Upstream lsquic provides equivalent stream-scoped handling. |
| LSQ-002 | `8764b70e173a57292b87b04cf7fadd099d415781` | Generated version table | None (generated by `gen-verstrs.pl`) | The pinned tree contains `lsquic_versions_to_string.c`, so the build runs no Perl and carries no overlay. | `zig build lib` compiles the pinned tree. | Upstream ships the generated file or the build can generate it without Perl. |
| LSQ-023 | `e2373c49d62007ec59bf6fbe453279da1b1fc308` | HPACK gitlink | Downstream alignment | Match the hardened HPACK revision used by Zig. | Compare both compression gitlinks with the manifest. | Base carries that revision or a reviewed successor. |
| LSQ-029 | `5666a30a4877c992c3597c8f4e45cab7fb45163b` | QPACK storage | 4.13.0 base above | Keep physical storage at zero logical capacity. | test_final_headers_wait_for_encoder | Upstream supports zero capacity with valid storage. |
| LSQ-030 | `80ccf84c4eef3848dcd2d999a07bbf728cb8d72f` | Transport parameters | 4.13.0 base above | Scan zero bytes at any alignment. | test_trapa offset and tail cases | Upstream zero detection tolerates unaligned input. |
| LSQ-031 | `873a7d94fff97e5f197ee604678a716f8d3be676` | xxHash | 4.13.0 base above | Copy unaligned words before hashing. | test_lsquic_hash at both widths | Upstream accepts arbitrary alignment without typed loads. |
| LSQ-032 | `5a09b04f226619816bc22803f62cd61ebd0b2573` | Empty FIN | 4.13.0 base above | Provide a valid read base for FIN-only frames. | Blocked trailer late FIN with both input implementations | Upstream avoids null pointer arithmetic on FIN. |
| LSQ-033 | `e481b2277d1ef1518cd247a34b0ad5f5aa817326` | HTTP/3 isolation | 4.13.0 base above | Reject only the request, preserve siblings and release headers once. Fatal errors still abort. | 22 framing groups including LSQ-001 rejection | Upstream tests equivalent error scopes and ownership. |
| H1S-001 | `999ba9e8f318b1c0ebbff1278b98bc5833f1af18` | Deno connection cleanup | None (downstream test runner) | Each test connection is unreferenced when opened and closed when its test completes, so the runner exits without leaking sockets. | h1spec compliance job exits cleanly. | Upstream h1spec closes and unrefs completed connections itself. |
| H1S-002 | `6a1b6b42cfb9156a3b5a84cde4d8d2dcfecfa7da`<br>`931ca0727d25583010deec38e3b2f3aaf3083c79` | Deno failure cleanup | None (downstream) | Unref and attempt close once on all exits, clear timers and log plain PASS or FAIL. | h1spec_write_failure_closes_once and response label check | Upstream covers success, timeout and rejection without hangs and uses plain labels. |

### Compatibility checks for raw libxev users

Rebuild raw kqueue and IOCP UDP consumers. Use `addr.any` for the generic
peer address. On x86_64-windows-gnu the nested IOCP `recvfrom` payload grows
from 88 to 96 bytes. Review fixed-size copies. The enclosing operation and
completion sizes, UDP callback API and opaque C completion storage are unchanged.

Review exhaustive error switches for kqueue `TooLate` and
`ConnectionResetByPeer`, io_uring poll `Canceled`, and Windows
`ConnectionRefused`, `TimedOut` and `NotFound`. Use the exported Windows
cancel error sets including timer and dynamic aliases. A cancellation miss
leaves the target callback responsible for its result. Use a fresh socket
per Windows connect and keep it on the owning loop. Drain both callbacks
after canceling a submitted connect. A queued connect suppressed before
submission has only a cancellation callback.

### lsquic security backports for 2.5.0

The 2.5.0 pin retained the 4.10.2 base, LSQ-001 and LSQ-002. The reviewed
mirror at the time of these backports was upstream 4.12.1, commit
`09c914f499f7e926ae06276e3b0785cc4bb5a37c`. The protected mirror must match
the current record and the protected integration branch must contain the pin for the
online release gate. [Upstream release](https://github.com/litespeedtech/lsquic/releases/tag/v4.12.1)

| ID | Integration commit | Invariant |
| --- | --- | --- |
| LSQ-023 | `e2373c49d62007ec59bf6fbe453279da1b1fc308` | Align the HPACK gitlink with the hardened package already used by the build. |
| LSQ-024 | `b4727e2cac4d68e4c45a72717ef66058044fc1c7` | Pause reads for pending QPACK header blocks and keep terminal decoder errors terminal. |
| LSQ-025 | `8bf2a264e86f9709e74dff58ec069b0b062ad718` | Keep compact receive history within its fixed capacity. |
| LSQ-026 | `930d43596b4d85d04307ad7fc8032cee6463cd84` | Keep callback scheduling quiescent during connection destruction. |
| LSQ-027 | `f34bc4b382dd595c96d2cea74fd7516f08194103` | Preserve validated paths when provisional slots are full. |
| LSQ-028 | `e09014948172e96666c9f7a450bfcdfde834d7bb` | Bound queued path probes, release expired path ownership, and invalidate ciphertext when a packet changes. |

Each commit records its upstream source, direct verification and retirement
criterion. The regular native and pinned HTTP/3 gates exercise the integrated
package. The 4.13.0 integration retains
LSQ-001, LSQ-002 and LSQ-023. Upstream implementations supersede LSQ-024
through LSQ-028. Those commits remain in history.

Patch commits use this format:

```text
uwz(<area>): <imperative summary>

Ledger: <ID>
Upstream: <issue or pull request URL, or "None (reason)">
Invariant: <behavior the patch guarantees>
Test evidence: <command or test that fails without the patch>
Retirement criterion: <condition that makes the patch unnecessary>
```

One commit carries one patch. Do not mix formatting, dependency refreshes, or
unrelated upstream merges into a `uwz` commit. A generated build input that is
not a patch gets its own ledger row and commit.

### Historical local proposals, 2026-11-17

These experimental checkpoints remain separate from the published ledger.
The published XEV-008 uses a different commit. LSQ-029 and LSQ-033 replace
the LSQ-004 and LSQ-006 proposals respectively. No build or CI step applies
these archives. Inclusion here does not activate WebTransport.

| Proposed ID | Fork | Local commit | Invariant and evidence | Retirement criterion |
| --- | --- | --- | --- | --- |
| XEV-008 | libxev | `5b2cde22c4ab8e472b4d810a2f7225ff95cd61d5` | Canceled io_uring polls report typed `Canceled`; native Debug/ReleaseSafe and both downstream Linux backends pass | Base contains equivalent mapping and lifecycle regression |
| LSQ-003 | lsquic | `f2c1329fd116fa7f6d40d142aeb55359c4ad8501` | ACK callback types match exactly; strict real TLS sanitizer regression passes | Base provides equivalent typed callbacks |
| LSQ-004 | lsquic | `f7bfd697c967f550bf59fc6a720f48a15d3191d7` | Physical QPACK storage remains valid at logical capacity zero; strict HTTP/3 sanitizer regression passes | Base handles zero capacity without zero-length VLAs |
| LSQ-005 | lsquic | `5accc8aea1d4a0fb2e02530686ab1ab42527f98f` | Immediate engine destruction reclaims retired crypto exactly once; unchanged TLS-only LSan probe passes | Base reclaims service-only retired crypto |
| LSQ-006 | lsquic | `1aaac18c467e8b19a481dc6ef96db2b798e76edc` | Framing tests enforce LSQ-001 stream errors, sibling isolation and header ownership; all 83 existing Linux cases pass | Base tests equivalent maintained error policy |
| LSQ-007 | lsquic | `0f7382b17b38d7fb0496a0b75b3c66ace79e49e8` | Synchronous uni creation preserves credit and lifetime; eight real-engine groups pass three modes | Base provides equivalent creation and lifetime semantics |
| LSQ-008 | lsquic | `3e6c31890cb7c48d933b5114136324c5113fb0a8` | Historical reliable-reset implementation checkpoint; runtime validation was incomplete and receive advertisement remained disabled | Base provides equivalent reliable reset; final follow-through is LSQ-010 |
| LSQ-009 | lsquic | `c434c4ae3a2ad9f584d2c17536f800623ef36df6` | Historical negotiated-reset checkpoint; independent interoperability passed, but legacy linking/lifetime assertions and ACK batching remained unresolved | Base provides equivalent negotiated runtime and lifetime behavior; LSQ-010 resolves this checkpoint |
| LSQ-010 | lsquic | `3640992bb231d3f0f2647e03fda6a2776fcc23ca` | Reliable-reset prefix/final-credit ownership, obsolete ACKs, eight-stream ACK scans and deferred cleanup; 83 native Debug cases and ten ReleaseSafe regressions pass | Base preserves equivalent reset ownership and ACK accounting |
| LSQ-011 | lsquic | `74b8a8e1213b73b3c86f3b43c9b6437f30f0d908` | Default-off bounded draft-16 SETTINGS generation; actual encrypted records pass three modes, while peer publication remained a following slice | Base provides equivalent opt-in settings generation |
| LSQ-012 | lsquic | `8b0ef12414cdcf7b8c20e0b9f4fceb321358c2d0` | Immutable peer SETTINGS and quiescent notification after live handshake; fragmented/invalid delivery and lifecycle checks pass three modes | Base provides equivalent immutable peer publication |
| LSQ-013 | lsquic | `9f0088c58fe67cccf1871dc172c90c2ec6f97944` | WT client uni admission/advertisement and initiator-specific bidi credit agree; encrypted uni and four bidi-half checks pass three modes | Base provides equivalent directional stream-credit policy |
| LSQ-014 | lsquic | `a1947ce3a4ceeb98413e53014cc87f72b6d89869` | Historical child-stream checkpoint; 41 focused Debug scenarios passed, but delayed SETTINGS still exposed reset before typed publication | Base provides equivalent child association; LSQ-015 and LSQ-016 resolve this checkpoint |
| LSQ-015 | lsquic | `202ed8b9e92929d1ec62ffe2e5034d1a00fda355` | Reset/STOP wait for typed publication, final size precedes suffix discard and rejected negotiation drains; 51 scenarios pass three modes, with placement findings still open | Base provides equivalent publication/reset ordering; LSQ-016 resolves placement findings |
| LSQ-016 | lsquic | `2e229b3e0a9bb293c4d7f74f7532e09213b8cb5c` | Forbidden child placement is rejected and existing children survive GOAWAY; 65 scenarios, 83 native cases and foreign-library compilation pass | Base provides equivalent placement and GOAWAY isolation |
| LSQ-017 | lsquic | `530e9e505eb04a0a4095b290f7eb052504ace94e` | Full-width explicit receive-half cancellation preserves transmit state and immutable peer errors; wire/logger and terminal-lifetime regressions pass | Base provides equivalent coded receive cancellation and full-width event metadata |
| LSQ-018 | lsquic | `005ab244169f269689e511d6b77dd2187e318df1` | Opt-in WT uni closure replenishes peer count credit despite persistent critical streams; real App/TLS credit recovery passes three modes | Base provides equivalent deadlock-free uni credit replenishment |
| LSQ-019 | lsquic | `c8cf3fbc201a5d6f6acb6ae45af476cfcd5d7840` | Quiescent receive high-water observations precede delivery/close, including NULL contexts and reset gaps; eight observer groups and 83 native cases pass | Base provides equivalent monotonic receive observation and rejected-association cleanup |
| LSQ-020 | lsquic | `d1104a9fab040af659295a95fb448c971a7bc6de` | Receive snapshots distinguish published NULL-context children without changing layout or scheduling; eight observer groups pass three modes | Base exposes equivalent typed-publication state in receive snapshots |
| LSQ-021 | lsquic | `8aca43c50bfa6995c3d007a8e75ad5145b5a2db8` | Adapt upstream `acd2bb73` QPACK terminal/blocking guards and guard the candidate-only reliable-reset header path; genuine prefix/context REDs turn GREEN, with exact ownership and a healthy sibling | Base provides equivalent terminal QPACK handling in ordinary and reliable-reset reads |
| LSQ-022 | lsquic | `ed8f8f7642fbf4fc9399a0a6bb8f90b281e1f300` | Upstream `c638b570` address selection never replaces validated paths when no unvalidated slot exists; real-layout IPv4/IPv6 and connection-mode regressions preserve full path snapshots | Base provides equivalent validated-path preservation and regression coverage |

The lsquic [review evidence record](../benchmarks/results/lsquic_uni_prerequisite_v1/2026_11_11/README.md)
also records the baseline failures, independent reviews, source identities and
cross-compilation limits. Raw evidence archives are not committed; the record
states that clean-clone replay is unavailable. These rows identify the original experimental
commits; intermediate failing checkpoints are historical, not independent
passing candidates. LSQ-019 replaces the provisional identifier
`LSQ-WT-RECEIVE-20261117`, and LSQ-020 records
`LSQ-WT-PUBLISHED-20261117` from the original message.

The [publication-preparation record](../benchmarks/results/dependency_publication_v2_3/2026_11_17/README.md)
documents the original/publication histories, unchanged XEV-008 history,
deterministic metadata conversion and exact per-commit source identities. Its
raw archive is not committed.
It preserves LSQ-003 through LSQ-007 byte-for-byte and maps the following
thirteen commits to separate equivalents containing all required ledger
fields. No published history is rewritten. The final converted source tree
matches the independent-client candidate; this does not resolve newer upstream
fixes, fork permissions, mirror equality or the remaining merge gates.

The following [compatible-fix artifact](../benchmarks/results/lsquic_compatible_fixes_v1/2026_11_17/README.md)
adds LSQ-021 and LSQ-022 without changing the original eighteen mappings.
Their separate publication equivalents append to the prepared history at
`3d775d801ccf7c9f04e0cc6d33952d81c66dae1f`, with the same source tree
`26b4ecc1d026c2aa21a852c20a3f6d9e0ea7cbeb` as original `ed8f8f7`.
All 85 native Debug cases, fifteen retained three-mode cohort runs and all
27 public-client cases pass on that source; independent source and runtime
reviews are clear. The original small incremental bundles reconstructed both
complete histories from the exact earlier artifact; those archives are not
committed, so clean-clone replay is unavailable. The newer upstream fixes are
thus covered in this local candidate; maintained-fork synchronization, review,
publication and production activation still require their own evidence.

For any remaining proposal, an authorized maintainer must import it into a
fork scratch branch, review it with a PR assignee and existing repository label, verify branch
protections, and merge into the append-only integration branch. Then fetch the
published integration commit, resolve fresh package hashes, update and compare
all four manifest views, and run the required empty-cache and downstream gates.
These local commit IDs are never substitutes for that integration process.

## Security and provenance review

Each mirror sync and integration merge is a supply-chain review:

- Confirm the mirror equality and inspect the exact commit range being merged.
- Inspect build scripts, workflows, submodules, binaries, license changes, and
  any change to networking, TLS, memory ownership, or platform backends.
- Require build/vendor and the owning domain specialist review for dependency
  changes. Verification confirms the gates and records the commands.
- Prefer a smaller reviewed range over a large periodic merge. Backport a
  compatible security fix even when newer upstream commits require a different
  toolchain or release.
- Record the review in the pull request: mirror range, integration range,
  findings, tests, and the resulting pin.
- Retain an archive or local bare mirror of every pinned integration commit,
  and prefer signed commits or annotated tags. These are evidence, not pin
  authority.

## CI and release provenance

- `scripts/check_libxev_fork.sh` verifies the libxev full commit, all four
  dependency views, the published ledger and both sides of each regression
  record. Online it verifies integration ancestry, the common upstream base
  and the commit-to-ID mapping against the full fork history. The mirror
  checks use the reviewed record and require live equality in exact mode.
  Run `sh scripts/test_libxev_fork.sh` to exercise the offline rejection cases.
- `scripts/check_lsquic_fork.sh` checks the full lsquic revision, the four
  dependency views and the absence of local patch and overlay references
  in the package and vendor build. Online it checks commit reachability,
  `uwz/main` ancestry and the mirror record.
- `scripts/check_h1spec_fork.sh` verifies the fork URL, full gitlink, checked-out
  submodule, integration-branch ancestry, mirror equality, and absence of a
  local patch in the compliance workflow.
- `scripts/check_dependency_forks.sh` runs all three checks in lint and release
  gates. `--exact-mirrors` also requires the live upstream branch to match the
  reviewed record; the release workflow and the weekly `Dependency Mirrors`
  workflow use that form.
- Before release, resolve each pinned commit from a second machine and against
  the retained archive or local bare mirror. Release and benchmark provenance
  record the fork commits and their upstream bases; tags are never
  authoritative.
- For 2.5.5, [run 49087130555](https://github.com/farbenbuilds/uWebZockets/actions/runs/49087130555)
  at `b08e5255232220df2b98a825a4298b6c145427a3` confirmed equality with
  upstream for all three fork mirrors. On a fresh hosted Linux runner,
  the archive job matched the retained trees for libxev, lsquic, h1spec,
  Tachyon, ls-qpack and ls-hpack. The commit/tree manifest SHA-256
  was `45973626af2db1172f1722470facf2ad8849935bbfa61dab150da2f62720139c`.
  The job verified all nine Zig package keys and Nix source hashes from
  fresh fetches and built the Nix Zig package bundle.
- The native Windows runtime job remains the gate for XEV-001 and XEV-002. The
  HTTP/3 compliance job remains the gate for LSQ-001 and the WebTransport work
  accepted by ADR 0001. The macOS arm64 and FreeBSD kqueue jobs run XEV-003
  through XEV-005; the 2.1.6 release recorded 65/65 macOS tests in Debug and
  ReleaseSafe on the exact XEV-005 tree.

## Migration record

### libxev (completed in 2.1.0)

- `uwz/zig-0.16` created at upstream `9ce8e8e6...` with XEV-001 and XEV-002.
- `build.zig.zon` pins `cbf01bc432a84cd91a99c1cb1031b46416d044c7`.
- The former overlay, audit patch, and overlay build step are deleted.
- `scripts/check_libxev_fork.sh` is the provenance gate.

### libxev kqueue hardening (completed in 2.1.6)

- `farbenbuilds/libxev` PR #1 merged with a merge commit at
  `c49f6dfb83038c146232472c063e4b2681d098d8`, based on
  `cbf01bc432a84cd91a99c1cb1031b46416d044c7`.
- XEV-003 and XEV-004 preserve a submit-reported rearm completion and deduplicate
  level-triggered completion queueing.
- XEV-005 guards nested submits in both dispatch loops, flushes pending
  `EV_DELETE` changes from `no_wait`, and balances `EV_ERROR`/non-kqueue rearm
  active counts.
- The exact XEV-005 tree passed 65/65 macOS arm64 kqueue tests in Debug and
  ReleaseSafe, 142/146 Linux tests (4 skipped), and the downstream suite at
  647/647 on Linux.
- `build.zig.zon` and all four dependency views pin
  `c49f6dfb83038c146232472c063e4b2681d098d8`.

### libxev Zig 0.17 migration (2.5.0)

- The 2.5.0 pin `b2b9304825fc8fe3c42a32d5308a554633bc8abf` was the tip of
  the protected `farbenbuilds/libxev` branch `uwz/zig-0.17` at release.
  It started at the reviewed mirror commit
  `451a2bc03644c2b70fb28a808313d12989bfa8e3`. It carries XEV-001 through
  XEV-005 and adds the compiler floor XEV-009.
- The read-only mirror `farbenbuilds/libxev` `main` is restored to
  `451a2bc03644c2b70fb28a808313d12989bfa8e3`, which equals the
  `mitchellh/libxev` default branch.
  `scripts/dependency_mirrors.env` records that reviewed commit, and
  `scripts/check_libxev_fork.sh` verifies mirror equality and
  integration-branch ancestry online.
- Its Zig package hash is
  `libxev-0.0.0-86vtc6VOFABwZi_Ea4unIF6d1y6aFMKSFhRWq1WoaHwW` and its Nix
  source hash is `sha256-m0X69FfQKd69qo9WH488TG1icCR9G0K8JRCdCpCWC/4=`.
  The license is MIT.
- The candidate passed 142 Linux fork tests in each of `debug` and `safe`, with
  four skips in each run. The Windows, macOS, and FreeBSD test binaries
  cross-compiled. Their native runtime gates remain independent.
- The release toolchain is Zig 0.17.1. The XEV-009 manifest floor of Zig 0.17.0
  is satisfied by it, so the dependency manifest is unchanged.

### lsquic and h1spec (implemented for 2.2.0)

- `farbenbuilds/lsquic` `uwz/main` created at upstream v4.10.2
  `a9616720...` with LSQ-001 and LSQ-002; `build.zig.zon` pins
  `85bd081c9103c077a7cc98271d09334d0f1043d4`.
- `farbenbuilds/h1spec` `uwz/main` created at upstream `f0a5650a...` with
  H1S-001; `.gitmodules` and the gitlink pin
  `999ba9e8f318b1c0ebbff1278b98bc5833f1af18`.
- `patches/` and `vendor/lsquic_overlay` are deleted. `builds/vendor/lsquic.zig`
  imports the fork tree directly, and the h1spec workflow no longer applies a
  patch.
- ADR 0001 is accepted for implementation after 2.2.0. The live WebTransport path
  remains capability-gated until the compliance work lands.

## Rollback

- If a fork is unreachable or a pin fails, revert the dependency migration
  commit set. If a revert is not possible, restore the last known-good
  upstream pin, the former overlay/patch from the pre-migration commit or a
  retained archive, and the matching build and CI wiring. Update all dependency
  views and notices in the same change.
- After a release pins a fork, publish a new patch release rather than rewriting
  the pinned commit.
- If a `uwz` patch proves wrong, add a revert commit with the same ledger ID and
  a retirement note. Integration branches are append-only from first push.

## Prohibited actions

- Editing `zig-pkg`, a global package cache, or a fetched dependency in place.
- Pinning a branch, tag, short SHA, or local path for a maintained dependency.
- Building or pinning a fork mirror branch.
- Adding downstream commits to a mirror or rewriting it outside the documented
  repair.
- Carrying a private, undocumented fork or an unledgered patch.
- Pushing, opening issues or pull requests, commenting, or submitting patches
  to `mitchellh/libxev`, `litespeedtech/lsquic`, or `uNetworking/h1spec`.
- Force-pushing a mirror except the documented repair, or force-pushing or
  rewriting any `uwz/*` commit.
- Disabling branch protection, or bypassing provenance checks outside the
  documented mirror repair.
- Reintroducing `patches/`, `vendor/lsquic_overlay`, or a CI `patch` step for a
  maintained dependency.
- Weakening the fork provenance, Windows runtime, HTTP/3, or release gates to
  make a pin pass.

## References

- [ADR 0005](adr/0005-libxev-fork.md): libxev fork adoption.
- [ADR 0006](adr/0006-dependency-forks.md): lsquic and h1spec fork adoption.
- [ADR 0001](adr/0001-http3-datagram-and-webtransport.md): HTTP/3 datagrams
  and WebTransport activation.
- [CONTRIBUTE.md](../CONTRIBUTE.md): dependency-update workflow.
- [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md): licenses and
  downstream modifications.
- `build.zig.zon`, `.gitmodules`, `scripts/check_dependency_forks.sh`,
  `scripts/check_libxev_fork.sh`, `scripts/check_lsquic_fork.sh`, and
  `scripts/check_h1spec_fork.sh`.
