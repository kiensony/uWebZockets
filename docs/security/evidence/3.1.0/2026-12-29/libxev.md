# libxev pin and regression audit

2026-12-29 UTC, V3.1-1, supporting SB-04, SB-06 and SB-07.
Codex (build/vendor) checked the 3.1.0 working tree based on
`299b31cc632d008fa93ab09edb0c325cc78e281f`. Only the ledger and its
verification changed for this dependency. The fork and dependency inputs
are unchanged. Independent review and downstream platform gates remain
separate.

## Source identity

| Input | Verified value |
| --- | --- |
| Integration ref | [farbenbuilds/libxev](https://github.com/farbenbuilds/libxev/tree/uwz/zig-0.17) `uwz/zig-0.17` |
| Live fork tip and retained bare archive tip | `a8090ddf385af40c05c1d24c202646eaeed23ec8` |
| Git tree | `2d35a03d0e892468dcfd5bd3b8ed0016a49f762b` |
| Live fork `main`, upstream `mitchellh/libxev` `main` and merge base | `451a2bc03644c2b70fb28a808313d12989bfa8e3` |
| Zig package | `libxev-0.0.0-86vtc4xnFQBJRXrobncsVSvXd3lPil3HKqXrFoI-J5Qa` |
| Nix source NAR | `sha256-taFF4AJarS1o+hRLgSNIXe19NSHL6Eqfd8uQTaJ9yyU=` |
| License | MIT |

The [current toolchain decision](../../../../adr/0015-zig-0-17-toolchain.md)
and [fork policy](../../../../dependency_forks.md) select the 0.17 integration
branch. The earlier 0.16 branch is historical. The zon manifest contains the
full Git URL, revision and package key. JSON and Nix use that key and agree
on the URL, revision and NAR hash. The text list carries only the URL and
revision. A clean Git export independently reproduced both hashes.

All 36 non-merge commits in the base-to-pin range have a matching ID and
full commit in the [published ledger](../../../../dependency_forks.md#patch-ledger).
All have upstream, invariant, test and retirement fields. The eight merges
add no independent patch. The only conflict resolution shown by
`git log --remerge-diff`, in `587e3641c719283d7dcaaf5a8b05937e7769cace`,
preserves both timer and cancellation tests. XEV-008 is
`c668be018482678f4d8e4c64bd244d530f1a3062`. The historical proposal
`5b2cde22c4ab8e472b4d810a2f7225ff95cd61d5` supplies no active evidence.

Both live branches returned `protected: true`. The detailed protection
endpoints returned HTTP 404, so required approvals and deletion and
force-push restrictions could not be independently confirmed. No remote
state changed.

## Verification

Use a disposable copy of the retained bare archive at `$archive` so Git
can recreate merge trees without writing to the original. The online gate fetches the
fork history and compares every non-merge commit and its ledger ID. The
offline test first failed because deleting the active XEV-008 row still
passed. It now rejects that deletion, substitution of the proposal,
missing or duplicate data, invalid hashes and branch drift.

```sh
sh scripts/test_libxev_fork.sh
sh scripts/check_libxev_fork.sh --exact-mirrors
git ls-remote --symref https://github.com/farbenbuilds/libxev HEAD refs/heads/main refs/heads/uwz/zig-0.17
git ls-remote --symref https://github.com/mitchellh/libxev HEAD refs/heads/main
pin=a8090ddf385af40c05c1d24c202646eaeed23ec8
base=451a2bc03644c2b70fb28a808313d12989bfa8e3
git -C "$archive" fsck --full --strict
git -C "$archive" merge-base --is-ancestor "$pin" refs/heads/uwz/zig-0.17
git -C "$archive" rev-parse "$pin^{tree}"
git -C "$archive" log --merges --remerge-diff --stat "$base..$pin"
git -C "$archive" log --no-merges --format='%H%n%B' "$base..$pin"
source_dir=$(mktemp -d)
git -C "$archive" archive "$pin" | tar -x -C "$source_dir"
nix --extra-experimental-features nix-command hash path "$source_dir"
zig fetch "$source_dir"
(cd "$source_dir" && zig build test -j3 -Doptimize=debug --summary all)
(cd "$source_dir" && zig build test -j3 -Doptimize=safe --summary all)
```

Linux x86_64 7.0.0-48-generic, Zig 0.17.1, compiler SHA-256
`58959f01285c05a74276f09327b551d42ed6006bf325a78dc661a024e314987b`.
The Nix command ran offline with the clean tree mounted read-only in
`nixos/nix@sha256:29fc5fe207f159ceb0143c25c19c774062fee02ce5eda118f3067547b3054894`.
Local debug and safe each passed 148/152 with four skips. Adding
`-Dtest-filter=timer_carries_second` passed 29/29 in each mode and
`-Dtest-filter=io_uring_poll_` passed 27/27. Filtered totals include
Zig declaration tests.

The [fork workflow](https://github.com/farbenbuilds/libxev/actions/runs/49085462253)
on the exact pin completed 12/12 jobs on 2026-12-13. The following counts
come from its native job logs. Seven additional jobs cross-compiled the
library.

| Fork host | Debug | Safe | Skips per run |
| --- | ---: | ---: | ---: |
| [Linux](https://github.com/farbenbuilds/libxev/actions/runs/49085462253/job/150989764525) | 148/152 | 148/152 | 4 |
| [macOS arm64](https://github.com/farbenbuilds/libxev/actions/runs/49085462253/job/150989764683) | 88/88 | 88/88 | 0 |
| [macOS Intel](https://github.com/farbenbuilds/libxev/actions/runs/49085462253/job/150989764729) | 88/88 | 88/88 | 0 |
| [Windows 2025](https://github.com/farbenbuilds/libxev/actions/runs/49085462253/job/150989764722) | 67/77 | 67/77 | 10 |
| [FreeBSD 15.1](https://github.com/farbenbuilds/libxev/actions/runs/49085462253/job/150989764775) | 73/88 | 73/88 | 15 |

## Regression replay

`work=$(sh docs/security/evidence/3.1.0/2026-12-29/libxev_replay.sh "$archive")`
[builds the probes](libxev_replay.sh) on Linux x86_64 with Zig 0.17.1.
The replay script SHA-256 is
`64653f98a655e8ddfd3cb32151652b7c501eff0154e2963de9c1a9c591155a1b`.
Run each executable from the matching platform directory under `$work`
with a 30-second limit. Earlier trees often lack the regression tests.
The script compiles test bodies from the pin as standalone probes against
unmodified old sources, adapting private access and the old UDP address
type. It only writes temporary files. Test failures and panics in the
earlier binaries are the expected observations. Check the named failure
as well as the exit status. The final column records the pinned result.

| Ledger | Earlier executable and observed result | Pinned executable and result |
| --- | --- | --- |
| XEV-001 | [Historical Windows rearm](https://github.com/farbenbuilds/libxev/commit/24fbdff47af2b0179ad176672a0c7233c4361835) returned WSAEINVAL 10022. The parent is the mirror, so only its source was inspected. | The pin clears ownership at all three exits. The downstream [rearm regression](../../../../../tests/core-test/iocp_tests.zig) passed under Wine. |
| XEV-002 | Windows `without.exe` panicked on invalid enum value 10038. | `with.exe` returned `error.Unexpected` for 10038 and 10061 and exited zero. |
| XEV-003, XEV-004 | FreeBSD `rearm` failed the active-state assertion and `queue` saw one of two reads. | `after` passed 39/43 including all six XEV-003 through XEV-005 cases. Four unrelated tests skipped. |
| XEV-005 | FreeBSD `dispatch` panicked on a null result. `reclose` saw only one close. The `account` control passed before and after. | `after` passed both nested submits, the non-kqueue rearm and the error control. |
| XEV-006, XEV-008 | Linux `timer-before` computed second 5 instead of 6 twice. `poll-before` returned `Unexpected` for errno 125. | `timer-after` passed 2/2 and `poll-after` passed 27/27 including the pending timerfd cancellation. |
| XEV-007 | FreeBSD `cancel` failed four cases. `nested` returned null instead of `TooLate`. | FreeBSD `pin` passed 32/32 including the cancellation cases and the FreeBSD checks below. |
| XEV-011 | FreeBSD `tcp` returned `Unexpected` on both reset timings. FIN controls passed. | `pin` distinguished both resets from FIN. |
| XEV-012, XEV-013 | FreeBSD `udp` panicked. `readiness` returned a stale IPv4 peer. `ipv6` differed at byte 8. | `pin` passed cancellation, readiness and complete sender checks. |
| XEV-014, XEV-015 | Windows `udp.exe` and `ipv6.exe` panicked on peer conversion. `poll.exe` missed a ready packet and left a wake queued. | Windows `pin.exe` passed 40/40 including these cases and the two rows below. |
| XEV-016 | Windows `connect.exe` reported `ConnectDeliveredToWrongLoop`. | `pin.exe` rejected cross-port submission. |
| XEV-017 | Windows `cancel.exe` mapped error 1168 to `Unexpected` in three cases. | `pin.exe` returned `NotFound` and preserved the target result. |
| XEV-018 | FreeBSD `process` returned `NoSuchProcess` for exit 0, exit 42 and signal termination. | `pin` recovered all three exits and passed the ownership controls. |

For XEV-009, Zig 0.17.1 `zig fmt --check` failed on
`src/backend/io_uring.zig` from the XEV-008 commit and
`src/backend/iocp.zig` from XEV-018. Both passed on the pin. The
`build.zig.zon` minimum changed from 0.16.0 to 0.17.0. For XEV-010,
compare `.github/workflows/test.yml` before the ledger commit with the
pin. The original matrix selected Zig 0.16.0. The successful hosted run
used Zig 0.17.1 with read-only repository contents.

FreeBSD replay used a network-isolated QEMU guest running FreeBSD 14.4
amd64 with loopback enabled. Windows replay used Wine 10 on Linux.
The hosted jobs above tested the fork. The separate
[native downstream jobs](README.md#native-platforms) tested the 3.1.0
candidate. SB-07 still requires Windows verification on the release commit.
