const std = @import("std");
const builtin = @import("builtin");
const xev = @import("xev");
const c = @import("c");
const Loop = @import("loop.zig").Loop;
const core_loop = @import("loop.zig");
const activation = @import("activation.zig");
const core_timer = @import("timer.zig");
const timer_wheel = @import("timer_wheel.zig");
const parking = @import("connection_parking.zig");
const http_parser = @import("../http/parser.zig");
const HttpParser = http_parser.HttpParser;
const http_status = @import("../http/status.zig");
const Request = @import("../http/request.zig").Request;
const http_response = @import("../http/response.zig");
const sse = @import("../http/sse.zig");
const chunked = @import("../http/chunked.zig");
const Response = http_response.Response;
const WebSocket = @import("../ws/socket.zig").WebSocket;
const ws_handshake = @import("../ws/handshake.zig");
const radix = @import("../router/radix.zig");
const Router = radix.Router;
const handshake = @import("../crypto/handshake.zig");
const tls = @import("../crypto/tls.zig");
const abort = @import("../http/abort.zig");
const DeflateContext = @import("../ws/deflate.zig").Context;
const http2_server = @import("../http2/server.zig");
const http_rejection = @import("../http/rejection.zig");
const http_compression_pool = @import("../http/compression_pool.zig");
const zero_copy = @import("zero_copy.zig");
const tcp_file = @import("tcp_file.zig");
const file_transfer = @import("../http/file_transfer.zig");
const body_decoder = @import("../http/body_decoder.zig");
const request_body = @import("../http/request_body.zig");
const streaming_request_module = @import("../http/streaming_request.zig");
const dev_log = @import("../observability/dev_log.zig");
const metrics = @import("../observability/metrics.zig");
const observe = @import("../observability/http.zig");
const module_options = @import("module_options");

const log = std.log.scoped(.tcp);

/// Bytes read from one POSIX socket completion at a time.
pub const socket_read_capacity = 8192;
/// Seconds a completed handshake waits for data before reporting an accept.
pub const defer_accept_seconds: c_int = 1;
/// Default maximum buffered HTTP/1 request bytes per TCP connection.
pub const request_buffer_capacity = http_parser.max_request_line_size +
    http_parser.max_header_size + http_parser.default_max_body_size + 1024;
/// Default bounded pending-output capacity per TCP connection.
pub const default_write_queue_capacity = 64 * 1024;
/// Maximum simultaneous HTTP/2 request streams per TCP connection.
pub const max_http2_streams = module_options.h2_max_streams;
/// Kernel-streamed bytes one connection may push in a single loop tick.
pub const file_tick_budget: usize = 4 * zero_copy.max_chunk;
/// First delayed accept retry after a repeated listener failure.
pub const accept_retry_initial_ms: u64 = 1;
/// Upper bound on the accept retry delay.
pub const accept_retry_max_ms: u64 = 1000;
/// Consecutive failures tolerated before any delay is applied.
///
/// libxev erases the errno for POSIX accept failures, so EMFILE, EAGAIN, and
/// ECONNABORTED are indistinguishable here. A single transient abort must not
/// throttle the listener.
pub const accept_failure_grace: u8 = 1;

const tls_bio_capacity = 32 * 1024;
pub const tls_plaintext_record_capacity = 16 * 1024;
const tls_record_overhead = 64;
/// HTTP/2 session type sized for one TCP connection's stream capacity.
pub const Http2Session = http2_server.server_session(max_http2_streams);

/// Per-stream HTTP/2 request-body sink state; ready-only, bounded by the slab.
const H2BodyState = struct {
    conn: *TcpConnection = undefined,
    index: u16 = 0,
    stream_id: u32 = 0,
    active: bool = false,
    route: ?*const request_body.BodyRoute = null,
    request: streaming_request_module.StreamingRequest = undefined,
    state: request_body.BodyState = .{},
};

/// Per-stream context for one asynchronous HTTP/2 response.
const Http2AsyncContext = struct {
    connection: *TcpConnection = undefined,
    stream_id: u32 = 0,
};

/// Resumes an application handler after a parked delay expires.
pub const SleepResume = parking.ResumeFn;

/// HTTP/1 parking slot plus one per HTTP/2 stream.
pub const sleep_slot_capacity = max_http2_streams + 1;

/// Returns a fully closed connection to its owning fixed-capacity pool.
pub const CloseCallback = *const fn (pool_ptr: *anyopaque, conn: *TcpConnection) void;

/// Plaintext protocol selected for one TCP connection.
pub const ProtocolState = enum(u8) {
    detect,
    http,
    http2,
    websocket,
};

/// Event-loop-confined TCP/TLS connection with bounded protocol storage.
pub const TcpConnection = struct {
    router: *const Router = undefined,
    pubsub: ?*@import("../ws/pubsub.zig").PubSubEngine = null,
    pool_ptr: ?*anyopaque = null,
    on_close_cb: ?CloseCallback = null,
    // Thread-owned development-log batch, or null when the feature is off.
    dev_log: ?*dev_log.Sink = null,
    // Hidden counter registry, or null when observability is off.
    metrics: ?*metrics.Registry = null,
    observer: ?*const observe.Worker = null,
    peer: [45]u8 = undefined,
    peer_len: u8 = 0,
    reject_policy: *const http_rejection.RejectionPolicy = &http_rejection.RejectionPolicy.default,
    loop: *xev.Loop = undefined,
    io: std.Io = undefined,
    socket: xev.TCP,
    ws_message_buffer: []u8 = &.{},
    ws_compression_buffer: []u8 = &.{},
    ws_compression_output_buffer: []u8 = &.{},
    ws_deflate: ?*DeflateContext = null,
    abort_controller: abort.AbortController = .{},

    read_completion: xev.Completion = .{},
    write_completion: xev.Completion = .{},
    close_completion: xev.Completion = .{},
    read_cancel_completion: xev.Completion = .{},
    write_cancel_completion: xev.Completion = .{},

    req: Request = .{},
    parser: HttpParser = .{},
    ws: WebSocket = .{},
    h2: Http2Session = .{},
    h2_async_states: [max_http2_streams]http_response.AsyncResponseState =
        @splat(http_response.AsyncResponseState{}),
    h2_async_contexts: [max_http2_streams]Http2AsyncContext = undefined,
    // Drain-driven HTTP/2 bodies, parallel to the async slots. The producer
    // owns its stream until it reports done or the stream is reset.
    h2_stream_producers: [max_http2_streams]?http_response.StreamProducer =
        @splat(null),
    h2_stream_producer_contexts: [max_http2_streams]*anyopaque = undefined,
    h2_stream_producer_close: [max_http2_streams]bool = @splat(false),
    // Status of the streaming response head committed per stream slot; zero
    // until `begin_response` succeeds. Completion logs read it before the
    // terminal frame releases the slot.
    h2_response_status: [max_http2_streams]u16 = @splat(0),
    h2_files: [max_http2_streams]file_transfer.FileTransfer = @splat(file_transfer.FileTransfer{}),
    h2_file_stream_ids: [max_http2_streams]u32 = @splat(0),
    h2_body_states: [max_http2_streams]H2BodyState = @splat(H2BodyState{}),

    // One wheel node per connection for keep-alive/header deadlines and the
    // parking slots used by deferred responses. All storage is in the pooled
    // connection; scheduling never allocates.
    timer_scheduler: ?*core_timer.Scheduler = null,
    idle_timer: timer_wheel.TimerNode = .{},
    idle_timeout_ms: u64 = 0,
    header_timeout_ms: u64 = 0,
    sleep_slots: [sleep_slot_capacity]parking.Slot = @as([sleep_slot_capacity]parking.Slot, @splat(.{})),
    /// Parked delayed responses. While non-zero, the connection idle deadline
    /// is suppressed so a long delay cannot be reaped mid-flight.
    parked_sleeps: u16 = 0,

    last_active_ms: i64 = 0,
    request_len: usize = 0,
    write_head: usize = 0,
    write_len: usize = 0,
    write_in_flight_len: usize = 0,

    // Kernel-streamed response body. The connection owns the handle whenever
    // `file_body` is set and closes it when the body drains or the peer dies.
    file_body: ?std.Io.File = null,
    file_offset: u64 = 0,
    file_remaining: u64 = 0,
    file_close_after: bool = false,

    // Drain-driven response producer. Set while a `begin_stream` body still has
    // bytes to pull; cleared when the producer finishes or the connection dies.
    stream_context: ?*anyopaque = null,
    stream_producer: ?http_response.StreamProducer = null,
    stream_close_after: bool = false,
    buffered_file: file_transfer.FileTransfer = .{},

    // HTTP/1 request-body streaming. The head stays pinned in request_buffer
    // through the end callback; body bytes are fed from the same buffer.
    streaming_active: bool = false,
    streaming_route: ?*const request_body.BodyRoute = null,
    streaming_request: streaming_request_module.StreamingRequest = undefined,
    streaming_pending_headers: request_body.PendingHeaders = .{},
    body_state: request_body.BodyState = .{},
    body_decoder: body_decoder.BodyDecoder = body_decoder.init(.none, .{}),
    body_start: usize = 0,
    body_len: usize = 0,
    streaming_candidate: bool = false,
    streaming_abort_reason: ?request_body.BodyCancelReason = null,

    ssl: ?*c.SSL = null,
    network_bio: ?*c.BIO = null,
    protocol_state: ProtocolState = .detect,
    is_tls_handshake_done: bool = false,
    awaiting_tls_request: bool = false,
    tls_shutdown_started: bool = false,
    read_active: bool = false,
    is_writing: bool = false,
    read_cancel_active: bool = false,
    write_cancel_active: bool = false,
    close_complete: bool = false,
    was_backpressured: bool = false,
    close_when_drained: bool = false,
    /// Stop after the current request or protocol close handshake.
    draining: bool = false,
    closing: bool = false,
    expect_continue_sent: bool = false,
    suppress_response_body: bool = false,
    dispatch_suspended: bool = false,
    pending_close_requested: bool = false,
    // Depth of the current read-dispatch write batch. Nested protocol entry
    // points increment the counter; only the outermost decrement flushes.
    write_batch_depth: u8 = 0,

    pending_request_consumed: usize = 0,
    protocol_probe_len: usize = 0,
    async_response_state: http_response.AsyncResponseState = .{},

    read_buffer: [socket_read_capacity]u8 = undefined,
    // Carved by the owning application from its contiguous request slab; the
    // stride must hold the request line, headers, and the configured body cap.
    request_buffer: []u8 = &.{},
    tls_write_buffer: [8192]u8 = undefined,
    protocol_probe: [@import("../http2/connection.zig").client_preface.len]u8 = undefined,
    /// Per-worker gzip pool borrowed from the owning application.
    http_compression: ?*http_compression_pool.Pool = null,
    write_queue: []u8 = &.{},
    // Per-connection route-capture capacity slices, set once by the owning
    // application and reused by every request dispatched on this connection.
    route_param_names: [][]const u8 = &.{},
    route_param_values: [][]const u8 = &.{},

    /// Read the real socket peer once. Proxy headers are never trusted here.
    pub fn capture_peer(self: *TcpConnection) void {
        self.peer_len = 0;
        var address: std.Io.Threaded.PosixAddress = undefined;
        var len: if (builtin.os.tag == .windows) c_int else std.posix.socklen_t = @sizeOf(@TypeOf(address));
        const fd = xev.tcp_fd(self.socket);
        const result = if (builtin.os.tag == .windows)
            winsock_getpeername(@intFromPtr(fd), @ptrCast(&address), &len)
        else
            std.c.getpeername(fd, &address.any, &len);
        if (result != 0) return;
        switch (address.any.family) {
            std.posix.AF.INET => if (len < @sizeOf(std.posix.sockaddr.in)) return,
            std.posix.AF.INET6 => if (len < @sizeOf(std.posix.sockaddr.in6)) return,
            else => return,
        }
        const text = observe.format_ip(std.Io.Threaded.addressFromPosix(&address), &self.peer);
        self.peer_len = @intCast(text.len);
    }

    pub fn peer_ip(self: *const TcpConnection) []const u8 {
        return self.peer[0..self.peer_len];
    }

    /// All queue mutations go through this point, including close and retry.
    pub fn set_write_len(self: *TcpConnection, length: usize) void {
        std.debug.assert(length <= self.write_queue.len);
        if (module_options.metrics) {
            if (self.metrics) |registry| metrics.update_write_queue(registry, self.write_len, length);
        }
        self.write_len = length;
    }

    /// Count only kernel-accepted bytes, including partial direct writes.
    pub fn record_write(self: *TcpConnection, length: usize) void {
        if (!module_options.metrics) return;
        if (self.metrics) |registry| metrics.add(registry, .bytes_sent, length);
    }

    /// Resets protocol detection and bounded HTTP/2 state after pool acquire.
    pub fn reset_protocol(self: *TcpConnection) !void {
        self.abort_controller.reset();
        self.draining = false;
        self.protocol_state = .detect;
        self.protocol_probe_len = 0;
        self.abort_streaming(.shutdown);
        self.clear_stream();
        try self.h2.reset();
        for (&self.h2_async_states, &self.h2_async_contexts) |*state, *context| {
            state.cancel();
            context.* = .{ .connection = self };
        }
        for (0..max_http2_streams) |index| self.clear_http2_producer(@intCast(index));
        @memset(&self.h2_response_status, 0);
    }

    /// Returns a cancellation signal scoped to the current pooled connection.
    pub fn abort_signal(self: *const TcpConnection) abort.AbortSignal {
        return self.abort_controller.signal();
    }

    /// Binds the worker scheduler and applies the connection timeout policy.
    pub fn attach_timer_scheduler(
        self: *TcpConnection,
        scheduler: *core_timer.Scheduler,
        idle_timeout_ms: u64,
        header_timeout_ms: u64,
    ) void {
        self.timer_scheduler = scheduler;
        self.idle_timeout_ms = idle_timeout_ms;
        self.header_timeout_ms = header_timeout_ms;
        self.touch_activity();
    }

    /// Resets the keep-alive or header-read deadline after observable activity.
    ///
    /// A partially received request uses the header deadline; a drained
    /// connection uses the keep-alive deadline. Deferred work owns its own
    /// parking timer and suppresses the idle deadline.
    pub fn touch_activity(self: *TcpConnection) void {
        const scheduler = self.timer_scheduler orelse return;
        if (self.closing or self.draining or self.dispatch_suspended or self.parked_sleeps != 0) {
            _ = scheduler.cancel(&self.idle_timer);
            return;
        }
        const partial_request = self.request_len != 0 or
            self.parser.state != .method and self.parser.state != .done;
        const timeout = if (partial_request) self.header_timeout_ms else self.idle_timeout_ms;
        if (timeout == 0) {
            _ = scheduler.cancel(&self.idle_timer);
            return;
        }
        scheduler.schedule_after(&self.idle_timer, timeout, on_idle_timeout, self);
    }

    /// Cancels every wheel node owned by this connection.
    pub fn cancel_timers(self: *TcpConnection) void {
        if (self.timer_scheduler) |scheduler| {
            _ = scheduler.cancel(&self.idle_timer);
            for (&self.sleep_slots) |*slot| {
                _ = scheduler.cancel(&slot.node);
                _ = parking.take(slot, &self.parked_sleeps);
            }
        }
        self.timer_scheduler = null;
    }

    fn cancel_sleep_slot(self: *TcpConnection, slot_index: usize) void {
        const slot = &self.sleep_slots[slot_index];
        if (parking.take(slot, &self.parked_sleeps) == null) return;
        if (self.timer_scheduler) |scheduler| _ = scheduler.cancel(&slot.node);
    }

    fn park_slot(
        self: *TcpConnection,
        slot_index: usize,
        delay_ms: u64,
        action: parking.Action,
    ) !void {
        const scheduler = self.timer_scheduler orelse return error.TimerUnavailable;
        const slot = &self.sleep_slots[slot_index];
        parking.park(slot, &self.parked_sleeps, self, action);
        _ = scheduler.cancel(&self.idle_timer);
        scheduler.schedule_after(&slot.node, delay_ms, on_sleep_expired_slot, slot);
    }

    fn park_http2(
        self: *TcpConnection,
        stream_id: u32,
        delay_ms: u64,
        action: parking.Action,
    ) !void {
        const index = self.h2.connection.streams.find(stream_id) orelse
            return error.StreamClosed;
        try self.park_slot(index + 1, delay_ms, action);
    }

    /// Allocates BoringSSL state and attaches bounded paired memory BIOs.
    pub fn init_tls(self: *TcpConnection, ssl_ctx: *c.SSL_CTX) !void {
        if (self.ssl != null or self.network_bio != null) return error.TlsAlreadyInitialized;

        const ssl = c.SSL_new(ssl_ctx) orelse return error.SslAllocationFailed;
        errdefer c.SSL_free(ssl);

        var ssl_bio: ?*c.BIO = null;
        var network_bio: ?*c.BIO = null;
        if (c.BIO_new_bio_pair(
            &ssl_bio,
            tls_bio_capacity,
            &network_bio,
            tls_bio_capacity,
        ) != 1) return error.BioAllocationFailed;
        errdefer {
            if (ssl_bio) |bio| _ = c.BIO_free(bio);
        }
        errdefer {
            if (network_bio) |bio| _ = c.BIO_free(bio);
        }

        c.SSL_set_bio(ssl, ssl_bio.?, ssl_bio.?);
        ssl_bio = null;
        c.SSL_set_accept_state(ssl);
        self.ssl = ssl;
        self.network_bio = network_bio;
        network_bio = null;
        self.tls_shutdown_started = false;
    }

    /// Releases BoringSSL and network BIO state when present.
    pub fn deinit_tls(self: *TcpConnection) void {
        const ssl = self.ssl orelse return;
        c.SSL_free(ssl);
        self.ssl = null;
        if (self.network_bio) |bio| _ = c.BIO_free(bio);
        self.network_bio = null;
        self.is_tls_handshake_done = false;
        self.awaiting_tls_request = false;
        self.tls_shutdown_started = false;
    }

    /// Feeds encrypted bytes through the handshake and plaintext dispatcher.
    pub fn process_tls_data(self: *TcpConnection, ssl: *c.SSL, encrypted_data: []const u8) void {
        const network_bio = self.network_bio orelse {
            close_connection(self);
            return;
        };
        var offset: usize = 0;

        while (offset < encrypted_data.len) {
            const remaining = encrypted_data.len - offset;
            const write_len: c_int = @intCast(@min(remaining, std.math.maxInt(c_int)));
            const written = c.BIO_write(network_bio, encrypted_data[offset..].ptr, write_len);
            if (written <= 0) {
                close_connection(self);
                return;
            }
            offset += @intCast(written);
        }

        if (!self.is_tls_handshake_done) {
            self.drive_tls_handshake(ssl) catch {
                close_connection(self);
                return;
            };
            if (!self.is_tls_handshake_done) return;
        }

        self.drain_tls_plaintext(ssl);
    }

    fn drive_tls_handshake(self: *TcpConnection, ssl: *c.SSL) !void {
        var attempts: usize = 0;
        while (attempts < 8) : (attempts += 1) {
            const status = handshake.step(ssl);
            try self.flush_tls_out(.standard);

            switch (status) {
                .success => {
                    self.is_tls_handshake_done = true;
                    self.protocol_probe_len = 0;
                    switch (tls.negotiated_protocol(ssl)) {
                        .http2 => {
                            try self.h2.reset();
                            self.protocol_state = .http2;
                        },
                        .http1, .none => {
                            self.protocol_state = .http;
                            // ALPN selects HTTP/1 before the client has had an
                            // opportunity to send its first request.
                            self.awaiting_tls_request = true;
                        },
                    }
                    return;
                },
                .want_read => return,
                .want_write => {
                    const network_bio = self.network_bio orelse return error.TlsUnavailable;
                    if (c.BIO_ctrl_pending(network_bio) != 0) return;
                },
                .failed => return error.TlsHandshakeFailed,
            }
        }
        return error.TlsHandshakeStalled;
    }

    fn drain_tls_plaintext(self: *TcpConnection, ssl: *c.SSL) void {
        var plain_buffer: [socket_read_capacity]u8 = undefined;
        // Keep decrypted chunks inside one write batch until the BIO drains.
        begin_write_batch(self);
        defer end_write_batch(self);
        // A rejection or keep-alive drain already decided to close; do not keep
        // decrypting and dispatching buffered pipelined bytes after that point.
        while (!self.closing and !self.close_when_drained and !self.read_paused()) {
            const capacity = self.streaming_read_capacity();
            if (capacity == 0) break;
            const read_bytes = c.SSL_read(ssl, &plain_buffer, @min(plain_buffer.len, capacity));
            if (read_bytes > 0) {
                self.awaiting_tls_request = false;
                self.route_decrypted_data(plain_buffer[0..@intCast(read_bytes)]);
                continue;
            }

            const ssl_error = c.SSL_get_error(ssl, read_bytes);
            switch (ssl_error) {
                c.SSL_ERROR_WANT_READ, c.SSL_ERROR_WANT_WRITE => break,
                c.SSL_ERROR_ZERO_RETURN => {
                    // A TLS 1.3 close_notify ends only the peer's writes. Let
                    // pending HTTP/2 output finish before sending our alert.
                    if (!self.draining or self.protocol_state != .http2 or self.h2.drain_complete()) {
                        close_after_flush(self);
                    }
                },
                // A server never observes EARLY_DATA_REJECTED: BoringSSL drops
                // unaccepted 0-RTT bytes and completes the handshake in place.
                else => close_connection(self),
            }
            break;
        }

        self.flush_tls_out(.standard) catch close_connection(self);
    }

    /// Routes mutable plaintext to HTTP/1, HTTP/2, or WebSocket state.
    pub fn route_decrypted_data(self: *TcpConnection, data: []u8) void {
        switch (self.protocol_state) {
            .detect => self.route_detect_data(data),
            .http => self.route_http_data(data),
            .http2 => self.route_http2_data(data),
            .websocket => {
                // Consecutive echo frames from one read share one write.
                begin_write_batch(self);
                defer end_write_batch(self);
                self.ws.on_data(data);
            },
        }
    }

    fn route_detect_data(self: *TcpConnection, data: []const u8) void {
        const preface = @import("../http2/connection.zig").client_preface;
        var offset: usize = 0;
        while (offset < data.len and self.protocol_probe_len < preface.len) {
            self.protocol_probe[self.protocol_probe_len] = data[offset];
            self.protocol_probe_len += 1;
            offset += 1;

            const probe = self.protocol_probe[0..self.protocol_probe_len];
            if (std.mem.eql(u8, probe, preface[0..probe.len])) continue;

            self.protocol_state = .http;
            self.route_http_data(probe);
            self.protocol_probe_len = 0;
            if (offset < data.len and !self.closing) self.route_http_data(data[offset..]);
            return;
        }

        if (self.protocol_probe_len != preface.len) return;
        self.protocol_state = .http2;
        self.route_http2_data(self.protocol_probe[0..self.protocol_probe_len]);
        self.protocol_probe_len = 0;
        if (offset < data.len and !self.closing) self.route_http2_data(data[offset..]);
    }

    fn route_http2_data(self: *TcpConnection, data: []const u8) void {
        const callbacks = self.http2_callbacks();
        self.h2.receive(data, callbacks) catch {
            close_connection(self);
            return;
        };
        if (self.h2.is_closed()) {
            close_after_flush(self);
            return;
        }
        if (self.closing or self.close_when_drained) return;
        // WINDOW_UPDATE frames processed above may have freed send credit for
        // producers parked on flow control.
        self.pump_http2_streams();
    }

    pub fn http2_callbacks(self: *TcpConnection) http2_server.Callbacks {
        const registration = if (self.h2.profile_runtime) |runtime| runtime.registration else null;
        // Profiles cannot opt a request into TLS early-data replay.
        const profile = if (registration != null and self.early_data_forbids(.post)) null else registration;
        return .{
            .context = self,
            .write_fn = write_http2_parts,
            .observer = self.observer,
            .peer_ip = self.peer_ip(),
            .request_fn = dispatch_http2_request,
            .ws_data_fn = ws_http2_data,
            .stream_closed_fn = close_http2_stream,
            .request_head_fn = begin_http2_body,
            .body_chunk_fn = h2_body_chunk,
            .profile = profile,
            .max_frame_payload = http2_frame_payload_capacity(
                self.write_queue.len,
                self.ssl != null,
            ),
        };
    }

    fn close_http2_stream(context: *anyopaque, stream_id: u32, index: u16) void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (self.ws.initialized and self.ws.h2_stream_id == stream_id) self.ws.deinit();
        if (index >= self.h2_async_states.len) return;

        // A slot is either still the closing stream, or already released and
        // not yet reused. A different active id means a stale notification for
        // a recycled slot and must not touch the new stream.
        const streams = &self.h2.connection.streams;
        const still_closing = streams.active[index] and streams.stream_ids[index] == stream_id;
        if (!still_closing and streams.active[index]) return;

        self.cancel_http2_body(index, .peer_closed);
        self.h2_response_status[index] = 0;
        self.clear_http2_producer(index);
        if (self.h2_async_contexts[index].stream_id != stream_id) return;
        self.cancel_sleep_slot(index + 1);
        if (self.h2_async_states[index].is_pending()) self.h2_async_states[index].cancel();
        self.h2_async_contexts[index].stream_id = 0;
        // A canceled parked delay must not leave the connection with no idle
        // deadline at all.
        self.touch_activity();
    }

    fn write_http2_parts(context: *anyopaque, parts: []const []const u8) !void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        try tcp_file.write_data_parts(self, parts);
    }

    fn write_http2_sse_parts(context: *anyopaque, parts: []const []const u8) !void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        try tcp_file.write_data_parts_mode(self, parts, .sse);
    }

    fn ws_http2_data(
        context: *anyopaque,
        stream_id: u32,
        data: []u8,
        end_stream: bool,
    ) bool {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (!self.ws.initialized or self.ws.h2_stream_id != stream_id) return false;
        self.ws.on_data(data);
        if (end_stream and self.ws.initialized and self.ws.h2_stream_id == stream_id) {
            // The close reply may still be waiting for stream credit.
            if (self.ws.draining and self.ws.close_received) return true;
            self.ws.terminate();
        }
        return true;
    }

    /// Borrowed request identity and committed status for one HTTP/2 stream.
    const Http2ResponseTarget = struct {
        method: []const u8,
        path: []const u8,
        /// Zero when no response head is committed.
        status: u16,
    };

    /// Returns the request identity of an active HTTP/2 stream; null once the
    /// stream slot is released. The slices stay valid until the slot is reused.
    fn http2_response_target(
        self: *const TcpConnection,
        stream_id: u32,
    ) ?Http2ResponseTarget {
        const index = self.h2.connection.streams.find(stream_id) orelse return null;
        return .{
            .method = self.h2.requests[index].method,
            .path = self.h2.requests[index].path,
            .status = self.h2_response_status[index],
        };
    }

    /// Records one completed HTTP/2 request/response cycle in the log.
    pub fn log_request(
        self: *TcpConnection,
        method: []const u8,
        path: []const u8,
        status: u16,
    ) void {
        const sink = self.dev_log orelse dev_log.thread_sink();
        if (!sink.enabled) return;
        sink.record(.{
            .timestamp_ms = dev_log.now_ms(self.io),
            .level = .info,
            .direction = .data_out,
            .event = .{ .http_request = .{
                .method = method,
                .path = path,
                .status = status,
            } },
        });
    }

    /// Offers a completed H2 head to a route-level sink.
    fn begin_http2_body(
        context: *anyopaque,
        request: *Request,
        stream_id: u32,
        declared: ?u64,
    ) anyerror!http2_server.RequestHeadDisposition {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (self.closing or self.close_when_drained) return error.ConnectionClosed;
        const index = self.h2.connection.streams.find(stream_id) orelse return error.StreamClosed;
        const state = &self.h2_body_states[index];
        if (state.active) {
            self.reject_http2_stream(stream_id, "500 Internal Server Error", "Upload already active");
            return .closed;
        }
        const method = radix.HttpMethod.parse(request.method) orelse return .buffered;
        if (method != .post and method != .put and method != .patch) return .buffered;
        if (self.early_data_forbids(method)) {
            self.reject_http2_stream(stream_id, "425 Too Early", "Early data is limited to safe methods");
            return .closed;
        }
        const matched = self.router.match_request(request, method) orelse return .buffered;
        const handler = matched.handler orelse return .buffered;
        const route_ptr = switch (handler) {
            .streaming => |pointer| pointer,
            else => return .buffered,
        };
        const route: *const request_body.BodyRoute = @ptrCast(@alignCast(route_ptr));
        if (self.observer == null and module_options.metrics) {
            if (self.metrics) |registry| registry.add(.http_requests, 1);
        }
        observe.route(request, matched.template);
        if (route.middleware_policy == .reject_legacy and self.router.has_middleware()) {
            self.reject_http2_stream(stream_id, "503 Service Unavailable", "Streaming route requires headers-only middleware");
            return .closed;
        }
        if (self.router.has_middleware()) {
            var response = self.http2_response(stream_id);
            response.request_body_complete = false;
            if (self.router.run_middleware(request, &response) == .stop) {
                self.finish_http2_dispatch(&response) catch {
                    // Best-effort reset; dispatch already failed, so the stream has no retry path.
                    self.h2.reset_stream(stream_id, .internal_error, self.http2_callbacks()) catch {};
                };
                return .closed;
            }
            self.h2.stash_stream_headers(stream_id, response.pending_headers[0..response.pending_header_length]);
        }
        var active: usize = 0;
        for (&self.h2_body_states) |*candidate| {
            if (candidate.active) active += 1;
        }
        if (active >= route.limits.max_active) {
            self.reject_http2_stream(stream_id, "503 Service Unavailable", "Upload admission limit reached");
            return .closed;
        }
        const body_generation = state.state.generation;
        state.* = .{
            .conn = self,
            .index = index,
            .stream_id = stream_id,
            .route = route,
            .request = streaming_request_module.StreamingRequest.from_request(request),
        };
        state.state.generation = body_generation;
        const control = state.state.arm(.{
            .context = state,
            .resume_fn = h2_body_resume,
            .cancel_fn = h2_body_cancel_control,
        }, route.limits, declared) catch |err| {
            state.route = null;
            const status = if (err == error.BodyTooLarge) "413 Payload Too Large" else "500 Internal Server Error";
            self.reject_http2_stream(stream_id, status, "Upload refused");
            return .closed;
        };
        const binding = route.sink.begin(route.sink.context, &state.request, control) catch {
            _ = state.state.reject_begin();
            state.route = null;
            self.reject_http2_stream(stream_id, "500 Internal Server Error", "Upload begin failed");
            return .closed;
        };
        state.active = true;
        if (state.state.accept_begin(binding)) |terminal| {
            state.active = false;
            switch (terminal) {
                .cancel => |cancellation| route.sink.cancel(cancellation.binding.context, cancellation.reason),
                .end => {},
            }
            _ = state.state.finish_terminal();
            state.route = null;
            self.reject_http2_stream(stream_id, "400 Bad Request", "Upload canceled");
            return .closed;
        }
        if (request.header_has_token("Expect", "100-continue")) {
            self.h2.send_continue(stream_id, self.http2_callbacks()) catch {
                self.cancel_http2_body(index, .sink_failure);
                return .closed;
            };
        }
        return .streaming;
    }

    /// Sends one bounded H2 error response and leaves the stream closed.
    fn reject_http2_stream(self: *TcpConnection, stream_id: u32, status: []const u8, body: []const u8) void {
        var response = self.http2_response(stream_id);
        response.request_body_complete = false;
        response.end_best_effort(status, body);
    }

    /// Delivers one H2 DATA event; ready-only sinks keep the stream bounded.
    fn h2_body_chunk(
        context: *anyopaque,
        stream_id: u32,
        bytes: []const u8,
        end_stream: bool,
    ) anyerror!http2_server.BodyChunkResult {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        const index = self.h2.connection.streams.find(stream_id) orelse return error.StreamClosed;
        const state = &self.h2_body_states[index];
        if (!state.active) return error.StreamClosed;
        const route = state.route orelse return error.StreamClosed;
        if (state.state.readiness == .paused) {
            return .{ .consumed = 0, .paused = true };
        }
        if (bytes.len != 0) {
            state.state.prepare_chunk(bytes.len) catch |err| {
                if (err == error.BodyTooLarge) {
                    self.cancel_http2_body(index, .body_too_large);
                    return error.BodyTooLarge;
                }
                self.cancel_http2_body(index, .invalid_body);
                return error.InvalidBody;
            };
            const binding = state.state.binding orelse return error.StreamClosed;
            const progress = route.sink.chunk(binding.context, bytes) catch {
                const failed = state.state.fail_chunk();
                switch (failed) {
                    .cancel => |cancellation| route.sink.cancel(cancellation.binding.context, cancellation.reason),
                    .end => {},
                }
                _ = state.state.finish_terminal();
                state.active = false;
                state.route = null;
                // Best-effort reset after a sink failure; the failed stream has no retry path.
                self.h2.reset_stream(stream_id, .internal_error, self.http2_callbacks()) catch {};
                return error.SinkFailed;
            };
            if (progress.consumed > bytes.len) {
                self.cancel_http2_body(index, .invalid_body);
                return error.InvalidBody;
            }
            const terminal = state.state.accept_chunk(progress) catch {
                const failed = state.state.fail_chunk();
                switch (failed) {
                    .cancel => |cancellation| route.sink.cancel(cancellation.binding.context, cancellation.reason),
                    .end => {},
                }
                _ = state.state.finish_terminal();
                state.active = false;
                state.route = null;
                // Best-effort reset after invalid upload state; the stream has no retry path.
                self.h2.reset_stream(stream_id, .internal_error, self.http2_callbacks()) catch {};
                return error.InvalidBody;
            };
            if (terminal) |pending_terminal| {
                switch (pending_terminal) {
                    .cancel => |cancellation| {
                        route.sink.cancel(cancellation.binding.context, cancellation.reason);
                        _ = state.state.finish_terminal();
                        state.active = false;
                        state.route = null;
                        switch (cancellation.reason) {
                            .body_too_large => self.reject_http2_stream(stream_id, "413 Payload Too Large", "Payload Too Large"),
                            .invalid_body, .sink_failure, .cancelled => self.reject_http2_stream(stream_id, "400 Bad Request", "Upload failed"),
                            // Best-effort reset; the stream is terminal and cannot retry.
                            else => self.h2.reset_stream(stream_id, .cancel, self.http2_callbacks()) catch {},
                        }
                        return .{ .consumed = progress.consumed, .paused = false, .closed = true };
                    },
                    .end => {},
                }
            }
            if (progress.consumed < bytes.len or progress.readiness == .paused) {
                return .{ .consumed = progress.consumed, .paused = true };
            }
        }
        if (end_stream) {
            const terminal = state.state.take_end(true, 0) catch {
                self.cancel_http2_body(index, .invalid_body);
                return error.InvalidBody;
            };
            var response = self.http2_response(stream_id);
            response.pending_header_length = self.h2.take_stream_headers(index, response.pending_headers[0..]);
            route.sink.end(terminal.end.context, &state.request, &response) catch {
                self.cancel_http2_body(index, .sink_failure);
                return error.SinkFailed;
            };
            if (!response.is_complete() and !response.is_started()) {
                response.end("500 Internal Server Error", "Handler did not complete the response") catch {
                    self.cancel_http2_body(index, .sink_failure);
                    return error.SinkFailed;
                };
            }
            _ = state.state.finish_terminal();
            state.active = false;
            state.route = null;
        }
        return .{ .consumed = bytes.len, .paused = false };
    }

    fn h2_body_resume(context: *anyopaque) error{BodyDeliveryFailed}!void {
        const state: *H2BodyState = @ptrCast(@alignCast(context));
        state.conn.h2.resume_stream_body(state.stream_id, state.conn.http2_callbacks()) catch
            return error.BodyDeliveryFailed;
    }

    fn h2_body_cancel_control(context: *anyopaque) void {
        const state: *H2BodyState = @ptrCast(@alignCast(context));
        state.conn.cancel_http2_body(state.index, .cancelled);
        // A refused reset leaves the stream to the peer's next DATA, which
        // cancels again; there is no response to synthesize after app cancel.
        state.conn.h2.reset_stream(state.stream_id, .cancel, state.conn.http2_callbacks()) catch {};
    }

    fn cancel_http2_body(self: *TcpConnection, index: u16, reason: request_body.BodyCancelReason) void {
        if (index >= self.h2_body_states.len) return;
        const state = &self.h2_body_states[index];
        if (!state.active) return;
        state.active = false;
        if (state.route) |route| {
            if (state.state.request_cancel(reason)) |terminal| {
                switch (terminal) {
                    .cancel => |cancellation| route.sink.cancel(cancellation.binding.context, cancellation.reason),
                    .end => {},
                }
            }
            _ = state.state.finish_terminal();
            state.route = null;
        }
    }

    fn http2_response(self: *TcpConnection, stream_id: u32) Response {
        return .{
            .target = .{ .http2 = .{
                .context = self,
                .router = self.router,
                .stream_id = stream_id,
                .end_fn = end_http2_response,
                .begin_fn = begin_http2_response,
                .write_fn = write_http2_response,
                .finish_fn = finish_http2_response,
                .abort_fn = abort_http2_response,
                .begin_stream_fn = begin_http2_stream,
                .stream_file_fn = begin_http2_file,
                .compression_pool = self.http_compression,
                .sse_connection = self,
            } },
            .sse_pool = self.router.sse_pool,
        };
    }

    fn dispatch_http2_request(
        context: *anyopaque,
        request: *Request,
        stream_id: u32,
    ) !void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (self.observer == null and module_options.metrics) {
            if (self.metrics) |registry| registry.add(.http_requests, 1);
        }
        var response = self.http2_response(stream_id);
        const method = radix.HttpMethod.parse(request.method);
        if (self.early_data_forbids(method)) {
            // RFC 8470: the stream retries once the handshake is confirmed.
            try response.end("425 Too Early", "Early data is limited to safe methods");
            return;
        }
        if (!request.valid_query_content_type()) {
            try response.end("400 Bad Request", "QUERY requires a valid Content-Type");
            return;
        }
        // Dispatch is serialized on this loop, so wiring the connection's
        // reusable capture slices onto the request is race-free.
        request.extra_param_names = self.route_param_names;
        request.extra_param_values = self.route_param_values;
        request.extra_param_count = 0;
        const route = self.router.match_request(request, method);
        if (route) |matched| observe.route(request, matched.template);
        if (self.router.run_middleware(request, &response) == .stop) {
            try self.finish_http2_dispatch(&response);
            return;
        }
        if (method == .options and std.mem.eql(u8, request.path, "*")) {
            try response.end("204 No Content", "");
            return;
        }

        const matched_route = route orelse {
            try response.end("404 Not Found", "Route not found");
            return;
        };
        const handler = matched_route.handler orelse {
            if (method == .options) {
                self.send_method_response(
                    &response,
                    matched_route.allowed_methods,
                    "204 No Content",
                    "",
                );
                return;
            }
            if (matched_route.ws_behavior) |ws_behavior| {
                if (std.mem.eql(u8, request.method, "CONNECT") and std.mem.eql(u8, request.protocol, "websocket")) {
                    if (self.ws.initialized) {
                        try response.end("503 Service Unavailable", "WebSocket tunnel capacity reached");
                        return;
                    }
                    if (!radix.valid_ws_limits(ws_behavior, self.ws_message_buffer.len)) {
                        try response.end("500 Internal Server Error", "Invalid WebSocket limits");
                        return;
                    }
                    // RFC 8441 Section 5 supersedes Sec-WebSocket-Key
                    // processing with the `:protocol` pseudo-header, so only
                    // the version field participates in the handshake.
                    ws_handshake.validate_extended_connect(
                        request.get_unique_header("sec-websocket-version"),
                    ) catch |err| {
                        switch (err) {
                            error.MissingVersion, error.UnsupportedVersion => try response.end_with_headers(
                                "426 Upgrade Required",
                                "Sec-WebSocket-Version: 13\r\n",
                                "WebSocket version 13 required",
                            ),
                        }
                        return;
                    };
                    if (ws_behavior.upgrade) |authorize| {
                        if (!authorize(request)) {
                            try response.end("403 Forbidden", "WebSocket upgrade rejected");
                            return;
                        }
                    }

                    self.ws = WebSocket{
                        .conn = self,
                        .pubsub = self.pubsub,
                        .h2_stream_id = stream_id,
                        .behavior = ws_behavior,
                    };

                    self.ws.init_protocol() catch {
                        try response.end("500 Internal Server Error", "Invalid WebSocket limits");
                        return;
                    };

                    try response.begin_chunked("200 OK", "");
                    // The tunnel only becomes live after the 200 commits, so a
                    // failed commit cannot fire close without a preceding open.
                    self.ws.initialized = true;
                    self.log_request(request.method, request.path, 200);
                    if (self.draining) self.ws.freeze_drain();
                    if (self.ws.behavior.open) |callback| callback(&self.ws);
                    if (self.draining) drain_connection(self);
                    return;
                }
                try response.end("501 Not Implemented", "HTTP/2 WebSocket dispatch is unavailable");
                return;
            }
            self.send_method_response(
                &response,
                matched_route.allowed_methods,
                "405 Method Not Allowed",
                "Method Not Allowed",
            );
            return;
        };

        switch (handler) {
            .synchronous => |callback| callback(request, &response),
            .contextual => |binding| binding.callback(binding.context, request, &response),
            .asynchronous => |callback| {
                const token = try self.arm_http2_async(stream_id);
                callback(request, token);
                return;
            },
            .contextual_async => |binding| {
                const token = try self.arm_http2_async(stream_id);
                binding.callback(binding.context, request, token);
                return;
            },
            .streaming => {
                response.end_best_effort("501 Not Implemented", "Streaming route is HTTP/1.1 only");
            },
        }
        try self.finish_http2_dispatch(&response);
    }

    fn finish_http2_dispatch(self: *TcpConnection, response: *Response) !void {
        if (response.is_complete() or response.sse_started) return;
        if (response.is_started()) {
            // An armed producer owns completion; ending here would emit a
            // second terminal frame when the producer later calls end_chunks.
            switch (response.target) {
                .http2 => |target| {
                    if (self.h2.connection.streams.find(target.stream_id)) |index| {
                        if (self.h2_stream_producers[index] != null) return;
                    }
                },
                .tcp, .http3 => {},
            }
            try response.end_chunks();
            return;
        }
        try response.end("500 Internal Server Error", "Handler did not complete the response");
    }

    fn end_http2_response(
        context: *anyopaque,
        stream_id: u32,
        status: []const u8,
        headers: []const u8,
        body: []const u8,
    ) !void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        const callbacks = self.http2_callbacks();
        const target = self.http2_response_target(stream_id);
        const code = http_response.status_code(status) orelse return error.InvalidStatus;
        try self.h2.send_response(stream_id, status, headers, body, callbacks);
        if (target) |view| log_request(self, view.method, view.path, code);
    }

    fn begin_http2_response(
        context: *anyopaque,
        stream_id: u32,
        status: []const u8,
        headers: []const u8,
    ) !void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        const index = self.h2.connection.streams.find(stream_id) orelse
            return error.StreamClosed;
        const code = http_response.status_code(status) orelse return error.InvalidStatus;
        const callbacks = self.http2_callbacks();
        try self.h2.begin_response(stream_id, status, headers, callbacks);
        self.h2_response_status[index] = code;
    }

    fn write_http2_response(
        context: *anyopaque,
        stream_id: u32,
        bytes: []const u8,
    ) !void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        return self.write_http2_body(stream_id, bytes, self.http2_callbacks());
    }

    fn write_http2_sse_response(context: *anyopaque, stream_id: u32, bytes: []const u8) !void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        var callbacks = self.http2_callbacks();
        callbacks.write_fn = write_http2_sse_parts;
        return self.write_http2_body(stream_id, bytes, callbacks);
    }

    fn write_http2_body(self: *TcpConnection, stream_id: u32, bytes: []const u8, callbacks: http2_server.Callbacks) !void {
        self.h2.write_response_data(stream_id, bytes, callbacks) catch |err| switch (err) {
            // Flow-control exhaustion is retryable: the reservation is atomic,
            // so no bytes or credit were consumed.
            error.SendWindowExhausted => return error.WouldBlock,
            else => |write_error| return write_error,
        };
    }

    fn abort_http2_response(context: *anyopaque, stream_id: u32) void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (self.h2.connection.streams.find(stream_id) == null) return;
        self.h2.reset_stream(stream_id, .internal_error, self.http2_callbacks()) catch
            close_connection(self);
    }

    fn finish_http2_response(context: *anyopaque, stream_id: u32) !void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        const callbacks = self.http2_callbacks();
        const target = self.http2_response_target(stream_id);
        self.h2.finish_response(stream_id, callbacks) catch |err| switch (err) {
            // The producer must retry its failed chunk before the terminal
            // frame can be written.
            error.ResponseWritePending => return error.WouldBlock,
            else => |finish_error| return finish_error,
        };
        if (target) |view| {
            if (view.status != 0) log_request(self, view.method, view.path, view.status);
        }
    }

    /// Arms one drain-driven HTTP/2 body and runs its first producer step.
    fn begin_http2_stream(
        context: *anyopaque,
        stream_id: u32,
        status: []const u8,
        headers: []const u8,
        producer_context: *anyopaque,
        producer: http_response.StreamProducer,
    ) anyerror!bool {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        const index = self.h2.connection.streams.find(stream_id) orelse
            return error.StreamClosed;
        const code = http_response.status_code(status) orelse return error.InvalidStatus;
        const callbacks = self.http2_callbacks();
        try self.h2.begin_response(stream_id, status, headers, callbacks);
        self.h2_response_status[index] = code;
        self.h2_stream_producers[index] = producer;
        self.h2_stream_producer_contexts[index] = producer_context;
        self.h2_stream_producer_close[index] = false;
        return self.step_http2_stream(index) == .done;
    }

    /// Header acceptance is the ownership boundary; later faults reset only this stream.
    fn begin_http2_file(
        context: *anyopaque,
        stream_id: u32,
        status: []const u8,
        headers: []const u8,
        source: http_response.FileSource,
    ) anyerror!void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (self.closing or self.close_when_drained) return error.ConnectionClosed;
        const index = self.h2.connection.streams.find(stream_id) orelse
            return error.StreamClosed;
        if (self.h2_stream_producers[index] != null or self.h2_files[index].file != null) {
            return error.StreamAlreadyActive;
        }
        const code = http_response.status_code(status) orelse return error.InvalidStatus;
        const head = std.mem.eql(u8, self.h2.requests[index].method, "HEAD");
        const target = self.http2_response_target(stream_id);
        self.begin_write_batch();
        defer self.end_write_batch();
        try self.h2.begin_file_response(stream_id, status, headers, source.length, self.http2_callbacks());
        if (head or source.length == 0) {
            source.file.close(source.io);
            if (target) |view| log_request(self, view.method, view.path, code);
            return;
        }
        self.h2_response_status[index] = code;
        self.h2_files[index] = .{
            .io = source.io,
            .file = source.file,
            .buffer = source.buffer,
            .offset = source.offset,
            .remaining = source.length,
        };
        self.h2_file_stream_ids[index] = stream_id;
        self.h2_stream_producer_contexts[index] = &self.h2_files[index];
        self.h2_stream_producers[index] = file_transfer.produce;
        self.h2_stream_producer_close[index] = false;
        _ = self.step_http2_stream(index);
    }

    fn http2_data_chunk_limit(self: *TcpConnection, index: u16) usize {
        const credit = @min(self.h2.connection.connection_send_window, self.h2.connection.streams.send_windows[index]);
        if (credit <= 0) return 0;
        var free = self.write_queue.len - self.write_len;
        if (self.ssl != null) {
            const bio = self.network_bio orelse return 0;
            const pending: usize = @intCast(c.BIO_ctrl_pending(bio));
            free -|= pending;
        }
        return @min(
            @as(usize, @intCast(credit)),
            @min(self.h2.data_frame_capacity(self.http2_callbacks()), http2_frame_payload_capacity(free, self.ssl != null)),
        );
    }

    /// Advances one armed HTTP/2 producer; a producer error resets its stream.
    fn step_http2_stream(self: *TcpConnection, index: u16) http_response.StreamStatus {
        const producer = self.h2_stream_producers[index] orelse return .done;
        if (!self.h2.connection.streams.active[index]) {
            self.clear_http2_producer(index);
            return .done;
        }
        const producer_context = self.h2_stream_producer_contexts[index];
        const stream_id = self.h2.connection.streams.stream_ids[index];
        const owned_file = self.h2_files[index].file != null;
        if (owned_file and self.h2_file_stream_ids[index] != stream_id) {
            self.clear_http2_producer(index);
            return .done;
        }
        if (self.closing or self.close_when_drained) {
            self.clear_http2_producer(index);
            return .done;
        }

        if (owned_file) {
            self.h2_files[index].chunk_limit = self.http2_data_chunk_limit(index);
            self.begin_write_batch();
        }
        defer if (owned_file) {
            // One bounded read can yield before filling the ring. Keep a real
            // completion queued so direct flushing cannot strand its next read.
            self.arm_write();
            self.end_write_batch();
        };

        var response = Response{
            .target = .{ .http2 = .{
                .context = self,
                .router = self.router,
                .stream_id = stream_id,
                .end_fn = end_http2_response,
                .begin_fn = begin_http2_response,
                .write_fn = if (producer == &produce_sse) write_http2_sse_response else write_http2_response,
                .finish_fn = finish_http2_response,
                .abort_fn = abort_http2_response,
                .compression_pool = self.http_compression,
            } },
            .state = .streaming,
            .close_after_end = self.h2_stream_producer_close[index],
        };
        const status = producer(producer_context, &response) catch {
            abort_http2_response(self, stream_id);
            self.clear_http2_producer(index);
            return .done;
        };
        if (response.is_complete()) {
            self.clear_http2_producer(index);
            return .done;
        }
        if (status == .pending) return .pending;
        abort_http2_response(self, stream_id);
        self.clear_http2_producer(index);
        return .done;
    }

    /// Resumes every armed HTTP/2 producer after queued output drains.
    pub fn pump_http2_streams(self: *TcpConnection) void {
        if (self.h2.profile_runtime != null and self.protocol_state == .http2 and
            !self.closing and !self.close_when_drained)
        {
            self.h2.pump_profiles(self.http2_callbacks()) catch {
                close_connection(self);
                return;
            };
        }
        for (0..self.h2_stream_producers.len) |slot| {
            if (self.closing or self.close_when_drained) return;
            if (self.h2_stream_producers[slot] == null) continue;
            _ = self.step_http2_stream(@intCast(slot));
        }
    }

    fn clear_http2_producer(self: *TcpConnection, index: u16) void {
        if (self.h2_stream_producers[index] == &produce_sse) {
            const slot: *sse.Slot = @ptrCast(@alignCast(self.h2_stream_producer_contexts[index]));
            slot.release();
        }
        self.h2_stream_producers[index] = null;
        self.h2_stream_producer_contexts[index] = undefined;
        self.h2_stream_producer_close[index] = false;
        self.h2_file_stream_ids[index] = 0;
        file_transfer.close(&self.h2_files[index]);
    }

    fn arm_http2_async(
        self: *TcpConnection,
        stream_id: u32,
    ) !http_response.AsyncResponse {
        const index = self.h2.connection.streams.find(stream_id) orelse
            return error.StreamClosed;
        self.h2_async_contexts[index] = .{
            .connection = self,
            .stream_id = stream_id,
        };
        return self.h2_async_states[index].arm(.{
            .context = &self.h2_async_contexts[index],
            .complete_fn = complete_http2_async_response,
            .wake_fn = wake_http2_async_response,
            .sleep_fn = sleep_http2_response,
            .sleep_complete_fn = sleep_complete_http2_response,
        });
    }

    fn sleep_complete_http2_response(
        context: *anyopaque,
        delay_ms: u64,
        token: http_response.AsyncResponse,
        status: []const u8,
        headers: []const u8,
        body: []const u8,
    ) void {
        const async_context: *Http2AsyncContext = @ptrCast(@alignCast(context));
        const self = async_context.connection;
        self.park_http2(async_context.stream_id, delay_ms, .{ .complete = .{
            .token = token,
            .status = status,
            .headers = headers,
            .body = body,
        } }) catch {
            const callbacks = self.http2_callbacks();
            self.h2.reset_stream(async_context.stream_id, .internal_error, callbacks) catch
                close_connection(self);
        };
    }

    fn sleep_http2_response(
        context: *anyopaque,
        delay_ms: u64,
        resume_ctx: *anyopaque,
        resume_fn: SleepResume,
    ) void {
        const async_context: *Http2AsyncContext = @ptrCast(@alignCast(context));
        const self = async_context.connection;
        self.park_http2(async_context.stream_id, delay_ms, .{ .handler = .{
            .context = resume_ctx,
            .callback = resume_fn,
        } }) catch {
            const callbacks = self.http2_callbacks();
            self.h2.reset_stream(async_context.stream_id, .internal_error, callbacks) catch
                close_connection(self);
        };
    }

    fn complete_http2_async_response(
        context: *anyopaque,
        status: []const u8,
        headers: []const u8,
        body: []const u8,
    ) !void {
        const async_context: *Http2AsyncContext = @ptrCast(@alignCast(context));
        const self = async_context.connection;
        if (self.closing or self.close_complete) return error.ConnectionClosed;
        const callbacks = self.http2_callbacks();
        const target = self.http2_response_target(async_context.stream_id);
        const code = http_response.status_code(status) orelse return error.InvalidStatus;
        self.h2.send_response(
            async_context.stream_id,
            status,
            headers,
            body,
            callbacks,
        ) catch |err| {
            self.h2.reset_stream(
                async_context.stream_id,
                .internal_error,
                callbacks,
            ) catch close_connection(self);
            return err;
        };
        if (target) |view| log_request(self, view.method, view.path, code);
    }

    fn wake_http2_async_response(_: *anyopaque) void {
        // HTTP/2 reads remain armed while other streams await completion.
    }

    /// Returns the request method before the parser consumes the request line.
    fn peek_method(buffer: []const u8) ?[]const u8 {
        const space = std.mem.indexOfScalar(u8, buffer, ' ') orelse return null;
        if (space == 0) return null;
        return buffer[0..space];
    }

    fn route_http_data(self: *TcpConnection, data: []const u8) void {
        // Re-arm the idle/header deadline after every parse or dispatch exit;
        // the partial-request check sees the post-dispatch parser state.
        defer self.touch_activity();
        // The outer TLS drain may already own a batch. Otherwise begin one
        // only when the parser proves another request follows, preserving the
        // single-request direct-send fast path.
        var batching = self.write_batch_depth != 0;
        if (batching) begin_write_batch(self);
        defer {
            if (batching) end_write_batch(self);
        }

        if (self.streaming_active) {
            self.append_streaming_data(data);
            return;
        }
        if (self.dispatch_suspended) {
            // SSE keeps reads armed to detect disconnects. An outstanding
            // read can also finish after the next pipelined handler parks.
            // Buffer it within the ingress window and let read_paused disarm.
            if (data.len > self.request_buffer.len - self.request_len) {
                close_connection(self);
                return;
            }
            @memcpy(self.request_buffer[self.request_len..][0..data.len], data);
            self.request_len += data.len;
            return;
        }
        const available = self.request_buffer.len - self.request_len;
        if (data.len > available) {
            switch (self.parser.state) {
                .body, .chunk_size, .chunk_ext, .chunk_data, .chunk_crlf, .chunk_trailer => {
                    self.reject_payload_too_large();
                },
                else => self.reject_headers_too_large(),
            }
            return;
        }

        @memcpy(self.request_buffer[self.request_len .. self.request_len + data.len], data);
        self.request_len += data.len;

        while (self.request_len > 0 and !self.closing) {
            if (!self.streaming_candidate and self.parser.state == .method) {
                if (peek_method(self.request_buffer[0..self.request_len])) |stream_method| {
                    const parsed = radix.HttpMethod.parse(stream_method);
                    if (parsed == .post or parsed == .put or parsed == .patch) {
                        self.streaming_candidate = true;
                    }
                }
            }
            if (self.streaming_candidate) {
                const head = http_parser.consume_head(
                    &self.parser,
                    &self.req,
                    self.request_buffer[0..self.request_len],
                );
                if (head.ready) |ready| {
                    self.streaming_candidate = false;
                    const method = radix.HttpMethod.parse(self.req.method);
                    if (method == .post or method == .put or method == .patch or method == .any) {
                        self.req.extra_param_names = self.route_param_names;
                        self.req.extra_param_values = self.route_param_values;
                        self.req.extra_param_count = 0;
                        if (self.router.match_request(&self.req, method)) |matched| {
                            if (matched.handler) |handler| switch (handler) {
                                .streaming => |route_ptr| {
                                    http_parser.commit_streaming_head(&self.parser, &self.req);
                                    self.begin_http1();
                                    observe.route(&self.req, matched.template);
                                    self.start_streaming_request(
                                        ready,
                                        @ptrCast(@alignCast(route_ptr)),
                                    );
                                    return;
                                },
                                else => {},
                            };
                        }
                    }
                    _ = http_parser.commit_head(&self.parser, &self.req, head);
                } else if (head.buffered_failure != null) {
                    self.streaming_candidate = false;
                    _ = http_parser.commit_head(&self.parser, &self.req, head);
                } else switch (self.parser.state) {
                    .body, .chunk_size, .chunk_ext, .chunk_data, .chunk_crlf, .chunk_trailer, .error_invalid, .error_headers_too_large, .error_too_large => {},
                    else => {
                        self.handle_expect_continue();
                        return;
                    },
                }
            }

            const consumed = http_parser.consume(
                &self.parser,
                &self.req,
                self.request_buffer[0..self.request_len],
            );

            if (self.parser.state == .error_invalid) {
                self.reject_http("400 Bad Request", "Bad Request");
                return;
            }
            if (self.parser.state == .error_headers_too_large) {
                self.reject_headers_too_large();
                return;
            }
            if (self.parser.state == .error_too_large) {
                self.reject_payload_too_large();
                return;
            }
            if (self.parser.state != .done) {
                self.handle_expect_continue();
                return;
            }
            self.streaming_candidate = false;

            const close_requested = self.req.header_has_token("Connection", "close");
            if (!batching and consumed < self.request_len) {
                begin_write_batch(self);
                batching = true;
            }
            self.dispatch_request();
            if (self.closing or self.close_when_drained) return;
            if (self.dispatch_suspended) {
                // Keep the whole ingress window for the next pipelined request.
                if (self.stream_producer == &produce_sse) {
                    self.retire_sse_head(consumed);
                    self.pending_request_consumed = 0;
                } else {
                    self.pending_request_consumed = consumed;
                }
                self.pending_close_requested = close_requested;
                return;
            }

            if (self.protocol_state == .websocket) {
                if (consumed < self.request_len) {
                    self.ws.on_data(self.request_buffer[consumed..self.request_len]);
                }
                self.request_len = 0;
                return;
            }

            if (self.draining or close_requested) {
                close_after_flush(self);
                return;
            }

            self.retire_http1_request(consumed);
        }
    }

    fn retire_http1_request(self: *TcpConnection, consumed: usize) void {
        const remaining = self.request_len - consumed;
        if (remaining != 0 and consumed != 0) {
            std.mem.copyForwards(
                u8,
                self.request_buffer[0..remaining],
                self.request_buffer[consumed..self.request_len],
            );
        }
        self.request_len = remaining;
        self.req = .{};
        http_parser.reset(&self.parser);
        self.expect_continue_sent = false;
        self.suppress_response_body = false;
    }

    fn retire_sse_head(self: *TcpConnection, consumed: usize) void {
        const exchange = self.req.observation;
        const worker = exchange.worker orelse return self.retire_http1_request(consumed);
        var path: []const u8 = "";
        if (worker.access_log != null) {
            const slot: *sse.Slot = @ptrCast(@alignCast(self.stream_context.?));
            // Anything longer than a whole line always fails the log bound.
            const saved = slot.access_path[0..@min(self.req.path.len, slot.access_path.len)];
            @memcpy(saved, self.req.path[0..saved.len]);
            path = saved;
        }
        const method = radix.HttpMethod.parse(self.req.method);
        self.retire_http1_request(consumed);
        self.req.observation = exchange;
        self.req.method = if (method) |known| known.name() else "_OTHER";
        self.req.path = path;
    }

    /// Starts a route-level body sink after the head is structurally ready.
    fn start_streaming_request(
        self: *TcpConnection,
        head: http_parser.HeadReady,
        route: *const request_body.BodyRoute,
    ) void {
        if (self.streaming_active) {
            self.close_streaming_connection("503 Service Unavailable", "Upload already active");
            return;
        }
        if (route.middleware_policy == .reject_legacy and self.router.has_middleware()) {
            self.close_streaming_connection(
                "500 Internal Server Error",
                "Streaming route requires headers-only middleware",
            );
            return;
        }
        if (route.limits.max_active == 0) {
            self.close_streaming_connection("500 Internal Server Error", "Invalid upload limits");
            return;
        }
        const method = radix.HttpMethod.parse(self.req.method);
        if (self.early_data_forbids(method)) {
            var response = Response{ .target = .{ .tcp = self }, .request_body_complete = false };
            response.end_with_headers(
                "425 Too Early",
                "Connection: close\r\n",
                "Early data is limited to safe methods",
            ) catch close_connection(self);
            close_after_flush(self);
            return;
        }

        self.streaming_candidate = false;
        self.req.body = "";
        self.req.extra_param_names = self.route_param_names;
        self.req.extra_param_values = self.route_param_values;
        self.streaming_pending_headers.clear();
        if (self.router.has_middleware()) {
            var response = Response{ .target = .{ .tcp = self }, .request_body_complete = false };
            if (self.router.run_middleware(&self.req, &response) == .stop) {
                self.finish_sync_dispatch(&response);
                close_after_flush(self);
                return;
            }
            self.streaming_pending_headers.capture(&response);
        }
        self.streaming_request = streaming_request_module.StreamingRequest.from_request(&self.req);
        self.streaming_route = route;
        self.body_start = head.header_end;
        self.body_len = self.request_len - head.header_end;
        self.body_decoder = body_decoder.init(head.framing, .{
            .max_body_bytes = route.limits.max_body_bytes,
            .max_header_bytes = self.parser.max_header_bytes,
            .buffered = false,
        });
        const declared: ?u64 = switch (head.framing) {
            .content_length => |length| length,
            else => null,
        };
        self.body_state.reset_for_reuse();
        const control = self.body_state.arm(.{
            .context = self,
            .resume_fn = resume_streaming_body,
            .cancel_fn = cancel_streaming_control,
        }, route.limits, declared) catch |err| {
            self.streaming_route = null;
            const status = if (err == error.BodyTooLarge) "413 Payload Too Large" else "500 Internal Server Error";
            self.close_streaming_connection(status, "Upload refused");
            return;
        };
        const binding = route.sink.begin(route.sink.context, &self.streaming_request, control) catch {
            _ = self.body_state.reject_begin();
            self.streaming_route = null;
            self.close_streaming_connection("500 Internal Server Error", "Upload begin failed");
            return;
        };
        self.streaming_active = true;
        self.dispatch_suspended = true;
        if (self.body_state.accept_begin(binding)) |terminal| {
            self.complete_streaming_terminal(terminal);
            return;
        }
        self.handle_expect_continue();
        // The pump performs its own terminal response and cleanup on failure.
        self.pump_streaming_body() catch {};
    }

    fn append_streaming_data(self: *TcpConnection, data: []const u8) void {
        if (data.len != 0) {
            const used = self.body_start + self.body_len;
            if (data.len > self.request_buffer.len - used) {
                self.fail_streaming(.body_too_large);
                return;
            }
            @memcpy(self.request_buffer[used..][0..data.len], data);
            self.body_len += data.len;
            self.request_len = used + data.len;
        }
        // The pump performs its own terminal response and cleanup on failure.
        self.pump_streaming_body() catch {};
    }

    fn pump_streaming_body(self: *TcpConnection) error{BodyDeliveryFailed}!void {
        if (!self.streaming_active) return;
        const route = self.streaming_route orelse return;
        while (self.body_len > 0) {
            if (self.body_state.readiness == .paused) {
                self.dispatch_suspended = true;
                return;
            }
            const event = body_decoder.next(
                &self.body_decoder,
                self.request_buffer[self.body_start..][0..self.body_len],
            );
            switch (event) {
                .need_more => break,
                .data => |bytes| {
                    self.body_state.prepare_chunk(bytes.len) catch |err| {
                        self.fail_streaming(if (err == error.BodyTooLarge) .body_too_large else .invalid_body);
                        return error.BodyDeliveryFailed;
                    };
                    const binding = self.body_state.binding orelse {
                        self.fail_streaming(.invalid_body);
                        return error.BodyDeliveryFailed;
                    };
                    const progress = route.sink.chunk(binding.context, bytes) catch {
                        const terminal = self.body_state.fail_chunk();
                        self.streaming_abort_reason = null;
                        self.invoke_streaming_cancel(terminal);
                        return error.BodyDeliveryFailed;
                    };
                    const terminal = self.body_state.accept_chunk(progress) catch {
                        const failed = self.body_state.fail_chunk();
                        self.streaming_abort_reason = null;
                        self.invoke_streaming_cancel(failed);
                        return error.BodyDeliveryFailed;
                    };
                    body_decoder.accept_payload(&self.body_decoder, progress.consumed) catch {
                        self.fail_streaming(.invalid_body);
                        return error.BodyDeliveryFailed;
                    };
                    self.compact_streaming_body(progress.consumed);
                    if (terminal) |pending| {
                        self.streaming_abort_reason = null;
                        self.invoke_streaming_terminal(pending);
                        return;
                    }
                    if (self.streaming_abort_reason) |reason| {
                        self.abort_streaming(reason);
                        return;
                    }
                    if (progress.readiness == .paused) {
                        self.dispatch_suspended = true;
                        return;
                    }
                },
                .end => {
                    const terminal = self.body_state.take_end(true, 0) catch {
                        self.fail_streaming(.invalid_body);
                        return error.BodyDeliveryFailed;
                    };
                    self.invoke_streaming_end(terminal.end);
                    return;
                },
                .invalid => {
                    self.fail_streaming(.invalid_body);
                    return error.BodyDeliveryFailed;
                },
                .too_large => {
                    self.fail_streaming(.body_too_large);
                    return error.BodyDeliveryFailed;
                },
            }
        }
        if (self.body_decoder.state == .done) {
            const terminal = self.body_state.take_end(true, 0) catch {
                self.fail_streaming(.invalid_body);
                return error.BodyDeliveryFailed;
            };
            self.invoke_streaming_end(terminal.end);
            return;
        }
        self.dispatch_suspended = false;
    }

    fn compact_streaming_body(self: *TcpConnection, consumed: usize) void {
        if (consumed == 0) return;
        body_decoder.discard_prefix(&self.body_decoder, consumed) catch {
            self.fail_streaming(.invalid_body);
            return;
        };
        const remaining = self.body_len - consumed;
        if (remaining != 0) {
            std.mem.copyForwards(
                u8,
                self.request_buffer[self.body_start..][0..remaining],
                self.request_buffer[self.body_start + consumed ..][0..remaining],
            );
        }
        self.body_len = remaining;
        self.request_len = self.body_start + remaining;
    }

    fn complete_streaming_terminal(self: *TcpConnection, terminal: request_body.BodyTerminal) void {
        const route = self.streaming_route orelse return;
        switch (terminal) {
            .cancel => |cancellation| {
                route.sink.cancel(cancellation.binding.context, cancellation.reason);
                _ = self.body_state.finish_terminal();
                self.close_streaming_connection("400 Bad Request", "Upload canceled");
            },
            .end => {},
        }
    }

    fn invoke_streaming_cancel(self: *TcpConnection, terminal: request_body.BodyTerminal) void {
        const route = self.streaming_route orelse return;
        switch (terminal) {
            .cancel => |cancellation| {
                route.sink.cancel(cancellation.binding.context, cancellation.reason);
                _ = self.body_state.finish_terminal();
                self.streaming_active = false;
                self.streaming_route = null;
                self.body_len = 0;
                if (self.closing) return;
                const status = if (cancellation.reason == .body_too_large)
                    "413 Payload Too Large"
                else if (cancellation.reason == .invalid_body)
                    "400 Bad Request"
                else
                    "500 Internal Server Error";
                self.close_streaming_connection(status, "Upload failed");
            },
            .end => {},
        }
    }

    fn invoke_streaming_terminal(self: *TcpConnection, terminal: request_body.BodyTerminal) void {
        switch (terminal) {
            .end => |binding| self.invoke_streaming_end(binding),
            .cancel => self.invoke_streaming_cancel(terminal),
        }
    }

    fn invoke_streaming_end(self: *TcpConnection, binding: request_body.BodyBinding) void {
        defer _ = self.body_state.finish_terminal();
        const route = self.streaming_route orelse return;
        var response = Response{ .target = .{ .tcp = self } };
        self.streaming_pending_headers.apply(&response);
        route.sink.end(binding.context, &self.streaming_request, &response) catch {
            self.close_streaming_connection("500 Internal Server Error", "Upload end failed");
            return;
        };
        if (!response.is_complete() and !response.is_started()) {
            response.end("500 Internal Server Error", "Handler did not complete the response") catch {
                self.close_streaming_connection("500 Internal Server Error", "Response failed");
                return;
            };
        }
        _ = self.body_state.finish_terminal();
        const consumed = self.body_start + self.body_decoder.mark;
        self.streaming_active = false;
        self.streaming_route = null;
        self.body_len = 0;
        const close_requested = self.req.header_has_token("Connection", "close");
        // A file ends the caller response before the transport finishes it.
        // Keep the request and its observation pinned until the file drains.
        if (response.is_complete() and self.file_body == null and self.buffered_file.file == null) {
            self.finish_streaming_request(consumed);
            if (close_requested) close_after_flush(self);
        } else {
            self.dispatch_suspended = true;
            self.pending_request_consumed = consumed;
            self.pending_close_requested = close_requested;
        }
    }

    fn finish_streaming_request(self: *TcpConnection, consumed: usize) void {
        self.streaming_active = false;
        self.streaming_route = null;
        self.body_len = 0;
        if (consumed > self.request_len) {
            close_connection(self);
            return;
        }
        const remaining = self.request_len - consumed;
        if (remaining != 0) {
            std.mem.copyForwards(
                u8,
                self.request_buffer[0..remaining],
                self.request_buffer[consumed..self.request_len],
            );
        }
        self.request_len = remaining;
        self.req = .{};
        http_parser.reset(&self.parser);
        self.expect_continue_sent = false;
        self.suppress_response_body = false;
        self.dispatch_suspended = false;
        if (remaining != 0 and !self.draining and !self.close_when_drained) self.route_http_data(&.{});
    }

    fn fail_streaming(self: *TcpConnection, reason: request_body.BodyCancelReason) void {
        if (self.streaming_route) |route| {
            if (self.body_state.request_cancel(reason)) |terminal| {
                switch (terminal) {
                    .cancel => |cancellation| {
                        route.sink.cancel(cancellation.binding.context, cancellation.reason);
                        _ = self.body_state.finish_terminal();
                    },
                    .end => {},
                }
            }
        }
        const status = if (reason == .body_too_large)
            "413 Payload Too Large"
        else if (reason == .invalid_body)
            "400 Bad Request"
        else
            "500 Internal Server Error";
        self.close_streaming_connection(status, "Upload failed");
    }

    /// Releases an H1 streaming body after close, reset, or protocol switch.
    ///
    /// The active callback path owns the terminal callback while a chunk is
    /// borrowed; in that case the reason is deferred until the callback exits.
    fn abort_streaming(self: *TcpConnection, reason: request_body.BodyCancelReason) void {
        if (!self.streaming_active and self.body_state.phase == .inactive) return;
        if (self.body_state.phase == .begin or self.body_state.phase == .chunk) {
            _ = self.body_state.request_cancel(reason);
            self.streaming_abort_reason = reason;
            return;
        }
        if (self.streaming_route) |route| {
            if (self.body_state.request_cancel(reason)) |terminal| {
                switch (terminal) {
                    .cancel => |cancellation| route.sink.cancel(cancellation.binding.context, cancellation.reason),
                    .end => {},
                }
            }
            _ = self.body_state.finish_terminal();
        }
        self.streaming_active = false;
        self.streaming_route = null;
        self.streaming_candidate = false;
        self.streaming_pending_headers.clear();
        self.body_start = 0;
        self.body_len = 0;
        self.streaming_abort_reason = null;
        self.body_state.reset_for_reuse();
    }

    fn close_streaming_connection(self: *TcpConnection, status: []const u8, body: []const u8) void {
        self.streaming_active = false;
        self.streaming_route = null;
        self.body_len = 0;
        self.body_state.reset_for_reuse();
        self.dispatch_suspended = false;
        var response = Response{ .target = .{ .tcp = self } };
        response.end_with_headers(status, "Connection: close\r\n", body) catch {
            close_connection(self);
            return;
        };
        close_after_flush(self);
        self.request_len = 0;
        self.req = .{};
        http_parser.reset(&self.parser);
    }

    fn resume_streaming_body(context: *anyopaque) error{BodyDeliveryFailed}!void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (!self.streaming_active) return error.BodyDeliveryFailed;
        try self.pump_streaming_body();
        if (self.streaming_active and self.body_state.readiness == .ready and
            !self.dispatch_suspended and !self.read_active and !self.closing)
        {
            self.arm_read();
        }
    }

    fn cancel_streaming_control(context: *anyopaque) void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        self.fail_streaming(.cancelled);
    }

    fn begin_http1(self: *TcpConnection) void {
        if (self.observer) |worker| return observe.begin(worker, &self.req, .http1);
        if (module_options.metrics) {
            if (self.metrics) |registry| registry.add(.http_requests, 1);
        }
    }

    fn dispatch_request(self: *TcpConnection) void {
        var response = Response{ .target = .{ .tcp = self }, .sse_pool = self.router.sse_pool };
        const method = radix.HttpMethod.parse(self.req.method);
        self.suppress_response_body = method == .head;

        self.begin_http1();

        if (self.early_data_forbids(method)) {
            // RFC 8470: tell the client to retry once the handshake confirms.
            response.end_with_headers(
                "425 Too Early",
                "Connection: close\r\n",
                "Early data is limited to safe methods",
            ) catch close_connection(self);
            return;
        }

        if (!self.req.valid_query_content_type()) {
            response.end("400 Bad Request", "QUERY requires a valid Content-Type") catch
                close_connection(self);
            return;
        }
        self.req.extra_param_names = self.route_param_names;
        self.req.extra_param_values = self.route_param_values;
        self.req.extra_param_count = 0;
        const route = self.router.match_request(&self.req, method);
        if (route) |matched| observe.route(&self.req, matched.template);
        if (self.router.run_middleware(&self.req, &response) == .stop) {
            self.finish_sync_dispatch(&response);
            return;
        }

        if (method == .options and std.mem.eql(u8, self.req.path, "*")) {
            response.end("204 No Content", "") catch close_connection(self);
            return;
        }

        const matched_route = route orelse {
            response.end("404 Not Found", "Route not found") catch close_connection(self);
            return;
        };

        const websocket_intent = matched_route.ws_behavior != null and method == .get and
            (self.req.get_header("Upgrade") != null or self.req.header_has_token("Connection", "upgrade"));
        if (websocket_intent) {
            self.ws = WebSocket{ .conn = self, .pubsub = self.pubsub };
            self.ws.upgrade(&self.req, &response, matched_route.ws_behavior.?);
            return;
        }

        if (matched_route.handler) |handler| {
            self.invoke_handler(handler, &response);
            return;
        }

        if (method == .options) {
            self.send_method_response(&response, matched_route.allowed_methods, "204 No Content", "");
            return;
        }

        if (matched_route.ws_behavior != null and method == .get) {
            response.end_with_headers(
                "426 Upgrade Required",
                "Connection: close\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n",
                "WebSocket upgrade required",
            ) catch {
                close_connection(self);
                return;
            };
            close_after_flush(self);
            return;
        }

        self.send_method_response(&response, matched_route.allowed_methods, "405 Method Not Allowed", "Method Not Allowed");
    }

    fn invoke_handler(self: *TcpConnection, handler: radix.RouteHandler, response: *Response) void {
        switch (handler) {
            .synchronous => |callback| {
                callback(&self.req, response);
                self.finish_sync_dispatch(response);
            },
            .contextual => |binding| {
                binding.callback(binding.context, &self.req, response);
                self.finish_sync_dispatch(response);
            },
            .asynchronous => |callback| {
                const token = self.async_response_state.arm(self.async_target());
                callback(&self.req, token);
                self.dispatch_suspended = token.is_pending();
            },
            .contextual_async => |binding| {
                const token = self.async_response_state.arm(self.async_target());
                binding.callback(binding.context, &self.req, token);
                self.dispatch_suspended = token.is_pending();
            },
            .streaming => {
                response.end_best_effort("501 Not Implemented", "Streaming route is HTTP/1.1 only");
            },
        }
    }

    fn finish_sync_dispatch(self: *TcpConnection, response: *Response) void {
        if (self.buffered_file.file != null) {
            self.dispatch_suspended = true;
            return;
        }
        if (response.is_complete()) {
            // A handler that ended its own streaming response leaves no
            // producer behind; clear any armed one defensively.
            self.clear_stream();
            return;
        }
        if (self.stream_producer != null) {
            // A session can receive tokens and close inside its own handler.
            // Pump them here, before the request parser records its suspension.
            if (self.stream_producer == &produce_sse and self.step_stream() == .done) return;
            // The producer owns completion and resumes dispatch on finish.
            self.dispatch_suspended = true;
            return;
        }
        if (response.is_started()) {
            close_after_flush(self);
            return;
        }
        response.end("500 Internal Server Error", "Handler did not complete the response") catch
            close_connection(self);
    }

    /// Arms a drained chunked body and pumps it once; true when finished.
    pub fn start_stream(
        self: *TcpConnection,
        context: *anyopaque,
        producer: http_response.StreamProducer,
        close_after: bool,
    ) bool {
        self.stream_context = context;
        self.stream_producer = producer;
        self.stream_close_after = close_after;
        return self.step_stream() == .done;
    }

    /// Advances the active producer once, clearing it when it finishes.
    fn step_stream(self: *TcpConnection) http_response.StreamStatus {
        const producer = self.stream_producer orelse return .done;
        const context = self.stream_context.?;
        if (self.closing or self.close_when_drained) {
            self.clear_stream();
            return .done;
        }

        const owns_file = self.buffered_file.file != null;
        if (owns_file) {
            self.buffered_file.chunk_limit = self.file_chunk_limit();
            // One bounded file read must leave a completion to pull its next window.
            self.begin_write_batch();
        }
        defer if (owns_file) self.end_write_batch();
        var response = Response{
            .target = .{ .tcp = self },
            .state = .streaming,
            .close_after_end = self.stream_close_after,
            .stream_framing = if (owns_file) .fixed_length else .chunked,
        };
        const status = producer(context, &response) catch {
            close_connection(self);
            return .done;
        };
        if (response.is_complete()) {
            self.clear_stream();
            return .done;
        }
        if (status == .done) close_connection(self);
        return status;
    }

    /// Re-invokes the active producer after queued output drained.
    pub fn pump_stream_body(self: *TcpConnection) void {
        if (self.stream_producer == null or self.closing) return;
        if (self.step_stream() == .done) self.resume_async_dispatch();
    }

    fn clear_stream(self: *TcpConnection) void {
        if (self.stream_producer == &produce_sse) {
            const slot: *sse.Slot = @ptrCast(@alignCast(self.stream_context.?));
            slot.release();
        }
        self.stream_producer = null;
        self.stream_context = null;
        self.stream_close_after = false;
        file_transfer.close(&self.buffered_file);
    }

    /// Maximum encoded SSE record that fits in a single HTTP/1.1 chunk.
    pub fn sse_http1_record_capacity(self: *const TcpConnection) usize {
        const chunk_overhead = 18;
        if (self.ssl == null) return self.write_queue.len -| chunk_overhead;
        // Chunk head, body, and CRLF are each passed to the TLS writer.
        return @min(tls_plaintext_record_capacity, self.write_queue.len -| (chunk_overhead + 3 * tls_record_overhead));
    }

    /// Binds a slot to the same stream writer used for drain and window wakes.
    pub fn sse_binding(self: *TcpConnection, stream_id: u32) sse.Binding {
        return .{
            .context = self,
            .stream_id = stream_id,
            .wake = wake_sse,
            .abort = abort_sse,
            .occupancy = sse_occupancy,
        };
    }

    fn wake_sse(context: *anyopaque, stream_id: u32) void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (stream_id == 0) {
            if (self.dispatch_suspended) self.pump_stream_body();
            return;
        }
        const index = self.h2.connection.streams.find(stream_id) orelse return;
        _ = self.step_http2_stream(index);
    }

    fn abort_sse(context: *anyopaque, stream_id: u32) void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (stream_id == 0) return close_connection(self);
        abort_http2_response(self, stream_id);
    }

    fn sse_occupancy(context: *anyopaque, _: u32) usize {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        const bio = self.network_bio orelse return self.write_len;
        return self.write_len +| @as(usize, @intCast(c.BIO_ctrl_pending(bio)));
    }

    /// Pulls complete HTTP/1 chunks or HTTP/2 fragments from an active SSE queue.
    pub fn produce_sse(context: *anyopaque, response: *Response) !http_response.StreamStatus {
        const slot: *sse.Slot = @ptrCast(@alignCast(context));
        while (slot.peek()) |record| {
            var count = record.len;
            if (response.target == .http2) {
                // The SSE producer is armed only on TCP-owned HTTP/2 streams.
                const target = response.target.http2;
                const conn: *TcpConnection = @ptrCast(@alignCast(target.context));
                const index = conn.h2.connection.streams.find(target.stream_id) orelse return error.StreamClosed;
                const limit = conn.http2_data_chunk_limit(index);
                count = if (slot.retry_size == 0) @min(count, limit) else slot.retry_size;
                if (count == 0 or count > limit) return .pending;
            }
            const written = switch (response.target) {
                .tcp => |conn| chunked.send_chunk_mode(conn, record[0..count], .sse),
                .http2 => response.write_chunk(record[0..count]),
                .http3 => return error.SseUnsupported,
            };
            written catch |err| {
                if (err != error.WouldBlock) return err;
                if (response.target == .http2) slot.retry_size = count;
                return .pending;
            };
            slot.retry_size = 0;
            slot.consume(count);
        }
        if (!slot.closing) return .pending;
        response.end_chunks() catch |err| {
            if (err == error.WouldBlock) return .pending;
            return err;
        };
        return .done;
    }

    fn file_chunk_limit(self: *const TcpConnection) usize {
        const free = self.write_queue.len - self.write_len;
        if (self.ssl == null) return free;
        const bio = self.network_bio orelse return 0;
        const pending: usize = @intCast(c.BIO_ctrl_pending(bio));
        if (pending >= free or tls_record_overhead >= free - pending) return 0;
        return @min(tls_plaintext_record_capacity, free - pending - tls_record_overhead);
    }

    const http1_async_ops: http_response.AsyncOptionalOps = .{
        .sleep = sleep_http1_response,
        .complete_writer = complete_async_writer,
    };

    fn async_target(self: *TcpConnection) http_response.AsyncTarget {
        return .{
            .context = self,
            .complete_fn = complete_async_response,
            .wake_fn = wake_async_dispatch,
            .optional_ops = &http1_async_ops,
            .sleep_complete_fn = sleep_complete_http1_response,
        };
    }

    fn sleep_complete_http1_response(
        context: *anyopaque,
        delay_ms: u64,
        token: http_response.AsyncResponse,
        status: []const u8,
        headers: []const u8,
        body: []const u8,
    ) void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        self.park_slot(0, delay_ms, .{ .complete = .{
            .token = token,
            .status = status,
            .headers = headers,
            .body = body,
        } }) catch close_connection(self);
    }

    fn sleep_http1_response(
        context: *anyopaque,
        delay_ms: u64,
        resume_ctx: *anyopaque,
        resume_fn: SleepResume,
    ) void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        self.park_slot(0, delay_ms, .{ .handler = .{
            .context = resume_ctx,
            .callback = resume_fn,
        } }) catch close_connection(self);
    }

    fn complete_async_response(
        context: *anyopaque,
        status: []const u8,
        headers: []const u8,
        body: []const u8,
    ) !void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (self.closing or self.close_complete) return error.ConnectionClosed;
        var response = Response{ .target = .{ .tcp = self } };
        response.end_with_headers(status, headers, body) catch |err| {
            close_connection(self);
            return err;
        };
    }

    fn complete_async_writer(
        context: *anyopaque,
        status: []const u8,
        headers: []const u8,
        render_context: *anyopaque,
        render: http_response.AsyncRenderFn,
    ) !void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (self.close_complete) return error.ConnectionClosed;
        try http_response.write_http1_rendered(self, status, headers, render_context, render);
    }

    fn wake_async_dispatch(context: *anyopaque) void {
        const self: *TcpConnection = @ptrCast(@alignCast(context));
        if (!self.dispatch_suspended or self.closing) return;
        self.resume_async_dispatch();
    }

    pub fn resume_async_dispatch(self: *TcpConnection) void {
        self.dispatch_suspended = false;
        const consumed = self.pending_request_consumed;
        self.pending_request_consumed = 0;
        if (self.close_when_drained) {
            self.pending_close_requested = false;
            return;
        }
        if (consumed > self.request_len) {
            close_connection(self);
            return;
        }
        if (self.draining or self.pending_close_requested) {
            self.pending_close_requested = false;
            close_after_flush(self);
            return;
        }

        self.retire_http1_request(consumed);
        self.route_http_data(&.{});

        if (!self.read_paused() and !self.closing and !self.close_when_drained) {
            if (self.ssl) |ssl| self.drain_tls_plaintext(ssl);
        }

        self.touch_activity();
        if (!self.read_paused() and !self.closing and !self.close_when_drained and
            !self.read_active)
        {
            self.arm_read();
        }
    }

    /// Bounds one socket read by the free streaming ingress window.
    fn streaming_read_capacity(self: *const TcpConnection) usize {
        if (!self.streaming_active) return self.read_buffer.len;
        const used = self.body_start + self.body_len;
        if (used > self.request_buffer.len) return 0;
        return @min(self.read_buffer.len, self.request_buffer.len - used);
    }

    fn arm_read(self: *TcpConnection) void {
        if (self.read_active or self.read_paused() or self.closing) return;
        const capacity = self.streaming_read_capacity();
        if (capacity == 0) return;
        self.read_active = true;
        self.socket.read(
            self.loop,
            &self.read_completion,
            .{ .slice = self.read_buffer[0..capacity] },
            TcpConnection,
            self,
            on_read_complete,
        );
    }

    fn read_paused(self: *const TcpConnection) bool {
        return self.dispatch_suspended and self.stream_producer != &produce_sse;
    }

    fn send_method_response(
        self: *TcpConnection,
        response: *Response,
        allowed_methods: u16,
        status: []const u8,
        body: []const u8,
    ) void {
        var allow_value_buffer: [64]u8 = undefined;
        const allow_value = radix.format_allowed_methods(allowed_methods, &allow_value_buffer) catch {
            close_connection(self);
            return;
        };
        var allow_header_buffer: [80]u8 = undefined;
        const allow_header = std.fmt.bufPrint(
            &allow_header_buffer,
            "Allow: {s}\r\n",
            .{allow_value},
        ) catch {
            close_connection(self);
            return;
        };
        response.end_with_headers(status, allow_header, body) catch close_connection(self);
    }

    fn handle_expect_continue(self: *TcpConnection) void {
        if (self.expect_continue_sent or self.closing) return;

        if (!self.streaming_active) {
            switch (self.parser.state) {
                .body, .chunk_size, .chunk_ext, .chunk_data, .chunk_crlf, .chunk_trailer => {},
                else => return,
            }
        }

        const expect_count = self.req.count_headers("Expect");
        if (expect_count == 0) return;
        const expect = self.req.get_unique_header("Expect") orelse "";
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, expect, " \t"), "100-continue")) {
            if (!self.streaming_active) self.begin_http1();
            self.reject_http("417 Expectation Failed", "Expectation Failed");
            return;
        }

        self.write_data("HTTP/1.1 100 Continue\r\n\r\n") catch {
            close_connection(self);
            return;
        };
        self.expect_continue_sent = true;
    }

    fn reject_http(self: *TcpConnection, status: []const u8, body: []const u8) void {
        var response = Response{ .target = .{ .tcp = self } };
        response.end_with_headers(status, "Connection: close\r\n", body) catch {
            close_connection(self);
            return;
        };
        close_after_flush(self);
    }

    /// Sends the structured 413 document describing the configured body limit.
    fn reject_payload_too_large(self: *TcpConnection) void {
        // A length rejection follows structural validation but can precede
        // the buffered parser's publication of overflow header views.
        http_parser.commit_streaming_head(&self.parser, &self.req);
        self.begin_http1();
        var buffer: [http_rejection.max_document_bytes]u8 = undefined;
        const body = self.reject_policy.payload_too_large(&buffer);
        self.reject_http_json("413 Payload Too Large", body);
    }

    /// Sends the structured 431 document describing the configured header limit.
    fn reject_headers_too_large(self: *TcpConnection) void {
        var buffer: [http_rejection.max_document_bytes]u8 = undefined;
        const body = self.reject_policy.headers_too_large(&buffer);
        self.reject_http_json("431 Request Header Fields Too Large", body);
    }

    fn reject_http_json(self: *TcpConnection, status: []const u8, body: []const u8) void {
        var response = Response{ .target = .{ .tcp = self } };
        response.end_with_headers(
            status,
            "Content-Type: application/json; charset=utf-8\r\nConnection: close\r\n",
            body,
        ) catch {
            close_connection(self);
            return;
        };
        close_after_flush(self);
    }

    fn flush_tls_out(self: *TcpConnection, mode: tcp_file.WriteMode) !void {
        if (self.ssl == null) return;
        const network_bio = self.network_bio orelse return error.TlsUnavailable;

        while (c.BIO_ctrl_pending(network_bio) > 0) {
            const available = self.write_queue.len - self.write_len;
            if (available == 0) return;

            const pending: usize = @intCast(c.BIO_ctrl_pending(network_bio));
            const read_len = @min(pending, @min(self.tls_write_buffer.len, available));
            const read_bytes = c.BIO_read(network_bio, &self.tls_write_buffer, @intCast(read_len));
            if (read_bytes <= 0) return error.TlsWriteFailed;

            const encrypted = self.tls_write_buffer[0..@intCast(read_bytes)];
            try tcp_file.enqueue_plain_parts(self, &.{encrypted}, mode);
        }
    }

    /// Reserve the whole response before emitting the first TLS record, even
    /// when the fields need several passes through bounded scratch.
    pub fn preflight_tls_write(self: *TcpConnection, plain_len: usize, record_count: usize) !void {
        const network_bio = self.network_bio orelse return error.TlsUnavailable;
        if (plain_len > self.write_queue.len) return error.WouldBlock;
        const pending: usize = @intCast(c.BIO_ctrl_pending(network_bio));
        if (record_count > self.write_queue.len / tls_record_overhead) return error.WouldBlock;
        const overhead = tls_record_overhead * record_count;
        if (overhead > self.write_queue.len - plain_len) return error.WouldBlock;
        const required = plain_len + overhead;
        if (pending > self.write_queue.len - required) return error.WouldBlock;
        if (self.write_batch_depth != 0 and
            required + pending > self.write_queue.len - self.write_len)
        {
            tcp_file.flush_batched(self);
            if (self.closing) return error.ConnectionClosed;
        }
        if (required + pending > self.write_queue.len - self.write_len) return error.WouldBlock;
    }

    pub fn write_tls_parts(self: *TcpConnection, parts: []const []const u8, mode: tcp_file.WriteMode) !void {
        var plain_len: usize = 0;
        var record_count: usize = 0;
        for (parts) |part| {
            if (part.len > self.write_queue.len - plain_len) return error.WouldBlock;
            plain_len += part.len;

            const part_records = std.math.divCeil(
                usize,
                part.len,
                tls_plaintext_record_capacity,
            ) catch return error.WouldBlock;
            if (part_records > std.math.maxInt(usize) - record_count) return error.WouldBlock;
            record_count += part_records;
        }

        // Small frame headers, payloads, and suffixes fit in one TLS record.
        // Use the same ciphertext capacity checks as the scatter/gather path.
        var coalesced: [512]u8 = undefined;
        var record: [1][]const u8 = undefined;
        var record_parts = parts;
        if (mode == .sse and record_count > 1 and plain_len <= coalesced.len) {
            var offset: usize = 0;
            for (parts) |part| {
                @memcpy(coalesced[offset..][0..part.len], part);
                offset += part.len;
            }
            record = .{coalesced[0..plain_len]};
            record_parts = &record;
            record_count = 1;
        }

        try self.preflight_tls_write(plain_len, record_count);
        try self.write_preflighted_tls_parts(record_parts, mode);
    }

    /// Emit records from one reservation. Only call after preflighting the
    /// aggregate length and record count, before returning to the event loop.
    pub fn write_preflighted_tls_parts(self: *TcpConnection, record_parts: []const []const u8, mode: tcp_file.WriteMode) !void {
        const ssl = self.ssl orelse return error.TlsUnavailable;
        for (record_parts) |part| {
            var offset: usize = 0;
            while (offset < part.len) {
                const remaining = part.len - offset;
                const chunk_len: c_int = @intCast(@min(remaining, tls_plaintext_record_capacity));
                const written = c.SSL_write(ssl, part[offset..].ptr, chunk_len);
                if (written <= 0) {
                    const ssl_error = c.SSL_get_error(ssl, written);
                    if (ssl_error != c.SSL_ERROR_WANT_WRITE) return error.TlsWriteFailed;
                    try self.flush_tls_out(mode);
                    continue;
                }
                offset += @intCast(written);
                try self.flush_tls_out(mode);
            }
        }
    }

    fn begin_tls_shutdown(self: *TcpConnection) !void {
        if (self.tls_shutdown_started or !self.is_tls_handshake_done) return;
        const ssl = self.ssl orelse return;
        self.tls_shutdown_started = true;

        const result = c.SSL_shutdown(ssl);
        if (result < 0) {
            const ssl_error = c.SSL_get_error(ssl, result);
            if (ssl_error != c.SSL_ERROR_WANT_READ and ssl_error != c.SSL_ERROR_WANT_WRITE) {
                return error.TlsShutdownFailed;
            }
        }
        try self.flush_tls_out(.standard);
    }

    pub fn start_write(self: *TcpConnection) void {
        if (self.write_batch_depth != 0) return;
        self.arm_write();
    }

    /// Arms the current ring without consulting the batch depth.
    ///
    /// Only the batch flusher uses this on the fallback path after a partial
    /// direct send, so the completion can drain the remainder.
    pub fn arm_write(self: *TcpConnection) void {
        if (self.is_writing or self.write_len == 0 or self.closing) return;

        const contiguous_len = @min(self.write_len, self.write_queue.len - self.write_head);
        self.write_in_flight_len = contiguous_len;
        self.is_writing = true;
        self.socket.write(
            self.loop,
            &self.write_completion,
            .{ .slice = self.write_queue[self.write_head .. self.write_head + contiguous_len] },
            TcpConnection,
            self,
            on_write_complete,
        );
    }

    /// Starts a write batch for one read completion.
    ///
    /// Pipelined HTTP/1 responses and consecutive WebSocket frames append to
    /// the bounded send ring without arming a completion per frame; the
    /// outermost `end_write_batch` flushes them with one socket write.
    pub fn begin_write_batch(conn: *TcpConnection) void {
        if (conn.write_batch_depth != std.math.maxInt(u8)) conn.write_batch_depth += 1;
    }

    /// Ends one write batch and flushes when no enclosing batch remains.
    pub fn end_write_batch(conn: *TcpConnection) void {
        if (conn.write_batch_depth == 0) return;
        conn.write_batch_depth -= 1;
        if (conn.write_batch_depth != 0) return;
        tcp_file.flush_batched(conn);
        // A direct batch flush can empty the ring without running the write
        // completion, so settle backpressure here after handlers have returned.
        if (!conn.closing) settle_backpressure(conn);
    }

    /// Copies one plaintext slice into the bounded transport write path.
    pub fn write_data(self: *TcpConnection, data: []const u8) !void {
        try tcp_file.write_data_parts(self, &.{data});
    }

    /// Streams an owned regular file as the response body at the kernel boundary.
    ///
    /// Returns `error.ZeroCopyUnavailable` without taking ownership when TLS
    /// owns the stream, when the peer only expects headers, or on a platform
    /// whose completion port the transport cannot observe. On success the
    /// connection owns `file` and closes it when the body drains. The caller
    /// must not retain or close `file` after a successful call. `pending` and
    /// `headers` are queued-scratch and caller fields; they are copied into the
    /// write ring as scatter parts.
    pub fn begin_file_response(
        self: *TcpConnection,
        status: []const u8,
        pending: []const u8,
        headers: []const u8,
        file: std.Io.File,
        offset: u64,
        length: u64,
        close_after: bool,
    ) !void {
        if (comptime !zero_copy.kernel_send_supported) return error.ZeroCopyUnavailable;
        if (self.ssl != null) return error.ZeroCopyUnavailable;
        if (self.file_body != null) return error.FileBodyAlreadyActive;
        if (self.buffered_file.file != null) return error.FileBodyAlreadyActive;

        var framing_buffer: [128]u8 = undefined;
        const framing = try http_status.format_http1_framing(&framing_buffer, status, length);
        const code = http_response.status_code(status) orelse return error.InvalidStatus;

        // HEAD keeps the transfer length but never streams body bytes.
        if (length == 0 or self.suppress_response_body) {
            try http_response.write_http1_parts(self, framing, pending, headers, "");
            file.close(self.io);
            observe.finish(&self.req, code, self.peer_ip());
            if (close_after) close_after_flush(self);
            return;
        }

        // Ownership precedes the head write so neither the direct-send path nor
        // a batched direct flush can finish the head without arming the
        // completion that pumps the body.
        self.file_body = file;
        self.file_offset = offset;
        self.file_remaining = length;
        self.file_close_after = close_after;
        // HTTP/1 responses are ordered: hold pipelined dispatch until the body
        // drains so no later response can interleave with the file bytes.
        self.dispatch_suspended = true;
        http_response.write_http1_parts(self, framing, pending, headers, "") catch |err| {
            // The transfer never started, so the caller still owns `file`.
            self.file_body = null;
            self.file_remaining = 0;
            self.file_close_after = false;
            self.dispatch_suspended = false;
            return err;
        };
        self.req.observation.status = code;
    }

    /// Accepts the descriptor only after the complete known-length head is queued.
    pub fn begin_buffered_file_response(
        self: *TcpConnection,
        status: []const u8,
        pending: []const u8,
        headers: []const u8,
        source: http_response.FileSource,
        close_after: bool,
    ) !void {
        if (self.closing or self.close_when_drained) return error.ConnectionClosed;
        if (self.file_body != null or self.buffered_file.file != null or self.stream_producer != null) {
            return error.FileBodyAlreadyActive;
        }
        if (source.buffer.len == 0) return error.InvalidFileSource;
        _ = std.math.add(u64, source.offset, source.length) catch return error.InvalidFileSource;
        if (source.length != 0 and !self.suppress_response_body and
            (self.write_queue.len == 0 or (self.ssl != null and self.write_queue.len <= tls_record_overhead)))
        {
            return error.FileStreamingUnsupported;
        }
        var framing_buffer: [128]u8 = undefined;
        const framing = try http_status.format_http1_framing(&framing_buffer, status, source.length);
        const code = http_response.status_code(status) orelse return error.InvalidStatus;
        self.begin_write_batch();
        defer self.end_write_batch();
        try http_response.write_http1_parts(self, framing, pending, headers, "");
        if (source.length == 0 or self.suppress_response_body) {
            source.file.close(source.io);
            observe.finish(&self.req, code, self.peer_ip());
            if (close_after) close_after_flush(self);
            return;
        }
        self.req.observation.status = code;
        self.buffered_file = .{
            .io = source.io,
            .file = source.file,
            .buffer = source.buffer,
            .offset = source.offset,
            .remaining = source.length,
        };
        self.dispatch_suspended = true;
        _ = self.start_stream(&self.buffered_file, file_transfer.produce, close_after);
    }

    /// Releases a pending response file without touching queued socket bytes.
    fn release_file_body(self: *TcpConnection) void {
        const file = self.file_body orelse return;
        self.file_body = null;
        self.file_remaining = 0;
        file.close(self.io);
    }

    /// Reports whether an unconfirmed handshake forbids this method.
    ///
    /// Early data is replayable, so only safe methods are dispatched before the
    /// handshake is confirmed.
    fn early_data_forbids(self: *const TcpConnection, method: ?radix.HttpMethod) bool {
        const ssl = self.ssl orelse return false;
        if (c.SSL_in_early_data(ssl) == 0) return false;
        const parsed = method orelse return true;
        return !radix.HttpMethod.early_data_safe(parsed);
    }

    /// Returns encrypted or plaintext bytes queued for the socket.
    pub fn buffered_amount(self: *const TcpConnection) usize {
        return self.write_len;
    }
};

/// Asserts the ring-copy bounds before any byte is written.
///
/// An out-of-range tail or an aggregate larger than the ring underflows
/// `buffer.len - tail` and writes outside the ring, so both helpers must
/// reject those programmer errors before the copy loop. `skip` is the
/// direct-send suffix offset for the suffix variant, or null for a full copy.
fn assert_ring_copy_bounds(
    buffer_len: usize,
    initial_tail: usize,
    parts: []const []const u8,
    skip: ?usize,
) void {
    std.debug.assert(initial_tail < buffer_len);

    var aggregate: usize = 0;
    for (parts) |part| {
        // A part wider than the ring wraps onto its own unread bytes.
        std.debug.assert(part.len <= buffer_len);
        // Saturate so the precondition itself cannot trap on hostile lengths.
        aggregate +|= part.len;
        std.debug.assert(aggregate <= buffer_len);
    }

    if (skip) |offset| std.debug.assert(offset <= aggregate);
}

/// Copies ordered parts into a caller-owned ring and returns the new tail.
///
/// `initial_tail` must be in range and the aggregate parts must fit `buffer`.
pub fn copy_parts_to_ring(buffer: []u8, initial_tail: usize, parts: []const []const u8) usize {
    std.debug.assert(buffer.len > 0);
    if (std.debug.runtime_safety) {
        assert_ring_copy_bounds(buffer.len, initial_tail, parts, null);
    }
    var tail = initial_tail;

    for (parts) |part| {
        const first_len = @min(part.len, buffer.len - tail);
        @memcpy(buffer[tail .. tail + first_len], part[0..first_len]);

        const second_len = part.len - first_len;
        if (second_len > 0) @memcpy(buffer[0..second_len], part[first_len..]);
        tail = (tail + part.len) % buffer.len;
    }
    return tail;
}

/// Copies the parts after the first `skip` bytes into a caller-owned ring and
/// returns the new tail.
///
/// The direct-send fast path queues exactly the suffix a partial `sendmsg`
/// left unsent; `skip` must not exceed the aggregate parts length.
pub fn copy_parts_suffix_to_ring(
    buffer: []u8,
    initial_tail: usize,
    parts: []const []const u8,
    skip: usize,
) usize {
    std.debug.assert(buffer.len > 0);
    if (std.debug.runtime_safety) {
        assert_ring_copy_bounds(buffer.len, initial_tail, parts, skip);
    }
    var tail = initial_tail;
    var to_skip = skip;

    for (parts) |part| {
        if (to_skip >= part.len) {
            to_skip -= part.len;
            continue;
        }
        tail = copy_parts_to_ring(buffer, tail, &.{part[to_skip..]});
        to_skip = 0;
    }
    std.debug.assert(to_skip == 0);
    return tail;
}

/// Returns the largest nonempty HTTP/2 payload that always fits an empty queue.
pub fn http2_frame_payload_capacity(queue_capacity: usize, encrypted: bool) usize {
    const frame_header_size = 9;
    if (!encrypted) return queue_capacity -| frame_header_size;

    const record_overhead = 2 * tls_record_overhead;
    const fixed_cost = frame_header_size + record_overhead;
    return @min(
        queue_capacity -| fixed_cost,
        tls_plaintext_record_capacity,
    );
}

/// Arms the first asynchronous socket read for a prepared connection.
pub fn read_start(conn: *TcpConnection, loop: *Loop) void {
    conn.loop = loop.get_xev_loop();
    conn.arm_read();
}

/// A backend may collapse unrelated faults into Unexpected, including on Darwin.
pub fn should_warn_read_error(err: anyerror) bool {
    return err != error.EOF and err != error.ConnectionResetByPeer;
}

fn on_read_complete(
    user_data: ?*TcpConnection,
    loop: *xev.Loop,
    completion: *xev.Completion,
    socket: xev.TCP,
    buffer: xev.ReadBuffer,
    result: xev.ReadError!usize,
) xev.CallbackAction {
    _ = completion;
    _ = socket;

    const conn = user_data.?;
    conn.loop = loop;
    conn.read_active = false;

    // A successful transfer can win the race with cancellation.
    if (module_options.metrics) {
        const received = result catch 0;
        if (received != 0 and received <= buffer.slice.len) {
            if (conn.metrics) |registry| metrics.add(registry, .bytes_received, received);
        }
    }
    if (conn.closing) {
        if (xev.cancel_owns_registration(conn.read_cancel_active)) return .rearm;
        release_closed_connection(conn);
        return .disarm;
    }
    // A pending read (including EOF) must not cancel the final queued bytes.
    if (conn.close_when_drained) return .disarm;

    const bytes_read = result catch |err| switch (err) {
        error.EOF => 0,
        else => {
            if (should_warn_read_error(err)) log.warn("read error: {}", .{err});
            close_connection(conn);
            return .disarm;
        },
    };

    if (conn.draining and conn.protocol_state == .http2) {
        // A peer FIN only ends input. A queued response or control frame can
        // still finish on a write completion before the worker deadline.
        if (conn.h2.drain_complete()) {
            close_after_flush(conn);
            return .disarm;
        }
        if (bytes_read == 0) return .disarm;
    }
    if (bytes_read == 0) {
        close_connection(conn);
        return .disarm;
    }
    const release = conn.on_close_cb;
    if (builtin.os.tag == .windows) conn.on_close_cb = null;
    defer if (builtin.os.tag == .windows) finish_iocp_dispatch(conn, release);

    const now = std.Io.Clock.now(.awake, conn.io);
    conn.last_active_ms = @intCast(@divTrunc(now.nanoseconds, std.time.ns_per_ms));
    conn.touch_activity();

    const data = conn.read_buffer[0..bytes_read];
    if (conn.ssl) |ssl| {
        conn.process_tls_data(ssl, data);
    } else {
        conn.route_decrypted_data(data);
    }

    if (conn.closing or conn.close_when_drained) return .disarm;
    if (conn.draining and conn.ssl != null and
        c.SSL_get_shutdown(conn.ssl) & c.SSL_RECEIVED_SHUTDOWN != 0) return .disarm;
    if (conn.read_paused() or conn.streaming_read_capacity() == 0) return .disarm;
    conn.read_active = true;
    return .rearm;
}

fn on_write_complete(
    user_data: ?*TcpConnection,
    loop: *xev.Loop,
    completion: *xev.Completion,
    socket: xev.TCP,
    buffer: xev.WriteBuffer,
    result: xev.WriteError!usize,
) xev.CallbackAction {
    _ = loop;
    _ = completion;
    _ = socket;
    _ = buffer;

    const conn = user_data.?;
    conn.is_writing = false;

    if (module_options.metrics) {
        const sent = result catch 0;
        if (sent != 0 and sent <= conn.write_in_flight_len) conn.record_write(sent);
    }
    if (conn.closing) {
        conn.write_in_flight_len = 0;
        if (xev.cancel_owns_registration(conn.write_cancel_active)) return .rearm;
        release_closed_connection(conn);
        return .disarm;
    }

    const written = result catch |err| {
        log.warn("write error: {}", .{err});
        close_connection(conn);
        return .disarm;
    };

    if (written == 0 or written > conn.write_in_flight_len) {
        close_connection(conn);
        return .disarm;
    }

    const release = conn.on_close_cb;
    if (builtin.os.tag == .windows) conn.on_close_cb = null;
    defer if (builtin.os.tag == .windows) finish_iocp_dispatch(conn, release);

    const now = std.Io.Clock.now(.awake, conn.io);
    conn.last_active_ms = @intCast(@divTrunc(now.nanoseconds, std.time.ns_per_ms));
    conn.touch_activity();

    conn.set_write_len(conn.write_len - written);
    conn.write_head = advance_write_head(
        conn.write_head,
        written,
        conn.write_len,
        conn.write_queue.len,
    );
    conn.write_in_flight_len = 0;

    conn.flush_tls_out(.standard) catch {
        close_connection(conn);
        return .disarm;
    };
    if (conn.ssl) |ssl| {
        if (!conn.is_tls_handshake_done and !conn.close_when_drained) {
            conn.drive_tls_handshake(ssl) catch {
                close_connection(conn);
                return .disarm;
            };
        }
    }
    if (conn.protocol_state == .http2 and !conn.close_when_drained) {
        conn.h2.flush_pending(conn.http2_callbacks()) catch {
            close_connection(conn);
            return .disarm;
        };
    }
    // Buffered frames and WINDOW credit freed by the flush can now resume
    // producers that stopped at transport backpressure.
    conn.pump_http2_streams();

    settle_backpressure(conn);

    if (conn.stream_producer != null) conn.pump_stream_body();

    if (conn.write_len == 0 and conn.close_when_drained) {
        close_connection(conn);
        return .disarm;
    }

    tcp_file.pump_file_body(conn);
    conn.start_write();
    return .disarm;
}

/// Clears transport backpressure and wakes a paused WebSocket producer.
///
/// The caller must be outside a user send callback: `notify_drain` may call
/// `ws.send` again, and re-entering the ring while a batch is still open would
/// reorder frames.
fn settle_backpressure(conn: *TcpConnection) void {
    if (!conn.was_backpressured) return;
    if (conn.write_len >= conn.write_queue.len / 2) return;
    conn.was_backpressured = false;
    if (conn.ws.initialized) conn.ws.notify_drain();
}

/// Advances a ring head after a completed partial or full write.
pub fn advance_write_head(
    current_head: usize,
    written: usize,
    remaining: usize,
    capacity: usize,
) usize {
    std.debug.assert(capacity != 0);
    if (remaining == 0) return 0;
    return (current_head + written) % capacity;
}

/// Stop admission without interrupting borrowed request data, parked callbacks,
/// or a protocol handshake that still needs reads. A blocked control frame
/// stays pending until the next worker poll or the shared grace deadline.
pub fn drain_connection(conn: *TcpConnection) void {
    if (conn.closing or conn.close_when_drained) return;
    if (!conn.draining) {
        conn.draining = true;
        conn.touch_activity();
    }
    switch (conn.protocol_state) {
        // An accept may already have won cancellation. Preserve the first
        // request, including protocol detection and the TLS handshake.
        .detect => return,
        .http => {
            if (conn.awaiting_tls_request) return;
            if (conn.request_len != 0 or conn.dispatch_suspended or conn.streaming_active) return;
            if (conn.stream_producer != null or conn.file_body != null) return;
            close_after_flush(conn);
            return;
        },
        .http2 => {
            if (conn.ws.initialized) conn.ws.freeze_drain();
            conn.h2.begin_drain(conn.http2_callbacks()) catch |err| {
                if (err != error.WouldBlock) close_connection(conn);
                return;
            };
        },
        .websocket => {},
    }
    if (conn.ws.initialized) {
        conn.ws.begin_drain() catch |err| {
            if (err != error.WouldBlock) close_connection(conn);
            return;
        };
    }
    if (conn.protocol_state == .http2 and conn.h2.drain_complete()) close_after_flush(conn);
}

/// Closes plaintext or gracefully shuts down TLS after queued bytes drain.
pub fn close_after_flush(conn: *TcpConnection) void {
    if (conn.closing) return;
    conn.begin_tls_shutdown() catch {
        close_connection(conn);
        return;
    };
    conn.flush_tls_out(.standard) catch {
        close_connection(conn);
        return;
    };
    conn.close_when_drained = true;
    if (conn.write_len == 0 and !conn.is_writing) close_connection(conn);
}

/// Cancels active completions and begins idempotent socket teardown.
pub fn close_connection(conn: *TcpConnection) void {
    if (conn.closing) return;
    conn.closing = true;
    if (conn.observer != null) {
        observe.abort(&conn.req, conn.peer_ip());
        conn.h2.abort_observations(conn.peer_ip());
    }
    _ = conn.abort_controller.abort(.connection_closed);
    conn.close_when_drained = false;
    conn.dispatch_suspended = false;
    conn.pending_request_consumed = 0;
    conn.pending_close_requested = false;
    conn.write_batch_depth = 0;
    conn.abort_streaming(.shutdown);
    conn.clear_stream();
    conn.protocol_probe_len = 0;
    conn.cancel_timers();
    conn.async_response_state.cancel();
    conn.h2.close_profiles();
    for (&conn.h2_async_states) |*state| state.cancel();
    for (0..max_http2_streams) |index| {
        conn.cancel_http2_body(@intCast(index), .shutdown);
        conn.clear_http2_producer(@intCast(index));
    }

    if (conn.ws.initialized) conn.ws.deinit();
    conn.release_file_body();
    conn.deinit_tls();

    if ((conn.read_active or conn.is_writing) and
        (builtin.os.tag == .windows or xev.submit_before_cancel()))
    {
        // A completion canceled before it starts may never deliver its own
        // callback: IOCP marks it dead, and kqueue drops it while it is still
        // in the submission queue. Flush first so every cancel observes an
        // active target whose callback clears the target flag.
        xev.submit(conn.loop) catch |err| {
            // Keep the target flags set: the backend cannot dispatch the
            // queued completions, so reusing the slot could fire a stale
            // callback into a new connection. Shutdown fails closed instead.
            log.err("queued completion submit failed before close: {}", .{err});
        };
    }

    // On kqueue a nested submit can run a close before the next tick
    // processes cancellations. Both target and cancel still own the fd.
    if (conn.read_active) {
        conn.read_cancel_active = true;
        core_loop.cancel(
            conn.loop,
            &conn.read_completion,
            &conn.read_cancel_completion,
            TcpConnection,
            conn,
            on_read_cancel_complete,
        );
    }
    if (conn.is_writing) {
        conn.write_cancel_active = true;
        core_loop.cancel(
            conn.loop,
            &conn.write_completion,
            &conn.write_cancel_completion,
            TcpConnection,
            conn,
            on_write_cancel_complete,
        );
    }

    release_closed_connection(conn);
}

fn submit_socket_close(conn: *TcpConnection) void {
    conn.socket.close(
        conn.loop,
        &conn.close_completion,
        TcpConnection,
        conn,
        (struct {
            fn cb(
                user_data: ?*TcpConnection,
                loop: *xev.Loop,
                completion: *xev.Completion,
                socket: xev.TCP,
                result: xev.CloseError!void,
            ) xev.CallbackAction {
                _ = loop;
                _ = completion;
                _ = socket;
                // The descriptor is already closed regardless of the reported close status.
                _ = result catch |err| {
                    log.debug("socket close error: {}", .{err});
                };

                const connection = user_data orelse return .disarm;
                connection.close_complete = true;
                if (xev.cancel_abandons_target()) {
                    // epoll drops the target callback; clear the target flags.
                    // kqueue and io_uring deliver it, so their callbacks own
                    // these flags and the release gate waits for them.
                    connection.read_active = false;
                    connection.is_writing = false;
                }
                release_closed_connection(connection);
                return .disarm;
            }
        }).cb,
    );
    xev.order_tcp_close(&conn.close_completion);
}

fn on_read_cancel_complete(
    user_data: ?*TcpConnection,
    _: *xev.Loop,
    _: *xev.Completion,
    result: xev.CancelError!void,
) xev.CallbackAction {
    const conn = user_data.?;
    _ = result catch |err| {
        if (err != error.NotFound) log.debug("read cancel error: {}", .{err});
    };
    conn.read_cancel_active = false;
    release_closed_connection(conn);
    return .disarm;
}

fn on_write_cancel_complete(
    user_data: ?*TcpConnection,
    _: *xev.Loop,
    _: *xev.Completion,
    result: xev.CancelError!void,
) xev.CallbackAction {
    const conn = user_data.?;
    _ = result catch |err| {
        if (err != error.NotFound) log.debug("write cancel error: {}", .{err});
    };
    conn.write_cancel_active = false;
    release_closed_connection(conn);
    return .disarm;
}

fn on_idle_timeout(ctx: *anyopaque) void {
    const conn: *TcpConnection = @ptrCast(@alignCast(ctx));
    if (conn.closing) return;
    close_connection(conn);
}

fn on_sleep_expired_slot(ctx: *anyopaque) void {
    const slot: *parking.Slot = @ptrCast(@alignCast(ctx));
    if (slot.pending == null) return;
    const conn: *TcpConnection = @ptrCast(@alignCast(slot.connection));
    const expiry = parking.take(slot, &conn.parked_sleeps) orelse return;
    if (conn.closing) return;
    // Re-arm before invoking application code: a resume may complete the
    // response and synchronously return the slot to the pool on Windows.
    conn.touch_activity();
    switch (expiry.action) {
        .handler => |handler| handler.callback(handler.context),
        .complete => |completion| completion.token.complete_with_headers(
            completion.status,
            completion.headers,
            completion.body,
        ) catch |err| {
            log.debug("delayed completion failed: {}", .{err});
        },
    }
}

// Dispatch holds the pool callback on the stack so inline close cannot recycle
// the connection while a handler still owns its buffers.
fn finish_iocp_dispatch(conn: *TcpConnection, release: ?CloseCallback) void {
    conn.on_close_cb = release;
    if (conn.closing) release_closed_connection(conn);
}

/// epoll and io_uring use eager asynchronous close.
pub const ClosePolicy = enum { eager, kqueue, iocp };
pub const CloseAction = enum { wait, submit, inline_close, release };

/// The socket and the pool slot have distinct retirement conditions.
pub fn close_action(policy: ClosePolicy, conn: *const TcpConnection, close_active: bool) CloseAction {
    if (!conn.closing) return .wait;
    if (policy == .eager and !conn.close_complete and !close_active) return .submit;
    if (conn.read_active or conn.is_writing) return .wait;
    if (conn.read_cancel_active or conn.write_cancel_active) return .wait;
    if (conn.close_complete) return .release;
    if (policy == .iocp) return .inline_close;
    if (!close_active) return .submit;
    return .wait;
}

/// Retires the socket before returning the connection to its owning pool.
pub fn release_closed_connection(conn: *TcpConnection) void {
    const policy: ClosePolicy = if (builtin.os.tag == .windows) .iocp else if (xev.is_kqueue()) .kqueue else .eager;
    // libxev owns the close completion from queue insertion until callback
    // dispatch, where close_complete takes over. This completion is never canceled.
    const close_active = conn.closing and policy != .iocp and !conn.close_complete and
        conn.close_completion.state() == .active;
    switch (close_action(policy, conn, close_active)) {
        .wait => return,
        .submit => if (builtin.os.tag != .windows) return submit_socket_close(conn) else unreachable,
        .inline_close => {
            close_socket(xev.tcp_fd(conn.socket));
            conn.close_complete = true;
        },
        .release => {},
    }

    const callback = conn.on_close_cb orelse return;
    const pool = conn.pool_ptr orelse return;

    conn.last_active_ms = 0;
    conn.request_len = 0;
    conn.write_head = 0;
    conn.set_write_len(0);
    conn.write_in_flight_len = 0;
    conn.release_file_body();
    conn.file_offset = 0;
    conn.file_close_after = false;
    conn.was_backpressured = false;
    conn.dispatch_suspended = false;
    conn.pending_request_consumed = 0;
    conn.pending_close_requested = false;
    conn.write_batch_depth = 0;
    conn.streaming_active = false;
    conn.streaming_route = null;
    conn.streaming_candidate = false;
    conn.streaming_abort_reason = null;
    conn.body_start = 0;
    conn.body_len = 0;
    conn.body_state.reset_for_reuse();
    conn.on_close_cb = null;
    conn.pool_ptr = null;
    callback(pool, conn);
}

/// Callback invoked for each accepted POSIX TCP descriptor.
pub const AcceptCallback = *const fn (socket: xev.TCP, user_data: ?*anyopaque) void;

/// Completion state for one bounded asynchronous TCP listener.
pub const TcpServer = struct {
    accept_completion: xev.Completion = .{},
    close_completion: xev.Completion = .{},
    accept_cancel_completion: xev.Completion = .{},
    /// One-shot delay armed only while the listener keeps failing to accept.
    accept_retry_completion: xev.Completion = .{},
    accept_retry_cancel_completion: xev.Completion = .{},
    accept_retry_timer: xev.Timer,
    listener: xev.TCP,
    on_connection: AcceptCallback,
    user_data: ?*anyopaque,
    /// Consecutive accept failures since the last successful accept.
    accept_fail_streak: u8 = 0,
    /// Hand an accept that beat cancellation to the worker for a last request.
    finish_accepted: bool = false,
    closing: bool = false,
    close_complete: bool = false,
    accept_retry_active: bool = false,
    accept_retry_cancel_active: bool = false,

    /// Closing a listener does not retire a concurrent accept or its cancel.
    /// A winning accept can still hand a connection to a draining worker.
    pub fn is_drained(self: *TcpServer) bool {
        if (!self.close_complete or self.accept_retry_active or self.accept_retry_cancel_active) return false;
        return self.accept_completion.state() == .dead and self.accept_cancel_completion.state() == .dead;
    }
};

/// Only the dedicated Linux pair steers new flows to a replacement.
pub const BindMode = enum { exclusive, reuse_port, rolling };

/// Binds a non-blocking TCP listener without starting accept completions.
pub fn init_server(address: []const u8, port: u16, callback: AcceptCallback, user_data: ?*anyopaque) !TcpServer {
    return init_server_options(address, port, callback, user_data, .exclusive);
}

/// Adopt a manager-owned listening socket without changing its bind, backlog
/// or listener tuning. The manager can retain a copy across worker exits.
pub fn init_activated_server(fd: i32, callback: AcceptCallback, user_data: ?*anyopaque) !TcpServer {
    var timer = try xev.Timer.init();
    errdefer timer.deinit();
    return .{
        .listener = try activation.adopt(fd),
        .accept_retry_timer = timer,
        .on_connection = callback,
        .user_data = user_data,
    };
}

/// Prepare all per-listener resources before joining a reuseport group.
pub fn init_server_options(
    address: []const u8,
    port: u16,
    callback: AcceptCallback,
    user_data: ?*anyopaque,
    mode: BindMode,
) !TcpServer {
    if (mode == .rolling and builtin.os.tag != .linux) return error.UnsupportedPlatform;
    const parsed_address = try std.Io.net.IpAddress.parse(address, port);
    var timer = try xev.Timer.init();
    errdefer timer.deinit();
    var listener = try xev.TCP.init(parsed_address);
    errdefer close_unregistered_socket(listener);
    if (mode != .exclusive) {
        if (builtin.os.tag == .windows) {
            // Windows has no SO_REUSEPORT. SO_REUSEADDR permits every worker to
            // bind the address, and each accepted connection stays wholly inside
            // the accepting worker's slab; kernel distribution is unspecified.
            try set_reuse_address_windows(xev.tcp_fd(listener));
        } else {
            try std.posix.setsockopt(
                xev.tcp_fd(listener),
                std.posix.SOL.SOCKET,
                std.posix.SO.REUSEPORT,
                &std.mem.toBytes(@as(c_int, 1)),
            );
        }
    }
    // TCP_DEFER_ACCEPT would strand connected clients waiting to send their
    // first request on the incumbent's kernel queue when it shuts down.
    if (mode != .rolling) apply_listener_tuning(xev.tcp_fd(listener));
    try listener.bind(parsed_address);
    try listener.listen(128);
    if (builtin.os.tag == .linux and mode == .rolling) try activation.select_successor(xev.tcp_fd(listener));

    return .{
        .accept_retry_timer = timer,
        .listener = listener,
        .on_connection = callback,
        .user_data = user_data,
    };
}

/// Returns the delay before the next accept attempt for a failure streak.
///
/// Zero means retry through the normal `.rearm` path immediately.
pub fn accept_retry_delay_ms(consecutive_failures: u8) u64 {
    if (consecutive_failures <= accept_failure_grace) return 0;
    const shift: u6 = @intCast(@min(consecutive_failures - accept_failure_grace - 1, 10));
    return @min(accept_retry_initial_ms << shift, accept_retry_max_ms);
}

/// Winsock `setsockopt` signature; referenced only by the Windows branch.
const WinsockSetsockoptFn = *const fn (
    usize,
    c_int,
    c_int,
    [*]const u8,
    c_int,
) callconv(.winapi) c_int;

/// Zig's `std.posix` has no socket-option entry point for Windows, so the
/// winsock symbol is bound here and only referenced by the Windows branch.
const winsock_setsockopt = @extern(WinsockSetsockoptFn, .{
    .name = "setsockopt",
    .library_name = "ws2_32",
});

fn set_reuse_address_windows(fd: std.os.windows.HANDLE) !void {
    var value: c_int = 1;
    const result = winsock_setsockopt(
        @intFromPtr(fd),
        std.os.windows.ws2_32.SOL.SOCKET,
        std.os.windows.ws2_32.SO.REUSEADDR,
        @ptrCast(&value),
        @sizeOf(c_int),
    );
    if (result != 0) return error.SocketOptionFailed;
}

/// AcceptEx leaves the new socket without the listener's context. Set it
/// before dispatch so Winsock can report both the local and peer addresses.
fn update_accept_context_windows(accepted: SocketFd, listener: SocketFd) !void {
    const ws = std.os.windows.ws2_32;
    const handle = @intFromPtr(listener);
    const result = winsock_setsockopt(
        @intFromPtr(accepted),
        ws.SOL.SOCKET,
        ws.SO.UPDATE_ACCEPT_CONTEXT,
        @ptrCast(&handle),
        @sizeOf(usize),
    );
    if (result != 0) return error.SocketOptionFailed;
}

/// Winsock `getsockname` signature; referenced only by the Windows branch.
const WinsockGetsocknameFn = *const fn (
    usize,
    *std.os.windows.ws2_32.sockaddr,
    *c_int,
) callconv(.winapi) c_int;

const winsock_getsockname = @extern(WinsockGetsocknameFn, .{
    .name = "getsockname",
    .library_name = "ws2_32",
});

const winsock_getpeername = @extern(WinsockGetsocknameFn, .{
    .name = "getpeername",
    .library_name = "ws2_32",
});

/// Returns the port a bound listener is accepting on.
///
/// `std.posix.system` exposes no sockname entry point with a usable Windows
/// descriptor, so the winsock symbol is bound here like the other options.
pub fn listener_port(server: *const TcpServer) !u16 {
    var storage: std.posix.sockaddr.storage = undefined;
    var length: if (builtin.os.tag == .windows) c_int else std.posix.socklen_t =
        @sizeOf(std.posix.sockaddr.storage);
    if (builtin.os.tag == .windows) {
        if (winsock_getsockname(
            @intFromPtr(xev.tcp_fd(server.listener)),
            @ptrCast(&storage),
            &length,
        ) != 0) return error.ListenerAddressUnavailable;
    } else {
        switch (std.posix.errno(std.posix.system.getsockname(
            xev.tcp_fd(server.listener),
            @ptrCast(&storage),
            &length,
        ))) {
            .SUCCESS => {},
            else => return error.ListenerAddressUnavailable,
        }
    }

    const family: *const std.posix.sockaddr = @ptrCast(&storage);
    return switch (family.family) {
        std.posix.AF.INET => std.mem.bigToNative(
            u16,
            @as(*const std.posix.sockaddr.in, @ptrCast(&storage)).port,
        ),
        std.posix.AF.INET6 => std.mem.bigToNative(
            u16,
            @as(*const std.posix.sockaddr.in6, @ptrCast(&storage)).port,
        ),
        else => error.ListenerAddressUnavailable,
    };
}

/// Bounds one blocking receive so a stalled peer fails a read instead of
/// hanging the caller. Windows receives a millisecond `DWORD`; POSIX receives
/// a `timeval`.
pub fn set_receive_timeout(fd: SocketFd, milliseconds: u32) !void {
    if (builtin.os.tag == .windows) {
        var value = milliseconds;
        const result = winsock_setsockopt(
            @intFromPtr(fd),
            std.os.windows.ws2_32.SOL.SOCKET,
            std.os.windows.ws2_32.SO.RCVTIMEO,
            @ptrCast(&value),
            @sizeOf(u32),
        );
        if (result != 0) return error.SocketOptionFailed;
        return;
    }

    var timeout = std.posix.timeval{
        .sec = @intCast(milliseconds / std.time.ms_per_s),
        .usec = @intCast((milliseconds % std.time.ms_per_s) * std.time.us_per_ms),
    };
    try std.posix.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&timeout),
    );
}

/// Descriptor type libxev exposes for TCP and UDP handles on this platform.
pub const SocketFd = if (builtin.os.tag == .windows) std.os.windows.HANDLE else std.posix.fd_t;

/// Applies a POSIX integer socket option without trapping on a vanished peer.
///
/// `std.posix.setsockopt` maps `EBADF`, `EINVAL`, and `ENOTSOCK` to
/// `unreachable`, so a `catch` cannot make these options best effort. The raw
/// result is ignored; a kernel without the option keeps its default policy.
fn set_socket_option_best_effort(fd: SocketFd, level: i32, option: u32, value: c_int) void {
    _ = std.posix.system.setsockopt(
        fd,
        level,
        option,
        &std.mem.toBytes(value),
        @sizeOf(c_int),
    );
}

/// Defers accepts until the first application byte arrives.
///
/// Linux-only; other kernels keep their default accept policy, so a handshake
/// that stalls still occupies a kernel backlog entry instead of a worker slot.
fn apply_listener_tuning(fd: SocketFd) void {
    if (builtin.os.tag == .linux) {
        set_socket_option_best_effort(
            fd,
            std.posix.IPPROTO.TCP,
            std.os.linux.TCP.DEFER_ACCEPT,
            defer_accept_seconds,
        );
    }
}

/// Requests immediate ACKs once per accepted connection.
///
/// Linux treats quickack as one-shot connection state. Re-arming it on every
/// read would add a syscall to the hot path and measurably reduce throughput,
/// so the flag is requested at accept where it still removes the initial
/// delayed-ACK stall. Other kernels keep their default ACK policy.
pub fn request_quickack(fd: SocketFd) void {
    if (builtin.os.tag == .linux) {
        // Best effort: a kernel without TCP_QUICKACK keeps delayed ACKs.
        set_socket_option_best_effort(
            fd,
            std.posix.IPPROTO.TCP,
            std.os.linux.TCP.QUICKACK,
            1,
        );
    }
}

/// Disables Nagle batching once per accepted connection.
///
/// The write path already coalesces response parts, so Nagle only adds a
/// delayed-ACK round trip to small responses. Best effort: POSIX kernels
/// without the option keep their default batching.
pub fn set_nodelay(fd: SocketFd) void {
    if (builtin.os.tag == .linux or builtin.os.tag == .macos or
        builtin.os.tag == .ios)
    {
        // macOS can return EINVAL for TCP_NODELAY after the peer resets.
        set_socket_option_best_effort(
            fd,
            std.posix.IPPROTO.TCP,
            std.posix.TCP.NODELAY,
            1,
        );
    }
}

/// Arms the listener's recurring accept completion.
pub fn accept_start(server: *TcpServer, loop: *Loop) void {
    if (server.closing or server.accept_retry_active) return;
    arm_accept(server, loop.get_xev_loop());
}

fn arm_accept(server: *TcpServer, loop: *xev.Loop) void {
    if (server.closing) return;
    server.listener.accept(
        loop,
        &server.accept_completion,
        TcpServer,
        server,
        on_accept_complete,
    );
}

/// Cancels accept and asynchronously closes the listener once.
pub fn close_server(server: *TcpServer, loop: *Loop) void {
    if (server.closing) return;
    server.closing = true;

    if (server.accept_retry_active and !server.accept_retry_cancel_active) {
        server.accept_retry_cancel_active = true;
        server.accept_retry_timer.cancel(
            loop.get_xev_loop(),
            &server.accept_retry_completion,
            &server.accept_retry_cancel_completion,
            TcpServer,
            server,
            on_accept_retry_cancel_complete,
        );
    }

    // kqueue and IOCP defer an armed accept until submit. Flush first so the
    // cancel observes an active target instead of dropping its callback.
    if (builtin.os.tag == .windows or xev.submit_before_cancel()) {
        xev.submit(loop.get_xev_loop()) catch |err| {
            log.err("accept submit before close failed: {}", .{err});
        };
    }

    if (server.accept_completion.state() == .active) {
        core_loop.cancel(
            loop.get_xev_loop(),
            &server.accept_completion,
            &server.accept_cancel_completion,
            TcpServer,
            server,
            on_accept_cancel_complete,
        );
    }
    if (builtin.os.tag == .windows) {
        finish_iocp_listener_close(server);
        return;
    }
    server.listener.close(
        loop.get_xev_loop(),
        &server.close_completion,
        TcpServer,
        server,
        on_server_close_complete,
    );
    xev.order_tcp_close(&server.close_completion);
}

/// Releases the retry timer after `close_server` has drained.
pub fn deinit_server(server: *TcpServer) void {
    std.debug.assert(!server.accept_retry_active);
    std.debug.assert(!server.accept_retry_cancel_active);
    server.accept_retry_timer.deinit();
}

// IOCP marks each completion dead immediately before invoking its callback.
fn finish_iocp_listener_close(server: *TcpServer) void {
    if (server.close_complete or server.accept_completion.state() == .active) return;
    if (server.accept_cancel_completion.state() == .active) return;
    close_socket(xev.tcp_fd(server.listener));
    server.close_complete = true;
}

fn on_accept_cancel_complete(
    user_data: ?*TcpServer,
    _: *xev.Loop,
    _: *xev.Completion,
    result: xev.CancelError!void,
) xev.CallbackAction {
    _ = result catch |err| {
        if (err != error.NotFound) log.debug("accept cancel error: {}", .{err});
    };
    if (builtin.os.tag == .windows) finish_iocp_listener_close(user_data.?);
    return .disarm;
}

fn retire_accept(server: *TcpServer) xev.CallbackAction {
    if (builtin.os.tag == .windows) finish_iocp_listener_close(server);
    if (xev.cancel_owns_registration(server.accept_cancel_completion.state() == .active)) return .rearm;
    return .disarm;
}

fn on_accept_complete(
    user_data: ?*TcpServer,
    loop: *xev.Loop,
    completion: *xev.Completion,
    result: xev.AcceptError!xev.TCP,
) xev.CallbackAction {
    _ = completion;

    const server = user_data.?;
    const accepted_socket = result catch |err| {
        if (!server.closing) return accept_failed(server, loop, err);
        return retire_accept(server);
    };

    if (server.closing and !server.finish_accepted) {
        // AcceptEx can win cancellation and transfer a live socket.
        close_unregistered_socket(accepted_socket);
        return retire_accept(server);
    }

    const fd = xev.tcp_fd(accepted_socket);
    if (builtin.os.tag == .windows) {
        update_accept_context_windows(fd, xev.tcp_fd(server.listener)) catch |err| {
            close_unregistered_socket(accepted_socket);
            if (server.closing) return retire_accept(server);
            return accept_failed(server, loop, err);
        };
    }
    server.accept_fail_streak = 0;
    request_quickack(fd);
    set_nodelay(fd);
    server.on_connection(accepted_socket, server.user_data);
    if (server.closing) return retire_accept(server);
    return .rearm;
}

/// Defers the next accept after a listener error without sleeping the loop.
fn accept_failed(server: *TcpServer, loop: *xev.Loop, err: anyerror) xev.CallbackAction {
    if (server.accept_retry_active) return .disarm;
    server.accept_fail_streak +|= 1;
    const delay_ms = accept_retry_delay_ms(server.accept_fail_streak);
    if (delay_ms == 0) {
        log.warn("accept error: {}; retrying", .{err});
        return .rearm;
    }

    log.debug("accept error: {}; retrying in {d} ms", .{ err, delay_ms });
    server.accept_retry_active = true;
    server.accept_retry_timer.run(
        loop,
        &server.accept_retry_completion,
        delay_ms,
        TcpServer,
        server,
        on_accept_retry,
    );
    return .disarm;
}

fn on_accept_retry(
    user_data: ?*TcpServer,
    loop: *xev.Loop,
    _: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    const server = user_data.?;
    server.accept_retry_active = false;
    _ = result catch |err| {
        if (err != error.Canceled) log.debug("accept retry timer error: {}", .{err});
        return .disarm;
    };
    arm_accept(server, loop);
    return .disarm;
}

fn on_accept_retry_cancel_complete(
    user_data: ?*TcpServer,
    _: *xev.Loop,
    _: *xev.Completion,
    result: xev.CancelError!void,
) xev.CallbackAction {
    const server = user_data.?;
    server.accept_retry_cancel_active = false;
    _ = result catch |err| {
        if (err != error.NotFound) log.debug("accept retry cancel error: {}", .{err});
    };
    return .disarm;
}

fn on_server_close_complete(
    user_data: ?*TcpServer,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.TCP,
    result: xev.CloseError!void,
) xev.CallbackAction {
    const server = user_data.?;
    _ = result catch |err| {
        log.warn("listener close error: {}", .{err});
    };
    server.close_complete = true;
    return .disarm;
}

pub fn close_socket(fd: SocketFd) void {
    if (builtin.os.tag == .windows) {
        _ = c.closesocket(@intCast(@intFromPtr(fd)));
    } else {
        _ = std.posix.system.close(fd);
    }
}

fn close_unregistered_socket(socket: xev.TCP) void {
    close_socket(xev.tcp_fd(socket));
}
