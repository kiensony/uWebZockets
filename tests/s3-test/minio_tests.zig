const std = @import("std");
const unsupported = @import("../skip.zig").unsupported;
const testing = std.testing;
const uz = @import("test_support").public_api;
const s3 = uz.s3;
const runner = @import("worker.zig");
const Transfer = @import("../transport-test/client_tests.zig").Transfer;

const bucket = "uwz-integration";
const original: s3.Object = .{ .bucket = bucket, .key = "case/a +%&.txt" };
const duplicate: s3.Object = .{ .bucket = bucket, .key = "case/b.txt" };
const payload = "signed object bytes";

fn run(worker: *runner.Worker, input: s3.Request, capture: *runner.Capture) !s3.Outcome {
    const result = try runner.run(worker, input, capture);
    if (result.outcome == .failure) return result.outcome.failure;
    return result.outcome;
}

fn check_objects(worker: *runner.Worker) !void {
    var capture: runner.Capture = .{};
    const put = try run(worker, .{ .put_object = .{ .object = original, .body = .{ .bytes = payload } } }, &capture);
    try testing.expect(put.object.etag.len != 0);
    const head = try run(worker, .{ .head_object = original }, &capture);
    try testing.expectEqual(@as(?u64, payload.len), head.object.content_length);
    const copy = try run(worker, .{ .copy_object = .{ .source = original, .destination = duplicate } }, &capture);
    try testing.expect(copy.object.etag.len != 0);
    var buffer: [128]u8 = undefined;
    _ = try run(worker, .{ .get_object = .{ .object = duplicate, .destination = .{ .buffer = &buffer } } }, &capture);
    try testing.expectEqualStrings(payload, buffer[0..@intCast(capture.result.delivered_bytes)]);

    var first_text: [4096]u8 = undefined;
    var next_text: [4096]u8 = undefined;
    var entries: [1]s3.xml.Entry = undefined;
    var list: s3.List = .{ .bucket = bucket, .prefix = "case/", .max_keys = 1, .entries = &entries, .text = &first_text };
    const first = (try run(worker, .{ .list_objects_v2 = list }, &capture)).page;
    try testing.expect(first.is_truncated);
    try testing.expectEqualStrings(original.key, first.entries[0].key);
    list.continuation_token = first.next_continuation_token;
    list.text = &next_text;
    const last = (try run(worker, .{ .list_objects_v2 = list }, &capture)).page;
    try testing.expect(!last.is_truncated);
    try testing.expectEqualStrings(duplicate.key, last.entries[0].key);
    _ = try run(worker, .{ .delete_object = duplicate }, &capture);
    const missing = try runner.run(worker, .{ .head_object = duplicate }, &capture);
    try testing.expectEqual(404, missing.status);
    try testing.expectEqual(error.NotFound, missing.outcome.failure);
    try testing.expect(missing.request_id.len > 0);
}

fn check_multipart(worker: *runner.Worker) !void {
    var initiation: runner.Capture = .{};
    var uploaded: runner.Capture = .{};
    var output: runner.Capture = .{};
    const created = try run(worker, .{ .create_multipart_upload = original }, &initiation);
    const upload: s3.Upload = .{ .object = original, .id = created.upload_id };
    var data: [81921]u8 = undefined;
    for (&data, 0..) |*byte, index| byte.* = @truncate(index);
    var source: Transfer = .{ .bytes = &data };
    const part = try run(worker, .{ .upload_part = .{
        .upload = upload,
        .number = 1,
        .body = .{ .producer = source.source() },
    } }, &uploaded);
    try testing.expectEqual(data.len, source.offset);
    var body: [1024]u8 = undefined;
    const completed = try run(worker, .{ .complete_multipart_upload = .{
        .upload = upload,
        .parts = &.{.{ .number = 1, .etag = part.object.etag }},
        .buffer = &body,
    } }, &output);
    try testing.expect(completed.object.etag.len > 0);
    var sink: Transfer = .{ .bytes = &data };
    _ = try run(worker, .{ .get_object = .{ .object = original, .destination = .{ .sink = sink.sink() } } }, &output);
    try testing.expectEqual(data.len, sink.offset);
    const next = try run(worker, .{ .create_multipart_upload = original }, &initiation);
    _ = try run(worker, .{ .abort_multipart_upload = .{ .object = original, .id = next.upload_id } }, &output);
}

/// Exercise bearer URLs as a separate client without adding Authorization.
fn check_presigned(config: s3.Config) !void {
    var storage: uz.client.FetchStorage = undefined;
    var capability: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &capability);
    const now = std.Io.Clock.now(.real, testing.io).nanoseconds;
    for ([_]uz.client.Method{ .put, .get }) |method| {
        const url = try s3.presign(&capability, config, .{
            .object = original,
            .method = method,
            .expires_seconds = 120,
            .unix_seconds = @intCast(@divTrunc(now, std.time.ns_per_s)),
        });
        const offset = std.mem.findScalar(u8, url["https://".len..], '/') orelse return error.MissingTarget;
        const outcome = try uz.client.fetch_blocking(testing.io, .{
            .method = method,
            .host = config.endpoint.peer,
            .authority = config.endpoint.authority,
            .path = url["https://".len + offset ..],
            .body = if (method == .put) payload else "",
        }, .{ .tls = .{ .ca_path = config.ca_path }, .port = config.endpoint.port }, &storage);
        if (outcome == .failure) return error.PresignedFetchFailed;
        try testing.expectEqual(200, outcome.response.status);
        if (method == .get) try testing.expect(std.mem.eql(u8, outcome.response.body, payload));
    }
}

test "s3: MinIO integration verifies signed operations, streaming and presigned access" {
    const allocator = testing.allocator;
    const port = testing.environ.getAlloc(allocator, "UWZ_MINIO_TEST_PORT") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return unsupported(
            "MinIO integration requires the disposable server from scripts/test_minio.sh",
        ),
        else => return err,
    };
    defer allocator.free(port);
    const login = try testing.environ.getAlloc(allocator, "UWZ_MINIO_TEST_USER");
    defer allocator.free(login);
    const password = try testing.environ.getAlloc(allocator, "UWZ_MINIO_TEST_PASSWORD");
    defer allocator.free(password);
    defer std.crypto.secureZero(u8, password);
    const path = try testing.environ.getAlloc(allocator, "UWZ_MINIO_TEST_CA");
    defer allocator.free(path);
    const ca_path = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(ca_path);
    const endpoint: s3.Endpoint = .{ .peer = "127.0.0.1", .authority = "localhost", .port = try std.fmt.parseUnsigned(u16, port, 10) };
    const config: s3.Config = .{
        .endpoint = endpoint,
        .allowlist = &.{endpoint},
        .ca_path = ca_path,
        .region = "us-east-1",
        .credentials = .{ .access_key_id = login, .secret_access_key = password },
    };
    var worker: runner.Worker = .{};
    try runner.start(&worker, config);
    defer runner.stop(&worker);
    try check_objects(&worker);
    try check_multipart(&worker);
    try check_presigned(config);
    var output: runner.Capture = .{};
    _ = try run(&worker, .{ .delete_object = original }, &output);
}
