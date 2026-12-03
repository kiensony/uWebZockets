//! Compiles the README Quick Start and streaming APIs against the package.
//!
//! `zig build check` proves a downstream consumer can fetch the package,
//! import `uWebZockets`, and build a real `App` with a route, listener, and
//! run call.

const std = @import("std");
const uz = @import("uWebZockets");
const consumer = @import("consumer_options");

comptime {
    if (@hasDecl(uz.sessions, "Worker") != consumer.sessions) @compileError("session feature mismatch");
    if (@hasDecl(uz.jwt, "verify") != consumer.jwt) @compileError("JWT feature mismatch");
    if (consumer.sessions and @hasDecl(uz.sessions.postgres, "Store") != consumer.sql) {
        @compileError("session PostgreSQL adapter feature mismatch");
    }
}

fn hello(_: *uz.Request, res: *uz.Response) void {
    res.end_with_headers_best_effort("200 OK", "Content-Type: text/plain; charset=utf-8\r\n", "hello from a dependency");
}

fn legacy_events(_: *uz.Request, response: *uz.Response) void {
    var events = response.sse() catch |err| {
        std.log.err("begin legacy SSE: {s}", .{@errorName(err)});
        return;
    };
    defer events.close() catch |err| std.log.err("close legacy SSE: {s}", .{@errorName(err)});
    events.send_event("token", "hello") catch |err| {
        std.log.err("send legacy SSE event: {s}", .{@errorName(err)});
        return;
    };
    events.heartbeat() catch |err| std.log.err("send legacy SSE heartbeat: {s}", .{@errorName(err)});
}

fn session_events(request: *uz.Request, response: *uz.Response) void {
    const events: uz.SseSession = response.begin_sse(request, .{}) catch |err| {
        std.log.err("begin SSE session: {s}", .{@errorName(err)});
        response.end_best_effort("503 Service Unavailable", "SSE session unavailable");
        return;
    };
    defer events.close();
    _ = events.send_event("token", "hello", "1") catch |err| {
        std.log.err("send SSE event: {s}", .{@errorName(err)});
        return;
    };
    _ = events.send_comment("keep-alive") catch |err| {
        std.log.err("send SSE comment: {s}", .{@errorName(err)});
        return;
    };
}

/// Compiles the documented cluster lifecycle without starting a server.
fn cluster_surface(init: std.process.Init, allocator: std.mem.Allocator) !void {
    try request_body_surface(allocator);
    try streaming_route_surface(init);
    try webtransport_stream_surface(init, allocator);
    const options: uz.ClusterOptions = .{};
    var group = try uz.Server.builder(init.io)
        .with_max_clients(8)
        .build_cluster(allocator, 4, options);
    defer group.deinit();

    const Group = @TypeOf(group);
    try group.configure(struct {
        fn routes(worker: *Group.Worker, index: usize) !void {
            _ = index;
            _ = try worker.get("/", hello);
            _ = try worker.trace("/probe", hello);
        }
    }.routes);
    try group.configure(struct {
        fn narrow_routes(_: *Group.Worker, _: usize) error{OutOfMemory}!void {}
    }.narrow_routes);

    const state: uz.ClusterState = group.state();
    const phases = [_]uz.FailurePhase{ .spawn, .run, .cleanup };
    _ = state;
    _ = phases;
    _ = group.worker_count();
    _ = group.worker_capacity();
    _ = group.first_failure();
    _ = group.failure_count();
    _ = group.worker(0);
    _ = group.threads;
    _ = group.active_workers;
    _ = group.thread_count;
    _ = group.worker_failed;
    _ = group.deinitialized;
    _ = try group.publish("topic", "payload", true);
    const report: uz.PublishReport = try group.publish_report("topic", "payload", true);
    _ = report.attempted();
    _ = report.all_delivered();

    const run_fn: *const fn (*Group) uz.cluster.RunError!void = &Group.run;
    _ = run_fn;
    const file_fn: *const fn (*uz.Response, []const u8, []const u8, uz.FileSource) anyerror!void = &uz.Response.stream_file;
    _ = file_fn;
    const encoding_fn: *const fn (uz.fetch.HeadersView, uz.negotiate.EncodingAvailability) ?uz.negotiate.Encoding = &uz.negotiate.select_encoding_headers;
    _ = encoding_fn;

    try group.enable_https_ephemeral();
    try group.listen("127.0.0.1", 0);
    try group.catch_shutdown_signals();
    try group.deinit_checked();
}

fn webtransport_stream_surface(init: std.process.Init, allocator: std.mem.Allocator) !void {
    const limits: uz.webtransport.FlowLimits = .{ .data = 8192, .streams_bidi = 8, .streams_uni = 4 };
    const configuration = (uz.ServerConfig{}).with(.{ .webtransport_flow_limits = limits });
    try configuration.validate();
    var app = try uz.Server.builder(init.io)
        .with_max_clients(2)
        .with_webtransport_flow_limits(limits)
        .build(allocator);
    defer app.deinit();
    _ = try app.webtransport_streams("/session", .{ .open = accept_webtransport_child, .writable = webtransport_writable });
    const Handle = uz.webtransport_stream.Handle;
    const finish: *const fn (*@TypeOf(app), Handle) uz.webtransport_stream.OperationError!void = &@TypeOf(app).webtransport_stream_finish;
    const cancel: *const fn (*@TypeOf(app), Handle, u32) uz.webtransport_stream.OperationError!void = &@TypeOf(app).webtransport_stream_cancel;
    const write: *const fn (*@TypeOf(app), Handle, []const u8) uz.webtransport_stream.WriteError!usize = &@TypeOf(app).webtransport_stream_write;
    const want: *const fn (*@TypeOf(app), Handle, bool) uz.webtransport_stream.OperationError!void = &@TypeOf(app).webtransport_stream_want_writable;
    _ = finish;
    _ = cancel;
    _ = write;
    _ = want;
}

fn webtransport_writable(_: *anyopaque, _: uz.webtransport_stream.Handle) void {}

fn accept_webtransport_child(_: *anyopaque, _: uz.webtransport_stream.Info) bool {
    return true;
}

const LegacyFormError = error{
    MissingContentType,
    TooManyQueryParameters,
    QueryComponentTooLong,
    UnsupportedMediaType,
};

fn narrow_legacy_form(request: *const uz.Request) LegacyFormError!uz.query.QueryParams {
    return try request.form();
}

fn exhaustive_legacy_form(request: *const uz.Request) ?uz.query.QueryParams {
    return request.form() catch |err| switch (err) {
        error.MissingContentType => null,
        error.TooManyQueryParameters => null,
        error.QueryComponentTooLong => null,
        error.UnsupportedMediaType => null,
    };
}

/// Compiles new sink metadata and unchanged legacy helpers without a live route.
fn request_body_surface(allocator: std.mem.Allocator) !void {
    try multipart_surface();
    try multipart_sink_surface();
    const begin: uz.BodyBeginFn = body_begin;
    const chunk: uz.BodyChunkFn = body_chunk;
    const end: uz.BodyEndFn = body_end;
    const cancel: uz.BodyCancelFn = body_cancel;
    var context: u8 = 0;
    const route = uz.BodyRoute{
        .sink = uz.BodySink{ .context = &context, .begin = begin, .chunk = chunk, .end = end, .cancel = cancel },
        .limits = uz.BodyLimits{ .max_body_bytes = 100_000_000, .max_active = 1 },
    };
    const policy: uz.BodyMiddlewarePolicy = route.middleware_policy;
    const resume_fn: *const fn (uz.BodyControl) uz.BodyControlError!void = &uz.BodyControl.@"resume";
    const cancel_fn: *const fn (uz.BodyControl) uz.BodyControlError!void = &uz.BodyControl.cancel;
    _ = policy;
    _ = resume_fn;
    _ = cancel_fn;
    var request = uz.Request{ .body = "name=buffered" };
    try request.add_header("Content-Type", "application/x-www-form-urlencoded");
    const form = try narrow_legacy_form(&request);
    if (!std.mem.eql(u8, form.get("name").?, "buffered")) return error.UnexpectedForm;
    if (exhaustive_legacy_form(&request) == null) return error.UnexpectedForm;
    const streaming = uz.StreamingRequest.from_request(&request);
    const params: uz.RouteParamsView = streaming.params;
    _ = params;
    var owned: uz.OwnedStreamingRequest = try streaming.clone(allocator);
    defer owned.deinit();
    const snapshot = owned.view();
    const result: uz.BodyReadError!uz.query.QueryParams = snapshot.form();
    if (result) |_| return error.UnexpectedBufferedBody else |err| switch (err) {
        error.BodyNotBuffered => {},
    }
}

const LegacyMultipartError = error{
    MissingContentType,
    NotMultipartFormData,
    MissingMultipartBoundary,
    InvalidMultipartBoundary,
};

fn narrow_legacy_multipart(request: *const uz.Request) LegacyMultipartError!uz.multipart.Parser {
    return try request.multipart();
}

fn exhaustive_legacy_multipart(request: *const uz.Request) ?uz.multipart.Parser {
    return request.multipart() catch |err| switch (err) {
        error.MissingContentType => null,
        error.NotMultipartFormData => null,
        error.MissingMultipartBoundary => null,
        error.InvalidMultipartBoundary => null,
    };
}

/// Exercises incremental events through the supported package namespace.
fn multipart_surface() !void {
    const entity = "--a\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\ny\r\n--a--";
    var request = uz.Request{ .body = entity };
    try request.add_header("Content-Type", "multipart/form-data; boundary=a");
    var buffered = try narrow_legacy_multipart(&request);
    const part = (try buffered.next_part()) orelse return error.MissingPart;
    if (!std.mem.eql(u8, part.data, "y")) return error.UnexpectedPart;
    if (exhaustive_legacy_multipart(&request) == null) return error.MissingPart;

    var headers: [64]u8 = undefined;
    var carry: [5]u8 = undefined;
    const limits = uz.multipart.StreamingLimits{
        .max_body_bytes = entity.len,
        .max_parts = 1,
        .max_part_headers = 1,
    };
    const storage = uz.multipart.StreamingStorage{ .headers = &headers, .carry = &carry };
    var parser = try uz.multipart.StreamingParser.init("a", limits, storage);
    var offset: usize = 0;
    var data_bytes: usize = 0;
    while (offset < entity.len) {
        const step: uz.multipart.StreamingStep = try parser.next(entity[offset..]);
        offset += step.consumed;
        const event: uz.multipart.StreamingEvent = step.event orelse continue;
        switch (event) {
            .part_begin => |metadata| {
                const view: uz.multipart.PartMeta = metadata;
                if (!std.mem.eql(u8, view.name, "x")) return error.UnexpectedPart;
            },
            .part_data => |data| {
                if (!std.mem.eql(u8, data, "y")) return error.UnexpectedPart;
                data_bytes += data.len;
                offset += try parser.accept_data(data.len);
            },
            .part_end => {},
        }
    }
    try parser.finish();
    if (data_bytes != 1) return error.UnexpectedPart;
}

const MultipartConsumerState = struct {
    parts: usize = 0,
    data_bytes: usize = 0,
    cancellations: usize = 0,
};

fn multipart_sink_surface() !void {
    const entity = "--a\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\ny\r\n--a--";
    var headers: [64]u8 = undefined;
    var carry: [5]u8 = undefined;
    var state: MultipartConsumerState = .{};
    const begin: uz.multipart.PartBeginFn = part_begin;
    const write: uz.multipart.PartWriteFn = part_write;
    const end: uz.multipart.PartEndFn = part_end;
    const cancel: uz.multipart.PartCancelFn = part_cancel;
    const sink = uz.multipart.PartSink{
        .context = &state,
        .begin_part = begin,
        .write_chunk = write,
        .end_part = end,
        .cancel_part = cancel,
    };
    var adapter = uz.multipart.MultipartSink{
        .parser = try uz.multipart.StreamingParser.init("a", .{
            .max_body_bytes = entity.len,
            .max_parts = 1,
            .max_part_headers = 1,
        }, .{ .headers = &headers, .carry = &carry }),
        .sink = sink,
    };
    const progress: uz.BodyProgress = try adapter.consume(entity);
    if (progress.consumed != entity.len or progress.readiness != .ready) return error.UnexpectedProgress;
    try adapter.finish();
    adapter.cancel(.sink_failure);
    if (state.parts != 1 or state.data_bytes != 1 or state.cancellations != 0) return error.UnexpectedPart;
}

fn part_begin(_: *anyopaque, metadata: uz.multipart.PartMeta) !uz.BodyReadiness {
    if (!std.mem.eql(u8, metadata.name, "x")) return error.UnexpectedPart;
    return .ready;
}

fn part_write(context: *anyopaque, input: []const u8) !uz.BodyProgress {
    const state: *MultipartConsumerState = @ptrCast(@alignCast(context));
    state.data_bytes += input.len;
    return .{ .consumed = input.len, .readiness = .ready };
}

fn part_end(context: *anyopaque) !uz.BodyReadiness {
    const state: *MultipartConsumerState = @ptrCast(@alignCast(context));
    state.parts += 1;
    return .ready;
}

fn part_cancel(context: *anyopaque, _: uz.BodyCancelReason) void {
    const state: *MultipartConsumerState = @ptrCast(@alignCast(context));
    state.cancellations += 1;
}

fn body_begin(context: *anyopaque, _: *const uz.StreamingRequest, _: uz.BodyControl) !uz.BodyBinding {
    return .{ .context = context, .readiness = uz.BodyReadiness.ready };
}

fn body_chunk(_: *anyopaque, input: []const u8) !uz.BodyProgress {
    return .{ .consumed = input.len, .readiness = .ready };
}

fn body_end(_: *anyopaque, _: *const uz.StreamingRequest, response: *uz.Response) !void {
    try response.end("204 No Content", "");
}

fn body_cancel(_: *anyopaque, reason: uz.BodyCancelReason) void {
    _ = reason;
}

fn streaming_route_surface(init: std.process.Init) !void {
    var app = try uz.Server.builder(init.io)
        .with_max_clients(1)
        .build(std.heap.page_allocator);
    defer app.deinit();
    var context: u8 = 0;
    const route = uz.BodyRoute{
        .sink = uz.BodySink{
            .context = &context,
            .begin = body_begin,
            .chunk = body_chunk,
            .end = body_end,
            .cancel = body_cancel,
        },
        .limits = uz.BodyLimits{ .max_body_bytes = 1024 * 1024, .max_active = 1 },
        .middleware_policy = .headers_only,
    };
    _ = try app.post_stream("/upload", &route);
    _ = try app.put_stream("/upload", &route);
    _ = try app.patch_stream("/upload", &route);
}

pub fn main(init: std.process.Init) !void {
    var template_storage: [32]u8 = undefined;
    var template_writer = std.Io.Writer.fixed(&template_storage);
    try uz.template.render(&template_writer, "<p>{{ greeting }}</p>", .{ .greeting = "hello" });

    if (init.environ_map.get("UWZ_PACKAGE_CONSUMER_AUTH") != null) {
        if (consumer.sessions) try session_surface(init);
        if (consumer.jwt) try jwt_surface();
        if (consumer.sessions and consumer.sql) try session_postgres_surface(init.gpa);
        return;
    }

    if (comptime consumer.exercise_sql and @hasDecl(uz.sql, "Sql")) {
        if (init.environ_map.get("UWZ_PACKAGE_CONSUMER_SQL") != null) {
            try sql_surface(init.gpa);
        }
    }
    if (init.environ_map.get("UWZ_PACKAGE_CONSUMER_CLUSTER") != null) {
        try cluster_surface(init, std.heap.page_allocator);
    }

    var app = try uz.App(128).init_configured(init.io, std.heap.page_allocator, .{
        .max_connections = 128,
        .max_sse_sessions = 4,
    });
    defer app.deinit();

    _ = try app.get("/", hello);
    _ = try app.get("/events/legacy", legacy_events);
    _ = try app.get("/events", session_events);
    try app.listen("0.0.0.0", 3000);
    try app.run();
}

/// Epochs belong only to this fixture's fresh, single-process key.
const ConsumerSessionState = struct {
    epoch: u64 = 0,

    fn reserve(context: *anyopaque, _: usize, _: [32]u8) error{NonceUnavailable}!u64 {
        const state: *ConsumerSessionState = @ptrCast(@alignCast(context));
        state.epoch = std.math.add(u64, state.epoch, 1) catch return error.NonceUnavailable;
        return state.epoch;
    }

    fn now(_: *anyopaque) i64 {
        return 1_700_000_000;
    }
};

fn session_surface(init: std.process.Init) !void {
    var key: uz.sessions.Key = .{ .material = undefined, .id = 1 };
    try init.io.randomSecure(&key.material);
    defer std.crypto.secureZero(u8, &key.material);
    var state: ConsumerSessionState = .{};
    const config: uz.sessions.Config = .{
        .active_key = &key,
        .nonce_source = .{ .context = &state, .reserve = ConsumerSessionState.reserve },
        .clock = .{ .context = &state, .now = ConsumerSessionState.now },
        .audience = "package-consumer",
    };
    var app = try uz.ConfiguredApp(1, 1024, 4096).init(init.io);
    defer app.deinit();
    _ = try app.sessions(config);

    var worker: uz.sessions.Worker = .{};
    try worker.start(config, 0);
    defer worker.deinit();
    var request: uz.Request = .{ .session_worker = &worker };
    const handle: uz.sessions.Handle = request.session() orelse return error.SessionNotBound;
    var cookie: uz.sessions.CookieBuffer = undefined;
    const payload = "consumer";
    const issued = try handle.login(payload, &cookie);
    const separator = std.mem.indexOfScalar(u8, issued.set_cookie, ';') orelse return error.MissingCookieAttributes;
    try request.add_header("Cookie", issued.set_cookie[0..separator]);
    var storage: uz.sessions.OpenStorage = .{};
    defer storage.clear();
    const opened = try handle.open(&storage);
    if (!std.mem.eql(u8, opened.payload, payload)) return error.IncorrectSessionPayload;
}

fn jwt_surface() !void {
    // RFC 7515 Appendix A.1 publishes this token and its verification key.
    var secret: [64]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    try std.base64.url_safe_no_pad.Decoder.decode(&secret, "AyM1SysPpbyDfgZld3umj1qzKObwVMkoqQ-EstJQLr_T-1qS0gZH75aKtMN3Yj0iPS4hcgUuTwjAzZr1Z9CAow");
    const token = "eyJ0eXAiOiJKV1QiLA0KICJhbGciOiJIUzI1NiJ9." ++
        "eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ." ++
        "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    var key: uz.jwt.Key = .{ .material = try uz.jwt.hs256_key(&secret) };
    defer key.material.clear();
    var storage: uz.jwt.Storage = undefined;
    defer storage.clear();
    const claims = try uz.jwt.verify(uz.jwt.Claims, token, .{
        .algorithms = &.{.hs256},
        .keys = (&key)[0..1],
        .storage = &storage,
        .policy = .{ .now = 1_300_819_379 },
    });
    if (!std.mem.eql(u8, claims.iss orelse "", "joe")) return error.IncorrectJwtIssuer;

    try uz.jwt.jwks.validate_config(.{
        .peer = "127.0.0.1",
        .authority = "issuer.example",
        .path = "/.well-known/jwks.json",
        .ca_path = "consumer_ca.pem",
    });
}

fn session_postgres_surface(allocator: std.mem.Allocator) !void {
    const postgres = uz.sessions.postgres;
    const migration = postgres.migration(1);
    if (migration.sql.len == 0) return error.MissingSessionMigration;
    var module = try uz.sql.Sql.init(allocator, .{
        .user = "consumer",
        .database = "consumer",
        .allow_plaintext = true,
    });
    defer module.db.deinit();
    const store: postgres.Store = .{ .db = &module.db };
    var operation: postgres.Operation = .{};
    var completed = false;
    const action: postgres.Action = .{ .admit = .{ .id = @splat(1), .now_s = 1_700_000_000 } };
    store.submit(&operation, action, &completed, complete_session_probe) catch |err| {
        if (err != error.StoreUnavailable or completed) return err;
        return;
    };
    return error.UnstartedSessionStoreAcceptedQuery;
}

fn complete_session_probe(context: *anyopaque, _: uz.sessions.postgres.Outcome) void {
    const completed: *bool = @ptrCast(@alignCast(context));
    completed.* = true;
}

fn sql_surface(allocator: std.mem.Allocator) !void {
    var module = try uz.sql.Sql.init(allocator, .{
        .user = "consumer",
        .database = "consumer",
        .allow_plaintext = true,
    });
    defer module.db.deinit();
    const hooks: uz.modules.ServiceHooks = module.hooks();
    _ = hooks;
    const query_fn: *const fn (*uz.sql.Db, *uz.sql.Query) uz.sql.RuntimeError!void = &uz.sql.Db.query;
    const begin_fn: *const fn (*uz.sql.Tx, *uz.sql.Query) uz.sql.RuntimeError!void = &uz.sql.Tx.begin;
    _ = query_fn;
    _ = begin_fn;
    const migration = uz.sql.migrate.embedded(1, "consumer", "CREATE TABLE consumer(id INTEGER);");
    _ = migration;
    if (comptime @hasDecl(uz.sql.sqlite, "Db")) {
        var statements: [1]uz.sql.sqlite.Prepared = undefined;
        var lookaside: [8192]u8 align(8) = undefined;
        var db = try uz.sql.sqlite.Db.init(.{}, &statements, &lookaside);
        defer db.deinit();
        try db.prepare(0, "SELECT ?1");
        db.seal();
        var rows = try db.query(0, &.{.{ .value = .{ .int8 = 42 } }});
        defer rows.deinit();
        _ = try rows.next();
    }
}
