//! Opt-in automatic `405 Method Not Allowed` with a canonical `Allow` header.
//!
//! Register `NotAllowed` and pass the route through `App.composeRoute`. Routes
//! opt in by using the terminal verb matchers (`req.get()`, `req.post()`,
//! ...): when a terminal path is reached under a different method, the matcher
//! records the accepted verb in `Request.allowed`. If the route leaves the
//! response unhandled and `allowed` is non-empty, this wrapper writes 405 with
//! `Allow`; otherwise it leaves the response for dispatch's default 404 (or a
//! `NotFound` wrapper) exactly as before.
//!
//! Decisions (ADR-0002 §4.1):
//! - `restore` never clears `allowed`; recorded methods describe the path, not
//!   a failed alternative.
//! - HEAD is not implied by GET and OPTIONS is never added automatically. Use
//!   `req.head()` / `req.options()` on the route to advertise either.
//! - `Allow` uses the canonical order GET, HEAD, POST, PUT, PATCH, DELETE,
//!   OPTIONS, TRACE, CONNECT.
//! - The 405 body is marked generated, so a `status_handler` registered for
//!   405 may replace it. Register `not_found` before `not_allowed` in the
//!   plugin struct so this wrapper writes the 405 before the not-found
//!   fallback claims the response.
const std = @import("std");
const router = @import("../router.zig");
const response = @import("../response.zig");

pub const NotAllowed = struct {
    /// Borrowed plain-text body used for the generated 405. Copied into each
    /// response.
    body: []const u8 = "Method Not Allowed",

    pub fn wrapRoute(comptime H: type, comptime inner: H.RouteFn) H.RouteFn {
        return struct {
            fn run(ctx: *H.Context, req: *router.Request, res: *response.Response) anyerror!void {
                try inner(ctx, req, res);
                if (res.handled or req.allowed.count() == 0) return;

                var buffer: [96]u8 = undefined;
                const allow = formatAllow(req.allowed, &buffer);
                try res.text(405, H.plugin(ctx).body);
                try res.setHeader("Allow", allow);
                // This is a framework fallback, not an application body, so a
                // configured status_handler can style it.
                res.generated = true;
            }
        }.run;
    }
};

fn formatAllow(allowed: router.MethodSet, buffer: []u8) []const u8 {
    var used: usize = 0;
    var first = true;
    for (router.allow_order) |method| {
        if (!allowed.contains(method)) continue;
        const name = router.methodName(method);
        if (!first) {
            @memcpy(buffer[used..][0..2], ", ");
            used += 2;
        }
        @memcpy(buffer[used..][0..name.len], name);
        used += name.len;
        first = false;
    }
    return buffer[0..used];
}

const testing = std.testing;
const app_mod = @import("../app.zig");
const request = @import("../request.zig");
const not_found = @import("not_found.zig");
const status_handler = @import("status_handler.zig");

const Plugins = struct {
    not_found: not_found.NotFound = .{ .body = "custom 404" },
    not_allowed: NotAllowed = .{},
};
const App = app_mod.App(Plugins);

fn route(_: *App.Context, req: *router.Request, res: *response.Response) !void {
    if (req.onLiteral("users")) {
        if (req.onSegment()) |_| {
            if (req.get()) return res.text(200, "user");
            if (req.delete()) return res.text(204, "");
        }
        return;
    }
    if (req.get()) return res.text(200, "root");
    if (req.post()) return res.text(201, "created");
}

fn dispatch(app: *const App, method: router.Method, target: []const u8) !response.Response {
    var arena = try request.parseOriginForm(testing.allocator, .default, target);
    defer arena.deinit();
    var req = arena.requestView(method);
    return app.dispatch(&req);
}

fn makeApp(middleware: []const App.Middleware) !App {
    return App.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = App.composeRoute(route),
        .middleware = middleware,
    });
}

fn expectAllow(app: *const App, method: router.Method, target: []const u8, allow: []const u8) !void {
    var res = try dispatch(app, method, target);
    defer res.deinit();
    try testing.expectEqual(@as(u16, 405), res.status_code);
    try testing.expectEqualStrings("Method Not Allowed", res.body);
    try testing.expect(res.generated);
    try testing.expectEqualStrings(allow, (try res.getHeaderOne("Allow")).?);
}

test "known path under another verb returns 405 with Allow" {
    var app = try makeApp(&.{});
    defer app.deinit();

    try expectAllow(&app, .post, "/users/42", "GET, DELETE");
    try expectAllow(&app, .put, "/users/42", "GET, DELETE");
    try expectAllow(&app, .put, "/", "GET, POST");
}

test "unknown paths remain 404 and the not-found wrapper still applies" {
    var app = try makeApp(&.{});
    defer app.deinit();

    var res = try dispatch(&app, .post, "/missing");
    defer res.deinit();
    try testing.expectEqual(@as(u16, 404), res.status_code);
    try testing.expectEqualStrings("custom 404", res.body);
    try testing.expect((try res.getHeaderOne("Allow")) == null);
}

test "disabled configuration preserves the existing 404 behavior" {
    const Off = struct { not_found: not_found.NotFound = .{ .body = "custom 404" } };
    const OffApp = app_mod.App(Off);
    const off_route = struct {
        fn run(_: *OffApp.Context, req: *router.Request, res: *response.Response) !void {
            if (req.onLiteral("users") and req.isRoot() and req.get()) {
                return res.text(200, "user");
            }
        }
    }.run;
    var app = try OffApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = OffApp.composeRoute(off_route),
    });
    defer app.deinit();

    var arena = try request.parseOriginForm(testing.allocator, .default, "/users");
    defer arena.deinit();
    var req = arena.requestView(.post);
    var res = try app.dispatch(&req);
    defer res.deinit();
    try testing.expectEqual(@as(u16, 404), res.status_code);
    try testing.expectEqualStrings("custom 404", res.body);
}

test "HEAD and OPTIONS are explicit, not implied by GET" {
    const Explicit = struct { not_allowed: NotAllowed = .{} };
    const ExplicitApp = app_mod.App(Explicit);
    const explicit_route = struct {
        fn run(_: *ExplicitApp.Context, req: *router.Request, res: *response.Response) !void {
            if (req.onLiteral("resource")) {
                if (req.get()) return res.text(200, "get");
                if (req.head()) return res.text(200, "head");
                return;
            }
        }
    }.run;
    var app = try ExplicitApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = ExplicitApp.composeRoute(explicit_route),
    });
    defer app.deinit();

    // HEAD is advertised only because the route has an explicit head matcher.
    var res = try dispatchTo(&app, .post, "/resource");
    defer res.deinit();
    try testing.expectEqual(@as(u16, 405), res.status_code);
    try testing.expectEqualStrings("GET, HEAD", (try res.getHeaderOne("Allow")).?);

    // OPTIONS is never implied.
    var options_res = try dispatchTo(&app, .options, "/resource");
    defer options_res.deinit();
    try testing.expectEqual(@as(u16, 405), options_res.status_code);
    try testing.expectEqualStrings("GET, HEAD", (try options_res.getHeaderOne("Allow")).?);

    // HEAD matches the explicit matcher.
    var head_res = try dispatchTo(&app, .head, "/resource");
    defer head_res.deinit();
    try testing.expectEqual(@as(u16, 200), head_res.status_code);
    try testing.expectEqualStrings("head", head_res.body);
}

fn dispatchTo(app: anytype, method: router.Method, target: []const u8) !response.Response {
    var arena = try request.parseOriginForm(testing.allocator, .default, target);
    defer arena.deinit();
    var req = arena.requestView(method);
    return app.dispatch(&req);
}

test "status_handler can replace the generated 405" {
    const Handler = struct {
        fn run(_: *App.Context, _: *router.Request, res: *response.Response) !void {
            try res.text(405, "styled 405");
        }
    };
    const config = status_handler.Config(App){ .handlers = &.{
        .{ .status = 405, .run = Handler.run },
    } };
    var app = try makeApp(&.{try status_handler.middleware(App, &config)});
    defer app.deinit();

    var res = try dispatch(&app, .post, "/users/42");
    defer res.deinit();
    try testing.expectEqual(@as(u16, 405), res.status_code);
    try testing.expectEqualStrings("styled 405", res.body);
    try testing.expect(!res.generated);
    try testing.expectEqualStrings("GET, DELETE", (try res.getHeaderOne("Allow")).?);
}

test "failed alternatives keep their path candidates" {
    const Alt = struct { not_allowed: NotAllowed = .{} };
    const AltApp = app_mod.App(Alt);
    const alt_route = struct {
        fn run(_: *AltApp.Context, req: *router.Request, _: *response.Response) !void {
            const saved = req.mark();
            if (req.onLiteral("users")) {
                _ = req.get();
                req.restore(saved);
            }
            if (req.onLiteral("posts")) return;
        }
    }.run;
    var app = try AltApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = AltApp.composeRoute(alt_route),
    });
    defer app.deinit();

    // The first alternative recorded GET on /users before being rewound.
    var res = try dispatchTo(&app, .post, "/users");
    defer res.deinit();
    try testing.expectEqual(@as(u16, 405), res.status_code);
    try testing.expectEqualStrings("GET", (try res.getHeaderOne("Allow")).?);
}

test "not_found must be registered before not_allowed to prefer 405" {
    // Reverse order: NotFound is inner, writes its 404 first, and the wrapper
    // correctly leaves a handled response alone.
    const Reversed = struct {
        not_allowed: NotAllowed = .{},
        not_found: not_found.NotFound = .{ .body = "custom 404" },
    };
    const ReversedApp = app_mod.App(Reversed);
    const reversed_route = struct {
        fn run(_: *ReversedApp.Context, req: *router.Request, res: *response.Response) !void {
            if (req.onLiteral("users") and req.isRoot()) {
                if (req.get()) return res.text(200, "user");
                return;
            }
        }
    }.run;
    var app = try ReversedApp.init(testing.allocator, .{
        .response_allocator = testing.allocator,
        .plugins = .{},
        .route_fn = ReversedApp.composeRoute(reversed_route),
    });
    defer app.deinit();

    var res = try dispatchTo(&app, .post, "/users");
    defer res.deinit();
    try testing.expectEqual(@as(u16, 404), res.status_code);
    try testing.expectEqualStrings("custom 404", res.body);
}
