#!/usr/bin/env sh
set -eu

script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
repo_root=$(CDPATH='' cd "$script_dir/.." && pwd)
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_auth_gates.XXXXXXXX")
trap 'rm -rf "$output"' 0 1 2 15

require_symbols()
{
    cohort=$1
    feature=$2
    expected=$3
    pattern=$4
    actual=false
    if grep -Eq "$pattern" "$output/$cohort.symbols"; then actual=true; fi
    if [ "$actual" != "$expected" ]; then
        printf '%s\n' "$cohort: expected $feature symbols=$expected, found $actual" >&2
        exit 1
    fi
}

probe()
{
    cohort=$1
    sessions=$2
    jwt=$3
    sql=$4
    shift 4
    (
        cd "$repo_root/tests/package_consumer"
        zig build "$@" -Doptimize=debug -Dsessions="$sessions" -Djwt="$jwt" -Dsql="$sql" \
            --prefix "$output/$cohort"
    )
    binary=$output/$cohort/bin/package_consumer
    nm -a "$binary" > "$output/$cohort.symbols"
    require_symbols "$cohort" sessions "$sessions" 'sessions\.(root|keyring)\.'
    require_symbols "$cohort" jwt "$jwt" 'jwt\.(jwt|keys|claims)\.'
    require_symbols "$cohort" jwks "$jwt" 'jwt\.jwks\.'
    require_symbols "$cohort" postgres "$sql" 'sessions\.postgres\.'
    UWZ_PACKAGE_CONSUMER_AUTH=1 "$binary"
    printf '%s\n' "$cohort: sessions=$sessions jwt=$jwt session-postgres=$sql"
}

probe disabled false false false "$@"
probe sessions true false false "$@"
probe jwt false true false "$@"
probe both true true false "$@"
probe sessions_postgres true false true "$@"
