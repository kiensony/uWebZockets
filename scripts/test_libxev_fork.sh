#!/usr/bin/env sh
# Exercise the same offline gate as lint without changing a working checkout.
set -eu

cd "$(dirname "$0")/.."
fixture=$(mktemp -d "${TMPDIR:-/tmp}/uwz-libxev-ledger.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
mkdir "$fixture/scripts" "$fixture/docs"
cp scripts/check_libxev_fork.sh scripts/dependency_mirrors.env "$fixture/scripts/"
cp build.zig.zon build.zig.zon.json build.zig.zon.nix build.zig.zon.txt "$fixture/"
for path in .codex .github .opencode docs/adr ./*.md; do
    ln -s "$PWD/$path" "$fixture/$path"
done
ledger=docs/dependency_forks.md
cp "$ledger" "$fixture/$ledger"
gate="$fixture/scripts/check_libxev_fork.sh"
sh "$gate" --offline

reject()
{
    if sh "$gate" --offline > "$fixture/result" 2>&1; then
        printf 'gate accepted %s\n' "$1" >&2
        exit 1
    fi
    if ! grep -Fq "$2" "$fixture/result"; then
        cat "$fixture/result" >&2
        printf 'unexpected failure for %s\n' "$1" >&2
        exit 1
    fi
}

# The historical XEV-008 proposal must never satisfy the active ledger.
sed '/^| XEV-008 | `/d' "$ledger" > "$fixture/$ledger"
reject 'missing active XEV-008' XEV-008
proposal=$(awk -F '`' '/^\| XEV-008 \| libxev / { print $2 }' "$ledger")
sed "/^| XEV-008 | \`/s/\`[0-9a-f]*\`/\`$proposal\`/" "$ledger" > "$fixture/$ledger"
reject 'historical XEV-008 commit in the active ledger' XEV-008
sed '/^| XEV-001 |/p' "$ledger" > "$fixture/$ledger"
reject 'duplicate XEV-001' XEV-001
for column in 3 4 5 6 7 8; do
    awk -F '|' -v field="$column" 'BEGIN { OFS = FS }
        /^\| XEV-001 / { $field = "   " }
        { print }
    ' "$ledger" > "$fixture/$ledger"
    reject "empty XEV-001 column $column" XEV-001
done
sed '/^| XEV-007 |/s/<br>`[0-9a-f]*`/<br>`1234`/' "$ledger" > "$fixture/$ledger"
reject 'short follow-up commit' XEV-007
sed '/^| XEV-006 |/s/Without [^|]*<br>//' "$ledger" > "$fixture/$ledger"
reject 'missing failing test' XEV-006
sed '/^| XEV-006 |/s/<br>With [^|]*//' "$ledger" > "$fixture/$ledger"
reject 'missing passing test' XEV-006
sed '/^| libxev |/s|uwz/zig-0.17|uwz/zig-0.16|' "$ledger" > "$fixture/$ledger"
reject 'obsolete integration branch' 'libxev pin'
sed '/^| libxev |/s/`[0-9a-f]\{40\}`/`g123456789012345678901234567890123456789`/' "$ledger" > "$fixture/$ledger"
reject 'invalid upstream base' 'libxev pin'
sed '/^| libxev | `libxev-/p' "$ledger" > "$fixture/$ledger"
reject 'ambiguous recorded hashes' 'libxev hashes'
sed '/^| libxev |/s/sha256-/sha256-X/' "$ledger" > "$fixture/$ledger"
reject 'stale Nix source hash' 'libxev hashes'
cp "$ledger" "$fixture/$ledger"
sed 's/"libxev-0/"libxev-1/' build.zig.zon.nix > "$fixture/build.zig.zon.nix"
reject 'different Nix package key' 'build.zig.zon.nix'
printf '%s\n' 'libxev offline rejection checks passed'
