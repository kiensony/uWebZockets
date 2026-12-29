//! Exercise the real socket lifecycle with terminal logging switched off.
const std = @import("std");
const unsupported = @import("../skip.zig").unsupported;
const support = @import("test_support");
const testing = std.testing;
const options = @import("module_options");
const uz = support.public_api;
const metrics = support.metrics;
const logging = uz.logging;
const trace = uz.trace;
const App = uz.App(8);
const parent = "00-11111111111111111111111111111111-2222222222222222-01";
const TestConnection = @import("../http-test/file_stream_tests.zig").TestConnection;
const body = support.request_body;
const StreamingRequest = support.streaming_request.StreamingRequest;

const Run = struct {
    app: *App,
    failure: ?anyerror = null,

    fn run(self: *Run) void {
        self.app.run() catch |err| {
            self.failure = err;
        };
    }
};

fn entropy(ctx: ?*anyopaque, dst: []u8) error{EntropyFailed}!void {
    const value: *u8 = @ptrCast(@alignCast(ctx.?));
    @memset(dst, value.*);
    value.* += 1;
}

fn check_span(ctx: *anyopaque, request: *uz.Request, response: *uz.Response) uz.MiddlewareResult {
    const seen: *usize = @ptrCast(@alignCast(ctx));
    if (options.trace and request.trace_span() != null) seen.* += 1;
    if (!std.mem.eql(u8, request.path, "/stop")) return .continue_dispatch;
    response.end_best_effort("403 Forbidden", "no");
    return .stop;
}

fn page(_: *uz.Request, response: *uz.Response) void {
    response.end_best_effort("200 OK", "hello");
}

fn stream(_: *uz.Request, response: *uz.Response) void {
    response.begin_chunked("200 OK", "") catch @panic("cannot start test stream");
    response.write_chunk("abc") catch @panic("cannot write test stream");
    response.write_chunk("defg") catch @panic("cannot write test stream");
    response.end_chunks() catch @panic("cannot finish test stream");
}

fn delayed(_: *uz.Request, token: uz.AsyncResponse) void {
    token.sleep_complete(2, "202 Accepted", "", "ready") catch @panic("cannot delay test response");
}

fn fetch(storage: *uz.client.FetchStorage, port: u16, method: uz.client.Method, path: []const u8) !uz.client.ResponseView {
    const result = try uz.client.fetch_blocking(testing.io, .{
        .host = "127.0.0.1",
        .method = method,
        .path = path,
        .headers = &.{
            .{ .name = "Authorization", .value = "Bearer private-token" },
            .{ .name = "Cookie", .value = "access=private-token" },
            .{ .name = "Traceparent", .value = parent },
            .{ .name = "X-Forwarded-For", .value = "198.51.100.1" },
        },
    }, .{ .port = port, .read_timeout_ms = 3000 }, storage);
    return switch (result) {
        .response => |view| view,
        .failure => error.FetchFailed,
    };
}

fn requests(port: u16) !void {
    var storage: uz.client.FetchStorage = .{};
    try testing.expectEqual(200, (try fetch(&storage, port, .get, "/items/42?q=private-token")).status);
    try testing.expectEqual(200, (try fetch(&storage, port, .head, "/items/42")).status);
    try testing.expectEqual(403, (try fetch(&storage, port, .get, "/stop")).status);
    try testing.expectEqual(404, (try fetch(&storage, port, .get, "/missing")).status);
    try testing.expectEqual(202, (try fetch(&storage, port, .get, "/delay")).status);
    try testing.expectEqualStrings("abcdefg", (try fetch(&storage, port, .get, "/stream")).body);
    if (!options.metrics) return;
    const scrape = try fetch(&storage, port, .get, "/metrics");
    try testing.expectEqual(200, scrape.status);
    try testing.expect(std.mem.find(u8, scrape.body, "uwz_http_requests_total 7\n") != null);
    try testing.expect(std.mem.find(u8, scrape.body, "uwz_http_responses_total{class=\"2xx\"} 4\n") != null);
    try testing.expect(std.mem.find(u8, scrape.body, "uwz_http_responses_total{class=\"4xx\"} 2\n") != null);
    try testing.expect(std.mem.find(u8, scrape.body, "uwz_http_latency_microseconds_count 6\n") != null);
    try testing.expect(std.mem.find(u8, scrape.body, "uwz_active_connections 0\n") == null);
    try testing.expect(std.mem.find(u8, scrape.body, "private-token") == null);
}

test "HTTP/1 instrumentation observes real async, HEAD, streamed and rejected requests on one slab" {
    var allocations = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var server = try App.init_configured(testing.io, allocations.allocator(), .{
        .max_connections = 8,
        .observability = options.metrics,
        .enable_dev_log = false,
    });
    defer server.deinit();
    var lines: [8]logging.Line = undefined;
    var ring: logging.Ring = undefined;
    try logging.init(&ring, &lines, .{});
    try server.set_access_log(&ring);
    var sequence: u8 = 0xa1;
    var slots: if (options.trace) [2]trace.Slot else void = if (options.trace) @splat(.{}) else {};
    var spans: if (options.trace) [8]trace.Span else void = undefined;
    var tracer: if (options.trace) trace.Worker else void = undefined;
    if (options.trace) {
        tracer = .{ .queue = .{ .storage = &spans }, .slots = &slots, .entropy = .{ .context = &sequence, .fill = entropy } };
        try server.set_tracer(&tracer);
    }
    var seen: usize = 0;
    _ = try server.use(&seen, check_span);
    _ = try server.get("/items/:id", page);
    _ = try server.get("/stream", stream);
    _ = try server.get_async("/delay", delayed);
    try server.listen("127.0.0.1", 0);
    try testing.expectError(error.RoutesLocked, server.set_access_log(&ring));
    if (options.trace) try testing.expectError(error.RoutesLocked, server.set_tracer(&tracer));
    server.cluster_wakeup = try support.xev.Async.init();
    const port = try support.tcp.listener_port(&server.listeners[0]);
    var run: Run = .{ .app = &server };
    {
        const thread = try std.Thread.spawn(.{}, Run.run, .{&run});
        defer {
            server.request_shutdown();
            thread.join();
        }
        try requests(port);
    }
    if (run.failure) |err| return err;
    const count = if (options.metrics) 7 else 6;
    try testing.expectEqual(1, allocations.allocations);
    try testing.expect(!allocations.has_induced_failure);
    try testing.expectEqual(count, logging.pending(&ring));
    try testing.expectEqual(0, logging.dropped(&ring));
    var line: logging.Line = undefined;
    for ([_]u16{ 200, 200, 403, 404, 202, 200 }, [_]usize{ 5, 0, 2, 15, 5, 7 }, 0..) |status, bytes, index| {
        const value = logging.read(&ring, &line) orelse return error.MissingRecord;
        try testing.expect(std.mem.find(u8, value, "\"client_ip\":\"127.0.0.1\"") != null);
        try testing.expect(std.mem.find(u8, value, "private-token") == null);
        var buf: [64]u8 = undefined;
        const fields = try std.fmt.bufPrint(&buf, "\"status\":{d},\"bytes_sent\":{d},", .{ status, bytes });
        try testing.expect(std.mem.find(u8, value, fields) != null);
        if (options.trace) try check_trace(&tracer.queue, value, index);
    }
    if (options.trace) {
        try testing.expectEqual(count, seen);
        try testing.expectEqual(count - 6, trace.pending(&tracer.queue));
        try testing.expectEqual(0, trace.dropped(&tracer));
    }
    if (options.metrics) {
        const registry = server.metrics().?;
        try testing.expect(metrics.get(registry, .bytes_received) > 0);
        try testing.expect(metrics.get(registry, .bytes_sent) > 0);
        try testing.expectEqual(0, metrics.get(registry, .write_queue_depth));
        try testing.expectEqual(0, metrics.diagnostics(registry, .ring).active);
        try testing.expectEqual(0, metrics.diagnostics(registry, .slab).active);
        try testing.expectEqual(8, metrics.diagnostics(registry, .slab).capacity);
    }
}

fn check_trace(queue: *trace.Queue, line: []const u8, index: ?usize) !void {
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(queue, &span));
    try testing.expectEqual(trace.Kind.server, span.kind);
    try testing.expectEqual(@as([8]u8, @splat(0x22)), span.parent_span_id.?);
    try testing.expect(std.mem.find(u8, line, parent[3..35]) != null);
    const id = std.fmt.bytesToHex(span.context.span_id, .lower);
    try testing.expect(std.mem.find(u8, line, &id) != null);
    try testing.expect(std.mem.find(u8, std.mem.asBytes(&span), "private-token") == null);
    if (index == 0) {
        try testing.expect(std.mem.find(u8, std.mem.asBytes(&span), "/items/:id") != null);
        try testing.expect(std.mem.find(u8, std.mem.asBytes(&span), "/items/42") == null);
    }
    if (index == 4) try testing.expect(span.end_ns > span.start_ns);
}

/// A single active span slot exposes leaks when the next request is pipelined.
const Capture = struct {
    lines: [2]logging.Line = undefined,
    log: logging.Ring = undefined,
    registry: metrics.Registry = .{},
    sequence: u8 = 0xa1,
    slots: if (options.trace) [1]trace.Slot else void = if (options.trace) @splat(.{}) else {},
    spans: if (options.trace) [2]trace.Span else void = undefined,
    tracer: if (options.trace) trace.Worker else void = undefined,
    worker: support.observe_http.Worker = undefined,
    request: [2048]u8 = undefined,
    names: [2][]const u8 = undefined,
    values: [2][]const u8 = undefined,
    bundle: support.radix.Bundle(.{ .max_nodes = 8, .max_pattern_routes = 0, .max_route_path_size = 64, .registry_storage_size = 128 }) = .{},
    router: support.radix.Router = undefined,
    route: body.BodyRoute = undefined,
    source: ?uz.FileSource = null,
    kernel: bool = false,

    fn attach(self: *Capture, conn: *support.tcp.TcpConnection) !void {
        try logging.init(&self.log, &self.lines, .{});
        self.worker = .{ .io = testing.io, .access_log = &self.log, .registry = &self.registry };
        if (options.trace) {
            self.tracer = .{ .queue = .{ .storage = &self.spans }, .slots = &self.slots, .entropy = .{ .context = &self.sequence, .fill = entropy } };
            self.worker.tracer = &self.tracer;
        }
        self.route = .{
            .sink = .{ .context = self, .begin = begin, .chunk = chunk, .end = end, .cancel = cancel },
            .limits = .{ .max_body_bytes = 32, .max_active = 1 },
        };
        self.router = try support.radix.Router.init(self.bundle.storage());
        try self.router.route_stream(.post, "/upload", &self.route);
        try self.router.route_stream(.put, "/upload", &self.route);
        try self.router.route_stream(.patch, "/upload", &self.route);
        try self.router.get("/next", page);
        conn.observer = &self.worker;
        conn.router = &self.router;
        conn.protocol_state = .http;
        conn.request_buffer = &self.request;
        conn.parser.extra_header_names = &self.names;
        conn.parser.extra_header_values = &self.values;
    }

    fn begin(ctx: *anyopaque, _: *const StreamingRequest, _: body.BodyControl) !body.BodyBinding {
        return .{ .context = ctx, .readiness = .ready };
    }

    fn chunk(_: *anyopaque, bytes: []const u8) !body.BodyProgress {
        return .{ .consumed = bytes.len, .readiness = .ready };
    }

    fn end(ctx: *anyopaque, _: *const StreamingRequest, res: *uz.Response) !void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        const source = self.source orelse return res.end("200 OK", "uploaded");
        if (self.kernel) {
            try res.send_file("201 Created", "", source.file, source.offset, source.length);
        } else {
            try res.stream_file("201 Created", "", source);
        }
        self.source = null;
    }

    fn cancel(_: *anyopaque, _: body.BodyCancelReason) void {}
};

fn expect_upload_file(comptime kernel: bool) !void {
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    const file = try dir.dir.createFile(testing.io, "asset", .{ .read = true });
    var scratch: [2]u8 = undefined;
    var capture: Capture = .{
        .kernel = kernel,
        .source = .{ .io = testing.io, .file = file, .buffer = &scratch, .offset = 0, .length = 6 },
    };
    defer if (capture.source != null) file.close(testing.io);
    try file.writePositionalAll(testing.io, "abcdef", 0);
    var ring: [256]u8 = undefined;
    var fixture = TestConnection{};
    try fixture.init(&ring);
    defer fixture.deinit();
    const conn = &fixture.connection;
    try capture.attach(conn);
    const method = if (kernel) "PUT" else "PATCH";
    var input = (method ++ " /upload HTTP/1.1\r\nHost: test\r\nContent-Length: 3\r\n\r\nabc" ++
        "GET /next HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n").*;
    conn.route_decrypted_data(&input);
    try testing.expect(capture.source == null);
    try testing.expect(conn.dispatch_suspended);
    try testing.expectEqualStrings("/upload", conn.req.path);
    try testing.expectEqual(0, logging.pending(&capture.log));
    conn.end_write_batch();
    try fixture.loop.xev_loop.run(.until_done);
    try testing.expectEqual(2, logging.pending(&capture.log));
    var line: logging.Line = undefined;
    const upload = logging.read(&capture.log, &line) orelse return error.MissingRecord;
    try testing.expect(std.mem.find(u8, upload, "\"status\":201,\"bytes_sent\":6") != null);
    const next = logging.read(&capture.log, &line) orelse return error.MissingRecord;
    try testing.expect(std.mem.find(u8, next, "\"status\":200,\"bytes_sent\":5") != null);
    if (options.trace) {
        try testing.expectEqual(2, trace.pending(&capture.tracer.queue));
        try testing.expectEqual(0, trace.dropped(&capture.tracer));
    }
}

test "tcp observation keeps streamed upload pending until stream_file finishes" {
    try expect_upload_file(false);
}

test "tcp observation keeps streamed upload pending until send_file finishes" {
    if (!support.zero_copy.kernel_send_supported)
        return unsupported("streamed upload completion observation requires kernel sendfile");
    try expect_upload_file(true);
}

const parent_field = "Traceparent: " ++ parent ++ "\r\n";
const padding = "X-Pad: a\r\n";
const padding_fields = std.mem.asBytes(&@as([61][padding.len]u8, @splat(padding.*)));

fn expect_overflow_parent(comptime field: []const u8, inherited: bool) !void {
    if (!options.trace) return;
    var ring: [256]u8 = undefined;
    var conn: support.tcp.TcpConnection = .{ .socket = undefined, .io = testing.io, .write_queue = &ring, .write_batch_depth = 1 };
    var capture = Capture{};
    try capture.attach(&conn);
    var input = ("POST /upload HTTP/1.1\r\nHost: test\r\nContent-Length: 1\r\n" ++
        field ++ padding_fields ++ parent_field ++ "\r\nx").*;
    conn.route_decrypted_data(&input);
    var span: trace.Span = undefined;
    try testing.expect(trace.pop(&capture.tracer.queue, &span));
    try testing.expectEqual(inherited, span.parent_span_id != null);
    if (inherited) try testing.expectEqual(@as([8]u8, @splat(0x22)), span.parent_span_id.?);
}

test "tcp observation inherits streaming traceparent in header 65" {
    try expect_overflow_parent(padding, true);
}

test "tcp observation rejects duplicate streaming traceparent across header 64" {
    try expect_overflow_parent(parent_field, false);
}

fn expect_buffered_rejection(comptime fields: []const u8, comptime status: []const u8) !void {
    var ring: [2048]u8 = undefined;
    var conn: support.tcp.TcpConnection = .{ .socket = undefined, .io = testing.io, .write_queue = &ring, .write_batch_depth = 1 };
    var capture = Capture{};
    try capture.attach(&conn);
    conn.parser.max_body_size = 2;
    var head = ("POST /ordinary HTTP/1.1\r\nHost: test\r\n" ++ fields ++ parent_field).*;
    conn.route_decrypted_data(&head);
    try testing.expectEqual(0, logging.pending(&capture.log));
    var terminator = "\r\n".*;
    conn.route_decrypted_data(&terminator);
    try testing.expect(std.mem.startsWith(u8, ring[0..conn.write_len], "HTTP/1.1 " ++ status));
    const observed = comptime !std.mem.eql(u8, status, "400");
    const count: usize = @intFromBool(observed);
    try testing.expectEqual(count, logging.pending(&capture.log));
    if (options.metrics) {
        try testing.expectEqual(count, capture.registry.get(.http_requests));
        var storage: [metrics.render_capacity]u8 = undefined;
        const text = try metrics.render(&capture.registry, .prometheus, null, &storage);
        const expected = if (observed) "1\n" else "0\n";
        try testing.expect(std.mem.find(u8, text, "uwz_http_responses_total{class=\"4xx\"} " ++ expected) != null);
        try testing.expect(std.mem.find(u8, text, "uwz_http_latency_microseconds_count " ++ expected) != null);
    }
    if (options.trace) try testing.expectEqual(count, trace.pending(&capture.tracer.queue));
    if (!observed) return;
    var line: logging.Line = undefined;
    const record = logging.read(&capture.log, &line) orelse return error.MissingRecord;
    try testing.expect(std.mem.find(u8, record, "\"status\":" ++ status) != null);
    if (options.trace) try check_trace(&capture.tracer.queue, record, null);
}

test "tcp observation records a complete over-limit request head once" {
    try expect_buffered_rejection("Content-Length: 3\r\n" ++ padding_fields ++ padding, "413");
}

test "tcp observation records unsupported expectations once" {
    try expect_buffered_rejection("Content-Length: 1\r\nExpect: other\r\n", "417");
    try expect_buffered_rejection("Content-Length: 1\r\nExpect: 100-continue\r\nExpect: 100-continue\r\n", "417");
}

test "tcp observation ignores malformed buffered heads" {
    try expect_buffered_rejection("Content-Length: 3\r\nHost: another\r\n", "400");
}

test "tcp observation counts a successful read racing with close" {
    if (!options.metrics) return;
    var registry: metrics.Registry = .{};
    var ring: [16]u8 = undefined;
    var fixture = TestConnection{};
    try fixture.init(&ring);
    defer fixture.deinit();
    const conn = &fixture.connection;
    conn.metrics = &registry;
    // The peer queued one byte during accept. Simulate close before delivery.
    support.tcp.read_start(conn, &fixture.loop);
    conn.closing = true;
    try fixture.loop.xev_loop.run(.until_done);
    try testing.expectEqual(1, metrics.get(&registry, .bytes_received));
}

test "tcp observation counts a read during HTTP drain and ignores its cancelled successor" {
    if (!options.metrics) return;
    var registry: metrics.Registry = .{};
    var ring: [16]u8 = undefined;
    var fixture = TestConnection{};
    try fixture.init(&ring);
    defer fixture.deinit();
    const conn = &fixture.connection;
    conn.metrics = &registry;
    conn.protocol_state = .http;
    support.tcp.read_start(conn, &fixture.loop);
    conn.close_when_drained = true;
    try fixture.loop.xev_loop.run(.until_done);
    try testing.expectEqual(1, metrics.get(&registry, .bytes_received));
    conn.close_when_drained = false;
    support.tcp.read_start(conn, &fixture.loop);
    support.tcp.close_connection(conn);
    try fixture.loop.xev_loop.run(.until_done);
    try testing.expectEqual(1, metrics.get(&registry, .bytes_received));
}

test "tcp observation counts a successful write racing with close" {
    if (!options.metrics) return;
    var registry: metrics.Registry = .{};
    var ring: [16]u8 = undefined;
    var fixture = TestConnection{};
    try fixture.init(&ring);
    defer fixture.deinit();
    const conn = &fixture.connection;
    conn.metrics = &registry;
    try conn.write_data("wire");
    conn.arm_write();
    conn.closing = true;
    try fixture.loop.xev_loop.run(.until_done);
    try testing.expectEqual(4, metrics.get(&registry, .bytes_sent));
}
