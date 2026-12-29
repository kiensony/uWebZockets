#!/usr/bin/env bash
# Each policy and backend gets a new test process. A filter that matches
# nothing, a cached result or a silent skip must never count as proof.
set -euo pipefail
cd "$(dirname "$0")/.."
unset UWZ_RUNTIME_BACKEND UWZ_RUNTIME_POLICY UWZ_SOAK_SECONDS UWZ_GRO_BACKEND UWZ_UDP_WAKE_BACKEND
export UWZ_RUNTIME_MATRIX=1

usage() {
    echo 'Usage: check_event_loop.sh {linux|sanitize|kqueue|iocp|soak BACKEND}' >&2
    exit 2
}

flags=(-Doptimize=debug)
repetitions=1

check() {
    local filter=$1 minimum=$2 allowed_skip=${3-} timeout=120s
    if [[ ${UWZ_SOAK_SECONDS-} == 86400 ]]; then timeout=86520s; fi
    printf 'Running %s%s%s\n' "$filter" "${UWZ_RUNTIME_BACKEND:+ $UWZ_RUNTIME_BACKEND}" "${UWZ_RUNTIME_POLICY:+ $UWZ_RUNTIME_POLICY}"
    zig build test-unit "${flags[@]}" -Dtest-filter="$filter" --summary line \
        --color off --test-timeout "$timeout" -j3 2>&1 |
    awk -v filter="$filter" -v minimum="$minimum" -v reason="$allowed_skip" \
        -v backend="${UWZ_RUNTIME_BACKEND-}" -v policy="${UWZ_RUNTIME_POLICY-}" \
        -v seconds="${UWZ_SOAK_SECONDS-0}" '
        { sub(/\r$/, ""); print }
        /^Build Summary:/ { summaries++ }
        /^Build Summary: [0-9]+\/[0-9]+ steps succeeded; [0-9]+\/[0-9]+ tests passed( \(1 skipped\))?$/ {
            split($6, count, "/")
            passes = count[1] + 0
            complete = count[2] == passes + (reason != "") && (NF == 10) == (reason != "")
        }
        /^skip: / { skips++; if ($0 != "skip: " reason) bad = 1 }
        /^runtime backend=/ { markers++; if ($0 != "runtime backend=" backend) bad = 1 }
        /^runtime policy=/ {
            policies++
            expected = (policy ~ /^(seccomp|unsupported|setup)$/ ? "epoll" : "io_uring")
            if (policy == "memlock" && $3 == "backend=epoll") expected = "epoll"
            if ($0 != "runtime policy=" policy " backend=" expected) bad = 1
        }
        /^completion soak backend=[a-z_]+ elapsed_ms=[0-9]+ cycles=[1-9][0-9]* active_slots=0$/ {
            split($4, elapsed, "=")
            split($5, cycles, "=")
            if ($3 == "backend=" backend && elapsed[2] + 0 >= seconds * 1000 && cycles[2] % 4 == 0) soaks++
        }
        END {
            if (filter == "event loop:" || filter == "signal pipe:" || seconds) {
                if (markers != passes) bad = 1
            }
            if (policy != "" && policies != 1) bad = 1
            if (seconds && soaks != 1) bad = 1
            if (summaries == 1 && complete && passes >= minimum && skips == (reason != "") && !bad) exit 0
            print "Missing or inconsistent runtime evidence for " filter > "/dev/stderr"
            exit 1
        }'
}

matrix() {
    local -x UWZ_RUNTIME_BACKEND=$1
    local i other
    for ((i=0; i<repetitions; i++)); do
        check 'event loop:' 15
    done
    UWZ_SOAK_SECONDS=3 check 'completion soak:' 1
    if [[ $1 != iocp ]]; then check 'signal pipe:' 1; fi
    case $1 in
        epoll) other=io_uring ;;
        io_uring) other=epoll ;;
        *) return 0 ;;
    esac
    UWZ_GRO_BACKEND=$1 check 'udp GRO:' 11
    UWZ_UDP_WAKE_BACKEND=$1 check 'udp wake:' 9 "udp wake requires $other"
}

linux_matrix() {
    local policy
    matrix epoll
    matrix io_uring
    check 'epoll worker:' 1
    check 'udp receive:' 9
    check 'udp close:' 2
    for policy in native seccomp unsupported setup resources memlock; do
        UWZ_RUNTIME_POLICY=$policy check 'backend selection:' 1
    done
}

case ${1-} in
    soak)
        [[ $# == 2 ]] || usage
        case $2 in epoll|io_uring|kqueue|iocp) ;; *) usage ;; esac
        flags=(-Doptimize=safe)
        UWZ_RUNTIME_BACKEND=$2 UWZ_SOAK_SECONDS=86400 check 'completion soak:' 1
        exit 0
        ;;
    *) [[ $# == 1 ]] || usage ;;
esac

case $1 in
    linux) linux_matrix ;;
    sanitize)
        export ASAN_OPTIONS=detect_leaks=1:halt_on_error=1:strict_string_checks=1
        export UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1
        flags=(-Dsanitize=true -Doptimize=safe)
        repetitions=10
        linux_matrix
        ;;
    kqueue|iocp) matrix "$1" ;;
    *) usage ;;
esac
