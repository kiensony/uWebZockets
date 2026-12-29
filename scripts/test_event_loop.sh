#!/usr/bin/env bash
# Exercise the real gate without network access, platform runners or a day-long wait.
set -euo pipefail
cd "$(dirname "$0")/.."

# The checker must use both the exit code and a fresh, complete test summary.
zig() {
    local filter= flag passed=1 total=1 skipped= backend=${UWZ_RUNTIME_BACKEND-}
    for flag in "$@"; do
        case $flag in
            -Dtest-filter=*) filter=${flag#*=} ;;
        esac
    done
    if [[ $trial == sanitized ]]; then
        [[ $* == *-Dsanitize=true* && $* == *-Doptimize=safe* ]] || return 80
        [[ $ASAN_OPTIONS == *detect_leaks=1* && $UBSAN_OPTIONS == *halt_on_error=1* ]] || return 81
    fi
    case $filter in
        'event loop:')
            passed=15 total=15
            case $trial in
                cached) echo 'Build Summary: 53/53 steps succeeded'; return ;;
                missing) passed=14 total=14 ;;
                skipped) passed=14 skipped=' (1 skipped)' ;;
                wrong-backend) backend=other ;;
                empty) passed=0 total=0 ;;
            esac
            for ((i=0; i<passed; i++)); do printf 'runtime backend=%s\r\n' "$backend"; done
            ;;
        'signal pipe:') echo "runtime backend=$backend" ;;
        'epoll worker:'|'udp receive:'|'udp close:')
            [[ -z ${UWZ_RUNTIME_BACKEND+x} ]] || { echo "leaked $backend into $filter" >&2; return 86; }
            [[ ${UWZ_RUNTIME_MATRIX-} == 1 ]] || return 87
            if [[ $filter == 'udp receive:' ]]; then passed=9 total=9; fi
            if [[ $filter == 'udp close:' ]]; then passed=2 total=2; fi
            ;;
        'udp GRO:')
            [[ $UWZ_GRO_BACKEND == "$backend" ]] || return 82
            passed=11 total=11
            ;;
        'udp wake:')
            [[ $UWZ_UDP_WAKE_BACKEND == "$backend" ]] || return 83
            local other=io_uring
            if [[ $backend == io_uring ]]; then other=epoll; fi
            if [[ $trial == wrong-skip ]]; then other=$backend; fi
            if [[ $trial != silent-skip ]]; then echo "skip: udp wake requires $other"; fi
            passed=9 total=10 skipped=' (1 skipped)'
            ;;
        'backend selection:')
            case $UWZ_RUNTIME_POLICY in
                seccomp|unsupported|setup) backend=epoll ;;
                resources|native|memlock) backend=io_uring ;;
                *) return 84 ;;
            esac
            if [[ $trial == wrong-policy ]]; then backend=other; fi
            echo "runtime policy=$UWZ_RUNTIME_POLICY backend=$backend"
            ;;
        'completion soak:')
            local duration=$((UWZ_SOAK_SECONDS * 1000)) slots=0 cycles=128
            case $trial in
                short) duration=$((duration - 1)) ;;
                stranded) slots=1 ;;
                no-cycles) cycles=0 ;;
            esac
            echo "runtime backend=$backend"
            echo "completion soak backend=$backend elapsed_ms=$duration cycles=$cycles active_slots=$slots"
            ;;
        *) return 85 ;;
    esac
    printf 'Build Summary: 53/53 steps succeeded; %s/%s tests passed%s\r\n' "$passed" "$total" "$skipped" >&2
    if [[ $trial == failed ]]; then return 1; fi
    if [[ $trial == duplicate ]]; then echo 'Build Summary: 53/53 steps succeeded; 1/1 tests passed'; fi
}
export -f zig

gate() {
    trial=$1 bash scripts/check_event_loop.sh "${@:2}"
}

reject() {
    if gate "$@" >/dev/null 2>&1; then
        echo "Gate accepted invalid trial $*" >&2
        exit 1
    fi
}

for backend in kqueue iocp; do
    gate valid "$backend" >/dev/null
done
linux=$(gate valid linux)
for policy in native seccomp unsupported setup resources memlock; do
    grep -q "^runtime policy=$policy " <<<"$linux"
done
sanitized=$(gate sanitized sanitize)
for backend in epoll io_uring; do
    [[ $(grep -c "^runtime backend=$backend" <<<"$sanitized") -ge 150 ]]
done
# Environment overrides cannot shorten the release trial.
proof=$(UWZ_SOAK_SECONDS=1 gate valid soak epoll)
grep -q 'elapsed_ms=86400000 ' <<<"$proof"
for trial in failed cached missing skipped wrong-backend empty duplicate; do
    reject "$trial" iocp
done
for trial in wrong-skip silent-skip wrong-policy; do
    reject "$trial" linux
done
for trial in short stranded no-cycles; do
    reject "$trial" soak io_uring
done
reject valid unsupported
reject valid soak
reject valid soak unknown
reject valid soak epoll 1
echo "Event-loop gate fixtures passed"
