#!/usr/bin/env bash
# Exercise the same stream accounting as the live HTTP/3 replay.
set -euo pipefail
cd "$(dirname "$0")"

# Four valid requests, one expected reset, and its retransmission.
expected='[{"response":{"status":200},"sustained_requests":{"requests":0},
  "soak":{"malformed_requests":0},"malformed_cases":[],"malformed_stream_error":270}]'
trace=$(jq -nc '
    {traces:[{vantage_point:{type:"client"}, events:(
        [range(0; 16; 4) | {name:"http:frame_parsed",
          data:{stream_id:.,frame:{headers:[{name:":status",value:"200"}]}}}]
        + [range(2) | {name:"transport:packet_received", data:{frames:[
          {frame_type:"reset_stream",error_code:270,stream_id:16}]}}]
    )}]}')

check() {
    jq -se --argjson expected "$expected" -f qlog.jq
}

check <<<"$trace" | jq -e '.responses == 4 and .rejected == 1' >/dev/null
failures=0
for mutation in \
    'del(.traces[0].events[0].data.stream_id)' \
    '(.traces[0].events[].data.frames[]?.stream_id) = 0' \
    '.traces[0].events[1].data.stream_id = 5' \
    '.traces[0].events[1].data.stream_id = 20' \
    '.traces[0].events[1].data.stream_id = 0' \
    '.traces = []' \
    '.traces += .traces'; do
    invalid=$(jq "$mutation" <<<"$trace")
    if check <<<"$invalid" >/dev/null 2>&1; then
        echo "Accepted invalid qlog: $mutation" >&2
        failures=$((failures + 1))
    fi
done
[[ $failures == 0 ]]
echo "HTTP/3 qlog fixtures passed"
