# MCP tools over Streamable HTTP

Enable `-Dmcp=true` on a native build or pass `.mcp = true` to
`b.dependency`. The Zig API is `uz.mcp`. This contract covers the session
profiles [2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)
and [2025-06-18](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports).
The default is 2025-11-25. Version 3.0.0 supports tools only.
[ADR 0029](adr/0029-mcp-tools.md) records the boundary.

## Expose one route

Register a route, attach its immutable declaration once with `app.describe`,
then call `app.mcp` after describing all tools. The same handler serves
`GET /hello` and the `say_hello` tool. Register authentication on the HTTP
route as well as on the MCP endpoint. Both checks below share one policy.

```zig
const std = @import("std");
const uz = @import("uWebZockets");

fn authenticate(ctx: ?*anyopaque, req: *const uz.Request) ?uz.mcp.security.Identity {
    const auth: *const uz.middleware.Auth = @ptrCast(@alignCast(ctx orelse return null));
    if (!auth.accepts(req)) return null;
    return .{ .principal = "demo-reader", .scheme = .bearer };
}

fn hello(_: *uz.Request, res: *uz.Response) void {
    res.end_with_headers_best_effort("200 OK", "Content-Type: text/plain\r\n", "Hello");
}

pub fn main(init: std.process.Init) !void {
    const port = try std.fmt.parseInt(u16, init.environ_map.get("UWZ_HTTP_PORT") orelse "3000", 10);
    const secret = init.environ_map.get("UWZ_MCP_TOKEN") orelse return error.MissingToken;
    if (secret.len != 64) return error.InvalidToken;
    for (secret) |c| if (!std.ascii.isHex(c)) return error.InvalidToken;
    var auth = uz.middleware.auth(.{ .bearer = &.{.{ .token = secret[0..64] }} });
    var server: uz.mcp.Server = .{ .config = .{
        .auth = .{ .context = &auth, .authenticate = authenticate },
        .allowlist = &.{"say_hello"},
    } };
    var app = try uz.App(8).init_configured(init.io, init.gpa, .{
        .max_connections = 8,
        .max_sse_sessions = 4,
        .sse_pending_bytes = 32 * 1024,
    });
    defer app.deinit();
    _ = try app.use(&auth, uz.middleware.Auth.handler);
    _ = try app.get("/hello", hello);
    _ = try app.describe(.get, "/hello", &.{
        .operation_id = "say_hello",
        .summary = "Greet the reader",
        .mcp = .{},
    });
    _ = try app.mcp(&server);
    try app.listen("127.0.0.1", port);
    try app.catch_shutdown_signals();
    try app.run();
}
```

Use a fresh, random 32-byte value encoded as 64 hexadecimal characters for
`UWZ_MCP_TOKEN`. Keep the server, policy, callbacks, and all referenced
strings and schema declarations alive at stable addresses until after
`app.deinit()`. Create one server per worker. Mounting reserves three HTTP
routes and one worker service. New routes added later stay outside that
server's catalog.

## What clients see

The endpoint defaults to `/mcp`. Set `Config.path` to another literal path
before mounting. The application must protect the original HTTP routes
independently. A direct HTTP request has `req.mcp == null`. A tool call
uses a synthetic request, runs the same middleware and invokes the matched
handler in process. It uses the declared method and path, forwards caller
credentials and policy headers, and replaces representation headers with
the JSON body length and type. It strips MCP session headers. Arguments
cannot choose another handler, method, URL or set of headers.

In OpenAPI, path captures are parameters. GET, HEAD and DELETE declarations
do not require duplicate JSON bodies. POST, PUT, PATCH and QUERY can
describe JSON bodies. A pinned JSON-RPC procedure keeps its input and
output schemas in the tool catalog because the HTTP payload wraps them
in a protocol envelope.

1. Send one JSON-RPC 2.0 object per POST with `Content-Type: application/json`
   and `Accept: application/json, text/event-stream`. Include credentials
   on every request. Missing representations produce `406`. The server
   rejects batches, encoded bodies and unsupported protocol versions.
2. Send `initialize` with `protocolVersion`, `clientInfo` and `capabilities`.
   Keep the returned `Mcp-Session-Id` private. Send it and the negotiated
   `MCP-Protocol-Version` on subsequent requests. A supplied version must
   agree with the session. Send `notifications/initialized` before using
   tools. Accepted notifications receive `202` with no body.
3. Use `ping`, `tools/list` and `tools/call`. Discovery returns one page
   without a cursor. A second concurrent invocation in one session returns
   a busy error. Synchronous results normally use JSON. Deferred handlers
   and calls with `params._meta.progressToken` use an SSE response to the POST.
4. A separate GET with `Accept: text/event-stream` can subscribe to
   `notifications/tools/list_changed` when `capabilities.tools.listChanged`
   is true. Invoke `server.notify_tools_changed()` on the owning worker after
   changing visibility. The catalog itself stays fixed. One subscriber is
   allowed per session. The server rejects `Last-Event-ID` and keeps no replay
   history. A disconnected or slow subscriber can reconnect and list again.
5. Send `notifications/cancelled` with the pending `requestId` to abort a
   tool. The pending POST receives error `-32800` when writable. DELETE
   terminates the session and returns `204`. Expired, retired and differently
   owned sessions return `404`. Reinitialize to obtain a new session.

## Declare the public contract

`app.describe` takes the exact registered method and template, including
parameter names. An OpenAPI description alone leaves a route private to
MCP. Set `.mcp = .{}` to opt in. Internal, deprecated and disabled tools
stay out of discovery and invocation. An optional `.mcp.filter` runs at
startup. `Config.visible` can narrow access per request.

| Declaration | Rules |
| --- | --- |
| Tool name | `.mcp.name` wins, then `.operation_id`, then joined path segments. `/planet/:id` becomes `planet_id` and `/` becomes `root`. Names are unique, case-sensitive and limited to 128 ASCII letters, digits, dots, hyphens or underscores. |
| Public text | Title defaults to `summary`. Description defaults to `description`, then `summary`. Override either in `.mcp`. Titles are at most 128 bytes, descriptions 1,024, tags eight entries of 64 bytes each. |
| Icons | At most four public HTTPS asset URLs of 512 bytes each, with PNG, JPEG or WebP MIME types. No query, credentials or fragment. The server never downloads an icon. |
| Annotations | GET, HEAD and QUERY default to read-only. PUT and DELETE default to idempotent. Override `read_only_hint`, `destructive_hint`, `idempotent_hint` and `open_world_hint` under `.mcp.annotations`. Hints cannot grant permission. |
| Procedures | Set `.mcp.procedure` on a registered JSON-RPC POST route. The server pins the method. Objects supply named parameters, arrays supply positional parameters and scalars retain the named `input` wrapper. |

Use `uz.mcp.schema.Schema` for `input_schema` and `output_schema`. Objects
are closed, fields are required unless marked optional, arrays declare
one element type, and strings support Unicode scalar length bounds. Numeric
bounds are inclusive on signed 64-bit integers or finite numbers. Booleans
are supported. Declarations allow eight levels, 64 nodes, 16 fields per
object and 64 bytes per key. Unknown fields, duplicate keys, missing required
values and invalid types fail validation before the handler runs.

An omitted input schema accepts an empty object. A non-object declaration
advertises a required `input` property. For ordinary HTTP handlers the
body is the unwrapped JSON value. Declare each `:name` or terminal `*name`
capture as a required string, integer or number in the top-level object.
Values must fit a single unreserved path segment. Empty strings, dot
segments, slashes and percent escapes are rejected. Equivalent integer
spellings such as `3e0` and `3.0` produce the same capture as `3`.

Declare an object output schema only when every successful result is a
matching JSON object. The server checks that contract before sending the
result. Omit it for text, binary, empty or variably shaped responses.

| Handler result | Tool representation |
| --- | --- |
| Empty successful response | Empty content list |
| Text | Text content and `{"text":...}` as `structuredContent` |
| JSON | JSON text plus the object as `structuredContent`. Other JSON values use `{"value":...}`. |
| Image or audio | An `image` or `audio` content block with `mimeType` and base64 `data` |
| `application/octet-stream` | An embedded `resource` with `mimeType`, the local URI `urn:mcp:tool-result` and a base64 `blob` |
| Known rejection | `isError: true` with a bounded public reason. A declared success schema suppresses unrelated error fields in `structuredContent`. |
| Unexpected or invalid output | Generic internal error without response headers, diagnostics or the failed payload |

Use synchronous, contextual or deferred handlers. The raw streaming request
interface is excluded. For chunked responses the sink counts successful
bytes as progress and assembles one bounded final result. A tool may call
`req.mcp.?.progress.?.report(value, total)` after checking both optionals.
Progress must increase and the total must remain consistent. Without a
token the server sends no progress. Incoming progress notifications do
not generate tool output.

## Authorization and trust

- Require TLS outside local development. `Config.auth.authenticate` runs for
  every method, including initialization, subscription and deletion. With no
  callback the server returns `401`. Verify credentials in the application
  and return a stable, public principal of 1–64 ASCII letters, digits or
  `._:@-`. Never return bearer tokens, session identifiers or customer
  secrets as labels. A principal must distinguish callers across all enabled
  authentication schemes.
- A bearer identity requires a valid Authorization header. For `.cookie`,
  require a verified session and provide `auth.verify_csrf` to validate
  `X-CSRF-Token` against the same login on every request. For `.mtls`,
  authenticate the peer through a trusted TLS integration. The callback
  owns certificate validation and identity mapping. Never trust a
  client-supplied identity header.
- Configure up to 32 exact HTTP(S) origins with `auth.allowed_origins`.
  A present Origin must match. Null origins and browser fetch metadata
  without an origin are rejected. A server-side client sending only
  `Sec-Fetch-Mode: cors` without an origin needs an explicit bearer identity
  and no cookies. Configure CORS preflight and response headers separately
  if the application serves browsers.
- `auth.unauthenticated_loopback_development = true` is an explicit local
  exception. It logs a startup warning and refuses a worker with non-loopback
  listeners. Do not expose such a listener through a proxy or tunnel.
- Use `allowlist` to narrow the catalog. An empty list grants no tools.
  `visible` applies to both listing and invocation. Hidden tools return
  the same response as unknown names. Every non-read-only HTTP method
  requires `confirm`, even with a read-only hint. A read-only tool can
  opt into confirmation with `destructive_hint = true`. Without that
  callback destructive tools remain hidden.
- Validate a one-use approval bound to the authenticated principal, exact
  tool and validated arguments. Require approval independently on the HTTP
  route. A model-supplied boolean or annotation cannot prove human consent.
  Authorization, confirmation and rate control are independent checks.
- Treat descriptions, schemas, icons and successful results as public data.
  Metadata validation rejects common credential patterns and inline URLs.
  It cannot recognize every sensitive value. Only return fields suitable
  for the caller. Tool output may contain untrusted instructions. Require
  independent policy checks before acting on it. If a handler retrieves a
  resource, restrict destinations, redirects, MIME types and byte counts
  at the fetch boundary. The MCP runtime initiates no outbound requests.

## Bounds and lifetime

| Resource | Default and limit |
| --- | --- |
| Per worker | 16 tools, 16 sessions, 16 principal rate windows. No eviction of live sessions or active rate windows. |
| Per session | One invocation and one GET subscription. The ID contains 16 random bytes encoded as 32 hex digits. The default absolute TTL is 30 minutes. |
| Deadline | Earlier of the configured invocation timeout (30 seconds) and session expiry. Both `ttl_ms` and `timeout_ms` must be positive. |
| Rate window | 60 seconds. 120 requests per principal, 60 per session, 30 attempts per tool across the worker, at most five for a destructive tool. Exhaustion returns `429`. |
| Headers and body | 16 KiB each. Authorization and Cookie are each limited to 4,096 bytes, Origin to 512 and the CSRF token to 256. |
| Tool data | 8 KiB of arguments by default, configurable up to the request limit. At most 8 KiB of raw result. IDs and progress tokens are strings or integers of up to 128 encoded bytes. |
| Response and SSE event | 32 KiB each, configurable down to 512 bytes. JSON escaping, duplicate text and structured data, base64 and SSE framing all consume space. Discovery must fit one response. |

Set wire budgets under `Config.limits` and rates under `Config.rates`.
The router's header, body and output limits still apply. Enable SSE on
HTTP/1.1 or HTTP/2 by provisioning `max_sse_sessions` and at least 516
pending bytes per slot for a 512-byte record and its length. The HTTP/1.1
write queue must also fit the encoded record with transport overhead.
Size the pool for simultaneous GET and POST streams. If unsupported,
GET returns `405` and calls requiring SSE return `503`. A full pool
refuses new streams. A full subscriber queue disconnects the slow reader.
HTTP/3 supports synchronous JSON exchanges only.

Keep a client's requests on the same worker, including requests over
different connections. Session handles are worker-local and generation
checked. An MCP session ID supplies continuity, never authentication or
CSRF protection. The timing wheel expires sessions, handles deferred
sleeps and checks for disconnected calls. Shutdown stops admission,
cancels pending work, attempts a final SSE event, closes subscriptions
and clears session state.

`req.mcp` borrows the authenticated principal, private session ID,
request ID, public tool name, worker-local deadline, abort signal and
optional progress and trace handles. Finish on the owning worker.
Do not block the loop or keep request views after handler return for a
synchronous call, or after completion or cancellation for a deferred call.
A deadline cannot interrupt synchronous code. A deferred token retains a
private copy of its request bytes until retirement. Use the abort signal
to stop outstanding work. Expired tokens cannot complete a later call.

On x86-64 Linux with default settings, `@sizeOf(uz.mcp.Server)` is 625,368
bytes of caller-owned storage. Enabling MCP adds 76,288 bytes to the
default 1,024-connection application slab for metadata and context pointers.
This excludes any SSE pool you select. Disabled builds reserve neither.
Use `ServerConfig.slab_bytes()` and `@sizeOf` for your target and flags.
The server uses fixed buffers for parsing, validation and encoding.
Application handlers and telemetry sinks own their allocation policies.

## Audit and verification

`Config.audit` receives the registered tool name, public principal,
outcome, duration in milliseconds and worker-assigned request number.
For unexpected handler or encoding failures, `Audit.failure` reports a
fixed `mcp.Failure` category such as `HandlerStatus`, `InvalidOutput`
or `ResponseTooLarge`. The client receives a generic error. The default
logger uses the same fields. Correlate with `req.mcp.?.audit_id`.
Arguments, results, credentials, session IDs and client-selected request
IDs stay out of the audit, metrics and tool spans. Extend logging only
with an explicit allowlist. HTTP request logging needs its own policy.

Metrics expose `uwz_mcp_events_total` with fixed event labels for session
open and close, calls, failures, cancellations, drops and rate limits.
Tracing adds `mcp.tools.call` beneath the HTTP span with the public
`mcp.tool.name`. The child records execution. The HTTP parent and drop
counter account for subsequent transport failure. Session creation,
termination, throttling and dropped output produce `mcp.session.open`,
`mcp.session.close`, `mcp.rate_limit` and `mcp.drop`. They use the
active trace when available. Background work such as expiry can start
a new trace. Tracing also works with metrics disabled.

```sh
zig build mcp-example mcp-allocations -Dmcp=true
python3 -B scripts/check_mcp.py
zig build test-unit -Dmcp=true -Dtrace=true -Dtest-filter='MCP '
sh scripts/check_mcp_feature_gates.sh
```

The [example](../examples/mcp_server.zig) uses independent random
64-digit hexadecimal `UWZ_MCP_TOKEN` and `UWZ_MCP_CONFIRM` values.
Run `zig build mcp_server -Dmcp=true` with both in the environment.
It listens on `127.0.0.1:3000` unless `UWZ_HTTP_PORT` changes the port.
The checker starts its own processes with disposable credentials. It calls
`planet_lookup` with `{"id":3}` for Earth, streams progress from `wait`
and checks `erase` with and without the separate `X-MCP-Confirm` header.
The demo approval is reusable and applies only to an in-memory catalog.
Keep it out of general clients and replace it with operation-bound approval
in production.

The [observability example](../examples/observability.zig) adds
`item_lookup` when built with `-Dmcp=true -Dtrace=true` and launched
with `UWZ_MCP_TOKEN`. See [metrics](metrics.md), [tracing](tracing.md)
and the [module matrix](modules.md).

This release excludes resources, prompts, stdio, an outbound MCP client,
OAuth discovery, stateless protocol revisions, batch calls and C ABI
exposure. It requires no Node runtime or SDK in the Zig build.
