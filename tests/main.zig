comptime {
    const module_options = @import("module_options");
    _ = @import("mcp-test/feature_tests.zig");
    _ = @import("mcp-test/observation_tests.zig");
    if (module_options.mcp) {
        _ = @import("mcp-test/registry_tests.zig");
        _ = @import("mcp-test/session_tests.zig");
        _ = @import("mcp-test/wire_tests.zig");
        _ = @import("mcp-test/transport_tests.zig");
        _ = @import("mcp-test/server_tests.zig");
        _ = @import("mcp-test/deferred_tests.zig");
    }
    _ = @import("cache-test/feature_tests.zig");
    if (module_options.cache) {
        _ = @import("cache-test/values_tests.zig");
        _ = @import("cache-test/arena_tests.zig");
        _ = @import("cache-test/allocation_tests.zig");
        _ = @import("cache-test/diagnostics_tests.zig");
        _ = @import("cache-test/model_tests.zig");
        _ = @import("cache-test/lifecycle_tests.zig");
        _ = @import("cache-test/accounting_tests.zig");
        _ = @import("cache-test/memory_tests.zig");
    }
    _ = @import("jobs-test/feature_tests.zig");
    if (module_options.jobs) {
        _ = @import("jobs-test/types_tests.zig");
        _ = @import("jobs-test/policy_tests.zig");
        _ = @import("jobs-test/execution_tests.zig");
        _ = @import("jobs-test/metrics_tests.zig");
        _ = @import("jobs-test/config_tests.zig");
        _ = @import("jobs-test/postgres_tests.zig");
        _ = @import("jobs-test/postgres_worker_tests.zig");
        if (module_options.sqlite) {
            _ = @import("jobs-test/sqlite_tests.zig");
            _ = @import("jobs-test/service_tests.zig");
        }
    }
    _ = @import("s3-test/feature_tests.zig");
    if (module_options.s3) {
        _ = @import("s3-test/endpoint_tests.zig");
        _ = @import("s3-test/policy_tests.zig");
        _ = @import("s3-test/signing_tests.zig");
        _ = @import("s3-test/xml_tests.zig");
        _ = @import("s3-test/request_tests.zig");
        _ = @import("s3-test/response_tests.zig");
        _ = @import("s3-test/service_tests.zig");
        _ = @import("s3-test/minio_tests.zig");
    }
    if (module_options.jwt) _ = @import("app-test/jwt_tests.zig");
    if (module_options.sessions) _ = @import("app-test/sessions_tests.zig");
    if (module_options.sessions and module_options.jwt) _ = @import("app-test/auth_routes_tests.zig");
    _ = @import("sql-test/sql_migrate_tests.zig");
    _ = @import("sql-test/sql_metrics_tests.zig");
    _ = @import("sql-test/sql_fuzz_tests.zig");
    _ = @import("app-test/module_service_tests.zig");
    _ = @import("sql-test/sql_service_failure_tests.zig");
    _ = @import("sql-test/sql_wire_tests.zig");
    if (module_options.sql) {
        if (module_options.trace) _ = @import("sql-test/sql_trace_tests.zig");
        if (module_options.trace) _ = @import("observability-test/chain_tests.zig");
        if (module_options.sessions) _ = @import("sql-test/session_postgres_tests.zig");
        _ = @import("sql-test/sql_runtime_tests.zig");
        if (@import("builtin").os.tag == .windows) _ = @import("sql-test/sql_iocp_tests.zig");
        _ = @import("sql-test/sql_allocation_ownership_tests.zig");
        if (@import("builtin").os.tag == .linux or @import("builtin").os.tag == .macos) {
            _ = @import("sql-test/sql_receive_tests.zig");
        }
        _ = @import("sql-test/sql_pg_migration_tests.zig");
        _ = @import("sql-test/sql_migration_service_tests.zig");
        _ = @import("sql-test/sql_httparena_tests.zig");
        _ = @import("sql-test/sql_postgres_tests.zig");
    }
    if (module_options.sqlite) {
        _ = @import("sql-test/sqlite_tests.zig");
        _ = @import("sql-test/sqlite_fuzz_tests.zig");
        _ = @import("sql-test/sql_migration_backend_tests.zig");
    }
    _ = @import("http-test/multipart_streaming_tests.zig");
    _ = @import("ws-test/bleeding_edge_tests.zig");
    _ = @import("ffi-test/c_api_tests.zig");
    _ = @import("ffi-test/c_tests.zig");
    _ = @import("transport-test/client_tests.zig");
    _ = @import("app-test/config_tests.zig");
    _ = @import("core-test/datagram_ring_tests.zig");
    _ = @import("observability-test/dev_log_tests.zig");
    _ = @import("observability-test/feature_tests.zig");
    if (module_options.metrics or module_options.trace) _ = @import("observability-test/operation_tests.zig");
    _ = @import("observability-test/scrape_tests.zig");
    _ = @import("observability-test/logging_tests.zig");
    _ = @import("observability-test/metrics_tests.zig");
    _ = @import("observability-test/exchange_tests.zig");
    _ = @import("observability-test/http1_tests.zig");
    _ = @import("observability-test/client_trace_tests.zig");
    if (module_options.trace) {
        _ = @import("observability-test/trace_tests.zig");
        _ = @import("observability-test/otlp_tests.zig");
    }
    _ = @import("core-test/activation_tests.zig");
    _ = @import("core-test/core_tests.zig");
    _ = @import("core-test/drain_tests.zig");
    if (@import("builtin").os.tag == .windows) _ = @import("core-test/iocp_tests.zig");
    _ = @import("core-test/connection_parking_tests.zig");
    _ = @import("fuzz-test/fuzz_main.zig");
    _ = @import("http-test/multipart_large_tests.zig");
    _ = @import("http-test/file_stream_tests.zig");
    _ = @import("http2-test/file_stream_http2_tests.zig");
    _ = @import("quic-test/file_stream_http3_tests.zig");
    _ = @import("http-test/static_files_tests.zig");
    _ = @import("http-test/static_sidecar_tests.zig");
    _ = @import("http-test/sse_state_tests.zig");
    _ = @import("http-test/sse_integration_tests.zig");
    _ = @import("http-test/streaming_request_tests.zig");
    _ = @import("http-test/request_body_tests.zig");
    _ = @import("http-test/request_body_response_tests.zig");
    _ = @import("http-test/multipart_sink_tests.zig");
    _ = @import("app-test/framework_tests.zig");
    _ = @import("core-test/helpers_tests.zig");
    _ = @import("http-test/http_tests.zig");
    _ = @import("http-test/http_ownership_tests.zig");
    _ = @import("http-test/http_body_decoder_tests.zig");
    _ = @import("http2-test/http2_tests.zig");
    _ = @import("http2-test/http2_hpack_tests.zig");
    _ = @import("http2-test/http2_server_tests.zig");
    _ = @import("http2-test/observability_tests.zig");
    _ = @import("core-test/kernel_tests.zig");
    _ = @import("http-test/middleware_tests.zig");
    _ = @import("http-test/negotiate_tests.zig");
    _ = @import("observability-test/observability_tests.zig");
    _ = @import("quic-test/quic_tests.zig");
    _ = @import("quic-test/quic_connection_tests.zig");
    _ = @import("quic-test/quic_stream_lifecycle_tests.zig");
    _ = @import("quic-test/quic_phase3_tests.zig");

    _ = @import("quic-test/webtransport_runtime_tests.zig");
    _ = @import("quic-test/webtransport_session_index_tests.zig");
    _ = @import("quic-test/webtransport_session_flow_tests.zig");
    _ = @import("quic-test/webtransport_early_debt_tests.zig");
    _ = @import("quic-test/webtransport_session_control_tests.zig");
    _ = @import("quic-test/webtransport_child_ledger_tests.zig");
    _ = @import("quic-test/webtransport_child_runtime_tests.zig");
    _ = @import("quic-test/webtransport_child_tx_tests.zig");
    _ = @import("quic-test/udp_wake_tests.zig");
    _ = @import("quic-test/webtransport_admission_tests.zig");
    _ = @import("quic-test/webtransport_endpoints_tests.zig");
    _ = @import("quic-test/webtransport_capsule_stream_tests.zig");
    _ = @import("quic-test/webtransport_pending_datagram_tests.zig");
    _ = @import("quic-test/webtransport_pending_runtime_tests.zig");
    _ = @import("http-test/query_tests.zig");
    _ = @import("app-test/rpc_tests.zig");
    _ = @import("app-test/router_tests.zig");
    _ = @import("http-test/schema_cookie_tests.zig");
    _ = @import("app-test/shared_nothing_tests.zig");
    _ = @import("core-test/signal_tests.zig");
    _ = @import("core-test/signal_delivery_tests.zig");
    _ = @import("core-test/wakeup_tests.zig");
    _ = @import("http-test/template_escape_tests.zig");
    _ = @import("http-test/template_tests.zig");
    _ = @import("transport-test/tls_tests.zig");
    _ = @import("transport-test/tls_echo_tests.zig");
    _ = @import("quic-test/udp_tests.zig");
    _ = @import("quic-test/udp_close_tests.zig");
    _ = @import("quic-test/udp_receive_tests.zig");
    _ = @import("quic-test/udp_gro_tests.zig");
    _ = @import("quic-test/udp_receive_fuzz_tests.zig");
    _ = @import("observability-test/watch_tests.zig");
    _ = @import("ws-test/ws_tests.zig");
    _ = @import("http-test/web_standards_tests.zig");
    _ = @import("core-test/backend_selection_tests.zig");
    _ = @import("core-test/completion_tests.zig");
    _ = @import("core-test/xev_tests.zig");
}
