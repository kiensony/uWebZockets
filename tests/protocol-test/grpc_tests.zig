const std = @import("std");
const unsupported = @import("skip").unsupported;
const builtin = @import("builtin");
const support = @import("test_support");
const uz = support.public_api;
const grpc = @import("uz.grpc");
const proto = @import("uz.proto");
const frame = grpc.frame;
const h2 = uz.http2_profile;

test "gRPC frame consumes fragmented headers and payloads, then stops at the next message" {
    const options = frame.Options{ .max_message_bytes = 4, .max_messages = 2 };
    var reader: frame.Reader = .{};
    var scratch: [4]u8 = undefined;
    const prefix = try reader.consume(&.{ 0, 0, 0 }, &scratch, options);
    try std.testing.expectEqual(3, prefix.consumed);
    try std.testing.expectEqual(null, prefix.message);
    const middle = try reader.consume(&.{ 0, 3, 'a' }, &scratch, options);
    try std.testing.expectEqual(3, middle.consumed);
    try std.testing.expectEqual(null, middle.message);

    const tail = [_]u8{ 'b', 'c', 0, 0, 0, 0, 0 };
    const first = try reader.consume(&tail, &scratch, options);
    try std.testing.expectEqual(2, first.consumed);
    try std.testing.expectEqualStrings("abc", first.message.?.bytes);
    try std.testing.expect(!first.message.?.compressed);
    const second = try reader.consume(tail[first.consumed..], &scratch, options);
    try std.testing.expectEqual(5, second.consumed);
    try std.testing.expectEqual(0, second.message.?.bytes.len);
    try reader.finish();
}

test "gRPC frame rejects flags immediately and checks lengths, count and end of input" {
    const options = frame.Options{ .max_message_bytes = 2, .max_messages = 1 };
    var reader: frame.Reader = .{};
    var scratch: [2]u8 = undefined;
    try std.testing.expectError(error.InvalidCompressionFlag, reader.consume(&.{2}, &scratch, options));
    try std.testing.expectError(error.CompressionDisabled, reader.consume(&.{1}, &scratch, options));
    try std.testing.expectError(error.MessageTooLarge, reader.consume(&.{ 0, 0, 0, 0, 3 }, &scratch, options));

    reader = .{};
    _ = try reader.consume(&.{ 0, 0, 0, 0, 2, 'a' }, &scratch, options);
    try std.testing.expectError(error.TruncatedMessage, reader.finish());
    _ = try reader.consume("b", &scratch, options);
    try std.testing.expectError(error.TooManyMessages, reader.consume(&.{0}, &scratch, options));
    try reader.finish();
}

test "gRPC frame writes the canonical big-endian length and decodes configured compression" {
    const options = frame.Options{ .max_message_bytes = 2, .max_messages = 1, .allow_compressed = true };
    var header: [frame.header_size]u8 = undefined;
    frame.write_header(&header, true, 0x01020304);
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 2, 3, 4 }, &header);

    var scratch: [2]u8 = undefined;
    var reader: frame.Reader = .{};
    const result = try reader.consume(&.{ 1, 0, 0, 0, 2, 0x12, 0x34 }, &scratch, options);
    try std.testing.expectEqual(7, result.consumed);
    try std.testing.expect(result.message.?.compressed);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34 }, result.message.?.bytes);
}

test "fuzz: gRPC length framing is invariant under DATA fragmentation" {
    try std.testing.fuzz({}, fuzz_frames, .{ .corpus = &.{
        "\x00\x00\x00\x00\x00",
        "\x00\x00\x00\x00\x01\x08\x01\x00\x00\x00\x00",
        "\x00\x00\x00\x00\x05\x08",
        "\x00\xff\xff\xff\xff",
        "\x02",
    } });
}

fn fuzz_frames(_: void, smith: *std.testing.Smith) !void {
    @disableInstrumentation();
    var storage: [256]u8 = undefined;
    const len: usize = @intCast(smith.sliceWeightedBytes(&storage, &.{
        .rangeAtMost(u8, 0, 255, 2),
        .value(u8, 0, 12),
        .value(u8, 1, 5),
    }));
    const bytes = storage[0..len];
    const fragmented = try read_frames(bytes, smith.index(16) + 1);
    const contiguous = try read_frames(bytes, @max(bytes.len, 1));
    try std.testing.expectEqual(contiguous, fragmented);
}

/// A deterministic transcript of complete messages before a terminal error.
const FrameResult = struct {
    hash: u64,
    count: u32,
    failure: ?frame.Error,
};

fn read_frames(input: []const u8, chunk_size: usize) !FrameResult {
    const options = frame.Options{ .max_message_bytes = 32, .max_messages = 8, .allow_compressed = true };
    var scratch: [32]u8 = undefined;
    var reader: frame.Reader = .{};
    var hash = std.hash.Wyhash.init(0);
    var offset: usize = 0;
    while (offset < input.len) {
        const chunk = input[offset..][0..@min(chunk_size, input.len - offset)];
        const progress = reader.consume(chunk, &scratch, options) catch |err| {
            return .{ .hash = hash.final(), .count = reader.messages, .failure = err };
        };
        try std.testing.expect(progress.consumed > 0 and progress.consumed <= chunk.len);
        offset += progress.consumed;
        const message = progress.message orelse continue;
        try std.testing.expect(message.bytes.len <= options.max_message_bytes);
        hash.update(&.{ @intFromBool(message.compressed), @intCast(message.bytes.len) });
        hash.update(message.bytes);
    }
    const failure: ?frame.Error = if (reader.finish()) |_| null else |err| err;
    return .{ .hash = hash.final(), .count = reader.messages, .failure = failure };
}

test "gRPC unary validates request cardinality before running the message handler" {
    var fixture: Fixture = .{};
    try fixture.open(.unary, "/test.Service/Call", "application/grpc+proto");
    const input = "\x00\x00\x00\x00\x01a";
    try std.testing.expectEqual(input.len, fixture.data(input).consumed);
    try std.testing.expectEqual(0, fixture.execution.messages);
    fixture.end();
    try std.testing.expectEqual(1, fixture.execution.messages);
    try std.testing.expectEqual(1, fixture.execution.half_closes);
    try std.testing.expect(fixture.execution.zeroed_context);
    try std.testing.expectEqualStrings("\x00\x00\x00\x00\x02\x08\x01", fixture.wire.output[0..fixture.wire.output_len]);
    try std.testing.expectEqual(1, fixture.wire.initial_heads);
    try std.testing.expectEqual(1, fixture.wire.trailers);
    try std.testing.expectEqualStrings("0", fixture.wire.status[0..fixture.wire.status_len]);
    fixture.close(.completed);
    fixture.close(.reset);
    try std.testing.expectEqual(1, fixture.execution.completions);
    try std.testing.expectEqual(0, fixture.execution.cancels);

    try fixture.open(.unary, "/test.Service/Call", "application/grpc");
    const excess = input ++ input;
    try std.testing.expectEqual(excess.len, fixture.data(excess).consumed);
    fixture.end();
    try std.testing.expectEqual(0, fixture.execution.messages);
    try std.testing.expectEqual(1, fixture.wire.terminal_heads);
    try std.testing.expectEqualStrings("12", fixture.wire.status[0..fixture.wire.status_len]);

    try fixture.open(.unary, "/test.Service/Call", "application/grpc");
    fixture.end();
    try std.testing.expectEqual(0, fixture.execution.messages);
    try std.testing.expectEqual(1, fixture.wire.terminal_heads);
    try std.testing.expectEqualStrings("12", fixture.wire.status[0..fixture.wire.status_len]);
}

test "gRPC h2c unary completes without application allocations after startup" {
    // libxev IOCP reports INVALID_HANDLE when the selector cancels a pending
    // loopback connect, so the server thread cannot drain and the test runner
    // hangs until the job timeout. Frame and streaming coverage above still
    // runs on Windows; native gRPC runtime remains a Windows follow-up.
    if (builtin.os.tag == .windows)
        return unsupported("gRPC h2c loopback cannot drain canceled IOCP connects");
    var execution: Execution = .{};
    const methods = [_]grpc.Method{
        .{ .path = "/test.Service/Call", .mode = .unary, .handle = handle, .context = &execution },
    };
    const service = grpc.Service{ .methods = &methods, .max_message_bytes = 16, .context_bytes = @sizeOf(WorkerState) };
    var allocations = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var app = try LoopbackApp.init_configured(std.testing.io, allocations.allocator(), .{
        .max_connections = 1,
        .max_h2_profile_state_size = 4096,
    });
    defer app.deinit();
    try app.set_http2_profile(try service.profile());
    try app.listen("127.0.0.1", 0);
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", try support.tcp.listener_port(&app.listeners[0]));
    // A client failure can request shutdown as soon as the loop thread launches.
    app.cluster_wakeup = try support.xev.Async.init();

    var runner = LoopbackRunner{ .app = &app };
    const thread = try std.Thread.spawn(.{}, LoopbackRunner.run, .{&runner});
    var joined = false;
    defer if (!joined) {
        app.request_shutdown();
        thread.join();
    };
    {
        var pending: [2]ExchangeResult = undefined;
        var race = std.Io.Select(ExchangeResult).init(std.testing.io, &pending);
        defer race.cancelDiscard();
        try race.concurrent(.reply, exchange_h2_unary, .{address});
        try race.concurrent(.deadline, std.Io.sleep, .{ std.testing.io, .fromSeconds(5), .awake });
        switch (try race.await()) {
            .reply => |result| try result,
            .deadline => |result| {
                try result;
                return error.GrpcLoopbackDeadline;
            },
        }
    }
    app.request_shutdown();
    thread.join();
    joined = true;
    if (runner.failure) |err| return err;
    try std.testing.expectEqual(1, execution.messages);
    try std.testing.expectEqual(1, execution.completions);
    try std.testing.expectEqual(0, execution.cancels);
    try std.testing.expectEqual(1, allocations.allocations);
    try std.testing.expect(!allocations.has_induced_failure);
}

const LoopbackApp = uz.App(1);

test "SSE loopback a flow-controlled HTTP/2 event leaves its sibling gRPC call writable" {
    var execution: Execution = .{};
    const methods = [_]grpc.Method{
        .{ .path = "/test.Service/Call", .mode = .unary, .handle = handle, .context = &execution },
    };
    const service = grpc.Service{ .methods = &methods, .max_message_bytes = 16, .context_bytes = @sizeOf(WorkerState) };
    var app = try LoopbackApp.init_configured(std.testing.io, std.testing.allocator, .{
        .max_connections = 1,
        .max_h2_profile_state_size = 4096,
        .max_sse_sessions = 1,
        .sse_pending_bytes = 1024,
    });
    defer app.deinit();
    var route_error: ?anyerror = null;
    _ = try app.get_context("/sse", &route_error, start_sse);
    try app.set_http2_profile(try service.profile());
    try app.listen("127.0.0.1", 0);
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", try support.tcp.listener_port(&app.listeners[0]));
    app.cluster_wakeup = try support.xev.Async.init();

    var runner = LoopbackRunner{ .app = &app };
    const thread = try std.Thread.spawn(.{}, LoopbackRunner.run, .{&runner});
    var joined = false;
    defer if (!joined) {
        app.request_shutdown();
        thread.join();
    };
    {
        // IOCP must finish the loopback connect before the selector can cancel I/O.
        const client = try address.connect(std.testing.io, .{ .mode = .stream });
        defer client.close(std.testing.io);
        var pending: [2]ExchangeResult = undefined;
        var race = std.Io.Select(ExchangeResult).init(std.testing.io, &pending);
        defer race.cancelDiscard();
        try race.concurrent(.reply, exchange_sse_and_grpc, .{client});
        try race.concurrent(.deadline, std.Io.sleep, .{ std.testing.io, .fromSeconds(5), .awake });
        switch (try race.await()) {
            .reply => |result| try result,
            .deadline => |result| {
                try result;
                return error.SseGrpcLoopbackDeadline;
            },
        }
    }
    app.request_shutdown();
    thread.join();
    joined = true;
    if (runner.failure) |err| return err;
    if (route_error) |err| return err;
    try std.testing.expectEqual(1, execution.messages);
    try std.testing.expectEqual(1, execution.completions);
    try std.testing.expectEqual(0, execution.cancels);
}

fn start_sse(context: *anyopaque, req: *uz.Request, res: *uz.Response) void {
    const failure: *?anyerror = @ptrCast(@alignCast(context));
    const session = res.begin_sse(req, .{}) catch |err| {
        failure.* = err;
        return;
    };
    _ = session.send_event(null, "event larger than the stream window", null) catch |err| {
        failure.* = err;
        return;
    };
}

fn exchange_sse_and_grpc(client: std.Io.net.Stream) anyerror!void {
    var write_buffer: [128]u8 = undefined;
    var writer = client.writer(std.testing.io, &write_buffer);
    try writer.interface.writeAll(uz.http2.client_preface);
    // The SSE record exceeds 8 bytes. The gRPC reply fits in its own window.
    try write_h2_request_frame(&writer.interface, .settings, 0, 0, "\x00\x04\x00\x00\x00\x08");
    try write_h2_request_frame(&writer.interface, .headers, 0x5, 1, "\x82\x86\x04\x04/sse");
    const request = "\x83\x86\x04\x12/test.Service/Call\x0f\x10\x10application/grpc";
    try write_h2_request_frame(&writer.interface, .headers, 0x4, 3, request);
    try write_h2_request_frame(&writer.interface, .data, 0x1, 3, "\x00\x00\x00\x00\x00");
    try writer.interface.flush();

    var read_buffer: [128]u8 = undefined;
    var reader = client.reader(std.testing.io, &read_buffer);
    try expect_sse_and_grpc(&reader.interface);
}

fn expect_sse_and_grpc(reader: *std.Io.Reader) !void {
    var prefix: [8]u8 = undefined;
    var length: usize = 0;
    var grpc_message = false;
    var grpc_done = false;
    for (0..16) |_| {
        var encoded: [9]u8 = undefined;
        try reader.readSliceAll(&encoded);
        const header = try uz.http2.FrameHeader.parse(&encoded);
        var bytes: [128]u8 = undefined;
        if (header.payload_length > bytes.len) return error.SseGrpcFrameTooLarge;
        const payload = bytes[0..header.payload_length];
        try reader.readSliceAll(payload);
        if (header.stream_id == 1 and header.frame_type == @backingInt(uz.http2.FrameType.data)) {
            try std.testing.expectEqual(0, header.flags & 1);
            try std.testing.expect(payload.len <= prefix.len - length);
            @memcpy(prefix[length..][0..payload.len], payload);
            length += payload.len;
        }
        if (header.stream_id == 3 and header.frame_type == @backingInt(uz.http2.FrameType.data)) {
            try std.testing.expectEqualStrings("\x00\x00\x00\x00\x02\x08\x01", payload);
            grpc_message = true;
        }
        if (header.stream_id == 3 and header.frame_type == @backingInt(uz.http2.FrameType.headers) and header.flags & 1 != 0) {
            try expect_grpc_success_trailer(payload);
            grpc_done = true;
        }
        if (grpc_done and length == prefix.len) {
            try std.testing.expect(grpc_message);
            return std.testing.expectEqualStrings("data: ev", &prefix);
        }
    }
    return error.MissingGrpcReplyDuringSseStall;
}

fn expect_grpc_success_trailer(payload: []const u8) !void {
    const hpack = uz.http2_hpack;
    var table = try hpack.DynamicTable.init(&.{}, &.{}, 0);
    var decoder = hpack.Decoder.init(&table, 128);
    var fields: [1]hpack.Header = undefined;
    var field_bytes: [128]u8 = undefined;
    const decoded = try decoder.decode_fields(payload, &fields, &field_bytes);
    try std.testing.expectEqual(1, decoded.len);
    try std.testing.expectEqualStrings("grpc-status", decoded[0].name);
    try std.testing.expectEqualStrings("0", decoded[0].value);
}

/// Preserves event-loop errors until the test thread joins.
const LoopbackRunner = struct {
    app: *LoopbackApp,
    failure: ?anyerror = null,

    fn run(runner: *LoopbackRunner) void {
        runner.app.run() catch |err| {
            runner.failure = err;
        };
    }
};

/// The completed exchange or the deadline that bounds a stalled peer.
const ExchangeResult = union(enum) {
    reply: anyerror!void,
    deadline: std.Io.Cancelable!void,
};

fn exchange_h2_unary(address: std.Io.net.IpAddress) anyerror!void {
    const client = try address.connect(std.testing.io, .{ .mode = .stream });
    defer client.close(std.testing.io);
    var write_buffer: [128]u8 = undefined;
    var writer = client.writer(std.testing.io, &write_buffer);
    try writer.interface.writeAll(uz.http2.client_preface);
    try write_h2_request_frame(&writer.interface, .settings, 0, 0, "");
    // Indexed POST and http, followed by literal :path and content-type.
    const request = "\x83\x86\x04\x12/test.Service/Call\x0f\x10\x10application/grpc";
    try write_h2_request_frame(&writer.interface, .headers, 0x4, 1, request);
    try write_h2_request_frame(&writer.interface, .data, 0x1, 1, "\x00\x00\x00\x00\x00");
    try writer.interface.flush();

    var read_buffer: [128]u8 = undefined;
    var reader = client.reader(std.testing.io, &read_buffer);
    try expect_h2_unary_reply(&reader.interface);
}

fn write_h2_request_frame(writer: *std.Io.Writer, frame_type: uz.http2.FrameType, flags: u8, stream_id: u32, payload: []const u8) !void {
    var encoded: [9]u8 = undefined;
    const header = uz.http2.FrameHeader{
        .payload_length = @intCast(payload.len),
        .frame_type = @backingInt(frame_type),
        .flags = flags,
        .stream_id = stream_id,
    };
    try header.encode(&encoded);
    try writer.writeAll(&encoded);
    try writer.writeAll(payload);
}

/// Expected HTTP/2 ordering for a successful unary RPC.
const ReplyStage = enum { initial, message, trailers };

fn expect_h2_unary_reply(reader: *std.Io.Reader) !void {
    const hpack = uz.http2_hpack;
    var table = try hpack.DynamicTable.init(&.{}, &.{}, 0);
    var decoder = hpack.Decoder.init(&table, 256);
    var stage: ReplyStage = .initial;
    for (0..12) |_| {
        var encoded: [9]u8 = undefined;
        try reader.readSliceAll(&encoded);
        const header = try uz.http2.FrameHeader.parse(&encoded);
        var bytes: [128]u8 = undefined;
        try std.testing.expect(header.payload_length <= bytes.len);
        const payload = bytes[0..header.payload_length];
        try reader.readSliceAll(payload);
        if (header.stream_id == 0 or header.frame_type == @backingInt(uz.http2.FrameType.window_update)) continue;
        try std.testing.expectEqual(1, header.stream_id);

        if (stage == .message) {
            try std.testing.expectEqual(@backingInt(uz.http2.FrameType.data), header.frame_type);
            try std.testing.expectEqual(0, header.flags);
            try std.testing.expectEqualStrings("\x00\x00\x00\x00\x02\x08\x01", payload);
            stage = .trailers;
            continue;
        }
        try std.testing.expectEqual(@backingInt(uz.http2.FrameType.headers), header.frame_type);
        var fields: [4]hpack.Header = undefined;
        var field_bytes: [128]u8 = undefined;
        const decoded = try decoder.decode_fields(payload, &fields, &field_bytes);
        if (stage == .initial) {
            try std.testing.expectEqual(0x4, header.flags);
            try std.testing.expectEqual(2, decoded.len);
            try std.testing.expectEqualStrings(":status", decoded[0].name);
            try std.testing.expectEqualStrings("200", decoded[0].value);
            try std.testing.expectEqualStrings("content-type", decoded[1].name);
            try std.testing.expectEqualStrings("application/grpc", decoded[1].value);
            stage = .message;
            continue;
        }
        try std.testing.expectEqual(0x5, header.flags);
        try std.testing.expectEqual(1, decoded.len);
        try std.testing.expectEqualStrings("grpc-status", decoded[0].name);
        return std.testing.expectEqualStrings("0", decoded[0].value);
    }
    return error.MissingGrpcTrailers;
}

test "gRPC streaming keeps DATA ordering across partial writes and blocked trailers" {
    var fixture: Fixture = .{};
    try fixture.open(.bidirectional, "/test.Service/Call", "application/grpc");
    fixture.wire.credit = 3;
    const first = "\x00\x00\x00\x00\x01a";
    const second = "\x00\x00\x00\x00\x01b";
    const input = first ++ second;
    const progress = fixture.data(input);
    try std.testing.expect(progress.paused);
    try std.testing.expectEqual(first.len, progress.consumed);
    try std.testing.expectEqual(1, fixture.execution.messages);
    try std.testing.expectEqual(3, fixture.wire.output_len);

    fixture.wire.credit = 64;
    fixture.writable();
    try std.testing.expectEqualStrings(first, fixture.wire.output[0..fixture.wire.output_len]);
    try std.testing.expectEqual(second.len, fixture.data(input[progress.consumed..]).consumed);
    try std.testing.expectEqual(2, fixture.execution.messages);
    fixture.wire.block_terminal = true;
    fixture.end();
    try std.testing.expectEqualStrings(input, fixture.wire.output[0..fixture.wire.output_len]);
    try std.testing.expectEqual(0, fixture.wire.trailers);
    fixture.wire.block_terminal = false;
    fixture.writable();
    fixture.writable();
    try std.testing.expectEqual(1, fixture.wire.trailers);
    try std.testing.expectEqual(1, fixture.wire.initial_heads);
    try std.testing.expectEqualStrings("0", fixture.wire.status[0..fixture.wire.status_len]);
}

test "gRPC supports client-streaming accumulation and bounded server-streaming bursts" {
    var fixture: Fixture = .{};
    const message = "\x00\x00\x00\x00\x00";
    try fixture.open(.client_streaming, "/test.Service/Call", "application/grpc");
    const input = message ++ message;
    try std.testing.expectEqual(input.len, fixture.data(input).consumed);
    try std.testing.expectEqual(2, fixture.execution.messages);
    try std.testing.expectEqual(0, fixture.wire.output_len);
    fixture.end();
    try std.testing.expectEqualStrings("\x00\x00\x00\x00\x02\x08\x02", fixture.wire.output[0..fixture.wire.output_len]);
    try std.testing.expectEqualStrings("0", fixture.wire.status[0..fixture.wire.status_len]);

    try fixture.open(.server_streaming, "/test.Service/Call", "application/grpc");
    try std.testing.expectEqual(message.len, fixture.data(message).consumed);
    fixture.wire.credit = 5;
    fixture.end();
    try std.testing.expectEqual(0, fixture.wire.trailers);
    try std.testing.expectEqual(5, fixture.wire.output_len);
    fixture.wire.credit = 64;
    fixture.writable();
    try std.testing.expectEqualStrings(message ++ message ++ message, fixture.wire.output[0..fixture.wire.output_len]);
    try std.testing.expectEqual(1, fixture.wire.trailers);
    try std.testing.expectEqualStrings("0", fixture.wire.status[0..fixture.wire.status_len]);
}

test "gRPC rejects an early successful single-request call before application DATA" {
    var fixture: Fixture = .{ .early_finish = true };
    try fixture.open(.server_streaming, "/test.Service/Call", "application/grpc");
    try std.testing.expectEqual(error.RequestIncomplete, fixture.execution.send_failure.?);
    try std.testing.expectEqual(0, fixture.wire.initial_heads);
    try std.testing.expectEqual(1, fixture.wire.terminal_heads);
    try std.testing.expectEqualStrings("13", fixture.wire.status[0..fixture.wire.status_len]);
}

test "gRPC cancellation releases a blocked executor exactly once" {
    var fixture: Fixture = .{};
    try fixture.open(.bidirectional, "/test.Service/Call", "application/grpc");
    fixture.wire.credit = 0;
    const progress = fixture.data("\x00\x00\x00\x00\x01a");
    try std.testing.expect(progress.paused);
    fixture.close(.reset);
    fixture.close(.connection_closed);
    fixture.wire.credit = 64;
    fixture.writable();
    try std.testing.expectEqual(1, fixture.execution.cancels);
    try std.testing.expectEqual(h2.CloseReason.reset, fixture.execution.cancel_reason.?);
    try std.testing.expectEqual(0, fixture.execution.completions);
    try std.testing.expectEqual(0, fixture.wire.output_len);
    try std.testing.expectEqual(0, fixture.wire.trailers);
}

test "gRPC sends separate trailers for a successful empty stream" {
    var fixture: Fixture = .{};
    try fixture.open(.bidirectional, "/test.Service/Call", "application/grpc");
    fixture.wire.block_initial = true;
    fixture.wire.block_terminal = true;
    fixture.end();
    try std.testing.expectEqual(0, fixture.wire.initial_heads);
    try std.testing.expectEqual(0, fixture.wire.trailers);

    fixture.wire.block_initial = false;
    fixture.writable();
    try std.testing.expectEqual(1, fixture.wire.initial_heads);
    try std.testing.expectEqual(200, fixture.wire.http_status);
    try std.testing.expectEqual(0, fixture.wire.status_len);
    try std.testing.expectEqual(0, fixture.wire.trailers);

    fixture.wire.block_terminal = false;
    fixture.writable();
    fixture.writable();
    try std.testing.expectEqual(1, fixture.wire.initial_heads);
    try std.testing.expectEqual(1, fixture.wire.trailers);
    try std.testing.expectEqual(0, fixture.wire.terminal_heads);
    try std.testing.expectEqual(0, fixture.wire.output_len);
    try std.testing.expectEqualStrings("0", fixture.wire.status[0..fixture.wire.status_len]);
    try std.testing.expectEqual(1, fixture.execution.half_closes);
}

test "gRPC emits mapped trailers-only statuses and percent-encodes messages" {
    var fixture: Fixture = .{};
    try fixture.open(.unary, "/test.Service/Missing", "application/grpc");
    try std.testing.expectEqual(0, fixture.execution.opens);
    try std.testing.expectEqual(200, fixture.wire.http_status);
    try std.testing.expectEqual(0, fixture.wire.initial_heads);
    try std.testing.expectEqual(1, fixture.wire.terminal_heads);
    try std.testing.expectEqualStrings("12", fixture.wire.status[0..fixture.wire.status_len]);

    try fixture.open(.unary, "/test.Service/Call", "application/json");
    try std.testing.expectEqual(415, fixture.wire.http_status);
    try std.testing.expectEqual(0, fixture.execution.opens);

    try fixture.open(.unary, "/test.Service/Call", "application/grpc");
    _ = fixture.data("\x02");
    try std.testing.expectEqualStrings("13", fixture.wire.status[0..fixture.wire.status_len]);

    try fixture.open(.unary, "/test.Service/Call", "application/grpc");
    _ = fixture.data("\x00\x00\x00\x00\x11");
    try std.testing.expectEqualStrings("8", fixture.wire.status[0..fixture.wire.status_len]);

    try fixture.open(.unary, "/test.Service/Call", "application/grpc");
    _ = fixture.data("\x00\x00\x00\x00\x01");
    fixture.end();
    try std.testing.expectEqualStrings("13", fixture.wire.status[0..fixture.wire.status_len]);
    try std.testing.expectEqual(0, fixture.execution.messages);

    try fixture.open(.unary, "/test.Service/Call", "application/grpc");
    fixture.execution.failure = " percent%\n UTF-8 \xc3\xa9 ";
    _ = fixture.data("\x00\x00\x00\x00\x00");
    fixture.end();
    const status = fixture.wire.status[0..fixture.wire.status_len];
    const message = fixture.wire.message[0..fixture.wire.message_len];
    const headers = [_]uz.http2_hpack.Header{
        .{ .name = "grpc-status", .value = status },
        .{ .name = "grpc-message", .value = message },
    };
    var block: [128]u8 = undefined;
    _ = try uz.http2_hpack.encode_response(200, &headers, &block);
    _ = try uz.http2_hpack.encode_trailers(&headers, &block);
    try std.testing.expectEqualStrings("3", status);
    try std.testing.expectEqualStrings("%20percent%25%0A UTF-8 %C3%A9%20", message);
}

test "gRPC compression requires both configured codec and message negotiation" {
    var fixture: Fixture = .{ .use_codec = true };
    try fixture.open(.bidirectional, "/test.Service/Call", "application/grpc");
    const input = "\x01\x00\x00\x00\x02ba";
    try std.testing.expectEqual(input.len, fixture.data(input).consumed);
    fixture.end();
    try std.testing.expectEqual(1, fixture.execution.messages);
    try std.testing.expectEqualStrings(input, fixture.wire.output[0..fixture.wire.output_len]);
    try std.testing.expect(fixture.wire.encoding);

    fixture.use_codec = false;
    try fixture.open(.bidirectional, "/test.Service/Call", "application/grpc");
    _ = fixture.data(input);
    fixture.end();
    try std.testing.expectEqual(0, fixture.execution.messages);
    try std.testing.expectEqualStrings("13", fixture.wire.status[0..fixture.wire.status_len]);
}

/// Deliberately bounded transport surrogate with independently controlled HEADERS and DATA credit.
const Wire = struct {
    output: [128]u8 = undefined,
    output_len: usize = 0,
    credit: usize = 128,
    status: [2]u8 = undefined,
    status_len: usize = 0,
    message: [128]u8 = undefined,
    message_len: usize = 0,
    initial_heads: usize = 0,
    terminal_heads: usize = 0,
    trailers: usize = 0,
    resets: usize = 0,
    http_status: u16 = 0,
    block_initial: bool = false,
    block_terminal: bool = false,
    encoding: bool = false,
};

/// Terminal event counts and the application scenario under test.
const Execution = struct {
    opens: usize = 0,
    messages: usize = 0,
    half_closes: usize = 0,
    completions: usize = 0,
    cancels: usize = 0,
    cancel_reason: ?h2.CloseReason = null,
    failure: ?[]const u8 = null,
    send_failure: ?grpc.SendError = null,
    zeroed_context: bool = false,
    compress: bool = false,
    early_finish: bool = false,
};

/// A worker's fixed flow, message and application buffers for one RPC.
const Fixture = struct {
    storage: [4096]u8 align(h2.state_alignment) = undefined,
    execution: Execution = .{},
    wire: Wire = .{},
    method: grpc.Method = undefined,
    service: grpc.Service = undefined,
    profile: h2.Profile = undefined,
    raw: h2.Call = undefined,
    use_codec: bool = false,
    early_finish: bool = false,

    fn open(fixture: *Fixture, mode: grpc.Mode, path: []const u8, media: []const u8) !void {
        fixture.execution = .{ .compress = fixture.use_codec, .early_finish = fixture.early_finish };
        fixture.wire = .{};
        @memset(&fixture.storage, 0xa5);
        fixture.method = .{
            .path = "/test.Service/Call",
            .mode = mode,
            .handle = handle,
            .context = &fixture.execution,
        };
        fixture.service = .{
            .methods = (&fixture.method)[0..1],
            .max_message_bytes = 16,
            .max_messages_per_stream = 3,
            .context_bytes = @sizeOf(WorkerState),
            .codec = if (fixture.use_codec) .{ .name = "reverse", .decompress = reverse, .compress = reverse } else null,
        };
        fixture.profile = try fixture.service.profile();
        fixture.raw = .{
            .context = fixture.profile.context,
            .state = fixture.storage[0..fixture.profile.state_size],
            .stream = .{
                .context = &fixture.wire,
                .generation = 1,
                .id = 1,
                .index = 0,
                .write_head_fn = write_head,
                .write_data_fn = write_data,
                .reset_fn = reset,
            },
        };
        var request = uz.Request{ .path = path, .target = path, .method = "POST" };
        try request.add_header("content-type", media);
        if (fixture.use_codec) {
            try request.add_header("grpc-encoding", "reverse");
            try request.add_header("grpc-accept-encoding", "identity, reverse");
        }
        try std.testing.expect(fixture.profile.matches(fixture.profile.context, &request));
        fixture.profile.open(fixture.raw, &request);
    }

    fn close(fixture: *Fixture, reason: h2.CloseReason) void {
        fixture.profile.close(fixture.raw, reason);
    }

    fn data(fixture: *Fixture, bytes: []const u8) h2.DataResult {
        return fixture.profile.data(fixture.raw, bytes, false);
    }

    fn end(fixture: *Fixture) void {
        _ = fixture.profile.data(fixture.raw, "", true);
    }

    fn writable(fixture: *Fixture) void {
        fixture.profile.writable(fixture.raw);
    }
};

/// An example executor's typed per-call state.
const WorkerState = struct { count: u32 };

const Reply = struct {
    count: u32 = 0,
    pub const proto_fields: []const proto.FieldSpec = &.{.{ .number = 1, .field = "count", .kind = .uint32 }};
};

fn handle(call: *grpc.Call, event: grpc.Event) void {
    const execution: *Execution = @ptrCast(@alignCast(call.method.context.?));
    const state: *WorkerState = @ptrCast(call.state.ptr);
    switch (event) {
        .open => {
            execution.opens += 1;
            execution.zeroed_context = state.count == 0;
            if (execution.early_finish) {
                call.send("") catch |err| {
                    execution.send_failure = err;
                };
                call.finish(.ok, "");
            }
        },
        .message => |bytes| {
            execution.messages += 1;
            state.count += 1;
            if (call.method.mode == .bidirectional) {
                const result = if (execution.compress) call.send_compressed(bytes) else call.send(bytes);
                result catch call.finish(.internal, "unexpected staging error");
            }
        },
        .half_close => handle_end(call, execution, state),
        .writable => {
            if (call.method.mode == .server_streaming) send_burst(call, state);
        },
        .completed => execution.completions += 1,
        .cancelled => |reason| {
            execution.cancels += 1;
            execution.cancel_reason = reason;
        },
    }
}

fn handle_end(call: *grpc.Call, execution: *Execution, state: *WorkerState) void {
    execution.half_closes += 1;
    if (execution.failure) |failure| return call.finish(.invalid_argument, failure);
    switch (call.method.mode) {
        .unary, .client_streaming => {
            call.send_proto(Reply, &.{ .count = state.count }, .{}) catch return call.finish(.internal, "encoding failed");
            call.finish(.ok, "");
        },
        .server_streaming => {
            state.count = 3;
            send_burst(call, state);
        },
        .bidirectional => call.finish(.ok, ""),
    }
}

fn send_burst(call: *grpc.Call, state: *WorkerState) void {
    if (state.count == 0) return call.finish(.ok, "");
    call.send("") catch return call.finish(.internal, "unexpected staging error");
    state.count -= 1;
}

fn reverse(input: []const u8, output: []u8) grpc.CodecError!usize {
    if (input.len > output.len) return error.MessageTooLarge;
    for (input, 0..) |byte, i| output[input.len - 1 - i] = byte;
    return input.len;
}

fn write_head(stream: h2.Stream, kind: h2.HeadKind, http_status: u16, fields: []const h2.Header) h2.WriteError!void {
    const wire: *Wire = @ptrCast(@alignCast(stream.context));
    if (if (kind == .initial) wire.block_initial else wire.block_terminal) return error.WouldBlock;
    switch (kind) {
        .initial => wire.initial_heads += 1,
        .terminal => wire.terminal_heads += 1,
        .trailers => wire.trailers += 1,
    }
    if (kind != .trailers) wire.http_status = http_status;
    for (fields) |field| {
        if (std.mem.eql(u8, field.name, "grpc-status")) {
            wire.status_len = field.value.len;
            @memcpy(wire.status[0..wire.status_len], field.value);
        }
        if (std.mem.eql(u8, field.name, "grpc-message")) {
            wire.message_len = field.value.len;
            @memcpy(wire.message[0..wire.message_len], field.value);
        }
        if (std.mem.eql(u8, field.name, "grpc-encoding")) wire.encoding = true;
    }
}

fn write_data(stream: h2.Stream, input: []const u8) h2.WriteError!usize {
    const wire: *Wire = @ptrCast(@alignCast(stream.context));
    if (wire.credit == 0) return error.WouldBlock;
    const count = @min(input.len, wire.credit, wire.output.len - wire.output_len);
    if (count == 0) return error.WouldBlock;
    @memcpy(wire.output[wire.output_len..][0..count], input[0..count]);
    wire.output_len += count;
    wire.credit -= count;
    return count;
}

fn reset(stream: h2.Stream) h2.WriteError!void {
    const wire: *Wire = @ptrCast(@alignCast(stream.context));
    wire.resets += 1;
}
