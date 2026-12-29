# Only the sustained connection logs a trace. Count streams once even if a
# frame was retransmitted. Packet loss alone does not imply a request failed.
$expected[0] as $suite
| [.[].traces[] | select(.vantage_point.type == "client")] as $clients
| if ($clients | length) != 1 then error("expected one HTTP/3 client trace") else . end
| $clients[0].events as $events
| ([$events[] | select(.name == "http:frame_parsed") | .data
        | select(any(.frame.headers[]?; .name == ":status" and .value == ($suite.response.status | tostring)))
        | .stream_id] | unique) as $responses
| ([$events[] | select(.name == "transport:packet_received") | .data.frames[]
        | select(.frame_type == "reset_stream" and .error_code == $suite.malformed_stream_error)
        | .stream_id] | unique) as $rejected
# The probe allocates consecutive client bidirectional streams from zero.
# Keep duplicates across outcomes so an overlapping reset cannot pass.
| ($responses + $rejected | sort) as $observed
| if $observed != [range($observed | length) * 4]
  then error("expected one outcome for each client request stream") else . end
| {
    responses: ($responses | length),
    rejected: ($rejected | length),
    packet_losses: ([$events[] | select(.name == "recovery:packet_lost")] | length),
    packet_drops: ([$events[] | select(.name == "transport:packet_dropped")] | length)
  }
# Four more successes cover positive, trailers, oversized sibling and health.
| ($suite.malformed_cases | length) as $pairs
| if .responses != ($suite.sustained_requests.requests + $pairs + 4)
     or .rejected != ($suite.soak.malformed_requests + $pairs + 1)
  then error("HTTP/3 trace disagrees with the requested stream counts")
  else . end
