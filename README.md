<p align="center">
  <img src="assets/zoda-logo.png" alt="Zoda logo" width="256">
</p>

# Zoda

Zoda is a small Zig web toolkit inspired by
[Roda](https://github.com/jeremyevans/roda). You write routes as nested,
imperative code, and you extend a small core with plugins that you register
explicitly. It targets JSON APIs and server-rendered sites.

> **Status:** early development. The router, app dispatch, buffered
> responses, JSON plugin, embedded HTML templates, and a hardened HTTP/1.1 socket server are
> implemented and tested. HTTP/2 is an opt-in production listener on
> `x86_64-linux-gnu`: a bounded multi-connection TLS listener negotiates ALPN
> `h2` only, with no HTTP/1.1 fallback. The one-connection probe is a local
> h2c smoke test, not a production server. HTTP/2 is not part of the default
> build or stable API, and production support is gated on the real-client TLS
> integration suite. See [`http2_support.md`](http2_support.md) for the full
> contract. The roadmap is in [`zoda_plan.md`](zoda_plan.md).

## Requirements

- Zig **0.17.1** (exact pin) on `main`. Each Zoda release pins exactly one
  Zig version; pick the release that matches your compiler:

  | Zig version | Zoda release |
  | --- | --- |
  | 0.17.1 | [`v0.17.1`](https://github.com/kamalogudah/zoda/tree/v0.17.1) and `main` |
  | 0.16.0 | [`v0.16.0`](https://github.com/kamalogudah/zoda/tree/v0.16.0) |

  Other Zig versions are not supported.
- Primary platform: `x86_64-linux-gnu`. Other targets are best-effort.
- Native TLS builds the pinned OpenSSL 3.5.10 source and requires Perl, `make`,
  and a C compiler on the build host. No system OpenSSL development package is
  used.

[`PLATFORM.md`](PLATFORM.md) covers installation, the allocator and threading
contracts, and validation evidence.
[`SUPPORTED_API.md`](SUPPORTED_API.md) is the concise public support contract,
including defaults, unsupported capabilities, ownership, measured results,
and the compiler-checked [ADR §5 example](examples/contract.zig).

## Building and testing

The [Roda-to-Zig design talk](DESIGN_TALK.md) walks through the verified
route, plugin, ownership, middleware, and wrapper behavior with the compiling
example and measured results.

```sh
zig build                                        # library + demo executable
zig build openssl                                # build pinned OpenSSL provider
zig build test                                   # unit and acceptance tests
zig build test-examples                          # compiling ADR §5 API example
zig build test-hardening -Doptimize=ReleaseSafe  # adversarial HTTP/1.1 tests over real sockets
zig build test-http2 -Dhttp2=true                # opt-in nghttp2 adapter + real-TLS runtime tests
zig build build-http2-probe -Dhttp2=true         # local one-connection h2c smoke-test probe
zig build build-http2-server -Dhttp2=true        # bounded multi-connection h2 TLS listener
zig build http2-server -Dhttp2=true -- cert.pem key.pem 18443 # run the production listener
zig build test-load -Doptimize=ReleaseSafe       # 60-second load and overload measurement
zig fmt --check build.zig src examples           # formatting gate used by CI
./zig-out/bin/zoda                               # run the demo
```

The demo dispatches a few requests in memory and prints the outcomes:

```text
get / -> 200 text/plain
get /users/42 -> 200 application/json
get /page -> 200 text/html; charset=utf-8
get /users -> 404 text/plain
get /users/42/extra -> 404 text/plain
get /users/42/ -> 404 text/plain
post /users/42 -> 404 text/plain
```

### CI supply-chain policy

Workflows in `.github/workflows/` pin every action to a full commit SHA with a
`# vX.Y.Z` comment, and declare `permissions: contents: read` (no job needs
write access or secrets). `.github/dependabot.yml` opens weekly update PRs for
the pins; review the upstream diff before merging. To bump manually, resolve
the new tag with `gh api repos/<owner>/<repo>/tags` and replace both the SHA
and the version comment.

## HTTP/2

HTTP/2 is an opt-in, production-supported listener on the primary
`x86_64-linux-gnu` target. It uses nghttp2 commit
`5c7df8fa815ac1004d9ecb9d1f7595c4d37f46e1` (1.68.1, MIT license), fetched
lazily only with `-Dhttp2=true`. The normal build does not fetch or link it.
The opt-in build compiles the pinned nghttp2 and OpenSSL sources and requires
Zig `0.17.1`, a C compiler, `make`, and Perl.

The production entrypoint is `http2_transport.serveTls` in the separate
`zoda-http2` module. It serves a caller-owned listener, validates the
certificate chain and key before accepting, negotiates ALPN `h2` only, and has
no HTTP/1.1 fallback or shared-port ALPN routing. Requests and responses are
buffered; `Response.BodyStream` returns `501`. See
[`http2_support.md`](http2_support.md) for the API, defaults, request/response
conversion, limits, deadlines, shutdown, TLS topology, and unsupported
features.

Run the production example:

```sh
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout key.pem -out cert.pem -days 1 \
  -subj /CN=localhost -addext subjectAltName=DNS:localhost

zig build http2-server -Dhttp2=true -- cert.pem key.pem 18443
curl --http2 --cacert cert.pem https://localhost:18443/
h2load -n 128 -c 8 -m 16 https://localhost:18443/
```

The one-connection probe is only a local smoke test (h2c by default, with an
optional one-connection TLS mode) and is never a production deployment:

```sh
zig build http2-probe -Dhttp2=true -- 18972
curl --http2-prior-knowledge http://127.0.0.1:18972/
```

Production support is gated on the real-runtime integration suite passing for
the merge commit:

```sh
zig build test-http2 -Dhttp2=true --summary all
zig build build-http2-probe build-http2-server -Dhttp2=true --summary all
python3 tests/http2_real_client.py ./zig-out/bin/zoda-http2-server ./zig-out/bin/zoda-http2-probe
zig build build-http2-probe build-http2-server -Dhttp2=true -Doptimize=ReleaseSafe --summary all
python3 tests/http2_real_client.py ./zig-out/bin/zoda-http2-server ./zig-out/bin/zoda-http2-probe
```

CI runs these in `.github/workflows/ci.yml`. The exact commands and the current
advisory review are recorded in
[`http2_support.md` §8](http2_support.md#8-verification-evidence).

## Development loop

```sh
zig build watch                 # serves the demo on http://127.0.0.1:8080
zig build watch -- serve 9000   # arguments after -- go to the demo
```

The watcher checks `src/`, `build.zig`, and `build.zig.zon` for changes
several times a second, then runs `zig build`.
Embedded template edits under `src/` follow the same rebuild loop.
If an embedded template file is missing, Zig reports the build error and the
watcher keeps serving the last working page. Restoring the file starts a new
build and serves the updated page.

- **Build fails:** it prints the compiler diagnostics and keeps the last
  working server running.
- **Build succeeds:** it stops the old server (SIGTERM, then SIGKILL after
  5 s) and starts the new one.

The demo server adds an `X-Response-Time-Ms` header to each response
(see [Response timing](#response-timing)). Press Ctrl-C to stop both. Edit-to-response time measured 1.4–1.9 s on a
4-core laptop (`zig build test-devloop` repeats the measurement on your
machine and checks failed-build recovery). The watcher supports Linux only. You can also run the demo server
directly with `./zig-out/bin/zoda serve [port] [docroot]`; with a
`docroot`, it also serves [static files](#static-files) from that directory.

## MCP server

Zoda includes a read-only MCP server implemented with
[`mcp.zig`](https://muhammad-fiaz.github.io/mcp.zig/guide/getting-started.html).
It exposes a project overview tool and the `zoda://overview` resource. Build
and run it from a Zoda checkout:

```sh
zig build mcp
```

To connect an MCP client, use the built executable as a stdio server:

```json
{
  "mcpServers": {
    "zoda": {
      "command": "/absolute/path/to/zoda/zig-out/bin/zoda-mcp"
    }
  }
}
```

## Using Zoda in your project

Add the dependency, pinned to the release tag that matches your Zig version
(see [Requirements](#requirements)):

```sh
# Zig 0.17.1
zig fetch --save git+https://github.com/kamalogudah/zoda#v0.17.1

# Zig 0.16.0
zig fetch --save git+https://github.com/kamalogudah/zoda#v0.16.0
```

Then import the module in `build.zig`:

```zig
const zoda = b.dependency("zoda", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zoda", zoda.module("zoda"));
```

New to Zoda? [Getting started with Zoda](Getting_started_with_zoda.md) walks
through a notes app step by step: a plain JSON and HTML server, then a React
front end through Inertia, then sessions, CSRF, flash messages, and other
plugins working together.

## Usage

### Todo example

Run the interactive, in-memory todo app from this repository:

```sh
zig build run-todo
```

Open <http://localhost:8080> to add, complete, and delete todos. The example
source is in [`examples/todo.zig`](examples/todo.zig) and
[`examples/todo.html`](examples/todo.html). Its API tests run with
`zig build test-examples`.

The same todo app is also built with Inertia.js and your choice of React,
Svelte, or Vue in [`examples/inertia`](examples/inertia/README.md):

```sh
(cd examples/inertia/react && npm install && npm run build)
zig build run-inertia -- react
```

### A complete server

```zig
const std = @import("std");
const zoda = @import("zoda");

const router = zoda.router;
const response = zoda.response;

const User = struct { id: []const u8, name: []const u8 };

// Plugins are a struct of plugin instances. The app owns them.
const Plugins = struct { json: zoda.Json = .{} };
const App = zoda.app.App(Plugins);

fn route(ctx: *App.Context, req: *router.Request, res: *response.Response) !void {
    // GET /
    if (req.isRoot() and req.isGet()) return res.text(200, "hello from zoda");

    // GET /users/:id
    if (req.onLiteral("users")) {
        if (req.onSegment()) |id| {
            if (req.isRoot() and req.isGet()) {
                return ctx.plugins.json.render(res, User, .{ .id = id, .name = "unknown" });
            }
        }
        return; // the branch matched, so stop here; dispatch returns 404
    }

    // GET /search?q=...
    if (req.isLiteral("search") and req.isGet()) {
        const q = (try req.getOne("q")) orelse "";
        return res.text(200, q);
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // `serve` uses the allocator from concurrent connection tasks,
    // so it must be thread-safe.
    const gpa = std.heap.smp_allocator;

    const app: App = .{
        .response_allocator = gpa,
        .config = .{ .name = "example" },
        .plugins = .{},
        .route_fn = route,
    };

    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(8080) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    try zoda.server.serve(App, gpa, io, &listener, &app, .{});
}
```

```console
$ curl localhost:8080/
hello from zoda
$ curl localhost:8080/users/42
{"id":"42","name":"unknown"}
$ curl -i localhost:8080/users
HTTP/1.1 404 Not Found
$ curl 'localhost:8080/search?q=zig+lang'
zig lang
```

### Embedded HTML templates

Use `@embedFile` to include a template at build time. Field names refer to
fields of a Zig struct. Ordinary `{{field}}` interpolation escapes `&`, `<`,
`>`, double quotes, and apostrophes as HTML text. Rendering uses the response
allocator and respects its body size limit.

```zig
if (req.isLiteral("page") and req.isGet()) {
    const name = (try req.getOne("name")) orelse "world";
    return zoda.template.render(res, 200, @embedFile("page.html"), .{ .name = name });
}
```

For reviewed markup, `{{{field}}}` accepts only
`zoda.template.TrustedHtml.fromTrusted(html)`. Passing an ordinary string to
triple braces returns `error.UntrustedRawHtml`. Use this explicit API only for
static or sanitized HTML.

Interpolation is limited to HTML text nodes. Placeholders in tags and
attributes (including URLs), comments, `<script>`, or `<style>` are rejected.
Missing fields return `error.MissingField`; malformed placeholders or HTML tags
return `error.InvalidTemplate`.

For runtime-loaded templates, call `zoda.template.Template.load(allocator,
root_dir, "views/page.html", zoda.template.default_max_source_bytes)`. The
loader opens the file beneath the supplied directory using the same Linux
`openat2` confinement as static files (no symlinks or path escapes), enforces
the byte limit, and validates interpolation contexts before returning. The
result is either `.template` or `.parse_error` (kind plus byte offset). Render
with `tmpl.render(res, 200, data)` and release the owned parsed template with
`deinit()`. Load templates once at startup in production. Runtime
loading requires the platform's confined-file support; it fails closed when
that support is unavailable.

The demo serves [`src/page.html`](src/page.html) at `/page?name=...`. The
development watcher rebuilds when that file changes.

### Routing

Routing is ordinary Zig control flow over a single path cursor. Matchers
consume path segments, and they never allocate.
Cost depends on the number of sibling alternatives tried and the string
comparisons they make; there is no unconditional O(depth) bound.

| Matcher | Behavior |
|---|---|
| `req.onLiteral("users")` | Consumes the next segment if it equals `"users"`. |
| `req.onSegment()` | Consumes and returns the next segment (`?[]const u8`). |
| `req.onInt(u64)` | Parses the next segment as a base-10 integer, then consumes it (`?u64`). |
| `req.isLiteral("echo")` | Matches when `"echo"` is the final remaining segment. |
| `req.isInt(u64)` | Parses and consumes an integer only when it is the final remaining segment (`?u64`). |
| `req.isRoot()` | True when no segments remain. |
| `req.isGet()` / `req.method == .post` | Method checks. `isGet()` matches only GET. |
| `req.isGetOrHead()` | Explicitly let this route match GET and HEAD; `req.method` remains `.head` for HEAD. |
| `req.get()` / `post()` / `put()` / `patch()` / `delete()` / `head()` / `options()` | Terminal verb matchers. On a method mismatch at the final segment they record the accepted verb in `req.allowed` for the opt-in `not_allowed` plugin. |
| `req.mark()` / `req.restore(saved)` | Saves and rewinds the cursor to try another alternative. `allowed` candidates are preserved. |

For a dynamic segment, bind the returned slice locally, as the `/users/:id`
route above does. It borrows request storage and is valid only while that
request is alive. Named capture lookup is deferred pending a demonstrated
routing need; see the [Phase 4 decision](zoda_plan.md#named-captures-decision-issue-30).
For numeric IDs, `if (req.onInt(u64)) |id| { ... }` yields a parsed value.
The integer type sets the range; malformed or overflowing values return `null`.
Both integer matchers leave the cursor unchanged on failure, so a later
alternative can still read the original segment. `onSegment()` continues to
return a borrowed slice when the original text is needed.
An additional route DSL is deferred; see the
[compiler-supported conveniences decision](zoda_plan.md#compiler-supported-conveniences-decision-issue-31).

Rules to follow:

- A failed matcher leaves the cursor unchanged.
- After a prefix matches, **`return`** at the end of that branch even if you
  wrote no response. Otherwise `GET /users` could fall through to a later
  root handler. To delegate a whole branch, use `return child(ctx, req, res)`.
- Try alternatives before you write a response or cause side effects.
  `restore` rewinds only the routing cursor.
- If the route leaves the response unhandled, dispatch returns
  `404 Not Found`. Automatic 405/`Allow` is opt-in: register
  `not_allowed: zoda.NotAllowed` and use the terminal verb matchers. Without
  it, recorded candidates change nothing. HEAD does not match GET routes
  unless they use `req.isGetOrHead()` or `req.head()` explicitly; handlers can
  inspect `req.method == .head` to avoid side effects. The transport sends no
  body for HEAD while retaining the GET representation's headers and length.
- `/users` and `/users/` are different routes. Path segments are
  percent-decoded once. Dot segments, `\`, decoded `/`, and NUL are rejected
  with 400.

Query strings, headers, and the body are available on the request. The
returned slices borrow request storage and must not outlive the request:

```zig
var tags = req.getAll("tag");             // every ?tag= value, in order
while (tags.next()) |tag| { _ = tag; }
const page = try req.getOne("page");      // ?[]const u8; error.DuplicateQueryValue if repeated
const ua = try req.getHeaderOne("user-agent"); // case-insensitive lookup
const body = req.body;                    // fully buffered body
```

### Chunked request trailers

Trailer fields are **never** part of `req.headers`; `getHeaderOne` and
`getAllHeaders` (and every plugin built on them: bearer tokens, CSRF, sessions,
host authorization) see only the initial request head. Trailers are kept in a
separate `req.trailers` slice of `zoda.request.Trailer` (a distinct type from
`Header`), read with `req.getTrailerOne(name)` / `req.getAllTrailers(name)`.

The transport accepts only an integrity-digest allowlist: `Content-Digest`,
`Repr-Digest`, `Digest`, `Content-MD5`, `X-Checksum-SHA256`, `X-Checksum-CRC32`.
Any other trailer name (framing, routing, `Host`, `Authorization`, `Cookie`,
`Origin`, CSRF tokens, `Content-Type`, `X-Forwarded-*`, custom identity
fields, and so on) is answered with `400` and the connection is closed. So are
repeated trailer names, malformed field syntax, and control bytes. Trailers are
bounded by `request_limits.max_trailers` (default 8, `431` when exceeded) and
`request_limits.trailer_bytes` (default 4 KiB, `431`), separate from the head
limits. Trailer values are unverified client input arriving after the body:
never use them for authentication, routing, or origin decisions.

**Reverse proxy requirements.** Run Zoda behind a proxy that (1) strips or
overwrites every identity header (`X-Forwarded-*`, `Forwarded`, `X-Real-IP`,
`X-Remote-User`, and any custom ones) on the *request head*, and (2) drops
chunked request trailers (or terminates the request and re-sends it without
them). Zoda does not trust forwarded headers, and a trailer-supplied identity
field is rejected rather than ignored, but a proxy that forwards trailers
verbatim can still hand the backend fields the proxy never inspected.
Test case for a deployment: send `POST` with `Transfer-Encoding: chunked`,
`0\r\nX-Forwarded-For: 1.2.3.4\r\n\r\n` through the proxy. Expect `400` from
the backend or the proxy; a `200` that reports the forwarded value is a bug.
The in-tree equivalent is the transport test "trailers stay out of headers and
only allowlisted fields reach the trailer API".

### Typed JSON requests

Register `zoda.JsonParser` separately from the JSON response plugin. It parses
the already buffered body into a caller-selected type, with a default 1 MiB
parser bound. The transport's request body bound applies first for socket
requests. This route is compiled in `examples/contract.zig`:

```zig
const JsonInput = struct { name: []const u8 };
const Plugins = struct { json_parser: zoda.JsonParser = .{} };
const App = zoda.app.App(Plugins);

fn route(ctx: *App.Context, req: *zoda.router.Request, res: *zoda.response.Response) !void {
    if (req.isLiteral("names") and req.method == .post) {
        var parsed = ctx.plugins.json_parser.parse(res.allocator, req, JsonInput) catch |err| switch (err) {
            error.BodyTooLarge => return res.text(413, "body too large"),
            error.OutOfMemory => return err,
            else => return res.text(400, "invalid JSON request"),
        };
        defer parsed.deinit();
        return res.text(201, parsed.value.name);
    }
}
```

`parse` accepts one `Content-Type: application/json` field, optionally with
`charset=utf-8` (case-insensitive). It reports missing, duplicate, and
unsupported content types separately; empty, oversized, and invalid bodies
also have distinct errors. JSON object fields must match the selected type;
unknown and duplicate fields fail. Pass an allocator explicitly and call
`parsed.deinit()` after using the value. Parsed strings are copied and can
outlive the request, but become invalid after `deinit()`.

### Responses

A `Response` owns copies of its body and headers, allocated from the app's
`response_allocator`. Responses are fully buffered (1 MiB body limit by
default). Streaming is not supported.

```zig
try res.text(201, "created");                       // text/plain
try res.replaceJson(200, User, user);               // application/json
try ctx.plugins.json.render(res, User, user);       // same, through the plugin
try res.setHeader("Cache-Control", "no-store");     // CR, LF, and NUL are rejected
try res.setHeaderFmt("X-Request-Id", "{d}", .{id});
```

For a local redirect, choose the status explicitly in a route:

```zig
if (req.isLiteral("old") and req.isGet()) {
    return res.redirectPath(.found, "/new"); // 302
}
if (req.isLiteral("submit") and req.method == .post) {
    return res.redirectPath(.see_other, "/receipt"); // 303
}
```

`redirectPath` accepts a path beginning with one `/`, including an optional
query or fragment. It rejects external and ambiguous destinations, header
injection bytes, malformed escapes, and an existing `Location` header. The
redirect has an empty body and respects response header limits. Choose `.found`
(302) or `.see_other` (303) when a client may follow with GET; choose
`.temporary_redirect` (307) or `.permanent_redirect` (308) to preserve the
request method and body. See `examples/contract.zig` for a compiling route.
HTTPS redirection is not provided until the server has a trusted request-scheme
contract; forwarded scheme headers are not trusted by default.

Repeated headers such as `Set-Cookie` are kept as separate fields. The
transport sets `Content-Length` and other framing headers itself. A 1xx, 204,
or 304 response is sent with no `Content-Length`, `Content-Type`, or body, as
RFC 9110 requires, and the connection stays open.

### Plugins

A plugin is a struct instance in your `Plugins` struct. If it declares a
`State` type and an `initRequest` hook, Zoda creates per-request state, which
the route can read through `ctx.state.<name>`:

```zig
const RequestId = struct {
    prefix: []const u8,

    pub const State = struct { id: []const u8 };

    pub fn initRequest(self: *const RequestId, req: *zoda.router.Request) !State {
        _ = req;
        return .{ .id = self.prefix };
    }

    pub fn deinitRequest(_: *const RequestId, _: *State) void {}
};

const Plugins = struct {
    json: zoda.Json = .{},
    request_id: RequestId = .{ .prefix = "req" },
};
```

- State is initialized in declaration order and cleaned up in reverse order,
  including after a partial initialization failure.
- `deinitRequest` cannot fail and must not write a response.
- Plugin instances are immutable during dispatch. Any shared mutable resource
  they reference must do its own synchronization.
- Call plugin methods through `ctx.plugins.<name>` so the registered instance
  stays explicit. See the [Phase 4 decision](zoda_plan.md#compiler-supported-conveniences-decision-issue-31).
- A plugin can also wrap composed routes with a `wrapRoute` hook (see
  [Route wrappers](#route-wrappers)) or ship a middleware entry (see
  [Middleware](#middleware)).

Built-in plugins:

| Plugin | Use it for |
| --- | --- |
| `zoda.Json` | Rendering typed values as JSON responses |
| `zoda.JsonParser` | Parsing bounded request JSON into a caller-selected type |
| `zoda.NotFound` | A configured text fallback for route misses |
| `zoda.NotAllowed` | Opt-in automatic 405 with a canonical `Allow` header |
| `zoda.BearerToken` | Parsing and validating `Authorization: Bearer` credentials |
| `zoda.Sessions` | Signed (not encrypted) client-side cookie sessions with explicit saves; keys must come from runtime secret config, see PLUGINS.md "Session keys" |
| `zoda.plugins.csrf` | Session-bound CSRF tokens |
| `zoda.Flash` | One-time messages carried in the session |
| `zoda.plugins.http_cache` | Explicit `Cache-Control`, `ETag`, `Vary`, and conditional GET |
| `zoda.RequestTrace` | Request IDs and one access record per request |
| `zoda.plugins.status_handler`, `zoda.plugins.error_handler` | Configured error pages and error recovery middleware |
| `zoda.plugins.security_policy` | Validated CSP, Permissions-Policy, and HTTPS-gated HSTS headers |
| `zoda.Inertia` | Inertia.js HTML/JSON pages, asset-version conflicts, and redirects ([example](PLUGINS.md#inertiajs)) |

**See [PLUGINS.md](PLUGINS.md) for detailed usage and examples of every
plugin.**

### Middleware

Middleware wraps the whole route, including the default 404. Each entry pairs a
configuration pointer with a function that receives a single-use `next`
continuation:

```zig
const ApiKey = struct { expected: []const u8 };

fn requireKey(
    raw: *const anyopaque,
    ctx: *App.Context,
    req: *zoda.router.Request,
    res: *zoda.response.Response,
    next: App.Next,
) anyerror!void {
    const cfg: *const ApiKey = @ptrCast(@alignCast(raw));
    const key = (try req.getHeaderOne("x-api-key")) orelse "";
    // Short circuit: return without calling `next`.
    if (!std.mem.eql(u8, key, cfg.expected)) return res.text(401, "unauthorized");

    try next.call(ctx, req, res);
    // Success post-processing runs only if `next.call` succeeded.
    try res.setHeader("X-Authenticated", "1");
}

const api_key: ApiKey = .{ .expected = "secret" }; // must outlive the app

var app = try App.init(gpa, .{
    .response_allocator = gpa,
    .plugins = .{},
    .route_fn = route,
    .middleware = &.{.{ .config = &api_key, .invoke = requireKey }},
});
defer app.deinit();
```

- Entries run in registration order and unwind in reverse. After the route,
  an unhandled response becomes 404 before middleware unwinds, so every entry
  sees the 404. A short circuit that writes nothing skips the route, so outer
  entries see an unhandled response; `dispatch` applies the 404 after the
  chain returns.
- `App.init` copies the entry list, so the caller's array can be reused or go
  out of scope. The configuration objects are borrowed: keep them immutable
  and alive until `app.deinit()`. Static, stack, and heap configuration all
  work under that rule, and one configuration object can serve several entries,
  apps, and threads, because nothing writes to it.
- `next` runs the rest of the chain once. A second call, including a call
  through a copy, returns `error.NextAlreadyCalled` without running anything
  again.
- Errors propagate through middleware to `dispatch`. Put cleanup in `defer`.
  To recover from an error, call `res.clear()` before writing a replacement,
  or register [`error_handler`](PLUGINS.md#status-and-error-handlers).
- Each request gets its own continuation frames, including a request
  dispatched from inside middleware. Concurrent requests do not share them.
- Do not store `next`, return it, or call it after your function returns or
  from another thread. Zig cannot check this for you, and the tests do not
  make an escaped `next` safe: they cover only the supported uses above.

### Route wrappers

A plugin can wrap the route by declaring an optional `wrapRoute` hook. The
hook runs at comptime and returns a new route function. `H` describes the app
and this plugin: `H.Context` and `H.RouteFn` are the app's types,
`H.plugin(ctx)` is the configured plugin instance, and `H.state(ctx)` is its
request state, if it has one.

```zig
const RequireHeader = struct {
    name: []const u8,

    pub fn wrapRoute(comptime H: type, comptime inner: H.RouteFn) H.RouteFn {
        return struct {
            fn run(ctx: *H.Context, req: *zoda.router.Request, res: *zoda.response.Response) anyerror!void {
                const self = H.plugin(ctx);
                // Skip the inner wrappers and the route.
                if (try req.getHeaderOne(self.name) == null) return res.text(400, "missing header");
                try inner(ctx, req, res);
                try res.setHeader("X-Checked-By", ctx.config.name);
            }
        }.run;
    }
};

const Plugins = struct { require: RequireHeader = .{ .name = "x-client" } };
const App = zoda.app.App(Plugins);

var app = try App.init(gpa, .{
    .response_allocator = gpa,
    .plugins = .{},
    // Compose at comptime; `route` must be comptime-known.
    .route_fn = App.composeRoute(route),
});
defer app.deinit();
```

- `App.composeRoute(route)` wraps `route` with every plugin hook. The first
  plugin field is outermost: wrappers enter in declaration order and exit in
  reverse. Plugins without a hook are skipped. Without any hooks, you get
  `route` back.
- Wrappers run inside the middleware chain, just before the default 404. A
  wrapper that returns after a route miss still sees an unhandled response,
  so it can write its own fallback. Otherwise the 404 is applied afterwards,
  and middleware sees it.
- To skip the route, return without calling `inner`. Errors from the route
  propagate through the wrappers to middleware and `dispatch`.
- A route passed to `route_fn` without `composeRoute` runs no wrappers.

The built-in `NotFound` and `NotAllowed` plugins are route wrappers; see
[Not-found fallback](PLUGINS.md#not-found-fallback) and
[Automatic 405 and Allow](PLUGINS.md#automatic-405-and-allow).


### Protected routes

`zoda.route_table` declares each route as public or protected and checks
authentication, then CSRF, before the handler. See
[PLUGINS.md](PLUGINS.md#protected-routes-and-middleware-order) and
[examples/secure_notes.zig](examples/secure_notes.zig) for a production
middleware order. Middleware registered after a responder cannot protect it.

### Host authorization

`zoda.host_authorization.middleware(App, &hosts)` rejects requests before
routing or static serving unless exactly one `Host` field matches an allowed
authority. Put it before `zoda.static.middleware` and every other middleware
that can answer a request:

```zig
const hosts: zoda.host_authorization.Config = .{
    .allowed_hosts = &.{ "example.com", "example.com:8080" },
};
var app = try App.init(gpa, .{
    .response_allocator = gpa,
    .plugins = .{},
    .route_fn = route,
    .middleware = &.{
        try zoda.host_authorization.middleware(App, &hosts),
        zoda.static.middleware(App, &static_config),
    },
});
defer app.deinit();
```

The allowlist is validated when the middleware entry is created. A Host is an
ASCII DNS-style name (including IPv4-style names) with optional `:port`.
Names are compared case-insensitively, with no suffix matching. Ports must be
decimal from 1 through 65535, with no leading zeroes; a configured port only
matches that port, and an entry without a port only matches an unported Host.
Empty labels, trailing dots, internal whitespace, userinfo, bracketed IP literals,
and other malformed authorities are rejected. Surrounding spaces and tabs on a
request's Host field are ignored, as with the socket parser; allowlist entries
must contain no surrounding whitespace. Missing or duplicate Host fields
receive 403, including on HTTP/1.0 requests. An unauthorized request receives
`403 Forbidden` with a fixed body and never reaches downstream middleware or
the route. `X-Forwarded-Host` and `Forwarded` are ignored; no trusted-proxy
boundary is configured. The transport retains the ordered Host fields and does
not expose a normalized authority, so direct dispatch uses the same rule.
Keep the configuration and its strings immutable and alive until `app.deinit()`.

### Default response headers

`zoda.default_headers.middleware(App, &config)` adds configured headers after
downstream middleware and routing complete. Place it first to cover static
files, short circuits, and the default 404:

```zig
const defaults: zoda.default_headers.Config = .{
    .headers = &.{
        .{ .name = "X-Frame-Options", .value = "DENY" },
        .{ .name = "Referrer-Policy", .value = "no-referrer" },
    },
};
var app = try App.init(gpa, .{
    .response_allocator = gpa,
    .plugins = .{},
    .route_fn = route,
    .middleware = &.{try zoda.default_headers.middleware(App, &defaults)},
});
defer app.deinit();
```

The middleware validates its configuration when the entry is created. Header
names are case-insensitive: duplicate default names are rejected, and any
existing response field with that name wins. Default fields are appended only
after successful downstream dispatch; an error propagates without adding
them. `Content-Type` and transport-owned framing or connection fields cannot
be configured as defaults. Response header count and byte limits still apply.
The configuration and its nested strings must remain immutable and valid until
`app.deinit()`. The [compiling contract example](examples/contract.zig) includes
this middleware.
For `Content-Security-Policy`, `Permissions-Policy`, and HSTS, use
[`zoda.plugins.security_policy`](PLUGINS.md#security-response-policies)
instead: it validates the policy syntax and sends HSTS only over HTTPS.

### Response timing

`zoda.timing.middleware(App)` adds `X-Response-Time-Ms` (whole milliseconds,
truncated) to every response that completes without an error. It reads the
application clock from `config.clock`:

```zig
var app = try App.init(gpa, .{
    .response_allocator = gpa,
    // CLOCK_MONOTONIC on Linux, read through the app's `std.Io`.
    .config = .{ .clock = .monotonic(io) },
    .plugins = .{},
    .route_fn = route,
    // Register timing first so it also times the other middleware.
    .middleware = &.{ zoda.timing.middleware(App), .{ .config = &api_key, .invoke = requireKey } },
});
defer app.deinit();
```

- Routed responses, short circuits, and the default 404 are all timed. If
  `next.call` returns an error, the header is not added and the error
  propagates.
- The value is copied into the response, so it stays valid after the request
  is released.
- If `config.clock` is `null`, every request fails with
  `error.ClockNotConfigured` before downstream code runs.
- For deterministic tests, inject a clock with
  `.{ .source = .{ .context = &fake, .now = readFake } }`, where `readFake`
  returns a `std.Io.Timestamp`. A clock read by concurrent requests must be
  thread-safe; `.monotonic(io)` is.

### Static files

`zoda.static.middleware(App, &config)` serves `GET` and `HEAD` requests for
regular files beneath a document-root directory handle that you open and own:

```zig
const public = try std.Io.Dir.cwd().openDir(io, "public", .{});
defer public.close(io); // after app.deinit()
// Fails with error.ConfinementUnavailable where requests would fail closed.
try zoda.static.checkSupport(public);

const static_config: zoda.static.Config = .{
    .root = public,
    .prefix = &.{"assets"}, // GET /assets/app.css -> public/app.css
};

var app = try App.init(gpa, .{
    .response_allocator = gpa,
    .config = .{ .clock = .monotonic(io) },
    .plugins = .{},
    .route_fn = route,
    // Static first: hits skip timing and the route; everything else is timed.
    // Put timing first instead to time static hits too.
    .middleware = &.{ zoda.static.middleware(App, &static_config), zoda.timing.middleware(App) },
});
defer app.deinit();
```

- A hit writes a 200 with a content type chosen by extension and
  `X-Content-Type-Options: nosniff`, and does not call `next`, so the route
  never runs. Everything else calls `next` with the request unchanged: other
  methods, paths outside the prefix, missing files, directories without a
  matching configured index file, symlinks, dotfiles, and special files such as
  FIFOs.
- Files are opened with Linux `openat2` and
  `RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS`, so the kernel refuses `..` escapes,
  absolute paths, and symlinks in any path component in the same call that
  opens the file. There is no check-then-open race. Encoded traversal such as
  `%2e%2e` or `..%2F` is rejected earlier, by the request parser, with 400.
- Directories fall through by default. Set `index_file = "index.html"` to
  serve that single file for directory URLs; `/dir` redirects to `/dir/`, and
  `/dir/` serves the index only if it exists. The index is opened relative to
  the already-confined directory handle with symlinks refused. Hidden-file,
  `max_file_bytes`, and response-body limits apply to it too. Directory
  Listings are off by default. To enable one, set `listing = true` and provide
  `listing_io = io` in the config. A listing is generated only when no usable
  configured index file was served. It contains at most 256 files; directories
  with more entries fail closed with `error.BodyTooLarge` (generic 500), as do
  listings exceeding the response body limit. Scans stop after 4096 directory
  entries and fail the same way. Names are sorted, HTML-escaped, and URL-
  encoded. Dotfiles follow `allow_dotfiles`; symlinks and special files are
  omitted. **Listings
  disclose file names**; enable them only for document roots where that
  disclosure is intentional.
- Dotfiles (`.env`, `.git/…`) are hidden unless `allow_dotfiles = true`.
- Files are buffered. A file larger than `max_file_bytes` or the 1 MiB
  response limit fails with `error.BodyTooLarge`, which the transport answers
  with a generic 500. Treat that as a configuration error.
- Single `Range: bytes=` requests accept closed (`bytes=1-3`), open-ended
  (`bytes=2-`), and suffix (`bytes=-2`) forms. Satisfiable requests return 206
  and `Content-Range`; unsatisfiable ranges return 416 and
  `Content-Range: bytes */<length>`. Malformed and multiple ranges are ignored
  in favor of the full 200 response. `If-Range` honors a matching strong ETag;
  dates, weak tags, and non-matching validators return the full representation.
- **Platform support:** Linux 5.6 or later. On other systems, or where
  `openat2` is missing or blocked (for example by a seccomp filter), requests
  fail with `error.ConfinementUnavailable` instead of opening files without
  confinement. Run `checkSupport` at startup to find out early.
- A hard link inside the root to a file outside it is served like any other
  file. Keep the document root read-only to the server process.
- No `Cache-Control` or `ETag` is sent unless configured. `cache_control`
  takes a [`zoda.plugins.http_cache`](PLUGINS.md#http-caching) policy and
  applies it to hits only, with the same rules: `public` is refused (an
  error) on requests carrying `Authorization` or `Cookie` unless
  `allow_credentials = true`. `etag = true` adds a strong body `ETag` and
  answers a matching `If-None-Match` with 304:

  ```zig
  const static_config: zoda.static.Config = .{
      .root = public,
      .prefix = &.{"assets"},
      .cache_control = .{ .public = .{ .max_age = 3600, .allow_credentials = true } },
      .etag = true,
  };
  ```

#### Sending files from routes

`zoda.static.sendFile(req, res, root, path, options)` serves one file from a
route through the same confined open as the middleware. Use it when the route
chooses the file, for example after an authorization check:

```zig
if (req.isGet() and req.onLiteral("reports")) {
    const name = req.onSegment() orelse return;
    var buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "reports/{s}.txt", .{name}) catch
        return res.text(404, "no such report");
    if (!try zoda.static.sendFile(req, res, private_root, path, .{
        .cache_control = .{ .private = .{ .no_cache = true } },
        .etag = true,
    })) return res.text(404, "no such report");
}
```

- `path` is relative and `/`-separated. Each segment is checked like a
  request segment: a leading `/`, empty segments, `.`, `..`, `\`, NUL, and
  (unless `allow_dotfiles`) dotfiles are refused before the kernel sees the
  path. The kernel then refuses escapes and symlinks as above.
- Returns `true` when the file was sent as a 200 and `false` when it is
  missing, refused, a directory, a symlink, or a special file. On `false` the
  response is untouched and the route decides what to send.
- The method is not checked; the route decides which methods send files.
- `content_type` overrides the extension table. `max_file_bytes`,
  `cache_control`, and `etag` behave as in `Config`. Larger files fail with
  `error.BodyTooLarge`.
- Download names (`Content-Disposition`), ranges, and streaming are not
  supported.

### Dispatching without sockets

Tests can build a request and dispatch it directly, without the network:

```zig
var req_arena = try zoda.request.parseOriginForm(std.testing.allocator, .default, "/users/42");
defer req_arena.deinit();
var req = req_arena.requestView(.get);

var res = try app.dispatch(&req);
defer res.deinit();

try std.testing.expectEqual(@as(u16, 200), res.status_code);
try std.testing.expectEqualStrings("application/json", res.content_type);
```

### Server configuration

`zoda.server.serve` accepts connections until its task is canceled or the
listener is closed. All `server.Config` fields have defaults:

| Field | Default |
|---|---|
| `max_connections` | 128 (connections above the cap are rejected immediately) |
| `header_timeout` / `body_read_timeout` / `write_timeout` | 10 s each, as absolute deadlines |
| `keep_alive_idle_timeout` | 5 s |
| `shutdown_grace_period` | 10 s, then remaining sockets are shut down |
| `max_requests_per_connection` | 100 |
| `request_limits` | 8 KiB target, 100 headers / 32 KiB header bytes, 8 trailers / 4 KiB trailer bytes, 128 path segments, 256 query pairs, 1 MiB body |
| `handler_budget` | null; observation threshold only (see below), never cancels a handler |
| `stats` | optional `*server.Stats` with live `active`/`peak`/`admitted`/`rejected` counters plus `handlers_active`/`handlers_completed`/`handlers_over_budget` and `handler_nanoseconds_total`/`handler_nanoseconds_max` |

Requests that break a limit get a 400, 413, 414, or 431 response, and the
connection is closed. The server rejects `Expect`, content codings, and
ambiguous framing (for example, a signed `Content-Length` or malformed
chunked encoding).

### Handler execution budgets

Socket timeouts and handler time are separate things:

- **Framework-managed I/O deadlines** (`header_timeout`, `body_read_timeout`,
  `write_timeout`, `keep_alive_idle_timeout`) bound socket operations only.
- **`app.dispatch` is a synchronous call that Zoda cannot interrupt.** There is
  no handler deadline, cancellation token, or forced termination. A handler
  blocked on a database, an external service, or a CPU loop keeps its
  connection slot, request arena, and response memory until it returns, and
  none of the socket timeouts fire while it runs. Server shutdown waits for it
  to return (or for the task to reach an `Io` cancellation point) before the
  connection's memory is freed.
- Zoda deliberately does not abandon a running handler: detaching it would
  leave work holding request/response memory and able to write after
  cancellation.

What Zoda provides is observation: `handlers_active` (a stalled handler stays
counted), `handlers_completed`, `handler_nanoseconds_total`/`_max`, and
`handlers_over_budget` when `handler_budget` is set. Alert on `handlers_active`
approaching `max_connections` and on `rejected` growth.

**Production requirements (application/deployment responsibility):**

- Put a reverse proxy or load balancer in front with per-client and
  per-endpoint rate limits, and its own upstream response timeout.
- Give every outbound call (database, HTTP, queue) an explicit timeout.
- Send expensive work to a bounded queue or worker pool and reject when full,
  rather than running it in the handler.
- Use process isolation (separate worker process, supervisor restart) for work
  that must be forcibly stopped.
- Size `max_connections` and memory from measured peaks; a bounded body does
  not bound total process memory.

### Performance

Benchmark results, the standard `wrk` procedure, and the list of performance
proposals are kept in [performance_improvement.md](performance_improvement.md).
The default `max_connections` is 128, so a 400-connection run exceeds that cap
and reports socket read errors.

## License

MIT

## Maintainer
kamalogudah 
