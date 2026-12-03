//! Authoritative session identity records on a worker-local PostgreSQL pool.

const std = @import("std");
const sql = @import("../sql/root.zig");
const sessions = @import("root.zig");
const AsyncResponse = @import("../http/async_response.zig").AsyncResponse;
const log = std.log.scoped(.session_postgres);
const private_headers = "Cache-Control: no-store\r\n";

/// Appends the revocation schema to the application's checksummed migration history.
pub fn migration(comptime id: u64) sql.migrate.Migration {
    return sql.migrate.embedded(id, "uwz_session_revocation", @embedFile("postgres.sql"));
}

/// An application-authenticated identity and the injected UTC time at admission.
pub const Lookup = struct { id: [16]u8, now_s: i64 };
/// A fresh session identity and its absolute expiry as Unix seconds.
pub const Record = struct { id: [16]u8, expires_at_s: i64 };
/// Retires one active identity and publishes its fresh replacement atomically.
pub const Replacement = struct { old: Lookup, new: Record };
/// Independently authenticated login with a previous authenticated cookie.
pub const Reauthentication = struct { previous_id: [16]u8, new: Record };
/// One bounded SQL statement and at most one result row.
pub const Action = union(enum) {
    admit: Lookup,
    insert: Record,
    revoke: Lookup,
    replace: Replacement,
    reauthenticate: Reauthentication,
};
/// Only `.applied` authorizes admission or publication of a cookie change.
pub const Outcome = enum { applied, denied, unavailable };
/// Terminal completion on the owning loop. The operation slot can be reused here.
pub const Callback = *const fn (context: *anyopaque, outcome: Outcome) void;
/// A submission error retains no slot, commits no mutation and calls no callback.
pub const Error = error{ InvalidTimeout, InvalidReplacement, OperationBusy, StoreUnavailable };

/// Caller-owned slot. Keep it and its callback context stable through completion.
pub const Operation = struct {
    query: sql.Query = undefined,
    params: [4]sql.Param = undefined,
    context: *anyopaque = undefined,
    callback: ?Callback = null,

    fn complete(context: *anyopaque, outcome: sql.QueryOutcome) void {
        const self: *Operation = @ptrCast(@alignCast(context));
        const result = classify(outcome);
        const callback = self.callback.?;
        const callback_context = self.context;
        self.reset();
        callback(callback_context, result);
    }

    fn reset(self: *Operation) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&self.params));
        self.callback = null;
        self.context = undefined;
    }
};

/// Shared database state behind a pool that belongs to exactly one worker.
/// All pools must use the same authoritative PostgreSQL primary.
pub const Store = struct {
    db: *sql.Db,
    timeout_ms: u32 = 1500,

    /// Executes independently of application transactions. `now_s` is the
    /// check time at submission, so recheck cookie expiry after admission.
    /// A timeout or lost connection can leave an ambiguous mutation and must
    /// never be reported as success or followed by issuing a replacement cookie.
    pub fn submit(self: Store, operation: *Operation, action: Action, context: *anyopaque, callback: Callback) Error!void {
        if (self.timeout_ms == 0 or self.timeout_ms > 10_000) return error.InvalidTimeout;
        if (operation.callback != null) return error.OperationBusy;
        if (!self.db.started or self.db.stopping) return error.StoreUnavailable;
        const scheduler = self.db.scheduler orelse return error.StoreUnavailable;
        const params = try bind(action, &operation.params);
        operation.context = context;
        operation.callback = callback;
        errdefer operation.reset();
        operation.query = .{
            .statement = .{ .name = "", .sql = statement(action) },
            .params = params,
            .deadline_ms = scheduler.current_time_ms() +| @min(self.timeout_ms, self.db.config.query_timeout_ms),
            .context = operation,
            .callback = Operation.complete,
        };
        self.db.query(&operation.query) catch return error.StoreUnavailable;
    }
};

/// Runs only after authenticated cookie and authoritative record checks.
/// The session borrows the operation's plaintext until this callback returns.
pub const AdmittedCallback = *const fn (context: *anyopaque, session: sessions.Session, response: AsyncResponse) void;
/// Explicit application continuation for a protected route.
pub const Admission = struct { context: *anyopaque, callback: AdmittedCallback };
/// New privileges vetted by the application and bound to the current session.
pub const PrivilegeChange = struct { payload: []const u8, csrf_token: []const u8 };
/// Login assumes the application has already authenticated the caller and
/// validated login CSRF policy. Logout and replacement check session CSRF.
pub const RouteAction = union(enum) {
    admit: Admission,
    login: []const u8,
    logout: []const u8,
    replace: PrivilegeChange,
};

const RouteCompletion = union(enum) { admit: Admitted, issue: sessions.Issued, clear: []const u8 };
const Admitted = struct { continuation: Admission, session: sessions.Session };
const PreparedRoute = struct { action: Action, completion: RouteCompletion };
const RouteError = sessions.Error || error{InvalidCsrf};

/// One HTTP-to-SQL continuation slot, allocated by the application at startup.
/// One slot is occupied until the SQL callback finishes, including on disconnect.
/// A worker can choose an idle slot from a fixed array for concurrent requests.
pub const RouteOperation = struct {
    operation: Operation = .{},
    plaintext: sessions.OpenStorage = .{},
    cookie_buffer: sessions.CookieBuffer = undefined,
    response: AsyncResponse = undefined,
    worker: *sessions.Worker = undefined,
    completion: RouteCompletion = undefined,
    busy: bool = false,

    /// Admits a protected continuation or commits a cookie mutation before
    /// responding with 204 and Set-Cookie. Failures complete with 401, 403 or 503.
    /// Request and action slices are used only during this call. An admission
    /// callback's context stays live through completion.
    pub fn submit(self: *RouteOperation, store: Store, handle: sessions.Handle, response: AsyncResponse, action: RouteAction) void {
        if (!response.is_pending()) return;
        if (self.busy) return reply(response, "503 Service Unavailable", private_headers);

        const prepared = self.prepare(handle, action) catch |err| {
            self.clear();
            return reply(response, route_status(err), private_headers);
        };
        self.busy = true;
        self.response = response;
        self.worker = handle.worker;
        self.completion = prepared.completion;
        store.submit(&self.operation, prepared.action, self, complete) catch {
            self.clear();
            reply(response, "503 Service Unavailable", private_headers);
        };
    }

    fn prepare(self: *RouteOperation, handle: sessions.Handle, action: RouteAction) RouteError!PreparedRoute {
        if (action == .login) return self.prepare_login(handle, action.login);

        const session = try handle.open(&self.plaintext);
        const now_s = try handle.worker.check_expiry(session.identity);
        const lookup: Lookup = .{ .id = session.identity.id, .now_s = now_s };
        if (action == .admit) return .{
            .action = .{ .admit = lookup },
            .completion = .{ .admit = .{ .continuation = action.admit, .session = session } },
        };
        if (action == .logout) {
            if (!session.verify_csrf(action.logout)) return error.InvalidCsrf;
            return .{
                .action = .{ .revoke = lookup },
                .completion = .{ .clear = try handle.logout(&self.cookie_buffer) },
            };
        }
        if (!session.verify_csrf(action.replace.csrf_token)) return error.InvalidCsrf;
        const issued = try handle.rotate(session, action.replace.payload, &self.cookie_buffer);
        return .{
            .action = .{ .replace = .{ .old = lookup, .new = identity_record(issued.identity) } },
            .completion = .{ .issue = issued },
        };
    }

    fn prepare_login(self: *RouteOperation, handle: sessions.Handle, payload: []const u8) RouteError!PreparedRoute {
        const previous = handle.open(&self.plaintext) catch |err| switch (err) {
            error.MissingCookie, error.Expired, error.InvalidCookie => null,
            else => return err,
        };
        const issued = try handle.login(payload, &self.cookie_buffer);
        const stored = identity_record(issued.identity);
        const action: Action = if (previous) |session| .{ .reauthenticate = .{
            .previous_id = session.identity.id,
            .new = stored,
        } } else .{ .insert = stored };
        return .{ .action = action, .completion = .{ .issue = issued } };
    }

    fn complete(context: *anyopaque, outcome: Outcome) void {
        const self: *RouteOperation = @ptrCast(@alignCast(context));
        defer self.clear();
        const response = self.response;
        if (!response.is_pending()) return;
        switch (outcome) {
            .denied => return reply(response, "401 Unauthorized", private_headers),
            .unavailable => return reply(response, "503 Service Unavailable", private_headers),
            .applied => {},
        }
        switch (self.completion) {
            .admit => |admitted| {
                _ = self.worker.check_expiry(admitted.session.identity) catch |err| {
                    return reply(response, route_status(err), private_headers);
                };
                admitted.continuation.callback(admitted.continuation.context, admitted.session, response);
            },
            .issue => |issued| {
                _ = self.worker.check_expiry(issued.identity) catch |err| {
                    return reply(response, route_status(err), private_headers);
                };
                reply_cookie(response, issued.set_cookie);
            },
            .clear => |cookie| reply_cookie(response, cookie),
        }
    }

    fn clear(self: *RouteOperation) void {
        self.plaintext.clear();
        std.crypto.secureZero(u8, &self.cookie_buffer);
        self.busy = false;
    }
};

fn identity_record(identity: sessions.Identity) Record {
    return .{ .id = identity.id, .expires_at_s = identity.expires_at };
}

fn route_status(err: RouteError) []const u8 {
    return switch (err) {
        error.MissingCookie, error.InvalidCookie, error.Expired => "401 Unauthorized",
        error.InvalidCsrf => "403 Forbidden",
        else => "503 Service Unavailable",
    };
}

fn reply_cookie(response: AsyncResponse, cookie: []const u8) void {
    var buffer: [@sizeOf(sessions.CookieBuffer) + private_headers.len + "Set-Cookie: \r\n".len]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    const headers = std.fmt.bufPrint(&buffer, private_headers ++ "Set-Cookie: {s}\r\n", .{cookie}) catch {
        return reply(response, "503 Service Unavailable", private_headers);
    };
    reply(response, "204 No Content", headers);
}

fn reply(response: AsyncResponse, status: []const u8, headers: []const u8) void {
    response.complete_with_headers(status, headers, "") catch |err| log.debug("complete session route: {s}", .{@errorName(err)});
}

fn bind(action: Action, params: *[4]sql.Param) Error![]const sql.Param {
    switch (action) {
        .admit, .revoke => |lookup| {
            params[0] = .{ .value = .{ .uuid = .{ .bytes = lookup.id } } };
            params[1] = .{ .value = .{ .int8 = lookup.now_s } };
            return params[0..2];
        },
        .insert => |record| {
            params[0] = .{ .value = .{ .uuid = .{ .bytes = record.id } } };
            params[1] = .{ .value = .{ .int8 = record.expires_at_s } };
            return params[0..2];
        },
        .replace => |replacement| {
            if (std.mem.eql(u8, &replacement.old.id, &replacement.new.id) or
                replacement.new.expires_at_s <= replacement.old.now_s) return error.InvalidReplacement;
            params.* = .{
                .{ .value = .{ .uuid = .{ .bytes = replacement.old.id } } },
                .{ .value = .{ .int8 = replacement.old.now_s } },
                .{ .value = .{ .uuid = .{ .bytes = replacement.new.id } } },
                .{ .value = .{ .int8 = replacement.new.expires_at_s } },
            };
            return params;
        },
        .reauthenticate => |login| {
            if (std.mem.eql(u8, &login.previous_id, &login.new.id)) return error.InvalidReplacement;
            params[0] = .{ .value = .{ .uuid = .{ .bytes = login.previous_id } } };
            params[1] = .{ .value = .{ .uuid = .{ .bytes = login.new.id } } };
            params[2] = .{ .value = .{ .int8 = login.new.expires_at_s } };
            return params[0..3];
        },
    }
}

fn statement(action: Action) []const u8 {
    return switch (action) {
        .admit => "SELECT 1 FROM public.uwz_sessions WHERE session_id = $1 AND expires_at_s > $2",
        .insert => "INSERT INTO public.uwz_sessions (session_id, expires_at_s) VALUES ($1, $2) ON CONFLICT (session_id) DO NOTHING RETURNING 1",
        .revoke => "DELETE FROM public.uwz_sessions WHERE session_id = $1 AND expires_at_s > $2 RETURNING 1",
        // Updating the primary key under the old identity's predicate lets
        // concurrent revocation or rotation succeed only once.
        .replace => "UPDATE public.uwz_sessions SET session_id = $3, expires_at_s = $4 WHERE session_id = $1 AND expires_at_s > $2 RETURNING 1",
        // Independent credentials allow login after revocation. The insert
        // must roll back the disjoint retirement if the fresh identity collides.
        .reauthenticate => "WITH retired AS (DELETE FROM public.uwz_sessions WHERE session_id = $1) " ++
            "INSERT INTO public.uwz_sessions (session_id, expires_at_s) VALUES ($2, $3) RETURNING 1",
    };
}

fn classify(outcome: sql.QueryOutcome) Outcome {
    const result = switch (outcome) {
        .success => |result| result,
        .failure => return .unavailable,
    };
    // The final idle ReadyForQuery confirms the implicit transaction ended.
    if (result.transaction_status != 'I') return .unavailable;
    var rows = result.rows;
    if (rows.columns.len != 1 or rows.columns[0].oid != 23) return .unavailable;
    const row = (rows.next() catch return .unavailable) orelse return .denied;
    if ((row.get(i32, 0) catch return .unavailable) != 1) return .unavailable;
    if ((rows.next() catch return .unavailable) != null) return .unavailable;
    return .applied;
}
