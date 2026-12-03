//! Sealed-cookie and bearer authentication for the production-stack routes.
const std = @import("std");
const uz = @import("uWebZockets");

pub const App = uz.App(16);
const private_text_headers = "Cache-Control: no-store\r\nContent-Type: text/plain; charset=utf-8\r\nX-Content-Type-Options: nosniff\r\n";

/// Credentials and verification policy borrowed by a single worker.
pub const Routes = struct {
    clock: uz.sessions.Clock,
    keys: []const uz.jwt.Key,
    issuer: []const u8,
    audience: []const u8,
    jwks: ?*uz.jwt.jwks.Cache = null,

    /// Register at a stable address before binding the HTTPS listener.
    pub fn configure(self: *Routes, app: *App, session_config: uz.sessions.Config) !void {
        _ = try app.sessions(session_config);
        if (self.jwks) |cache| try app.provide(cache.hooks());
        _ = try app.route_context(.post, "/login", self, login);
        _ = try app.post("/logout", logout);
        _ = try app.get("/session", protected);
        _ = try app.get_context("/bearer", self, bearer);
        _ = try app.get_context("/jwks-bearer", self, jwks_bearer);
    }

    fn policy(self: *const Routes) uz.jwt.Policy {
        return .{
            .now = self.clock.now(self.clock.context),
            .issuer = self.issuer,
            .audience = self.audience,
            .required = .{ .sub = true },
        };
    }

    fn verify_local(self: *const Routes, request: *const uz.Request, storage: *uz.jwt.Storage) ?uz.jwt.Claims {
        return uz.jwt.verify(uz.jwt.Claims, bearer_token(request) orelse return null, .{
            .algorithms = &.{.hs256},
            .keys = self.keys,
            .storage = storage,
            .policy = self.policy(),
        }) catch null;
    }

    fn login(context: *anyopaque, request: *uz.Request, response: *uz.Response) void {
        const self: *const Routes = @ptrCast(@alignCast(context));
        var storage: uz.jwt.Storage = undefined;
        defer storage.clear();
        const claims = self.verify_local(request, &storage) orelse return unauthorized(response);
        const handle = request.session() orelse return unavailable(response);
        var cookie: uz.sessions.CookieBuffer = undefined;
        defer std.crypto.secureZero(u8, &cookie);
        const issued = handle.login(claims.sub.?, &cookie) catch return unavailable(response);
        respond_cookie(response, issued.set_cookie);
    }

    fn logout(request: *uz.Request, response: *uz.Response) void {
        const handle = request.session() orelse return unavailable(response);
        var opened: uz.sessions.OpenStorage = .{};
        defer opened.clear();
        const session = handle.open(&opened) catch return unauthorized(response);
        const csrf = request.get_unique_header("x-csrf-token") orelse return unauthorized(response);
        if (!session.verify_csrf(csrf)) return unauthorized(response);
        var cookie: uz.sessions.CookieBuffer = undefined;
        const cleared = handle.logout(&cookie) catch return unavailable(response);
        respond_cookie(response, cleared);
    }

    fn protected(request: *uz.Request, response: *uz.Response) void {
        const handle = request.session() orelse return unavailable(response);
        var opened: uz.sessions.OpenStorage = .{};
        defer opened.clear();
        const session = handle.open(&opened) catch return unauthorized(response);
        var cookie: uz.sessions.CookieBuffer = undefined;
        defer std.crypto.secureZero(u8, &cookie);
        const refreshed = handle.refresh(session, &cookie) catch return unavailable(response);
        response.append_header("Set-Cookie", refreshed.set_cookie) catch return unavailable(response);
        var csrf: uz.sessions.CsrfBuffer = undefined;
        defer std.crypto.secureZero(u8, &csrf);
        const token = session.csrf_token(&csrf);
        response.end_with_headers_best_effort("200 OK", private_text_headers, token);
    }

    fn bearer(context: *anyopaque, request: *uz.Request, response: *uz.Response) void {
        const self: *const Routes = @ptrCast(@alignCast(context));
        var storage: uz.jwt.Storage = undefined;
        defer storage.clear();
        const claims = self.verify_local(request, &storage) orelse return unauthorized(response);
        response.end_with_headers_best_effort("200 OK", private_text_headers, claims.sub.?);
    }

    fn jwks_bearer(context: *anyopaque, request: *uz.Request, response: *uz.Response) void {
        const self: *const Routes = @ptrCast(@alignCast(context));
        const cache = self.jwks orelse return unavailable(response);
        const token = bearer_token(request) orelse return unauthorized(response);
        var storage: uz.jwt.Storage = undefined;
        defer storage.clear();
        const claims = cache.verify(uz.jwt.Claims, token, .{
            .algorithms = &.{ .rs256, .es256, .eddsa },
            .storage = &storage,
            .policy = self.policy(),
        }) catch return unauthorized(response);
        response.end_with_headers_best_effort("200 OK", private_text_headers, claims.sub.?);
    }
};

fn bearer_token(request: *const uz.Request) ?[]const u8 {
    const value = request.get_unique_header("authorization") orelse return null;
    const prefix = "Bearer ";
    if (value.len <= prefix.len or !std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix)) return null;
    return value[prefix.len..];
}

fn respond_cookie(response: *uz.Response, header: []const u8) void {
    response.append_header("Set-Cookie", header) catch return unavailable(response);
    response.end_with_headers_best_effort("204 No Content", "Cache-Control: no-store\r\n", "");
}

fn unauthorized(response: *uz.Response) void {
    response.end_with_headers_best_effort("401 Unauthorized", "Cache-Control: no-store\r\n", "");
}

fn unavailable(response: *uz.Response) void {
    response.end_with_headers_best_effort("503 Service Unavailable", "Cache-Control: no-store\r\n", "");
}

fn read_clock(context: *anyopaque) i64 {
    const io: *const std.Io = @ptrCast(@alignCast(context));
    return std.Io.Clock.now(.real, io.*).toSeconds();
}

/// Reads deployment credentials at startup. Provision a private, durable
/// nonce directory once for each new session key with `--provision-nonce`.
pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const env = init.environ_map;
    var session_key: uz.sessions.Key = .{ .id = 1, .material = undefined };
    defer std.crypto.secureZero(u8, &session_key.material);
    const key_text = env.get("UWZ_SESSION_KEY_HEX") orelse return error.SessionKeyRequired;
    if ((try std.fmt.hexToBytes(&session_key.material, key_text)).len != 32) return error.InvalidSessionKey;
    const nonce_path = env.get("UWZ_SESSION_NONCE_DIR") orelse return error.NonceDirectoryRequired;
    var directory = try std.Io.Dir.openDirAbsolute(init.io, nonce_path, .{ .iterate = true });
    defer directory.close(init.io);
    var epochs: uz.sessions.NonceFile = .{ .dir = directory, .io = init.io };
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--provision-nonce")) return epochs.provision(&session_key);
    if (args.len != 1) return error.UnexpectedArguments;

    var signing_key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &signing_key);
    const signing_text = env.get("UWZ_JWT_KEY_HEX") orelse return error.JwtKeyRequired;
    if ((try std.fmt.hexToBytes(&signing_key, signing_text)).len != 32) return error.InvalidJwtKey;
    var keys = [_]uz.jwt.Key{.{ .material = try uz.jwt.hs256_key(&signing_key) }};
    defer keys[0].material.clear();
    std.crypto.secureZero(u8, &signing_key);

    const cert = try allocator.dupeSentinel(u8, env.get("UWZ_TLS_CERT") orelse return error.CertificateRequired, 0);
    const private_key = try allocator.dupeSentinel(u8, env.get("UWZ_TLS_KEY") orelse return error.PrivateKeyRequired, 0);
    const port = try std.fmt.parseInt(u16, env.get("UWZ_HTTP_PORT") orelse "8443", 10);
    const issuer = env.get("UWZ_JWT_ISSUER") orelse return error.IssuerRequired;
    const audience = env.get("UWZ_JWT_AUDIENCE") orelse return error.AudienceRequired;
    var cache: ?uz.jwt.jwks.Cache = if (env.get("UWZ_JWKS_PEER")) |peer| .{ .config = .{
        .peer = peer,
        .authority = env.get("UWZ_JWKS_AUTHORITY") orelse return error.AuthorityRequired,
        .path = env.get("UWZ_JWKS_PATH") orelse return error.JwksPathRequired,
        .ca_path = try allocator.dupeSentinel(u8, env.get("UWZ_JWKS_CA") orelse return error.JwksCaRequired, 0),
        .port = try std.fmt.parseInt(u16, env.get("UWZ_JWKS_PORT") orelse "443", 10),
    } } else null;
    var io = init.io;
    const clock: uz.sessions.Clock = .{ .context = &io, .now = read_clock };
    var routes: Routes = .{
        .clock = clock,
        .keys = &keys,
        .issuer = issuer,
        .audience = audience,
        .jwks = if (cache) |*active| active else null,
    };
    var app = try App.init_https(init.io, cert, private_key);
    defer app.deinit();
    try routes.configure(&app, .{ .active_key = &session_key, .clock = clock, .nonce_source = epochs.source(), .audience = audience });
    try app.listen("127.0.0.1", port);
    try app.run();
}
