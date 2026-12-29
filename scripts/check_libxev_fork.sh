#!/usr/bin/env sh
# Verify the libxev dependency pin is a full fork commit and that every
# dependency view agrees on the URL, revision, Zig package hash, and Nix hash.
# Check the published ledger offline and compare it to fork history online.
#
# Usage: check_libxev_fork.sh [--offline] [--exact-mirrors]
#   --offline skips the remote resolution step; lint and release gates run the
#   default online form.

set -eu

script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
cd "$script_dir/.."

fail()
{
    printf '%s\n' "$1" >&2
    exit 1
}

manifest_entry()
{
    # Use the generated indentation to keep fields within their package entry.
    awk -v header="$1" -v closing="$2" '
        $0 == header { entries++; inside = 1; next }
        inside && index($0, closing) == 1 { inside = 0; next }
        inside { print }
        END { if (entries != 1 || inside) exit 1 }
    ' "$3"
}

offline=0
exact_mirrors=0
for arg in "$@"; do
    case "$arg" in
        (--offline) offline=1 ;;
        (--exact-mirrors) exact_mirrors=1 ;;
        (*) fail "usage: $0 [--offline] [--exact-mirrors]" ;;
    esac
done
if [ "$offline" -eq 1 ] && [ "$exact_mirrors" -eq 1 ]; then
    fail "--offline cannot verify exact upstream mirror equality"
fi
mirror_mode=
if [ "$exact_mirrors" -eq 1 ]; then
    mirror_mode=--exact
fi

. "$script_dir/dependency_mirrors.env"

zon_entry=$(manifest_entry '        .libxev = .{' '        }' build.zig.zon) ||
    fail "build.zig.zon must contain one libxev entry"
zon_url=$(printf '%s\n' "$zon_entry" | sed -n \
    's|^[[:space:]]*\.url = "\(git+https://github.com/farbenbuilds/libxev#[0-9a-f]*\)",$|\1|p')
zon_hash=$(printf '%s\n' "$zon_entry" | sed -n \
    's|^[[:space:]]*\.hash = "\(libxev-[^"]*\)",$|\1|p')
[ -n "$zon_url" ] || fail "build.zig.zon does not pin farbenbuilds/libxev"
[ -n "$zon_hash" ] || fail "build.zig.zon has no libxev package hash"

rev=${zon_url##*#}
case "$rev" in
    (*[!0-9a-f]*|"") fail "libxev revision is not lowercase hexadecimal" ;;
esac
[ "${#rev}" -eq 40 ] || fail "libxev revision must be a full 40-hex commit"

json_entry=$(manifest_entry "  \"$zon_hash\": {" '  }' build.zig.zon.json) ||
    fail "build.zig.zon.json must contain one entry for the pinned libxev Zig hash"
json_url=$(printf '%s\n' "$json_entry" | sed -n 's/^[[:space:]]*"url": "\([^"]*\)",\{0,1\}$/\1/p')
json_hash=$(printf '%s\n' "$json_entry" | sed -n 's/^[[:space:]]*"hash": "\(sha256-[^"]*\)",\{0,1\}$/\1/p')
[ "$json_url" = "$zon_url" ] || fail "build.zig.zon.json URL disagrees with build.zig.zon"

nix_entry=$(manifest_entry "    \"$zon_hash\" = fetchZigGit {" '    };' build.zig.zon.nix) ||
    fail "build.zig.zon.nix must contain one Git entry for the pinned libxev Zig hash"
nix_url=$(printf '%s\n' "$nix_entry" | sed -n 's/^[[:space:]]*url = "\([^"]*\)";$/\1/p')
nix_rev=$(printf '%s\n' "$nix_entry" | sed -n 's/^[[:space:]]*rev = "\([^"]*\)";$/\1/p')
nix_hash=$(printf '%s\n' "$nix_entry" | sed -n 's/^[[:space:]]*hash = "\(sha256-[^"]*\)";$/\1/p')
repo_url=${zon_url#git+}
[ "$nix_url" = "${repo_url%#*}" ] || fail "build.zig.zon.nix URL disagrees with build.zig.zon"
[ "$nix_rev" = "$rev" ] || fail "build.zig.zon.nix revision disagrees with build.zig.zon"
[ -n "$nix_hash" ] || fail "build.zig.zon.nix is missing the pinned libxev content hash"
[ "$json_hash" = "$nix_hash" ] || fail "build.zig.zon.json and .nix hashes disagree"
[ "$(sed -n '/\/libxev#/p' build.zig.zon.txt)" = "$zon_url" ] ||
    fail "build.zig.zon.txt libxev URL disagrees with build.zig.zon"

ledger=docs/dependency_forks.md
base=$(awk -F '`' '/^\| libxev \| `mitchellh\/libxev` / && $10 ~ /^[0-9a-f]+$/ { print $10 }' "$ledger")
pin_row=$(printf '| libxev | `mitchellh/libxev` | `farbenbuilds/libxev` | `main` | `%s` | `%s` | `%s` |' \
    "$libxev_integration_branch" "$base" "$rev")
[ "${#base}" -eq 40 ] && [ "$(sed -n '/^| libxev | `mitchellh\//p' "$ledger")" = "$pin_row" ] ||
    fail "libxev pin in $ledger must match the fork, integration branch and revision"
hash_row=$(printf '| libxev | `%s` | `%s` |' "$zon_hash" "$nix_hash")
[ "$(sed -n '/^| libxev | `libxev-/p' "$ledger")" = "$hash_row" ] ||
    fail "libxev hashes in $ledger disagree with the manifests"

# Historical proposals can reuse an ID. Only the published table supplies proof.
patches=$(awk -F "|" '
    function invalid(id, why) {
        print id ": " why > "/dev/stderr"
        failed = 1
    }
    /^#/ { active = ($0 == "## Patch ledger") }
    /^\| XEV-.* \| libxev \|/ && !active {
        if ($4 in commits) invalid($2, "historical proposal used as a published commit")
    }
    active && /^\| XEV-/ {
        id = substr($2, 2, 7)
        if (NF != 9 || $2 !~ /^ XEV-[0-9][0-9][0-9] $/ || seen[id]++)
            invalid(id, "malformed or duplicate ledger row")
        for (i = 3; i <= 8; i++)
            if ($i !~ /[^[:space:]]/) invalid(id, "empty ledger field")
        if ($7 !~ /^ Without [^[:space:]].*<br>With [^[:space:]].* $/)
            invalid(id, "expected both Without and With test evidence")
        count = split(substr($3, 2, length($3) - 2), refs, "<br>")
        for (i = 1; i <= count; i++) {
            ref = refs[i]
            if (length(ref) != 42 || ref !~ /^`[0-9a-f]+`$/ || commits[" " ref " "]++)
                invalid(id, "invalid or repeated published commit")
            print id, substr(ref, 2, 40)
        }
    }
    END {
        for (i = 1; i <= 18; i++) {
            id = sprintf("XEV-%03d", i)
            if (!(id in seen)) invalid(id, "missing published ledger row")
        }
        if (failed) exit 1
    }
' "$ledger") || fail "invalid libxev patch ledger in $ledger"

if [ "$offline" -eq 0 ]; then
    tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/uwebzockets-xev.XXXXXX")
    trap 'rm -rf "$tmp_dir"' 0 1 2 15
    git init --quiet --bare "$tmp_dir/repo"
    if ! git -C "$tmp_dir/repo" fetch --quiet --no-tags \
        https://github.com/farbenbuilds/libxev "$rev" \
        "refs/heads/$libxev_integration_branch:refs/heads/uwz" \
        "refs/heads/main:refs/heads/mirror"; then
        fail "unable to resolve libxev commit $rev and its fork history"
    fi
    git -C "$tmp_dir/repo" cat-file -e "$rev^{commit}" ||
        fail "pinned libxev revision is not a commit on farbenbuilds/libxev"

    git -C "$tmp_dir/repo" merge-base --is-ancestor "$rev" refs/heads/uwz ||
        fail "pinned libxev revision is not on $libxev_integration_branch"
    [ "$(git -C "$tmp_dir/repo" merge-base "$rev" refs/heads/mirror)" = "$base" ] ||
        fail "libxev pin has a different upstream base than $ledger"

    # Compare every patch to its own ID, including follow-ups on merged branches.
    git -C "$tmp_dir/repo" log --no-merges --format='@%H %s%n%B' "$base..$rev" > "$tmp_dir/history"
    awk '
        /^@[0-9a-f]+ / {
            if ($2 !~ /^uwz\(/) exit 1
            sha = substr($1, 2)
            total++
        }
        /^Ledger: / { print $2, sha; recorded++ }
        END { if (total != recorded) exit 1 }
    ' "$tmp_dir/history" > "$tmp_dir/commits" || fail "unledgered libxev patch in fork history"
    LC_ALL=C sort "$tmp_dir/commits" > "$tmp_dir/actual"
    printf '%s\n' "$patches" | LC_ALL=C sort > "$tmp_dir/expected"
    diff -u "$tmp_dir/expected" "$tmp_dir/actual" ||
        fail "libxev patch commits disagree with $ledger"

    sh "$script_dir/check_mirror_state.sh" \
        libxev \
        https://github.com/farbenbuilds/libxev main \
        https://github.com/mitchellh/libxev main \
        "$libxev_mirror" \
        "$mirror_mode"
fi

stale_files="AGENTS.md CONTRIBUTE.md SKILL.md CODEBASE.md CI_CD_PIPELINE.md CODING_CONVENTION.md docs/dependency_forks.md docs/adr/0001-http3-datagram-and-webtransport.md docs/adr/0004-windows-iocp-accept-and-queued-close.md docs/adr/0005-libxev-fork.md docs/adr/0006-dependency-forks.md .opencode/agents/build_vendor.md .opencode/agents/transport_io.md .codex/agents/build_vendor.toml .codex/agents/transport_io.toml .github/PULL_REQUEST_TEMPLATE.md THIRD_PARTY_NOTICES.md"
stale_multi='still[[:space:]]+pins[[:space:]]+upstream|overlay[[:space:]]+remains[[:space:]]+authoritative|not[[:space:]]+migrated|no[[:space:]]+integration[[:space:]]+branch|migration[[:space:]]+lands|will[[:space:]]+build[[:space:]]+after[[:space:]]+migration|does[[:space:]]+not[[:space:]]+exist[[:space:]]+until|current[[:space:]]+Windows[[:space:]]+IOCP[[:space:]]+overlay|is[[:space:]]+still[[:space:]]+upstream|next[[:space:]]+libxev[[:space:]]+dependency[[:space:]]+update|current[[:space:]]+overlay[[:space:]]+gate|auditable[[:space:]]+overlay|connection[[:space:]]+sweeper'
if command -v rg >/dev/null 2>&1; then
    if rg -n -U -e "$stale_multi" $stale_files; then
        fail "current-state documentation still contains a pre-migration libxev claim"
    fi
else
    if grep -En -e "$stale_multi" $stale_files; then
        fail "current-state documentation still contains a pre-migration libxev claim"
    fi
fi

printf '%s\n' "libxev pin is a full fork commit and all four views agree"
