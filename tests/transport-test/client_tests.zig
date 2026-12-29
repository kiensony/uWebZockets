//! Client suite: pure HTTP/1.1 response parsing, request writing, loopback
//! transport behavior, and TLS trust handling.

const std = @import("std");
const unsupported = @import("../skip.zig").unsupported;
const c = @import("c");
const xev = @import("xev");
const support = @import("test_support");

const client = support.client;
const http1 = client.http1;
const request_writer = client.request_writer;
const net = std.Io.net;

test "client module is reachable" {
    _ = support.client;
}

const test_response_capacity = 96 * 1024;
const tls_bio_bytes = 16 * 1024;

/// Accumulates raw bytes and drives one parser, mirroring the transport.
const ResponseHarness = struct {
    parser: http1.Parser,
    buffer: [test_response_capacity]u8 = undefined,
    raw_len: usize = 0,

    fn feed(self: *ResponseHarness, data: []const u8) http1.Progress {
        if (data.len > self.buffer.len - self.raw_len) {
            return .{ .failed = .head_too_large };
        }
        @memcpy(self.buffer[self.raw_len..][0..data.len], data);
        self.raw_len += data.len;

        const progress = self.parser.consume(&self.buffer, self.raw_len);
        switch (progress) {
            .need_more => self.raw_len = self.parser.compact(&self.buffer, self.raw_len),
            .complete, .failed => {},
        }
        return progress;
    }

    fn finish(self: *ResponseHarness) http1.Progress {
        return self.parser.finish_eof(&self.buffer, self.raw_len);
    }
};

/// Feeds one complete response and asserts it parses.
fn expect_complete(body_capacity: usize, wire: []const u8) !http1.ResponseView {
    var harness = ResponseHarness{ .parser = http1.Parser.init(body_capacity, false) };
    switch (harness.feed(wire)) {
        .complete => |view| return view,
        .need_more => return error.MissingFinalResponse,
        .failed => return error.ResponseParseFailed,
    }
}

/// Feeds one response and returns its failure, or null when it did not fail.
fn parse_failure(body_capacity: usize, wire: []const u8) ?http1.ParseFailure {
    var harness = ResponseHarness{ .parser = http1.Parser.init(body_capacity, false) };
    switch (harness.feed(wire)) {
        .failed => |failure| return failure,
        .complete, .need_more => return null,
    }
}

test "client parser: parses status line and headers" {
    const view = try expect_complete(
        1024,
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-Test:  yes  \r\n\r\nhello",
    );
    try std.testing.expectEqual(@as(u16, 200), view.status);
    try std.testing.expectEqualStrings("hello", view.body);
    try std.testing.expectEqual(@as(usize, 2), view.headers.len);
    try std.testing.expectEqualStrings("Content-Length", view.headers[0].name);
    try std.testing.expectEqualStrings("5", view.headers[0].value);
    try std.testing.expectEqualStrings("X-Test", view.headers[1].name);
    try std.testing.expectEqualStrings("yes", view.headers[1].value);
}

test "client parser: accepts an empty reason phrase" {
    const view = try expect_complete(64, "HTTP/1.1 204 \r\n\r\n");
    try std.testing.expectEqual(@as(u16, 204), view.status);
    try std.testing.expectEqual(@as(usize, 0), view.body.len);
}

test "client parser: rejects malformed status lines" {
    const cases = [_][]const u8{
        "HTTP/1.0 200 OK\r\n\r\n",
        "HTTP/1.1 20 OK\r\n\r\n",
        "HTTP/1.1 2000 OK\r\n\r\n",
        "HTTP/1.1  200 OK\r\n\r\n",
        "HTTP/1.1 200OK\r\n\r\n",
        "HTTP/1.1 099 Nope\r\n\r\n",
        "HTTP/1.1 600 Nope\r\n\r\n",
        "HTTP/1.1 200 OK\n\r\n",
    };
    for (cases) |wire| {
        try std.testing.expectEqual(http1.ParseFailure.malformed, parse_failure(64, wire).?);
    }
}

test "client parser: rejects malformed header lines" {
    const cases = [_][]const u8{
        "HTTP/1.1 200 OK\r\nNoColonHere\r\n\r\n",
        "HTTP/1.1 200 OK\r\nBad Name: value\r\n\r\n",
        "HTTP/1.1 200 OK\r\nName: bad\x01value\r\n\r\n",
        "HTTP/1.1 200 OK\r\n: value\r\n\r\n",
    };
    for (cases) |wire| {
        try std.testing.expectEqual(http1.ParseFailure.malformed, parse_failure(64, wire).?);
    }
}

test "client parser: rejects folded continuation lines" {
    try std.testing.expectEqual(
        http1.ParseFailure.malformed,
        parse_failure(64, "HTTP/1.1 200 OK\r\nX-A: one\r\n two\r\n\r\n").?,
    );
}

test "client parser: content-length body spans partial reads" {
    const wire = "HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\nhello world";
    var harness = ResponseHarness{ .parser = http1.Parser.init(64, false) };
    var offset: usize = 0;
    while (offset + 3 < wire.len) : (offset += 3) {
        switch (harness.feed(wire[offset .. offset + 3])) {
            .need_more => {},
            .complete => return error.CompletedTooEarly,
            .failed => return error.ResponseParseFailed,
        }
    }
    switch (harness.feed(wire[offset..])) {
        .complete => |view| {
            try std.testing.expectEqualStrings("hello world", view.body);
            try std.testing.expectEqual(@as(u16, 200), view.status);
        },
        .need_more, .failed => return error.MissingFinalResponse,
    }
}

test "client parser: chunked body decodes with trailers" {
    const wire = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "5\r\nhello\r\n" ++
        "6;ext=1\r\n world\r\n" ++
        "0\r\nX-Trailer: yes\r\n\r\n";
    const view = try expect_complete(1024, wire);
    try std.testing.expectEqual(@as(u16, 200), view.status);
    try std.testing.expectEqualStrings("hello world", view.body);
}

test "client parser: chunked body survives byte-at-a-time delivery" {
    const wire = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "5\r\nhello\r\n" ++
        "6\r\n world\r\n" ++
        "0\r\n\r\n";
    var harness = ResponseHarness{ .parser = http1.Parser.init(1024, false) };
    for (wire, 0..) |_, index| {
        switch (harness.feed(wire[index .. index + 1])) {
            .need_more => {},
            .complete => |view| {
                try std.testing.expectEqualStrings("hello world", view.body);
                return;
            },
            .failed => return error.ResponseParseFailed,
        }
    }
    return error.MissingFinalResponse;
}

test "client parser: chunk extension limit excludes both bytes of a split terminator" {
    const first = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1;x=" ++ @as([1022]u8, @splat('a'));
    const last = "\r\nz\r\n0\r\n\r\n";
    for (0..2) |split| {
        var harness: ResponseHarness = .{ .parser = http1.Parser.init(1, false) };
        try std.testing.expect(harness.feed(first) == .need_more);
        if (split == 1) try std.testing.expect(harness.feed("\r") == .need_more);
        const result = harness.feed(last[split..]);
        try std.testing.expect(result == .complete);
        try std.testing.expectEqualStrings("z", result.complete.body);
    }
}

test "client parser: chunk extension limit applies to a complete line" {
    const first = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1;x=" ++ @as([1023]u8, @splat('a'));
    const wire = first ++ "\r\nz\r\n0\r\n\r\n";
    try std.testing.expectEqual(http1.ParseFailure.malformed, parse_failure(1, wire));
    try std.testing.expectEqual(http1.ParseFailure.malformed, parse_failure(1, first));
}

test "client parser: chunked body survives every two-part split" {
    const wire = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n1\r\n!\r\n0\r\n\r\n";
    var split: usize = 1;
    while (split < wire.len) : (split += 1) {
        var harness = ResponseHarness{ .parser = http1.Parser.init(1024, false) };
        switch (harness.feed(wire[0..split])) {
            .need_more => {},
            .complete => return error.CompletedTooEarly,
            .failed => return error.EarlyFailure,
        }
        switch (harness.feed(wire[split..])) {
            .complete => |view| {
                if (!std.mem.eql(u8, view.body, "hello!")) return error.WrongBody;
            },
            .need_more => return error.MissingFinalResponse,
            .failed => return error.LateFailure,
        }
    }
}

test "client parser: scan work stays linear for dribbled responses" {
    const wires = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nX-Test: yes\r\n\r\nhello world",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "5\r\nhello\r\n6;ext=1\r\n world\r\n0\r\nX-Trailer: yes\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "3\r\nabc\r\n3\r\ndef\r\n0\r\n\r\n",
    };
    for (wires) |wire| {
        var harness = ResponseHarness{ .parser = http1.Parser.init(1024, false) };
        var completed = false;
        for (wire, 0..) |_, index| {
            switch (harness.feed(wire[index .. index + 1])) {
                .need_more => {},
                .complete => |view| {
                    completed = true;
                    try std.testing.expect(view.body.len != 0);
                    break;
                },
                .failed => return error.ResponseParseFailed,
            }
        }
        try std.testing.expect(completed);
        try std.testing.expect(harness.parser.scan_work <= 4 * wire.len + 32);
    }
}

test "client parser: header and trailer terminators split at every position" {
    const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "2\r\nhi\r\n0\r\nX-Trailer: yes\r\n\r\n";
    var split: usize = 1;
    while (split < head.len) : (split += 1) {
        var harness = ResponseHarness{ .parser = http1.Parser.init(64, false) };
        switch (harness.feed(head[0..split])) {
            .need_more => {},
            .complete => return error.CompletedTooEarly,
            .failed => return error.EarlyFailure,
        }
        switch (harness.feed(head[split..])) {
            .complete => |view| try std.testing.expectEqualStrings("hi", view.body),
            .need_more => return error.MissingFinalResponse,
            .failed => return error.LateFailure,
        }
    }
}

test "client parser: trailer limit excludes every split of the final delimiter" {
    const prefix = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nz\r\n0\r\nX: " ++
        @as([http1.max_trailer_bytes - 3]u8, @splat('a'));
    const end = "\r\n\r\n";
    const wire = prefix ++ end;
    for (0..end.len) |split| {
        var harness: ResponseHarness = .{ .parser = http1.Parser.init(1, false) };
        try std.testing.expect(harness.feed(wire[0 .. prefix.len + split]) == .need_more);
        const result = harness.feed(end[split..]);
        try std.testing.expect(result == .complete);
        try std.testing.expectEqualStrings("z", result.complete.body);
    }
    try std.testing.expectEqual(http1.ParseFailure.trailer_too_large, parse_failure(1, prefix ++ "a"));
    try std.testing.expectEqual(http1.ParseFailure.trailer_too_large, parse_failure(1, prefix ++ "a" ++ end));
}

test "client parser: rejects conflicting framing" {
    try std.testing.expectEqual(
        http1.ParseFailure.conflicting_framing,
        parse_failure(
            1024,
            "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\nhello",
        ).?,
    );
    try std.testing.expectEqual(
        http1.ParseFailure.conflicting_framing,
        parse_failure(
            1024,
            "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello",
        ).?,
    );
}

test "client parser: rejects unsupported transfer codings" {
    try std.testing.expectEqual(
        http1.ParseFailure.unsupported_transfer_encoding,
        parse_failure(1024, "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n").?,
    );
}

test "client parser: skips an unsolicited 100 and rejects other interim codes" {
    const view = try expect_complete(
        64,
        "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n",
    );
    try std.testing.expectEqual(@as(u16, 204), view.status);

    const with_headers = try expect_complete(
        64,
        "HTTP/1.1 100 Continue\r\nX-Info: pending\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
    );
    try std.testing.expectEqualStrings("ok", with_headers.body);

    try std.testing.expectEqual(
        http1.ParseFailure.unexpected_interim,
        parse_failure(64, "HTTP/1.1 101 Switching Protocols\r\n\r\n").?,
    );
    try std.testing.expectEqual(
        http1.ParseFailure.unexpected_interim,
        parse_failure(64, "HTTP/1.1 103 Early Hints\r\n\r\n").?,
    );
}

test "client parser: enforces head and field bounds" {
    var oversized: [http1.max_head_bytes + 32]u8 = undefined;
    @memcpy(oversized[0.."HTTP/1.1 200 OK\r\nX-Big: ".len], "HTTP/1.1 200 OK\r\nX-Big: ");
    @memset(oversized["HTTP/1.1 200 OK\r\nX-Big: ".len..], 'a');
    try std.testing.expectEqual(
        http1.ParseFailure.head_too_large,
        parse_failure(64, &oversized).?,
    );

    var fields: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&fields);
    try writer.writeAll("HTTP/1.1 200 OK\r\n");
    for (0..http1.max_header_fields + 1) |index| {
        try writer.print("X-{d}: v\r\n", .{index});
    }
    try writer.writeAll("\r\n");
    try std.testing.expectEqual(
        http1.ParseFailure.too_many_headers,
        parse_failure(64, writer.buffered()).?,
    );
}

test "client parser: enforces body capacity" {
    try std.testing.expectEqual(
        http1.ParseFailure.body_too_large,
        parse_failure(8, "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n123456789").?,
    );
    try std.testing.expectEqual(
        http1.ParseFailure.body_too_large,
        parse_failure(
            8,
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n9\r\n123456789\r\n0\r\n\r\n",
        ).?,
    );
}

test "client parser: head requests ignore a large content length" {
    var parser = http1.Parser.init(64, true);
    var buffer: [256]u8 = undefined;
    const wire = "HTTP/1.1 200 OK\r\nContent-Length: 512\r\n\r\n";
    @memcpy(buffer[0..wire.len], wire);
    switch (parser.consume(&buffer, wire.len)) {
        .complete => |view| try std.testing.expectEqual(@as(usize, 0), view.body.len),
        .need_more, .failed => return error.MissingFinalResponse,
    }
}

test "client parser: no-body statuses complete with empty bodies" {
    const cases = [_][]const u8{
        "HTTP/1.1 204 No Content\r\nContent-Length: 512\r\n\r\n",
        "HTTP/1.1 304 Not Modified\r\nContent-Length: 512\r\n\r\n",
    };
    for (cases) |wire| {
        const view = try expect_complete(64, wire);
        try std.testing.expectEqual(@as(usize, 0), view.body.len);
    }
}

test "client parser: eof-delimited body completes at close" {
    var harness = ResponseHarness{ .parser = http1.Parser.init(64, false) };
    switch (harness.feed("HTTP/1.1 200 OK\r\nX-Test: yes\r\n\r\npartial body")) {
        .need_more => {},
        .complete, .failed => return error.UnexpectedParseResult,
    }
    switch (harness.finish()) {
        .complete => |view| {
            try std.testing.expectEqualStrings("partial body", view.body);
            try std.testing.expectEqual(@as(u16, 200), view.status);
        },
        .need_more, .failed => return error.MissingFinalResponse,
    }
}

test "client parser: copies a view into caller storage" {
    const view = try expect_complete(64, "HTTP/1.1 201 Created\r\nX-A: one\r\nContent-Length: 4\r\n\r\ndone");
    var headers: [http1.max_header_fields]client.Header = undefined;
    var head: [http1.max_head_bytes]u8 = undefined;
    var body: [64]u8 = undefined;
    const copied = try http1.copy_view(view, &headers, &head, &body);
    try std.testing.expectEqual(@as(u16, 201), copied.status);
    try std.testing.expectEqualStrings("done", copied.body);
    try std.testing.expectEqualStrings("X-A", copied.headers[0].name);
    try std.testing.expectEqualStrings("one", copied.headers[0].value);
}

test "client request: formats an origin-form head" {
    const headers = [_]client.Header{.{ .name = "Accept", .value = "text/plain" }};
    const request = client.Request{
        .method = .post,
        .host = "127.0.0.1",
        .path = "/submit?x=1",
        .headers = &headers,
        .body = "abc",
    };
    var buffer: [512]u8 = undefined;
    const head = try request_writer.write_head(request, .{ .port = 8080, .tls = false }, &buffer);
    try std.testing.expectEqualStrings(
        "POST /submit?x=1 HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nContent-Length: 3\r\nConnection: close\r\nAccept: text/plain\r\n\r\n",
        head,
    );
}

test "client streaming: empty PUT and POST declare a zero length" {
    var buffer: [256]u8 = undefined;
    for ([_]client.Method{ .put, .post, .get }) |method| {
        const head = try request_writer.write_head(
            .{ .method = method, .host = "127.0.0.1" },
            .{ .port = 80, .tls = false },
            &buffer,
        );
        const zero = std.mem.indexOf(u8, head, "\r\nContent-Length: 0\r\n") != null;
        try std.testing.expectEqual(method != .get, zero);
    }
}

test "client request: brackets IPv6 hosts and omits default ports" {
    var buffer: [256]u8 = undefined;
    const secure = try request_writer.write_head(
        .{ .method = .get, .host = "::1", .path = "/" },
        .{ .port = 443, .tls = true },
        &buffer,
    );
    try std.testing.expectEqualStrings("GET / HTTP/1.1\r\nHost: [::1]\r\nConnection: close\r\n\r\n", secure);

    const plain = try request_writer.write_head(
        .{ .method = .query, .host = "127.0.0.1", .path = "/lookup" },
        .{ .port = 80, .tls = false },
        &buffer,
    );
    try std.testing.expectEqualStrings("QUERY /lookup HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", plain);

    const trace = try request_writer.write_head(
        .{ .method = .trace, .host = "127.0.0.1", .path = "/probe" },
        .{ .port = 80, .tls = false },
        &buffer,
    );
    try std.testing.expectEqualStrings("TRACE /probe HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", trace);
}

test "client request: configured DNS authority controls Host for a numeric peer" {
    var buffer: [512]u8 = undefined;
    const request: client.Request = .{ .host = "127.0.0.1", .authority = "issuer.example", .path = "/jwks" };
    const head = try request_writer.write_head(request, .{ .port = 8443, .tls = true }, &buffer);
    try std.testing.expectEqualStrings(
        "GET /jwks HTTP/1.1\r\nHost: issuer.example:8443\r\nConnection: close\r\n\r\n",
        head,
    );
    for ([_][]const u8{ "", "a..example", "-issuer.example", "issuer.example:8443", "issuer.example/path" }) |name| {
        var invalid = request;
        invalid.authority = name;
        try std.testing.expectError(error.InvalidHost, request_writer.write_head(invalid, .{ .port = 443, .tls = true }, &buffer));
    }
}

test "JWKS rejects endpoint configuration before starting network work" {
    if (!@import("module_options").jwt)
        return unsupported("JWKS endpoint validation requires -Djwt=true");
    const jwks = support.public_api.jwt.jwks;
    var config: jwks.Config = .{ .peer = "127.0.0.1", .authority = "issuer.example", .path = "/jwks", .ca_path = "ca.pem" };
    try jwks.validate_config(config);
    config.peer = "issuer.example";
    try std.testing.expectError(error.InvalidConfiguration, jwks.validate_config(config));
    config.peer = "127.0.0.1";
    config.path = "//different.example/jwks";
    try std.testing.expectError(error.InvalidConfiguration, jwks.validate_config(config));
    config.path = "/jwks";
    config.capacity = jwks.max_keys + 1;
    try std.testing.expectError(error.InvalidConfiguration, jwks.validate_config(config));
}

test "client request: rejects reserved and malformed fields" {
    const reserved = [_]client.Header{.{ .name = "Content-Length", .value = "9" }};
    var buffer: [512]u8 = undefined;
    try std.testing.expectError(
        error.ReservedHeader,
        request_writer.write_head(.{ .host = "127.0.0.1", .headers = &reserved }, .{ .port = 80, .tls = false }, &buffer),
    );

    const invalid_name = [_]client.Header{.{ .name = "Bad Name", .value = "v" }};
    try std.testing.expectError(
        error.InvalidHeaderName,
        request_writer.write_head(.{ .host = "127.0.0.1", .headers = &invalid_name }, .{ .port = 80, .tls = false }, &buffer),
    );

    const invalid_value = [_]client.Header{.{ .name = "X-A", .value = "bad\nvalue" }};
    try std.testing.expectError(
        error.InvalidHeaderValue,
        request_writer.write_head(.{ .host = "127.0.0.1", .headers = &invalid_value }, .{ .port = 80, .tls = false }, &buffer),
    );

    try std.testing.expectError(
        error.InvalidPath,
        request_writer.write_head(.{ .host = "127.0.0.1", .path = "no-slash" }, .{ .port = 80, .tls = false }, &buffer),
    );
}

/// Writes every byte, returning false on any transport failure.
fn write_all(io: std.Io, handle: net.Socket.Handle, bytes: []const u8) bool {
    var offset: usize = 0;
    while (offset < bytes.len) {
        // The trailing pattern slice is not written because `splat` is zero.
        const result = io.operate(.{ .net_write = .{ .socket_handle = handle, .data = &.{bytes[offset..]} } }) catch return false;
        const written = result.net_write catch return false;
        if (written == 0) return false;
        offset += written;
    }
    return true;
}

/// Reads one request head; returns false when the peer fails or closes early.
fn read_request_head(io: std.Io, handle: net.Socket.Handle) bool {
    var buffer: [4096]u8 = undefined;
    var total: usize = 0;
    while (total < buffer.len) {
        var data = [1][]u8{buffer[total..]};
        const result = io.operate(.{ .net_read = .{ .socket_handle = handle, .data = &data } }) catch return false;
        const read = (result.net_read catch return false).data_len;
        if (read == 0) return false;
        total += read;
        if (std.mem.indexOf(u8, buffer[0..total], "\r\n\r\n") != null) return true;
    }
    return false;
}

fn listen_loopback(io: std.Io) !net.Server {
    const address = net.IpAddress{ .ip4 = .loopback(0) };
    return address.listen(io, .{});
}

/// A TLS test peer can validate a complete binary POST across split records.
const ExpectedPost = struct {
    path: []const u8,
    content_type: []const u8,
    body: []const u8,
};

/// Per-connection expectations for a scripted TLS peer. Never print a
/// mismatched request since a signed head can contain authentication fields.
pub const ExpectedRequest = struct {
    line: []const u8,
    fields: []const []const u8 = &.{},
    body: []const u8 = "",
    hold_ms: u32 = 0,
};

/// The caller owns the context until the peer has stopped.
const TlsReply = struct {
    context: *c.SSL_CTX,
    responses: []const []const u8,
    expected_host: ?[]const u8 = null,
    expected_post: ?ExpectedPost = null,
    checks: []const ExpectedRequest = &.{},
    close_notify: bool = false,
};

/// A TLS peer accepts one connection per response.
const Reply = union(enum) {
    plain: []const u8,
    early: []const u8,
    tls: TlsReply,
    stall,
};

/// The task borrows the listener handle, so cancellation must finish before close.
pub const Peer = struct {
    listener: net.Server,
    task: std.Io.Future(void),
};

pub fn start_peer(reply: Reply) !Peer {
    if (reply == .tls and reply.tls.checks.len != 0 and reply.tls.checks.len != reply.tls.responses.len) {
        return error.InvalidPeerScript;
    }
    const io = std.testing.io;
    var listener = try listen_loopback(io);
    errdefer listener.deinit(io);
    const task = try io.concurrent(serve_peer, .{ listener, reply });
    return .{ .listener = listener, .task = task };
}

pub fn stop_peer(peer: *Peer) void {
    // Cancel also joins, including when fetch failed before connecting.
    peer.task.cancel(std.testing.io);
    peer.listener.deinit(std.testing.io);
}

fn serve_peer(listener: net.Server, reply: Reply) void {
    const io = std.testing.io;
    var server = listener;
    if (reply == .tls) {
        // Rejected certificates and protocol versions deliberately abort handshakes.
        for (reply.tls.responses, 0..) |wire, index| {
            const check = if (reply.tls.checks.len == 0) null else reply.tls.checks[index];
            serve_tls(&server, reply.tls, wire, check) catch return;
        }
        return;
    }
    var stream = server.accept(io) catch return;
    defer stream.close(io);
    // Outlast the 50 ms read deadline even if cleanup is delayed.
    if (reply == .stall) return std.Io.sleep(io, .fromSeconds(5), .awake) catch return;
    const handle = stream.socket.handle;
    if (!read_request_head(io, handle)) return;
    if (reply == .early) {
        if (!write_all(io, handle, reply.early)) return;
        // Keep the socket open so a reset cannot hide an early final response.
        return std.Io.sleep(io, .fromSeconds(5), .awake) catch return;
    }
    if (!write_all(io, handle, reply.plain)) return;
    // The response is complete even if the peer has already closed.
    stream.shutdown(io, .send) catch return;
}

/// Test-only CA and leaf generated with BoringSSL.
const TestPki = struct {
    ca_cert: *c.X509,
    ca_key: *c.EVP_PKEY,
    leaf_cert: *c.X509,
    leaf_key: *c.EVP_PKEY,

    pub fn deinit(self: *TestPki) void {
        c.X509_free(self.leaf_cert);
        c.EVP_PKEY_free(self.leaf_key);
        c.X509_free(self.ca_cert);
        c.EVP_PKEY_free(self.ca_key);
        self.* = undefined;
    }
};

/// Generates a P-256 CA and a localhost leaf signed by it.
pub fn generate_test_pki() !TestPki {
    const ca_key = try generate_p256_key();
    errdefer c.EVP_PKEY_free(ca_key);
    const ca_cert = c.X509_new() orelse return error.CertificateFailed;
    errdefer c.X509_free(ca_cert);

    try set_certificate_fields(ca_cert);
    try add_extension(ca_cert, c.NID_basic_constraints, "critical,CA:TRUE");
    try add_extension(ca_cert, c.NID_key_usage, "critical,keyCertSign,cRLSign");
    try add_subject_name(ca_cert, "uWebZockets test CA");
    if (c.X509_set_issuer_name(ca_cert, c.X509_get_subject_name(ca_cert)) != 1) {
        return error.CertificateFailed;
    }
    if (c.X509_set_pubkey(ca_cert, ca_key) != 1) return error.CertificateFailed;
    if (c.X509_sign(ca_cert, ca_key, c.EVP_sha256()) == 0) return error.CertificateFailed;

    const leaf_key = try generate_p256_key();
    errdefer c.EVP_PKEY_free(leaf_key);
    const leaf_cert = c.X509_new() orelse return error.CertificateFailed;
    errdefer c.X509_free(leaf_cert);

    try set_certificate_fields(leaf_cert);
    try add_extension(leaf_cert, c.NID_basic_constraints, "critical,CA:FALSE");
    try add_extension(leaf_cert, c.NID_key_usage, "critical,digitalSignature");
    try add_extension(leaf_cert, c.NID_ext_key_usage, "serverAuth");
    try add_extension(leaf_cert, c.NID_subject_alt_name, "DNS:localhost, IP:127.0.0.1");
    try add_subject_name(leaf_cert, "localhost");
    if (c.X509_set_issuer_name(leaf_cert, c.X509_get_subject_name(ca_cert)) != 1) {
        return error.CertificateFailed;
    }
    if (c.X509_set_pubkey(leaf_cert, leaf_key) != 1) return error.CertificateFailed;
    if (c.X509_sign(leaf_cert, ca_key, c.EVP_sha256()) == 0) return error.CertificateFailed;

    return .{
        .ca_cert = ca_cert,
        .ca_key = ca_key,
        .leaf_cert = leaf_cert,
        .leaf_key = leaf_key,
    };
}

fn generate_p256_key() !*c.EVP_PKEY {
    const keygen = c.EVP_PKEY_CTX_new_id(c.EVP_PKEY_EC, null) orelse return error.KeyFailed;
    defer c.EVP_PKEY_CTX_free(keygen);
    if (c.EVP_PKEY_keygen_init(keygen) != 1) return error.KeyFailed;
    if (c.EVP_PKEY_CTX_set_ec_paramgen_curve_nid(keygen, c.NID_X9_62_prime256v1) != 1) {
        return error.KeyFailed;
    }
    var key: ?*c.EVP_PKEY = null;
    if (c.EVP_PKEY_keygen(keygen, &key) != 1) return error.KeyFailed;
    return key orelse error.KeyFailed;
}

fn set_certificate_fields(certificate: *c.X509) !void {
    if (c.X509_set_version(certificate, 2) != 1) return error.CertificateFailed;
    if (c.ASN1_INTEGER_set(c.X509_get_serialNumber(certificate), 1) != 1) {
        return error.CertificateFailed;
    }
    if (c.X509_gmtime_adj(c.X509_getm_notBefore(certificate), -3600) == null) {
        return error.CertificateFailed;
    }
    if (c.X509_gmtime_adj(c.X509_getm_notAfter(certificate), 90 * 24 * 3600) == null) {
        return error.CertificateFailed;
    }
}

fn add_subject_name(certificate: *c.X509, common_name: []const u8) !void {
    const subject = c.X509_get_subject_name(certificate) orelse return error.CertificateFailed;
    if (c.X509_NAME_add_entry_by_txt(
        subject,
        "CN",
        c.MBSTRING_UTF8,
        common_name.ptr,
        @intCast(common_name.len),
        -1,
        0,
    ) != 1) return error.CertificateFailed;
}

fn add_extension(certificate: *c.X509, nid: c_int, value: [*:0]const u8) !void {
    const extension = c.X509V3_EXT_nconf_nid(null, null, nid, value) orelse {
        return error.CertificateFailed;
    };
    defer c.X509_EXTENSION_free(extension);
    if (c.X509_add_ext(certificate, extension, -1) != 1) return error.CertificateFailed;
}

/// TLS 1.2 alone exercises the client's TLS 1.3 floor.
const TestProtocol = enum { default, tls12_only };

pub fn prepare_tls(pki: *const TestPki, ca_path: ?[:0]const u8, protocol: TestProtocol) !*c.SSL_CTX {
    const context = c.SSL_CTX_new(c.TLS_server_method()) orelse return error.SslCreationFailed;
    errdefer c.SSL_CTX_free(context);
    if (protocol == .tls12_only) {
        if (c.SSL_CTX_set_min_proto_version(context, c.TLS1_2_VERSION) != 1) return error.ProtocolFailed;
        if (c.SSL_CTX_set_max_proto_version(context, c.TLS1_2_VERSION) != 1) return error.ProtocolFailed;
    }
    if (c.SSL_CTX_use_certificate(context, pki.leaf_cert) != 1) return error.CertificateFailed;
    if (c.SSL_CTX_use_PrivateKey(context, pki.leaf_key) != 1) return error.KeyFailed;
    if (c.SSL_CTX_check_private_key(context) != 1) return error.KeyMismatch;
    if (ca_path) |path| try write_certificate_pem(std.testing.io, pki.ca_cert, path);
    return context;
}

/// Writes one certificate as a PEM trust anchor.
fn write_certificate_pem(io: std.Io, certificate: *c.X509, path: [:0]const u8) !void {
    const bio = c.BIO_new(c.BIO_s_mem()) orelse return error.BioCreationFailed;
    defer _ = c.BIO_free(bio);
    if (c.PEM_write_bio_X509(bio, certificate) != 1) return error.CertificateFailed;

    var buffer: [4096]u8 = undefined;
    var total: usize = 0;
    while (c.BIO_ctrl_pending(bio) > 0 and total < buffer.len) {
        const read = c.BIO_read(bio, buffer[total..].ptr, @intCast(buffer.len - total));
        if (read <= 0) return error.CertificateFailed;
        total += @intCast(read);
    }

    if (c.BIO_ctrl_pending(bio) != 0) return error.CertificateTooLarge;
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, buffer[0..total]);
}

/// Drains ciphertext from a BIO to the socket.
fn bio_flush(io: std.Io, handle: net.Socket.Handle, outgoing: *c.BIO) bool {
    var buffer: [tls_bio_bytes]u8 = undefined;
    while (c.BIO_ctrl_pending(outgoing) > 0) {
        const pending: usize = @intCast(c.BIO_ctrl_pending(outgoing));
        const read = c.BIO_read(outgoing, &buffer, @intCast(@min(pending, buffer.len)));
        if (read <= 0) return false;
        if (!write_all(io, handle, buffer[0..@intCast(read)])) return false;
    }
    return true;
}

/// Reads ciphertext from the socket into a BIO.
fn bio_fill(io: std.Io, handle: net.Socket.Handle, incoming: *c.BIO) bool {
    var buffer: [tls_bio_bytes]u8 = undefined;
    var data = [1][]u8{&buffer};
    const result = io.operate(.{ .net_read = .{ .socket_handle = handle, .data = &data } }) catch return false;
    const read = (result.net_read catch return false).data_len;
    if (read == 0) return false;

    var offset: usize = 0;
    while (offset < read) {
        const written = c.BIO_write(incoming, buffer[offset..].ptr, @intCast(read - offset));
        if (written <= 0) return false;
        offset += @intCast(written);
    }
    return true;
}

fn check_post(request: []const u8, post: ExpectedPost) !void {
    const end = std.mem.indexOf(u8, request, "\r\n\r\n") orelse return error.MissingHead;
    const head = request[0 .. end + 4];
    var buffer: [512]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "POST {s} HTTP/1.1\r\n", .{post.path});
    try std.testing.expect(std.mem.startsWith(u8, head, line));
    const mime = try std.fmt.bufPrint(&buffer, "\r\nContent-Type: {s}\r\n", .{post.content_type});
    try std.testing.expect(std.mem.indexOf(u8, head, mime) != null);
    const len = try std.fmt.bufPrint(&buffer, "\r\nContent-Length: {d}\r\n", .{post.body.len});
    try std.testing.expect(std.mem.indexOf(u8, head, len) != null);
    try std.testing.expectEqualSlices(u8, post.body, request[head.len..]);
}

fn check_request(request: []const u8, expected: ExpectedRequest) !void {
    const end = std.mem.find(u8, request, "\r\n\r\n") orelse return error.MissingHead;
    const head = request[0 .. end + 4];
    const line_end = std.mem.find(u8, head, "\r\n") orelse return error.MissingHead;
    if (!std.mem.eql(u8, expected.line, head[0..line_end])) return error.RequestMismatch;
    for (expected.fields) |field| {
        if (std.mem.find(u8, head, field) == null) return error.MissingField;
    }
    if (!std.mem.eql(u8, expected.body, request[head.len..])) return error.BodyMismatch;
}

/// Serves one request/response exchange on a blocking memory-BIO session.
fn serve_tls(server: *net.Server, tls: TlsReply, response: []const u8, check: ?ExpectedRequest) !void {
    const io = std.testing.io;
    var stream = try server.accept(io);
    defer stream.close(io);
    const handle = stream.socket.handle;
    const ssl = c.SSL_new(tls.context) orelse return error.SslCreationFailed;
    defer c.SSL_free(ssl);

    var ssl_bio: ?*c.BIO = null;
    var network_bio: ?*c.BIO = null;
    if (c.BIO_new_bio_pair(&ssl_bio, tls_bio_bytes, &network_bio, tls_bio_bytes) != 1) {
        return error.BioCreationFailed;
    }
    defer {
        if (network_bio) |bio| _ = c.BIO_free(bio);
    }
    c.SSL_set_bio(ssl, ssl_bio.?, ssl_bio.?);
    c.SSL_set_accept_state(ssl);

    var rounds: usize = 0;
    while (c.SSL_is_init_finished(ssl) == 0 and rounds < 64) : (rounds += 1) {
        const result = c.SSL_do_handshake(ssl);
        const ssl_error = c.SSL_get_error(ssl, result);
        switch (ssl_error) {
            c.SSL_ERROR_NONE, c.SSL_ERROR_WANT_READ, c.SSL_ERROR_WANT_WRITE => {},
            else => return error.HandshakeFailed,
        }
        if (!bio_flush(io, handle, network_bio.?)) return error.HandshakeIoFailed;
        if (ssl_error == c.SSL_ERROR_WANT_READ and !bio_fill(io, handle, network_bio.?)) {
            return error.HandshakeIoFailed;
        }
    }
    if (c.SSL_is_init_finished(ssl) != 1) return error.HandshakeStalled;

    var request: [test_response_capacity]u8 = undefined;
    var request_len: usize = 0;
    while (request_len < request.len) {
        const read = c.SSL_read(ssl, request[request_len..].ptr, @intCast(request.len - request_len));
        if (read > 0) {
            request_len += @intCast(read);
            const end = std.mem.indexOf(u8, request[0..request_len], "\r\n\r\n") orelse continue;
            const required = if (check) |want| want.body.len else if (tls.expected_post) |post| post.body.len else 0;
            if (request_len - end - 4 >= required) break;
            continue;
        }
        const ssl_error = c.SSL_get_error(ssl, read);
        if (ssl_error != c.SSL_ERROR_WANT_READ and ssl_error != c.SSL_ERROR_WANT_WRITE) {
            return error.RequestReadFailed;
        }
        if (!bio_flush(io, handle, network_bio.?)) return error.RequestReadFailed;
        if (!bio_fill(io, handle, network_bio.?)) return error.RequestReadFailed;
    }
    if (std.mem.indexOf(u8, request[0..request_len], "\r\n\r\n") == null) {
        return error.RequestTooLarge;
    }
    if (tls.expected_post) |post| try check_post(request[0..request_len], post);
    if (check) |want| try check_request(request[0..request_len], want);
    if (tls.expected_host) |host| {
        const port = server.socket.address.getPort();
        var header: [280]u8 = undefined;
        const expected = try std.fmt.bufPrint(&header, "\r\nHost: {s}:{d}\r\n", .{ host, port });
        if (std.mem.indexOf(u8, request[0..request_len], expected) == null) return error.UnexpectedHost;
    }

    var written_total: usize = 0;
    while (written_total < response.len) {
        const written = c.SSL_write(ssl, response[written_total..].ptr, @intCast(response.len - written_total));
        if (written > 0) {
            written_total += @intCast(written);
            if (!bio_flush(io, handle, network_bio.?)) return error.ResponseWriteFailed;
            continue;
        }
        const ssl_error = c.SSL_get_error(ssl, written);
        if (ssl_error != c.SSL_ERROR_WANT_WRITE and ssl_error != c.SSL_ERROR_WANT_READ) {
            return error.ResponseWriteFailed;
        }
        if (!bio_flush(io, handle, network_bio.?)) return error.ResponseWriteFailed;
        if (ssl_error == c.SSL_ERROR_WANT_READ and !bio_fill(io, handle, network_bio.?)) {
            return error.ResponseWriteFailed;
        }
    }
    if (tls.close_notify and c.SSL_shutdown(ssl) < 0) return error.ShutdownFailed;
    if (!bio_flush(io, handle, network_bio.?)) return error.ResponseWriteFailed;
    if (check) |want| {
        if (want.hold_ms != 0) try std.Io.sleep(io, .fromMilliseconds(want.hold_ms), .awake);
    }
}

/// Each callback checks progress against a binary fixture across transport splits.
pub const Transfer = struct {
    bytes: []const u8,
    offset: usize = 0,
    calls: usize = 0,
    fail: bool = false,
    overreport: bool = false,
    dirty: bool = false,
    cancel: ?*client.ClientConnection = null,

    fn read(context: *anyopaque, out: []u8) error{SourceFailed}!usize {
        const transfer: *Transfer = @ptrCast(@alignCast(context));
        transfer.calls += 1;
        if (!std.mem.allEqual(u8, out, 0)) transfer.dirty = true;
        if (transfer.fail) return error.SourceFailed;
        if (transfer.overreport) return out.len + 1;
        const remaining = transfer.bytes[transfer.offset..];
        const limit = if (transfer.calls == 1) @min(13, out.len) else out.len;
        const count = @min(limit, remaining.len);
        @memcpy(out[0..count], remaining[0..count]);
        transfer.offset += count;
        if (transfer.cancel) |slot| slot.cancel();
        return count;
    }

    fn write(context: *anyopaque, bytes: []const u8) error{SinkFailed}!void {
        const transfer: *Transfer = @ptrCast(@alignCast(context));
        transfer.calls += 1;
        if (transfer.fail or bytes.len == 0) return error.SinkFailed;
        const remaining = transfer.bytes[transfer.offset..];
        if (!std.mem.startsWith(u8, remaining, bytes)) return error.SinkFailed;
        transfer.offset += bytes.len;
        if (transfer.cancel) |slot| slot.cancel();
    }

    pub fn source(transfer: *Transfer) client.BodySource {
        return .{ .context = transfer, .length = transfer.bytes.len, .read = read };
    }

    pub fn sink(transfer: *Transfer) client.BodySink {
        return .{ .context = transfer, .limit = transfer.bytes.len, .write = write };
    }
};

test "client streaming: request length is explicit and mutually exclusive with buffered data" {
    var transfer = Transfer{ .bytes = "" };
    var request = client.Request{
        .host = "127.0.0.1",
        .method = .put,
        .source = transfer.source(),
    };
    request.source.?.length = 4_294_967_297;
    const options = request_writer.HeadOptions{ .port = 443, .tls = true };
    var buffer: [256]u8 = undefined;
    const head = try request_writer.write_head(request, options, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, head, "\r\nContent-Length: 4294967297\r\n") != null);
    request.body = "conflict";
    try std.testing.expectError(
        error.ConflictingBody,
        request_writer.write_head(request, options, &buffer),
    );
    try std.testing.expectEqual(0, transfer.calls);
}

test "client streaming: dribbled responses release each decoded prefix exactly once" {
    const wires = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nhello!",
        "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "5;a=b\r\nhello\r\n1\r\n!\r\n0\r\nX-Trailer: yes\r\n\r\n",
        "HTTP/1.1 200 OK\r\n\r\nhello!",
    };
    for (wires) |wire| {
        var parser = http1.Parser.init(1, false);
        parser.stream_limit = 6;
        var transfer = Transfer{ .bytes = "hello!" };
        var buffer: [96]u8 = undefined;
        var raw_len: usize = 0;
        var progress: http1.Progress = .need_more;
        for (wire) |byte| {
            try std.testing.expect(progress == .need_more);
            buffer[raw_len] = byte;
            raw_len += 1;
            progress = parser.consume(&buffer, raw_len);
            const bytes = parser.take_streamed(&buffer);
            if (bytes.len > 0) try Transfer.write(&transfer, bytes);
            try std.testing.expectEqual(0, parser.take_streamed(&buffer).len);
            raw_len = parser.compact(&buffer, raw_len);
        }
        if (progress == .need_more) progress = parser.finish_eof(&buffer, raw_len);
        try std.testing.expect(progress == .complete);
        try std.testing.expectEqual(0, progress.complete.body.len);
        try std.testing.expectEqual(6, transfer.offset);
        try std.testing.expectEqual(6, transfer.calls);
    }
}

test "client streaming: decoded limits outlive compaction and diagnostic scan counts" {
    var parser = http1.Parser.init(0, false);
    parser.stream_limit = 3;
    const first = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n";
    var buffer: [128]u8 = undefined;
    @memcpy(buffer[0..first.len], first);
    try std.testing.expect(parser.consume(&buffer, first.len) == .need_more);
    try std.testing.expectEqualStrings("abc", parser.take_streamed(&buffer));
    const offset = parser.compact(&buffer, first.len);
    // A large number of tiny chunks can exhaust the diagnostic counter on a 32-bit target.
    parser.scan_work = std.math.maxInt(usize) - 1;
    @memcpy(buffer[offset..][0..3], "1\r\n");
    const progress = parser.consume(&buffer, offset + 3);
    try std.testing.expect(progress == .failed);
    try std.testing.expectEqual(http1.ParseFailure.body_too_large, progress.failed);
    try std.testing.expectEqual(std.math.maxInt(usize), parser.scan_work);
}

test "client streaming: verified TLS sends partial source reads and decodes a large chunk" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const ca_path = try std.fs.path.joinZ(
        std.testing.allocator,
        &.{ ".zig-cache", "tmp", &directory.sub_path, "ca.pem" },
    );
    defer std.testing.allocator.free(ca_path);
    var pki = try generate_test_pki();
    defer pki.deinit();
    const context = try prepare_tls(&pki, ca_path, .default);
    defer c.SSL_CTX_free(context);

    const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n14001\r\n";
    const tail = "\r\n0\r\nX-Trailer: ok\r\n\r\n";
    const size = 0x14001;
    var wire: [head.len + size + tail.len]u8 = undefined;
    @memcpy(wire[0..head.len], head);
    const body = wire[head.len..][0..size];
    for (body, 0..) |*byte, index| byte.* = @truncate(index *% 73);
    @memcpy(wire[head.len + size ..], tail);
    const mime = "application/octet-stream";
    var peer = try start_peer(.{ .tls = .{
        .context = context,
        .responses = &.{&wire},
        .expected_post = .{ .path = "/", .content_type = mime, .body = body },
    } });
    defer stop_peer(&peer);
    var upload = Transfer{ .bytes = body };
    var download = Transfer{ .bytes = body };
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(std.testing.io, .{
        .host = "127.0.0.1",
        .method = .post,
        .headers = &.{.{ .name = "Content-Type", .value = mime }},
        .source = upload.source(),
    }, .{
        .port = peer.listener.socket.address.getPort(),
        .tls = .{ .ca_path = ca_path, .server_name = "localhost" },
        .response_body_capacity = 1,
        .sink = download.sink(),
    }, &storage);
    try std.testing.expect(outcome == .response);
    try std.testing.expectEqual(200, outcome.response.status);
    try std.testing.expectEqualStrings("chunked", outcome.response.headers[0].value);
    try std.testing.expectEqual(0, outcome.response.body.len);
    try std.testing.expectEqual(size, upload.offset);
    try std.testing.expectEqual(size, download.offset);
    try std.testing.expect(upload.calls > 2);
    try std.testing.expect(download.calls > 2);
    try std.testing.expect(!upload.dirty);
}

test "client streaming: TLS close-delimited success requires a closure alert" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const ca_path = try std.fs.path.joinZ(
        std.testing.allocator,
        &.{ ".zig-cache", "tmp", &directory.sub_path, "ca.pem" },
    );
    defer std.testing.allocator.free(ca_path);
    var pki = try generate_test_pki();
    defer pki.deinit();
    const context = try prepare_tls(&pki, ca_path, .default);
    defer c.SSL_CTX_free(context);
    for ([_]bool{ true, false }) |notify| {
        var peer = try start_peer(.{ .tls = .{
            .context = context,
            .responses = &.{"HTTP/1.1 200 OK\r\n\r\nend"},
            .close_notify = notify,
        } });
        defer stop_peer(&peer);
        var download = Transfer{ .bytes = "end" };
        var storage = client.FetchStorage{};
        const outcome = try client.fetch_blocking(std.testing.io, .{ .host = "127.0.0.1" }, .{
            .port = peer.listener.socket.address.getPort(),
            .tls = .{ .ca_path = ca_path, .server_name = "localhost" },
            .sink = download.sink(),
        }, &storage);
        try std.testing.expectEqual(3, download.offset);
        if (notify) {
            try std.testing.expect(outcome == .response);
        } else {
            try std.testing.expect(outcome == .failure);
            try std.testing.expectEqual(client.FailureKind.closed, outcome.failure.kind);
        }
    }
}

fn fill_upload(_: *anyopaque, bytes: []u8) error{SourceFailed}!usize {
    @memset(bytes, 0xff);
    return bytes.len;
}

test "client streaming: a premature final reply cannot acknowledge an unfinished source" {
    for ([_]u16{ 200, 403 }) |status| {
        var buffer: [128]u8 = undefined;
        const wire = try std.fmt.bufPrint(
            &buffer,
            "HTTP/1.1 {d} Status\r\nContent-Length: 3\r\n\r\nabc",
            .{status},
        );
        var peer = try start_peer(.{ .early = wire });
        defer stop_peer(&peer);
        var download = Transfer{ .bytes = "abc" };
        var storage = client.FetchStorage{};
        const outcome = try client.fetch_blocking(std.testing.io, .{
            .host = "127.0.0.1",
            .method = .put,
            .source = .{
                .context = &download,
                .read = fill_upload,
                .length = std.math.maxInt(u64),
            },
        }, .{
            .port = peer.listener.socket.address.getPort(),
            .sink = download.sink(),
            .total_timeout_ms = 1000,
        }, &storage);
        if (status == 200) {
            try std.testing.expect(outcome == .failure);
            try std.testing.expectEqual(client.FailureKind.protocol, outcome.failure.kind);
        } else {
            try std.testing.expect(outcome == .response);
            try std.testing.expectEqualStrings("abc", outcome.response.body);
        }
        try std.testing.expectEqual(0, download.calls);
    }
}

test "client streaming: plain fixed and close-delimited bodies bypass the buffered bound" {
    var body: [client.default_response_body_capacity + 763]u8 = undefined;
    for (&body, 0..) |*byte, index| byte.* = @truncate(index);
    for ([_][]const u8{ "Content-Length: 66299\r\n", "" }) |framing| {
        var buffer: [test_response_capacity]u8 = undefined;
        const wire = try std.fmt.bufPrint(
            &buffer,
            "HTTP/1.1 200 OK\r\n{s}\r\n{s}",
            .{ framing, &body },
        );
        var peer = try start_peer(.{ .plain = wire });
        defer stop_peer(&peer);
        var download = Transfer{ .bytes = &body };
        var storage = client.FetchStorage{};
        const outcome = try client.fetch_blocking(std.testing.io, .{ .host = "127.0.0.1" }, .{
            .port = peer.listener.socket.address.getPort(),
            .response_body_capacity = 0,
            .sink = download.sink(),
        }, &storage);
        try std.testing.expect(outcome == .response);
        try std.testing.expectEqual(0, outcome.response.body.len);
        try std.testing.expectEqual(body.len, download.offset);
        try std.testing.expect(download.calls > 1);
    }
}

test "client streaming: redirects, partial and error responses remain buffered" {
    for ([_]u16{ 206, 307, 403 }) |status| {
        var buffer: [128]u8 = undefined;
        const wire = try std.fmt.bufPrint(
            &buffer,
            "HTTP/1.1 {d} Status\r\nContent-Length: 3\r\n\r\nerr",
            .{status},
        );
        var peer = try start_peer(.{ .plain = wire });
        defer stop_peer(&peer);
        var download = Transfer{ .bytes = "", .fail = true };
        var storage = client.FetchStorage{};
        const outcome = try client.fetch_blocking(std.testing.io, .{ .host = "127.0.0.1" }, .{
            .port = peer.listener.socket.address.getPort(),
            .response_body_capacity = 3,
            .sink = download.sink(),
        }, &storage);
        try std.testing.expect(outcome == .response);
        try std.testing.expectEqual(status, outcome.response.status);
        try std.testing.expectEqualStrings("err", outcome.response.body);
        try std.testing.expectEqual(0, download.calls);
    }
}

test "client streaming: zero progress, oversized reads and source errors stop an upload" {
    var transfers = [_]Transfer{
        .{ .bytes = "" },
        .{ .bytes = "x", .overreport = true },
        .{ .bytes = "x", .fail = true },
    };
    for (&transfers) |*upload| {
        var peer = try start_peer(.stall);
        defer stop_peer(&peer);
        var storage = client.FetchStorage{};
        var source = upload.source();
        source.length = 1;
        const outcome = try client.fetch_blocking(std.testing.io, .{
            .method = .put,
            .host = "127.0.0.1",
            .source = source,
        }, .{ .port = peer.listener.socket.address.getPort() }, &storage);
        try std.testing.expect(outcome == .failure);
        try std.testing.expectEqual(client.FailureKind.protocol, outcome.failure.kind);
        try std.testing.expectEqual(1, upload.calls);
    }
}

test "client streaming: sink errors, limits, bad trailers and truncated bodies fail closed" {
    const Case = struct {
        wire: []const u8,
        kind: client.FailureKind,
        reject: bool = false,
    };
    const chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    const fixed = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n";
    const cases = [_]Case{
        .{ .wire = fixed ++ "abc", .kind = .protocol, .reject = true },
        .{ .wire = fixed ++ "ab", .kind = .closed },
        .{ .wire = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n", .kind = .capacity },
        .{ .wire = "HTTP/1.1 200 OK\r\n\r\nabcd", .kind = .capacity },
        .{ .wire = chunked ++ "3\r\nabc\r\n1\r\nd\r\n0\r\n\r\n", .kind = .capacity },
        .{ .wire = chunked ++ "3\r\nabc\r\n0\r\nHost: bad\r\n\r\n", .kind = .protocol },
        .{ .wire = chunked ++ "3\r\nabc\r\n", .kind = .closed },
    };
    for (cases) |case| {
        var peer = try start_peer(.{ .plain = case.wire });
        defer stop_peer(&peer);
        var download = Transfer{ .bytes = "abc", .fail = case.reject };
        var storage = client.FetchStorage{};
        const outcome = try client.fetch_blocking(std.testing.io, .{ .host = "127.0.0.1" }, .{
            .port = peer.listener.socket.address.getPort(),
            .sink = download.sink(),
        }, &storage);
        try std.testing.expect(outcome == .failure);
        try std.testing.expectEqual(case.kind, outcome.failure.kind);
        if (case.reject) try std.testing.expectEqual(1, download.calls);
        try std.testing.expect(download.offset <= 3);
    }
}

fn expire_read_budget(context: *anyopaque, _: []const u8) error{SinkFailed}!void {
    const slot: *client.ClientConnection = @ptrCast(@alignCast(context));
    // Model time consumed by the sink without sleeping on the worker.
    slot.deadline_ms = 0;
}

test "client streaming: final sink write respects the read deadline without a total timeout" {
    var peer = try start_peer(.{ .plain = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx" });
    defer stop_peer(&peer);
    var instance = try client.client(1).init(std.testing.io);
    defer instance.deinit();
    var capture: OutcomeCapture = .{};
    const slot = &instance.slots[0];
    try instance.fetch(.{ .host = "127.0.0.1" }, .{
        .port = peer.listener.socket.address.getPort(),
        .sink = .{ .context = slot, .limit = 1, .write = expire_read_budget },
    }, &capture, OutcomeCapture.on_outcome);
    try instance.run();
    try std.testing.expectEqual(0, slot.deadline_ms);
    try std.testing.expect(capture.completed and capture.outcome == .failure);
    try std.testing.expectEqual(client.FailureKind.timeout, capture.outcome.failure.kind);
    try expect_reused_slot(&instance);
}

test "client streaming: total deadline survives connect and returns a reusable slot" {
    var instance = try client.client(1).init(std.testing.io);
    defer instance.deinit();
    for ([_]u32{ 0, 30 }) |deadline| {
        var peer = try start_peer(.stall);
        defer stop_peer(&peer);
        var capture = OutcomeCapture{};
        try instance.fetch(.{ .host = "127.0.0.1" }, .{
            .port = peer.listener.socket.address.getPort(),
            .total_timeout_ms = deadline,
        }, &capture, OutcomeCapture.on_outcome);
        const synchronous = capture.completed;
        try instance.run();
        try std.testing.expect(!synchronous);
        try std.testing.expect(capture.completed);
        try std.testing.expect(capture.outcome == .failure);
        try std.testing.expectEqual(client.FailureKind.timeout, capture.outcome.failure.kind);
    }
    try expect_reused_slot(&instance);
}

test "client streaming: cancel from a source or sink preserves one final outcome" {
    var instance = try client.client(1).init(std.testing.io);
    defer instance.deinit();
    for ([_]bool{ true, false }) |upload| {
        const wire = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc";
        var peer = try start_peer(if (upload) .stall else .{ .plain = wire });
        defer stop_peer(&peer);
        var capture = OutcomeCapture{};
        var transfer = Transfer{ .bytes = "abc", .cancel = &instance.slots[0] };
        try instance.fetch(.{
            .host = "127.0.0.1",
            .method = if (upload) .put else .get,
            .headers = &.{.{ .name = "Authorization", .value = "test-only" }},
            .source = if (upload) transfer.source() else null,
        }, .{
            .port = peer.listener.socket.address.getPort(),
            .sink = if (upload) null else transfer.sink(),
        }, &capture, OutcomeCapture.on_outcome);
        try instance.run();
        try std.testing.expect(capture.completed);
        try std.testing.expect(capture.outcome == .failure);
        try std.testing.expectEqual(client.FailureKind.closed, capture.outcome.failure.kind);
        try std.testing.expectEqual(1, transfer.calls);
        if (upload) {
            try std.testing.expect(!transfer.dirty);
            try std.testing.expect(std.mem.allEqual(u8, &instance.slots[0].request_head, 0));
        }
    }
}

test "client: fetches a content-length response over loopback" {
    const wire = "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nX-Test: yes\r\n\r\nhello world";
    var peer = try start_peer(.{ .plain = wire });
    defer stop_peer(&peer);

    const port = peer.listener.socket.address.getPort();
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(
        std.testing.io,
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{ .port = port, .read_timeout_ms = 5_000 },
        &storage,
    );

    switch (outcome) {
        .response => |view| {
            try std.testing.expectEqual(@as(u16, 200), view.status);
            try std.testing.expectEqualStrings("hello world", view.body);
            try std.testing.expectEqual(@as(usize, 2), view.headers.len);
            try std.testing.expectEqualStrings("X-Test", view.headers[1].name);
            try std.testing.expectEqualStrings("yes", view.headers[1].value);
        },
        .failure => return error.FetchFailed,
    }
}

test "client: fetches a chunked response over loopback" {
    const wire = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "5\r\nhello\r\n" ++
        "1\r\n!\r\n" ++
        "0\r\n\r\n";
    var peer = try start_peer(.{ .plain = wire });
    defer stop_peer(&peer);

    const port = peer.listener.socket.address.getPort();
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(
        std.testing.io,
        .{ .method = .get, .host = "127.0.0.1", .path = "/chunked" },
        .{ .port = port, .read_timeout_ms = 5_000 },
        &storage,
    );

    switch (outcome) {
        .response => |view| try std.testing.expectEqualStrings("hello!", view.body),
        .failure => return error.FetchFailed,
    }
}

test "client: reports a protocol failure for a malformed response" {
    var peer = try start_peer(.{ .plain = "GARBAGE\r\n\r\n" });
    defer stop_peer(&peer);

    const port = peer.listener.socket.address.getPort();
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(
        std.testing.io,
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{ .port = port, .read_timeout_ms = 5_000 },
        &storage,
    );

    switch (outcome) {
        .failure => |failure| try std.testing.expectEqual(client.FailureKind.protocol, failure.kind),
        .response => return error.UnexpectedResponse,
    }
}

test "client: reports closed when the peer truncates the body" {
    const wire = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc";
    var peer = try start_peer(.{ .plain = wire });
    defer stop_peer(&peer);

    const port = peer.listener.socket.address.getPort();
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(
        std.testing.io,
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{ .port = port, .read_timeout_ms = 5_000 },
        &storage,
    );

    switch (outcome) {
        .failure => |failure| try std.testing.expectEqual(client.FailureKind.closed, failure.kind),
        .response => return error.UnexpectedResponse,
    }
}

test "client: times out a stalled response" {
    var peer = try start_peer(.stall);
    defer stop_peer(&peer);

    const port = peer.listener.socket.address.getPort();
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(
        std.testing.io,
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{ .port = port, .read_timeout_ms = 50 },
        &storage,
    );

    switch (outcome) {
        .failure => |failure| try std.testing.expectEqual(client.FailureKind.timeout, failure.kind),
        .response => return error.UnexpectedResponse,
    }
}

test "client: rejects a fetch when inflight capacity is reached" {
    const wire = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    var instance = try client.client(1).init(std.testing.io);
    defer instance.deinit();

    var peer = try start_peer(.{ .plain = wire });
    defer stop_peer(&peer);

    var capture = OutcomeCapture{};
    const request = client.Request{ .method = .get, .host = "127.0.0.1", .path = "/" };
    const options = client.FetchOptions{ .port = peer.listener.socket.address.getPort(), .read_timeout_ms = 5_000 };
    try instance.fetch(request, options, &capture, OutcomeCapture.on_outcome);
    try std.testing.expectError(
        error.InflightCapacityReached,
        instance.fetch(request, options, &capture, OutcomeCapture.on_outcome),
    );
    try instance.run();
    try std.testing.expect(capture.completed);
    switch (capture.outcome) {
        .response => |view| try std.testing.expectEqualStrings("ok", view.body),
        .failure => return error.FetchFailed,
    }
}

test "client: tls verification without a ca path fails closed" {
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(
        std.testing.io,
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{
            .port = 443,
            .tls = .{ .verify = true, .ca_path = null, .server_name = "localhost" },
        },
        &storage,
    );

    switch (outcome) {
        .failure => |failure| try std.testing.expectEqual(client.FailureKind.tls, failure.kind),
        .response => return error.UnexpectedResponse,
    }
}

test "client: tls verification without a ca path returns the named error" {
    var instance = try client.client(1).init(std.testing.io);
    defer instance.deinit();

    var capture = OutcomeCapture{};
    try std.testing.expectError(
        error.CaPathRequired,
        instance.fetch(
            .{ .method = .get, .host = "127.0.0.1", .path = "/" },
            .{
                .port = 443,
                .tls = .{ .verify = true, .ca_path = null, .server_name = "localhost" },
            },
            &capture,
            OutcomeCapture.on_outcome,
        ),
    );
    try std.testing.expect(!capture.completed);
}

test "client: tls verification rejects an untrusted trust anchor" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();

    const ca_path = try std.fs.path.joinZ(
        std.testing.allocator,
        &.{ ".zig-cache", "tmp", &directory.sub_path, "untrusted-ca.pem" },
    );
    defer std.testing.allocator.free(ca_path);

    var serving_pki = try generate_test_pki();
    defer serving_pki.deinit();
    var untrusted_pki = try generate_test_pki();
    defer untrusted_pki.deinit();
    try write_certificate_pem(std.testing.io, untrusted_pki.ca_cert, ca_path);

    const wire = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";
    const context = try prepare_tls(&serving_pki, null, .default);
    defer c.SSL_CTX_free(context);
    var peer = try start_peer(.{ .tls = .{ .context = context, .responses = &.{wire} } });
    defer stop_peer(&peer);

    const port = peer.listener.socket.address.getPort();
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(
        std.testing.io,
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{
            .port = port,
            .tls = .{ .verify = true, .ca_path = ca_path, .server_name = "localhost" },
            .read_timeout_ms = 5_000,
        },
        &storage,
    );

    switch (outcome) {
        .failure => |failure| try std.testing.expectEqual(client.FailureKind.tls, failure.kind),
        .response => return error.UnexpectedResponse,
    }
}

test "client: tls verification rejects the wrong server name" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();

    const ca_path = try std.fs.path.joinZ(
        std.testing.allocator,
        &.{ ".zig-cache", "tmp", &directory.sub_path, "ca.pem" },
    );
    defer std.testing.allocator.free(ca_path);

    var pki = try generate_test_pki();
    defer pki.deinit();

    const wire = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";
    const context = try prepare_tls(&pki, ca_path, .default);
    defer c.SSL_CTX_free(context);
    var peer = try start_peer(.{ .tls = .{ .context = context, .responses = &.{wire} } });
    defer stop_peer(&peer);

    const port = peer.listener.socket.address.getPort();
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(
        std.testing.io,
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{
            .port = port,
            .tls = .{ .verify = true, .ca_path = ca_path, .server_name = "not-localhost" },
            .read_timeout_ms = 5_000,
        },
        &storage,
    );

    switch (outcome) {
        .failure => |failure| try std.testing.expectEqual(client.FailureKind.tls, failure.kind),
        .response => return error.UnexpectedResponse,
    }
}

test "client: rejects a tls 1.2 only server" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();

    const ca_path = try std.fs.path.joinZ(
        std.testing.allocator,
        &.{ ".zig-cache", "tmp", &directory.sub_path, "ca.pem" },
    );
    defer std.testing.allocator.free(ca_path);

    var pki = try generate_test_pki();
    defer pki.deinit();

    const wire = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";
    const context = try prepare_tls(&pki, ca_path, .tls12_only);
    defer c.SSL_CTX_free(context);
    var peer = try start_peer(.{ .tls = .{ .context = context, .responses = &.{wire} } });
    defer stop_peer(&peer);

    const port = peer.listener.socket.address.getPort();
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(
        std.testing.io,
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{
            .port = port,
            .tls = .{ .verify = true, .ca_path = ca_path, .server_name = "localhost" },
            .read_timeout_ms = 5_000,
        },
        &storage,
    );

    switch (outcome) {
        .failure => |failure| try std.testing.expectEqual(client.FailureKind.tls, failure.kind),
        .response => return error.UnexpectedResponse,
    }
}

test "client: a failed fetch releases its slot for reuse" {
    var instance = try client.client(1).init(std.testing.io);
    defer instance.deinit();

    if (@import("builtin").os.tag == .windows) {
        // IOCP refusal can outlast a short deadline. Force expiry before the loop runs.
        const peer = try WindowsPeer.bind();
        defer support.tcp.close_socket(xev.tcp_fd(peer.socket));
        try peer.socket.listen(4);
        var expired = DrainCapture{ .owner = &instance };
        try instance.fetch(
            .{ .method = .get, .host = "127.0.0.1", .path = "/" },
            .{ .port = peer.port, .connect_timeout_ms = 0, .read_timeout_ms = 200 },
            &expired,
            DrainCapture.record,
        );
        try instance.run();
        try expired.expect_failure(.timeout);
        try expect_reused_slot(&instance);
        try expired.expect_failure(.timeout);
        return;
    }

    var refused = OutcomeCapture{};
    try instance.fetch(
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{ .port = 1, .connect_timeout_ms = 200, .read_timeout_ms = 200 },
        &refused,
        OutcomeCapture.on_outcome,
    );
    try instance.run();
    try std.testing.expect(refused.completed);
    try std.testing.expectEqual(client.FailureKind.connect, refused.outcome.failure.kind);

    try expect_reused_slot(&instance);
}

fn expect_reused_slot(instance: *client.client(1)) !void {
    const wire = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var peer = try start_peer(.{ .plain = wire });
    defer stop_peer(&peer);

    const port = peer.listener.socket.address.getPort();
    var accepted = OutcomeCapture{};
    try instance.fetch(
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{ .port = port, .read_timeout_ms = 5_000 },
        &accepted,
        OutcomeCapture.on_outcome,
    );
    try instance.run();
    try std.testing.expect(accepted.completed);
    try std.testing.expectEqual(@as(u16, 204), accepted.outcome.response.status);
}

/// Records one outcome for callback-based tests.
const OutcomeCapture = struct {
    outcome: client.FetchOutcome = .{ .failure = .{ .kind = .closed, .message = "pending" } },
    completed: bool = false,

    fn on_outcome(context: *anyopaque, outcome: client.FetchOutcome) void {
        const self: *OutcomeCapture = @ptrCast(@alignCast(context));
        self.outcome = outcome;
        self.completed = true;
    }
};

test "client: fetches over tls without verification" {
    const wire = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";
    var context = try support.tls.TlsContext.init_ephemeral(.{});
    defer context.deinit();
    var peer = try start_peer(.{ .tls = .{ .context = context.ctx, .responses = &.{wire} } });
    defer stop_peer(&peer);

    const port = peer.listener.socket.address.getPort();
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(
        std.testing.io,
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{
            .port = port,
            .tls = .{ .verify = false, .ca_path = null, .server_name = "localhost" },
            .read_timeout_ms = 5_000,
        },
        &storage,
    );

    switch (outcome) {
        .response => |view| {
            try std.testing.expectEqual(@as(u16, 200), view.status);
            try std.testing.expectEqualStrings("hello", view.body);
        },
        .failure => return error.FetchFailed,
    }
}

test "client: fetches over tls with a generated trust anchor" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();

    const ca_path = try std.fs.path.joinZ(
        std.testing.allocator,
        &.{ ".zig-cache", "tmp", &directory.sub_path, "ca.pem" },
    );
    defer std.testing.allocator.free(ca_path);

    var pki = try generate_test_pki();
    defer pki.deinit();

    const wire = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";
    const context = try prepare_tls(&pki, ca_path, .default);
    defer c.SSL_CTX_free(context);
    var peer = try start_peer(.{ .tls = .{ .context = context, .responses = &.{wire} } });
    defer stop_peer(&peer);

    const port = peer.listener.socket.address.getPort();
    var storage = client.FetchStorage{};
    const outcome = try client.fetch_blocking(
        std.testing.io,
        .{ .method = .get, .host = "127.0.0.1", .path = "/" },
        .{
            .port = port,
            .tls = .{ .verify = true, .ca_path = ca_path, .server_name = "localhost" },
            .read_timeout_ms = 5_000,
        },
        &storage,
    );

    switch (outcome) {
        .response => |view| {
            try std.testing.expectEqual(@as(u16, 200), view.status);
            try std.testing.expectEqualStrings("hello", view.body);
        },
        .failure => return error.FetchFailed,
    }
}

test "client: failed CA setup reports a terminal result" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();

    const ca_path = try std.fs.path.joinZ(
        std.testing.allocator,
        &.{ ".zig-cache", "tmp", &directory.sub_path, "missing", "ca.pem" },
    );
    defer std.testing.allocator.free(ca_path);

    var pki = try generate_test_pki();
    defer pki.deinit();

    try std.testing.expectError(error.FileNotFound, prepare_tls(&pki, ca_path, .default));
}

test "client: loopback startup preserves the listen error" {
    try std.testing.expectError(error.NetworkDown, listen_loopback(std.Io.failing));
}

test "client: peer cleanup cancels accept without a client" {
    var peer = try start_peer(.stall);
    defer stop_peer(&peer);
    try std.testing.expect(peer.listener.socket.address.getPort() != 0);
}

/// A bound socket reserves the refusal port until the probe finishes.
const WindowsPeer = struct {
    socket: xev.TCP,
    port: u16,

    fn bind() !WindowsPeer {
        const address = net.IpAddress{ .ip4 = .loopback(0) };
        const socket = try xev.TCP.init(address);
        const fd = xev.tcp_fd(socket);
        errdefer support.tcp.close_socket(fd);
        try socket.bind(address);
        return .{ .socket = socket, .port = try local_port(socket) };
    }

    fn local_port(socket: xev.TCP) !u16 {
        const fd = xev.tcp_fd(socket);
        var bound: std.os.windows.ws2_32.sockaddr.in = undefined;
        var len: c_int = @sizeOf(@TypeOf(bound));
        if (c.getsockname(@intFromPtr(fd), @ptrCast(&bound), &len) != 0) return error.GetSockNameFailed;
        return std.mem.bigToNative(u16, bound.port);
    }
};

/// Observe ownership while the borrowed outcome is still valid.
const DrainCapture = struct {
    owner: *client.client(1),
    calls: usize = 0,
    retained: bool = false,
    kind: ?client.FailureKind = null,

    fn record(context: *anyopaque, outcome: client.FetchOutcome) void {
        const capture: *DrainCapture = @ptrCast(@alignCast(context));
        const slot = &capture.owner.slots[0];
        capture.calls += 1;
        capture.retained = capture.owner.free_count == 0 and slot.active and slot.close_complete and
            !slot.connect_active and !slot.read_active and !slot.write_active and !slot.timer_active and
            !slot.connect_cancel_active and !slot.read_cancel_active and !slot.write_cancel_active and
            !slot.timer_cancel_active;
        capture.kind = if (outcome == .failure) outcome.failure.kind else null;
    }

    fn expect_failure(capture: DrainCapture, kind: client.FailureKind) !void {
        try std.testing.expectEqual(1, capture.calls);
        try std.testing.expect(capture.retained);
        try std.testing.expectEqual(@as(?client.FailureKind, kind), capture.kind);
        try std.testing.expectEqual(1, capture.owner.free_count);
        try std.testing.expectEqual(0, capture.owner.inflight);
    }
};

test "event loop: client cancellation retains its socket across a nested submit" {
    try @import("../core-test/runtime_backend.zig").before_app();
    var instance = try client.client(1).init(std.testing.io);
    defer instance.deinit();
    const loop = instance.loop.get_xev_loop();
    const slot = &instance.slots[0];

    // A silent listener leaves the receive pending until we cancel it.
    const windows = @import("builtin").os.tag == .windows;
    const Target = enum { read, read_write, connect };
    for ([_]Target{ .read, .read_write, .connect }) |target| {
        var listener = if (windows) try WindowsPeer.bind() else try listen_loopback(std.testing.io);
        defer if (windows) {
            support.tcp.close_socket(xev.tcp_fd(listener.socket));
        } else listener.deinit(std.testing.io);
        if (windows) try listener.socket.listen(4);
        const port = if (windows) listener.port else listener.socket.address.getPort();
        var capture = DrainCapture{ .owner = &instance };
        try instance.fetch(.{ .host = "127.0.0.1" }, .{ .port = port }, &capture, DrainCapture.record);
        while (target != .connect and slot.active and slot.phase != .teardown) {
            if (slot.read_active and (target == .read_write or !slot.write_active)) break;
            try loop.run(.once);
        }

        slot.cancel();
        slot.cancel();
        const pending = switch (target) {
            .read => slot.read_active and slot.read_cancel_active and !slot.write_active,
            .read_write => slot.read_active and slot.read_cancel_active and
                slot.write_active and slot.write_cancel_active,
            .connect => slot.connect_active and slot.connect_cancel_active,
        };
        // kqueue dispatches a queued close to a worker on submit, before
        // the next tick can process the separate cancellation queue.
        const early_close = xev.is_kqueue() and slot.close_completion.state() != .dead;
        try xev.submit(loop);
        const live = if (comptime !xev.dynamic and xev.is_kqueue())
            std.c.fcntl(xev.tcp_fd(slot.socket), std.posix.F.GETFD) >= 0
        else
            true;
        const retained = !slot.close_complete and instance.free_count == 0 and capture.calls == 0;
        try instance.run();
        try std.testing.expect(pending);
        if (early_close) return error.ClientCloseBeforeCancelRetirement;
        try std.testing.expect(live);
        try std.testing.expect(retained);
        try capture.expect_failure(.closed);
    }
}

test "client IOCP retains a pending receive through cancellation" {
    if (@import("builtin").os.tag != .windows)
        return unsupported("client receive cancellation requires Windows IOCP");
    var instance = try client.client(1).init(std.testing.io);
    defer instance.deinit();
    const peer = try WindowsPeer.bind();
    defer support.tcp.close_socket(xev.tcp_fd(peer.socket));
    try peer.socket.listen(4);
    var capture = DrainCapture{ .owner = &instance };
    try instance.fetch(.{ .host = "127.0.0.1" }, .{ .port = peer.port, .read_timeout_ms = 100 }, &capture, DrainCapture.record);

    const loop = instance.loop.get_xev_loop();
    const slot = &instance.slots[0];
    while (slot.phase != .teardown and slot.active) try loop.run(.once);
    const pending = slot.read_active and slot.read_cancel_active and !slot.write_active;
    const retained = !slot.close_complete and instance.free_count == 0 and capture.calls == 0;
    // The cancellation callback runs before the receive packet is dequeued.
    try loop.run(.once);
    const waiting = !slot.read_cancel_active and slot.read_active and !slot.close_complete and
        instance.free_count == 0 and capture.calls == 0;
    const port = WindowsPeer.local_port(slot.socket);
    try instance.run();
    try std.testing.expect(pending);
    try std.testing.expect(retained);
    try std.testing.expect(waiting);
    try std.testing.expect(try port != 0);
    try capture.expect_failure(.timeout);
}

test "client IOCP reports refusal before a sufficient deadline" {
    if (@import("builtin").os.tag != .windows)
        return unsupported("client connection refusal requires Windows IOCP");
    var instance = try client.client(1).init(std.testing.io);
    defer instance.deinit();
    const peer = try WindowsPeer.bind();
    defer support.tcp.close_socket(xev.tcp_fd(peer.socket));
    const request = client.Request{ .host = "127.0.0.1" };
    var refused = DrainCapture{ .owner = &instance };
    try instance.fetch(request, .{ .port = peer.port, .connect_timeout_ms = 10_000 }, &refused, DrainCapture.record);
    try instance.run();
    try refused.expect_failure(.connect);
    try expect_reused_slot(&instance);
    try refused.expect_failure(.connect);
}

test "client IOCP deadline wins before queued connect and slot reuse" {
    if (@import("builtin").os.tag != .windows)
        return unsupported("client connect deadline requires Windows IOCP");
    var instance = try client.client(1).init(std.testing.io);
    defer instance.deinit();
    const peer = try WindowsPeer.bind();
    defer support.tcp.close_socket(xev.tcp_fd(peer.socket));
    const request = client.Request{ .host = "127.0.0.1" };
    try peer.socket.listen(4);
    var expired = DrainCapture{ .owner = &instance };
    try instance.fetch(request, .{ .port = peer.port, .connect_timeout_ms = 0 }, &expired, DrainCapture.record);
    const slot = &instance.slots[0];
    const pending = slot.connect_active and slot.connect_cancel_active and !slot.close_complete;
    try instance.run();
    try std.testing.expect(pending);
    try expired.expect_failure(.timeout);

    // The existing timer stays armed through connect. Its next wake observes
    // the zero read deadline and starts teardown after clearing timer_active.
    var next = DrainCapture{ .owner = &instance };
    try instance.fetch(request, .{ .port = peer.port, .read_timeout_ms = 0 }, &next, DrainCapture.record);
    const loop = instance.loop.get_xev_loop();
    while (slot.connect_active) try loop.run(.once);
    const sending = slot.phase == .sending and slot.read_active and slot.write_active and
        slot.timer_active and !slot.timer_cancel_active;
    // Make the one-millisecond timer due before IOCP can dispatch the write.
    try xev.submit(loop);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake);
    while (slot.active and slot.phase != .teardown) try loop.run(.once);
    const timed_out = slot.phase == .teardown and !slot.timer_active and !slot.timer_cancel_active and
        slot.read_active and slot.read_cancel_active;
    try instance.run();
    try std.testing.expect(sending);
    try std.testing.expect(timed_out);
    try next.expect_failure(.timeout);
    try expired.expect_failure(.timeout);
}

test "client IOCP retains a write whose completion races the deadline" {
    if (@import("builtin").os.tag != .windows)
        return unsupported("client write deadline requires Windows IOCP");
    var instance = try client.client(1).init(std.testing.io);
    defer instance.deinit();
    const peer = try WindowsPeer.bind();
    defer support.tcp.close_socket(xev.tcp_fd(peer.socket));
    try peer.socket.listen(4);
    var capture = DrainCapture{ .owner = &instance };
    try instance.fetch(.{ .host = "127.0.0.1" }, .{ .port = peer.port, .read_timeout_ms = 100 }, &capture, DrainCapture.record);
    const loop = instance.loop.get_xev_loop();
    const slot = &instance.slots[0];
    while (slot.connect_active) try loop.run(.once);
    // Leave the write packet unconsumed until the timer is due.
    try xev.submit(loop);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(150), .awake);
    try loop.run(.once);
    const pending = slot.write_active and slot.write_cancel_active and !slot.close_complete;
    try instance.run();
    try std.testing.expect(pending);
    try capture.expect_failure(.timeout);
}

const Ed25519 = std.crypto.sign.Ed25519;
const jwks_encoding = std.base64.url_safe_no_pad.Encoder;

fn jwks_token(out: []u8, key: Ed25519.KeyPair, kid: []const u8) ![]const u8 {
    var header: [128]u8 = undefined;
    const json = try std.fmt.bufPrint(&header, "{{\"alg\":\"EdDSA\",\"kid\":\"{s}\"}}", .{kid});
    const payload = "{\"exp\":200,\"sub\":\"fixture\",\"iss\":\"loopback\",\"aud\":\"production-stack\"}";
    const header_encoded = jwks_encoding.encode(out, json);
    out[header_encoded.len] = '.';
    const payload_encoded = jwks_encoding.encode(out[header_encoded.len + 1 ..], payload);
    const input_len = header_encoded.len + 1 + payload_encoded.len;
    const signature = try key.sign(out[0..input_len], null);
    out[input_len] = '.';
    const encoded_signature = jwks_encoding.encode(out[input_len + 1 ..], &signature.toBytes());
    return out[0 .. input_len + 1 + encoded_signature.len];
}

fn jwks_response(out: []u8, kid: []const u8, encoded_key: []const u8, extra_keys: []const u8) ![]const u8 {
    var buffer: [2048]u8 = undefined;
    const body = try std.fmt.bufPrint(
        &buffer,
        "{{\"keys\":[{{\"kty\":\"OKP\",\"crv\":\"Ed25519\",\"kid\":\"{s}\",\"alg\":\"EdDSA\",\"x\":\"{s}\"}}{s}{s}]}}",
        .{ kid, encoded_key, if (extra_keys.len == 0) "" else ",", extra_keys },
    );
    return std.fmt.bufPrint(out, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
}

test "JWKS loopback verifies authority, replaces keys, and expires after a failed refresh" {
    if (!@import("module_options").jwt)
        return unsupported("JWKS loopback refresh requires -Djwt=true");
    const vectors = @import("../support/jwt_vectors.zig");
    const uz = support.public_api;
    const jwt = uz.jwt;
    const key = try Ed25519.KeyPair.generateDeterministic(@splat(7));
    const replacement = try Ed25519.KeyPair.generateDeterministic(@splat(8));
    var encoded: [jwks_encoding.calcSize(32)]u8 = undefined;
    var first_wire: [1024]u8 = undefined;
    var next_wire: [2304]u8 = undefined;
    const untagged = "{\"kty\":\"RSA\",\"kid\":\"RS384\",\"e\":\"AQAB\",\"n\":\"" ++ vectors.rs384_n ++ "\"}";
    const first = try jwks_response(&first_wire, "initial", jwks_encoding.encode(&encoded, &key.public_key.toBytes()), untagged);
    const next = try jwks_response(&next_wire, "next", jwks_encoding.encode(&encoded, &replacement.public_key.toBytes()), vectors.jwks_members);
    var token_buffer: [256]u8 = undefined;
    var next_buffer: [256]u8 = undefined;
    const token = try jwks_token(&token_buffer, key, "initial");
    const next_token = try jwks_token(&next_buffer, replacement, "next");

    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const ca_path = try std.fs.path.joinZ(std.testing.allocator, &.{ ".zig-cache", "tmp", &directory.sub_path, "ca.pem" });
    defer std.testing.allocator.free(ca_path);
    var pki = try generate_test_pki();
    defer pki.deinit();
    const context = try prepare_tls(&pki, ca_path, .default);
    defer c.SSL_CTX_free(context);
    var issuer = try start_peer(.{ .tls = .{
        .context = context,
        .responses = &.{ first, next },
        .expected_host = "localhost",
    } });
    defer stop_peer(&issuer);
    const port = issuer.listener.socket.address.getPort();

    var loop = try support.loop.init();
    defer support.loop.deinit(&loop);
    var scheduler = try support.timer.Scheduler.init(std.testing.io);
    defer scheduler.deinit();
    scheduler.start(&loop);
    var cache: jwt.jwks.Cache = .{ .config = .{
        .peer = "127.0.0.1",
        .authority = "localhost",
        .path = "/jwks",
        .ca_path = ca_path,
        .port = port,
        .ttl_ms = 1000,
        .refresh_interval_ms = 100,
        .timeout_ms = 350,
    } };
    const server_config: uz.ServerConfig = .{};
    const worker: uz.modules.WorkerContext = .{
        .worker_index = 0,
        .io = std.testing.io,
        .loop = &loop,
        .scheduler = &scheduler,
        .config = &server_config,
    };
    var registry: uz.modules.Registry = .{};
    try registry.provide(cache.hooks());
    defer {
        registry.stop(&worker);
        scheduler.stop(&loop);
        loop.xev_loop.run(.until_done) catch @panic("JWKS test did not drain");
        registry.deinit();
    }
    try registry.start(&worker);

    var storage: jwt.Storage = undefined;
    const options: jwt.jwks.VerifyOptions = .{ .algorithms = &.{.eddsa}, .storage = &storage, .policy = .{ .now = 100 } };
    for ([_][]const u8{ token, next_token }, 0..) |current, index| {
        if (index == 1) {
            // A miss signals the timer immediately, without starting a fetch.
            try std.testing.expect(!cache.refresh_requested);
            const gate = cache.fetch_after;
            const fetching = cache.connection.is_active();
            try std.testing.expectError(error.KeyNotFound, cache.verify(jwt.Claims, current, options));
            try std.testing.expect(cache.refresh_requested);
            for (0..32) |_| try std.testing.expectError(error.KeyNotFound, cache.verify(jwt.Claims, current, options));
            try std.testing.expectEqual(gate, cache.fetch_after);
            try std.testing.expectEqual(fetching, cache.connection.is_active());
            // The same RSA key needs an explicit RS384 binding in the new set.
            try std.testing.expectError(error.KeyNotFound, cache.verify(jwt.Claims, vectors.rs384_token, .{
                .algorithms = &.{.rs384},
                .storage = &storage,
                .policy = .{ .now = 100 },
            }));
        }
        const deadline = scheduler.current_time_ms() + 2000;
        while (true) {
            if (cache.verify(jwt.Claims, current, options)) |claims| {
                try std.testing.expectEqualStrings("fixture", claims.sub.?);
                break;
            } else |err| {
                try std.testing.expectEqual(error.KeyNotFound, err);
            }
            if (scheduler.current_time_ms() >= deadline) return error.JwksTestTimeout;
            for (0..32) |_| try std.testing.expectError(error.KeyNotFound, cache.verify(jwt.Claims, current, options));
            try loop.xev_loop.run(.once);
        }
    }
    try std.testing.expectError(error.KeyNotFound, cache.verify(jwt.Claims, token, options));
    for (vectors.tokens) |signed| {
        try std.testing.expectError(error.AlgorithmNotAllowed, cache.verify(jwt.Claims, signed, options));
        const claims = try cache.verify(jwt.Claims, signed, .{
            .algorithms = &.{ .rs384, .rs512, .es384 },
            .storage = &storage,
            .policy = .{ .now = 100 },
        });
        try std.testing.expectEqualStrings("fixture", claims.sub.?);
    }
    const expires_at = cache.expires_at;
    while (scheduler.current_time_ms() < expires_at) try loop.xev_loop.run(.once);
    try std.testing.expectError(error.KeyNotFound, cache.verify(jwt.Claims, next_token, options));
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&storage), 0));
}

const JwksRouteClock = struct {
    fn now(_: *anyopaque) i64 {
        return 100;
    }

    fn reserve(context: *anyopaque, _: usize, _: [32]u8) error{NonceUnavailable}!u64 {
        const epoch: *u64 = @ptrCast(@alignCast(context));
        defer epoch.* += 1;
        return epoch.*;
    }
};

test "JWKS-backed auth route admits a verified bearer token over loopback" {
    const options = @import("module_options");
    if (!options.jwt or !options.sessions)
        return unsupported("JWKS auth route requires -Djwt=true and -Dsessions=true");
    const routes_module = @import("auth_routes");
    const uz = support.public_api;
    const key = try Ed25519.KeyPair.generateDeterministic(@splat(9));
    var encoded: [jwks_encoding.calcSize(32)]u8 = undefined;
    const x = jwks_encoding.encode(&encoded, &key.public_key.toBytes());
    var wire: [1024]u8 = undefined;
    const response = try jwks_response(&wire, "remote", x, "");
    var token_buffer: [320]u8 = undefined;
    const prefix = "Bearer ";
    @memcpy(token_buffer[0..prefix.len], prefix);
    const token = try jwks_token(token_buffer[prefix.len..], key, "remote");

    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const ca_path = try std.fs.path.joinZ(std.testing.allocator, &.{ ".zig-cache", "tmp", &directory.sub_path, "ca.pem" });
    defer std.testing.allocator.free(ca_path);
    var pki = try generate_test_pki();
    defer pki.deinit();
    const context = try prepare_tls(&pki, ca_path, .default);
    defer c.SSL_CTX_free(context);
    var issuer = try start_peer(.{ .tls = .{
        .context = context,
        .responses = &.{response},
        .expected_host = "localhost",
    } });
    defer stop_peer(&issuer);

    var app = try routes_module.App.init(std.testing.io);
    defer app.deinit();
    var cache: uz.jwt.jwks.Cache = .{ .config = .{
        .peer = "127.0.0.1",
        .authority = "localhost",
        .path = "/jwks",
        .ca_path = ca_path,
        .port = issuer.listener.socket.address.getPort(),
        .refresh_interval_ms = 100,
    } };
    var epoch: u64 = 1;
    const clock: uz.sessions.Clock = .{ .context = &epoch, .now = JwksRouteClock.now };
    const session_key: uz.sessions.Key = .{ .id = 1, .material = @splat(0x41) };
    var routes: routes_module.Routes = .{ .keys = &.{}, .clock = clock, .issuer = "loopback", .audience = "production-stack", .jwks = &cache };
    try routes.configure(&app, .{
        .active_key = &session_key,
        .clock = clock,
        .audience = "production-stack",
        .nonce_source = .{ .context = &epoch, .reserve = JwksRouteClock.reserve },
    });
    try app.listen("127.0.0.1", 0);
    app.cluster_wakeup = try support.xev.Async.init();
    const port = try support.tcp.listener_port(&app.listeners[0]);
    const AppThread = struct {
        fn run(server: *routes_module.App) void {
            server.run() catch |err| std.debug.panic("JWKS route fixture failed: {s}", .{@errorName(err)});
        }
    };
    const app_thread = try std.Thread.spawn(.{}, AppThread.run, .{&app});
    defer {
        app.request_shutdown();
        app_thread.join();
    }

    var storage: client.FetchStorage = .{};
    const missing = try client.fetch_blocking(std.testing.io, .{
        .host = "127.0.0.1",
        .path = "/jwks-bearer",
    }, .{ .port = port, .read_timeout_ms = 1000 }, &storage);
    if (missing != .response) return error.FetchFailed;
    try std.testing.expectEqual(401, missing.response.status);
    for (missing.response.headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "www-authenticate")) continue;
        try std.testing.expectEqualStrings("Bearer realm=\"uwz\"", header.value);
        break;
    } else return error.MissingBearerChallenge;

    for (0..100) |_| {
        const outcome = try client.fetch_blocking(std.testing.io, .{
            .host = "127.0.0.1",
            .path = "/jwks-bearer",
            .headers = &.{.{ .name = "Authorization", .value = token_buffer[0 .. prefix.len + token.len] }},
        }, .{ .port = port, .read_timeout_ms = 1000 }, &storage);
        const view = switch (outcome) {
            .failure => return error.FetchFailed,
            .response => |view| view,
        };
        if (view.status == 200) {
            try std.testing.expectEqualStrings("fixture", view.body);
            for (view.headers) |header| {
                if (!std.ascii.eqlIgnoreCase(header.name, "content-type")) continue;
                try std.testing.expectEqualStrings("text/plain; charset=utf-8", header.value);
                return;
            }
            return error.MissingContentType;
        }
        try std.testing.expectEqual(@as(u16, 401), view.status);
        try std.testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.JwksRouteTimeout;
}
