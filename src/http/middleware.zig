const std = @import("std");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;
const is_tchar = @import("response_fields.zig").is_tchar;
const radix = @import("../router/radix.zig");

/// CORS policy. Origins match exactly. An origin or header wildcard grants
/// public access only when credentials are disabled.
pub const CorsOptions = struct {
    origins: []const []const u8,
    methods: []const radix.HttpMethod = &.{ .get, .head, .post },
    allow_headers: []const []const u8 = &.{},
    expose_headers: []const []const u8 = &.{},
    allow_credentials: bool = false,
    max_age: ?u32 = null,
};

pub const Cors = struct {
    options: CorsOptions,

    pub fn handler(context: *anyopaque, request: *Request, response: *Response) radix.MiddlewareResult {
        const self: *const Cors = @ptrCast(@alignCast(context));
        return apply_cors(self.options, request, response) catch {
            fail_response(response);
            return .stop;
        };
    }
};

fn apply_cors(options: CorsOptions, request: *const Request, response: *Response) !radix.MiddlewareResult {
    if (options.origins.len == 0) return .continue_dispatch;
    const options_request = std.mem.eql(u8, request.method, "OPTIONS");
    // Even a denial, or a cached response to a request without Origin, can
    // have a different CORS result when these fields change.
    try response.append_header("Vary", if (options_request)
        "Origin, Access-Control-Request-Method, Access-Control-Request-Headers"
    else
        "Origin");
    const origin = allowed_origin(options, request);
    if (options_request and request.get_header("access-control-request-method") != null) {
        try preflight(options, request, response, origin);
        return .stop;
    }

    const allowed = origin orelse return .continue_dispatch;
    const method = radix.HttpMethod.parse(request.method) orelse return .continue_dispatch;
    if (!contains_method(options.methods, method)) return .continue_dispatch;
    try append_list(response, "Access-Control-Expose-Headers", options.expose_headers);
    try append_origin(response, allowed, options.allow_credentials);
    return .continue_dispatch;
}

fn preflight(options: CorsOptions, request: *const Request, response: *Response, origin: ?[]const u8) !void {
    const requested = request.get_unique_header("access-control-request-method") orelse "";
    const method = radix.HttpMethod.parse(requested);
    if (origin == null or method == null or !contains_method(options.methods, method.?) or
        !requested_headers_allowed(request, options))
    {
        try response.end("403 Forbidden", "");
        return;
    }

    try append_methods(response, options.methods, method.?);
    try append_list(response, "Access-Control-Allow-Headers", options.allow_headers);
    if (options.max_age) |max_age| {
        var buffer: [10]u8 = undefined;
        const value = try std.fmt.bufPrint(&buffer, "{d}", .{max_age});
        try response.append_header("Access-Control-Max-Age", value);
    }
    try append_origin(response, origin.?, options.allow_credentials);
    try response.end("204 No Content", "");
}

fn allowed_origin(options: CorsOptions, request: *const Request) ?[]const u8 {
    const origin = request.get_unique_header("origin") orelse return null;
    if (!valid_origin(origin)) return null;
    if (contains_exact(options.origins, origin)) return origin;
    if (!options.allow_credentials and contains_exact(options.origins, "*")) return "*";
    return null;
}

fn valid_origin(origin: []const u8) bool {
    if (std.mem.eql(u8, origin, "null")) return true;
    if (origin.len > 512) return false;
    for (origin) |byte| if (byte <= ' ' or byte >= 127 or byte == ',' or byte == '\\') return false;
    const uri = std.Uri.parse(origin) catch return false;
    return uri.host != null and uri.user == null and uri.path.isEmpty() and
        uri.query == null and uri.fragment == null;
}

fn append_origin(response: *Response, origin: []const u8, allow_credentials: bool) !void {
    try response.append_header("Access-Control-Allow-Origin", origin);
    if (allow_credentials) try response.append_header("Access-Control-Allow-Credentials", "true");
}

pub fn cors(options: CorsOptions) Cors {
    return .{ .options = options };
}

pub const SecurityHeadersOptions = struct {
    strict_transport_security: ?[]const u8 = "max-age=31536000; includeSubDomains",
    content_security_policy: ?[]const u8 = "default-src 'self'",
    x_content_type_options: bool = true,
    x_frame_options: ?[]const u8 = "DENY",
    referrer_policy: ?[]const u8 = "no-referrer",
};

pub const SecurityHeaders = struct {
    options: SecurityHeadersOptions,

    pub fn handler(context: *anyopaque, _: *Request, response: *Response) radix.MiddlewareResult {
        const self: *const SecurityHeaders = @ptrCast(@alignCast(context));
        append(response, "Strict-Transport-Security", self.options.strict_transport_security) catch {
            fail_response(response);
            return .stop;
        };
        append(response, "Content-Security-Policy", self.options.content_security_policy) catch {
            fail_response(response);
            return .stop;
        };
        if (self.options.x_content_type_options) {
            response.append_header("X-Content-Type-Options", "nosniff") catch {
                fail_response(response);
                return .stop;
            };
        }
        append(response, "X-Frame-Options", self.options.x_frame_options) catch {
            fail_response(response);
            return .stop;
        };
        append(response, "Referrer-Policy", self.options.referrer_policy) catch {
            fail_response(response);
            return .stop;
        };
        return .continue_dispatch;
    }
};

pub fn security_headers(options: SecurityHeadersOptions) SecurityHeaders {
    return .{ .options = options };
}

/// One plaintext Basic credential accepted by `auth`.
pub const BasicCredential = struct {
    username: []const u8,
    password: []const u8,
};

/// One plaintext Bearer token accepted by `auth`.
pub const BearerToken = struct {
    token: []const u8,
};

/// Challenge realm and accepted credentials for `auth`.
pub const AuthOptions = struct {
    realm: []const u8 = "restricted",
    basic: []const BasicCredential = &.{},
    bearer: []const BearerToken = &.{},
};

/// Fixed-state Basic and Bearer authentication middleware.
///
/// Credentials are borrowed from the caller for the lifetime of the handler.
/// Each request decodes at most one 512-byte Basic payload on the stack and
/// compares credentials with a constant-time primitive. Missing, duplicate, or
/// invalid credentials receive `401 Unauthorized` with a challenge that lists
/// only the configured schemes.
pub const Auth = struct {
    options: AuthOptions,

    pub fn handler(context: *anyopaque, request: *Request, response: *Response) radix.MiddlewareResult {
        const self: *const Auth = @ptrCast(@alignCast(context));
        if (request.get_unique_header("authorization")) |value| {
            if (authorized(self.options, value)) return .continue_dispatch;
        }
        reject_auth(self.options, response);
        return .stop;
    }
};

/// Builds Basic and Bearer authentication over caller-owned credentials.
pub fn auth(options: AuthOptions) Auth {
    return .{ .options = options };
}

/// Maximum decoded credential bytes accepted from one Basic field.
const max_credential_bytes = 512;

/// Maximum formatted authentication challenge, including the realm.
const max_challenge_bytes = 1024;

/// Fixed block size used for constant-time credential comparison.
const comparison_block_bytes = 64;

fn authorized(options: AuthOptions, value: []const u8) bool {
    if (scheme_remainder(value, "Basic")) |encoded| return authorized_basic(options.basic, encoded);
    if (scheme_remainder(value, "Bearer")) |token| return authorized_bearer(options.bearer, token);
    return false;
}

/// Splits `value` after the case-insensitive `scheme` and its whitespace.
fn scheme_remainder(value: []const u8, scheme: []const u8) ?[]const u8 {
    if (value.len <= scheme.len) return null;
    if (!std.ascii.eqlIgnoreCase(value[0..scheme.len], scheme)) return null;
    const separator = value[scheme.len];
    if (separator != ' ' and separator != '\t') return null;
    return std.mem.trimStart(u8, value[scheme.len..], " \t");
}

fn authorized_basic(credentials: []const BasicCredential, encoded: []const u8) bool {
    var decoded_buffer: [max_credential_bytes]u8 = undefined;
    const decoded = decode_basic(encoded, &decoded_buffer) orelse return false;
    const separator = std.mem.indexOfScalar(u8, decoded, ':') orelse return false;
    const username = decoded[0..separator];
    const password = decoded[separator + 1 ..];

    var matches: u1 = 0;
    for (credentials) |credential| {
        const username_equal: u1 = @intFromBool(constant_time_eql(username, credential.username));
        const password_equal: u1 = @intFromBool(constant_time_eql(password, credential.password));
        matches |= username_equal & password_equal;
    }
    return matches != 0;
}

fn authorized_bearer(tokens: []const BearerToken, token: []const u8) bool {
    if (token.len == 0) return false;
    var matches: u1 = 0;
    for (tokens) |candidate| {
        matches |= @intFromBool(constant_time_eql(token, candidate.token));
    }
    return matches != 0;
}

/// Decodes one RFC 4648 Basic payload into bounded caller storage.
fn decode_basic(encoded: []const u8, buffer: []u8) ?[]const u8 {
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return null;
    if (size > buffer.len) return null;
    decoder.decode(buffer[0..size], encoded) catch return null;
    return buffer[0..size];
}

/// Compares equal-length byte strings through a constant-time primitive.
///
/// Length is public metadata, so unequal lengths return false immediately.
/// Equal-length content is zero-padded into fixed blocks and compared with
/// `std.crypto.timing_safe.eql`, which never exits early.
fn constant_time_eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var difference: u8 = 0;
    var index: usize = 0;
    while (index < a.len) : (index += comparison_block_bytes) {
        const count = @min(comparison_block_bytes, a.len - index);
        var left: [comparison_block_bytes]u8 = @splat(0);
        var right: [comparison_block_bytes]u8 = @splat(0);
        @memcpy(left[0..count], a[index..][0..count]);
        @memcpy(right[0..count], b[index..][0..count]);
        difference |= @intFromBool(!std.crypto.timing_safe.eql([comparison_block_bytes]u8, left, right));
    }
    return difference == 0;
}

fn reject_auth(options: AuthOptions, response: *Response) void {
    var buffer: [max_challenge_bytes]u8 = undefined;
    const challenge = format_challenge(&buffer, options) catch {
        fail_response(response);
        return;
    };
    if (challenge.len != 0) {
        response.append_header("WWW-Authenticate", challenge) catch {
            fail_response(response);
            return;
        };
    }
    response.end_best_effort("401 Unauthorized", "");
}

/// Formats the challenge for the configured schemes without CR/LF or quotes
/// leaking out of the realm.
fn format_challenge(buffer: []u8, options: AuthOptions) ![]const u8 {
    const has_basic = options.basic.len != 0;
    const has_bearer = options.bearer.len != 0;
    if (has_basic and has_bearer) {
        try validate_realm(options.realm);
        return std.fmt.bufPrint(buffer, "Basic realm=\"{s}\", Bearer", .{options.realm});
    }
    if (has_basic) {
        try validate_realm(options.realm);
        return std.fmt.bufPrint(buffer, "Basic realm=\"{s}\"", .{options.realm});
    }
    if (has_bearer) return "Bearer";
    return "";
}

fn validate_realm(realm: []const u8) !void {
    if (std.mem.indexOfAny(u8, realm, "\"\r\n") != null) return error.InvalidRealm;
}

/// Rate-limit types and entry points; `rate_limit.zig` owns the table and LRU.
pub const RateLimitBucket = @import("rate_limit.zig").RateLimitBucket;
pub const RateLimitKeyFn = @import("rate_limit.zig").RateLimitKeyFn;
pub const RateLimitOptions = @import("rate_limit.zig").RateLimitOptions;
pub const RateLimitDecision = @import("rate_limit.zig").RateLimitDecision;
pub const RateLimitIndexSlot = @import("rate_limit.zig").RateLimitIndexSlot;
pub const RateLimitLink = @import("rate_limit.zig").RateLimitLink;
pub const RateLimitTable = @import("rate_limit.zig").RateLimitTable;
pub const RateLimit = @import("rate_limit.zig").RateLimit;
pub const RateLimitWorker = @import("rate_limit.zig").rate_limit_worker;
pub const rate_limit = @import("rate_limit.zig").rate_limit;
pub const rate_limit_indexed = @import("rate_limit.zig").rate_limit_indexed;
pub const rate_limit_step = @import("rate_limit.zig").rate_limit_step;
pub const fnv1a_64 = @import("rate_limit.zig").fnv1a_64;

fn requested_headers_allowed(request: *const Request, options: CorsOptions) bool {
    const name = "access-control-request-headers";
    const value = request.get_unique_header(name) orelse return request.get_header(name) == null;
    const wildcard = !options.allow_credentials and contains_exact(options.allow_headers, "*");
    var headers = std.mem.splitScalar(u8, value, ',');
    while (headers.next()) |raw_header| {
        const header = std.mem.trim(u8, raw_header, " \t");
        if (!valid_field_token(header)) return false;
        // Fetch requires Authorization to match explicitly even with `*`.
        if (wildcard and !std.ascii.eqlIgnoreCase(header, "Authorization")) continue;
        if (!contains_field_name(options.allow_headers, header)) return false;
    }
    return true;
}

fn contains_field_name(names: []const []const u8, expected: []const u8) bool {
    for (names) |name| if (std.ascii.eqlIgnoreCase(name, expected)) return true;
    return false;
}

fn valid_field_token(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| if (!is_tchar(byte)) return false;
    return true;
}

fn contains_exact(values: []const []const u8, expected: []const u8) bool {
    for (values) |value| {
        if (std.mem.eql(u8, value, expected)) return true;
    }
    return false;
}

fn contains_method(methods: []const radix.HttpMethod, expected: radix.HttpMethod) bool {
    for (methods) |method| {
        if (method == expected or method == .any) return true;
    }
    return false;
}

fn append(response: *Response, name: []const u8, value: ?[]const u8) !void {
    if (value) |present| try response.append_header(name, present);
}

fn append_list(response: *Response, name: []const u8, values: []const []const u8) !void {
    if (values.len == 0) return;
    var buffer: [1024]u8 = undefined;
    const value = try format_list(&buffer, values);
    try response.append_header(name, value);
}

fn append_methods(response: *Response, methods: []const radix.HttpMethod, requested: radix.HttpMethod) !void {
    var names: [10][]const u8 = undefined;
    if (methods.len > names.len) return error.TooManyCorsMethods;
    for (methods, 0..) |method, index| {
        if (method == .any) return response.append_header("Access-Control-Allow-Methods", requested.name());
        names[index] = method.name();
    }
    try append_list(response, "Access-Control-Allow-Methods", names[0..methods.len]);
}

fn format_list(buffer: []u8, values: []const []const u8) ![]const u8 {
    var offset: usize = 0;
    for (values, 0..) |value, index| {
        if (!valid_field_token(value)) return error.InvalidHeaderValue;
        const separator = if (index == 0) "" else ", ";
        if (separator.len + value.len > buffer.len - offset) return error.BufferTooSmall;
        @memcpy(buffer[offset..][0..separator.len], separator);
        offset += separator.len;
        @memcpy(buffer[offset..][0..value.len], value);
        offset += value.len;
    }
    return buffer[0..offset];
}

fn fail_response(response: *Response) void {
    response.end_best_effort("500 Internal Server Error", "");
}
