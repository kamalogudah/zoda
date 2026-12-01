//! Embedded and confined runtime HTML templates with text-node interpolation.
const std = @import("std");
const response = @import("response.zig");
const static = @import("static.zig");

pub const default_max_source_bytes: usize = 1 << 20;

pub const ParseError = struct {
    kind: ParseErrorKind,
    offset: usize,
};

pub const ParseErrorKind = enum { invalid_template, unsupported_context };

pub const LoadResult = union(enum) {
    template: Template,
    parse_error: ParseError,
};

const Node = union(enum) {
    text: struct { start: usize, end: usize },
    field: struct { start: usize, end: usize, trusted: bool },
};

fn validRelativePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or std.mem.indexOfScalar(u8, path, 0) != null or std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// A parsed, owned runtime template. Keep it alive while rendering; `deinit`
/// releases the source and IR. Load once at startup in production.
pub const Template = struct {
    allocator: std.mem.Allocator,
    source: []u8,
    nodes: []Node,

    pub fn deinit(self: *Template) void {
        self.allocator.free(self.nodes);
        self.allocator.free(self.source);
        self.* = undefined;
    }

    /// Loads and validates a template from beneath a confined directory handle.
    /// No symlink components or path escapes are accepted by the kernel.
    pub fn load(allocator: std.mem.Allocator, root: std.Io.Dir, relative_path: []const u8, max_source_bytes: usize) anyerror!LoadResult {
        if (!validRelativePath(relative_path)) return error.InvalidPath;
        if (relative_path.len > static.max_path_bytes) return error.NameTooLong;
        const zpath_bytes = try allocator.alloc(u8, relative_path.len + 1);
        @memcpy(zpath_bytes[0..relative_path.len], relative_path);
        zpath_bytes[relative_path.len] = 0;
        const zpath: [:0]u8 = zpath_bytes[0..relative_path.len :0];
        defer allocator.free(zpath_bytes);
        const source = try static.readConfined(allocator, root, zpath, max_source_bytes);
        errdefer allocator.free(source);
        const parsed = try parse(allocator, source);
        if (parsed.failure) |failure| {
            allocator.free(parsed.nodes);
            allocator.free(source);
            return .{ .parse_error = failure };
        }
        return .{ .template = .{ .allocator = allocator, .source = source, .nodes = parsed.nodes } };
    }

    /// Renders with the same typed lookup, escaping, and trusted-markup rules
    /// as the embedded renderer.
    pub fn render(self: *const Template, res: *response.Response, status_code: u16, data: anytype) RenderError!void {
        return renderNodes(res, status_code, self.source, self.nodes, data);
    }
};

/// Raw markup is accepted only through this explicit type. Construct it only
/// from reviewed static markup or HTML produced by a trusted sanitizer.
pub const TrustedHtml = struct {
    bytes: []const u8,

    pub fn fromTrusted(bytes: []const u8) TrustedHtml {
        return .{ .bytes = bytes };
    }
};

pub const RenderError = response.OwnedBodyError || error{
    MissingField,
    InvalidTemplate,
    UnsupportedContext,
    UntrustedRawHtml,
    UnsupportedFieldType,
};

/// Render an embedded template into a bounded, owned HTML response. `{{name}}`
/// escapes text. `{{{name}}}` inserts only a `TrustedHtml` value. Field names
/// refer to direct fields of a struct. Errors leave `res` unchanged.
pub fn render(res: *response.Response, status_code: u16, comptime source: []const u8, data: anytype) RenderError!void {
    return renderSource(res, status_code, source, data);
}

fn renderSource(res: *response.Response, status_code: u16, source: []const u8, data: anytype) RenderError!void {
    const T = @TypeOf(data);
    comptime if (@typeInfo(T) != .@"struct") @compileError("template data must be a struct");

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(res.allocator);
    var i: usize = 0;
    var raw: ?[]const u8 = null;
    while (i < source.len) {
        if (raw) |tag| {
            if (startsClosingTag(source[i..], tag)) {
                const end = try scanTag(source, i);
                try appendBounded(&out, res, source[i..end]);
                i = end;
                raw = null;
            } else {
                if (std.mem.startsWith(u8, source[i..], "{{")) return error.UnsupportedContext;
                try appendBounded(&out, res, source[i .. i + 1]);
                i += 1;
            }
        } else if (std.mem.startsWith(u8, source[i..], "<!--")) {
            const end_rel = std.mem.indexOf(u8, source[i + 4 ..], "-->") orelse return error.InvalidTemplate;
            const end = i + 4 + end_rel + 3;
            if (std.mem.indexOf(u8, source[i..end], "{{") != null) return error.UnsupportedContext;
            try appendBounded(&out, res, source[i..end]);
            i = end;
        } else if (source[i] == '<') {
            const end = try scanTag(source, i);
            const tag = source[i..end];
            try appendBounded(&out, res, tag);
            if (openingTag(tag, "script")) raw = "script";
            if (openingTag(tag, "style")) raw = "style";
            i = end;
        } else if (std.mem.startsWith(u8, source[i..], "{{")) {
            const trusted = std.mem.startsWith(u8, source[i..], "{{{");
            const start = i + (if (trusted) @as(usize, 3) else 2);
            const close = if (trusted) "}}}" else "}}";
            const offset = std.mem.indexOf(u8, source[start..], close) orelse return error.InvalidTemplate;
            const name = source[start .. start + offset];
            if (!validName(name)) return error.InvalidTemplate;
            try appendField(&out, res, name, data, trusted);
            i = start + offset + close.len;
        } else {
            try appendBounded(&out, res, source[i .. i + 1]);
            i += 1;
        }
    }
    if (raw != null) return error.InvalidTemplate;
    const body = try out.toOwnedSlice(res.allocator);
    errdefer res.allocator.free(body);
    try res.replaceOwnedBody(status_code, "text/html; charset=utf-8", body);
}

fn renderNodes(res: *response.Response, status_code: u16, source: []const u8, nodes: []const Node, data: anytype) RenderError!void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(res.allocator);
    for (nodes) |node| switch (node) {
        .text => |span| try appendBounded(&out, res, source[span.start..span.end]),
        .field => |field| try appendField(&out, res, source[field.start..field.end], data, field.trusted),
    };
    const body = try out.toOwnedSlice(res.allocator);
    errdefer res.allocator.free(body);
    try res.replaceOwnedBody(status_code, "text/html; charset=utf-8", body);
}

const Parsed = struct { nodes: []Node, failure: ?ParseError };

fn parse(allocator: std.mem.Allocator, source: []const u8) std.mem.Allocator.Error!Parsed {
    var nodes: std.ArrayList(Node) = .empty;
    errdefer nodes.deinit(allocator);
    var i: usize = 0;
    var text_start: usize = 0;
    var raw: ?[]const u8 = null;
    while (i < source.len) {
        if (raw) |tag| {
            if (startsClosingTag(source[i..], tag)) {
                const end = scanTag(source, i) catch return .{ .nodes = try nodes.toOwnedSlice(allocator), .failure = .{ .kind = .invalid_template, .offset = i } };
                i = end;
                raw = null;
            } else {
                if (std.mem.startsWith(u8, source[i..], "{{")) return .{ .nodes = try nodes.toOwnedSlice(allocator), .failure = .{ .kind = .unsupported_context, .offset = i } };
                i += 1;
            }
        } else if (std.mem.startsWith(u8, source[i..], "<!--")) {
            const end_rel = std.mem.indexOf(u8, source[i + 4 ..], "-->") orelse return .{ .nodes = try nodes.toOwnedSlice(allocator), .failure = .{ .kind = .invalid_template, .offset = i } };
            const end = i + 4 + end_rel + 3;
            if (std.mem.indexOf(u8, source[i..end], "{{")) |rel| return .{ .nodes = try nodes.toOwnedSlice(allocator), .failure = .{ .kind = .unsupported_context, .offset = i + rel } };
            i = end;
        } else if (source[i] == '<') {
            const end = scanTag(source, i) catch |err| {
                const offset = if (err == error.UnsupportedContext)
                    i + (std.mem.indexOf(u8, source[i..], "{{") orelse 0)
                else
                    i;
                return .{ .nodes = try nodes.toOwnedSlice(allocator), .failure = .{ .kind = if (err == error.UnsupportedContext) .unsupported_context else .invalid_template, .offset = offset } };
            };
            const tag = source[i..end];
            if (openingTag(tag, "script")) raw = "script";
            if (openingTag(tag, "style")) raw = "style";
            i = end;
        } else if (std.mem.startsWith(u8, source[i..], "{{")) {
            if (i > text_start) try nodes.append(allocator, .{ .text = .{ .start = text_start, .end = i } });
            const trusted = std.mem.startsWith(u8, source[i..], "{{{");
            const start = i + (if (trusted) @as(usize, 3) else 2);
            const close = if (trusted) "}}}" else "}}";
            const rel = std.mem.indexOf(u8, source[start..], close) orelse return .{ .nodes = try nodes.toOwnedSlice(allocator), .failure = .{ .kind = .invalid_template, .offset = i } };
            if (!validName(source[start .. start + rel])) return .{ .nodes = try nodes.toOwnedSlice(allocator), .failure = .{ .kind = .invalid_template, .offset = start } };
            try nodes.append(allocator, .{ .field = .{ .start = start, .end = start + rel, .trusted = trusted } });
            i = start + rel + close.len;
            text_start = i;
        } else i += 1;
    }
    if (raw != null) return .{ .nodes = try nodes.toOwnedSlice(allocator), .failure = .{ .kind = .invalid_template, .offset = source.len } };
    if (text_start < source.len) try nodes.append(allocator, .{ .text = .{ .start = text_start, .end = source.len } });
    return .{ .nodes = try nodes.toOwnedSlice(allocator), .failure = null };
}

fn appendBounded(out: *std.ArrayList(u8), res: *response.Response, bytes: []const u8) RenderError!void {
    if (bytes.len > res.limits.max_body_bytes - out.items.len) return error.BodyTooLarge;
    try out.appendSlice(res.allocator, bytes);
}

fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |c, j| {
        if (std.ascii.isAlphabetic(c) or c == '_' or (j != 0 and std.ascii.isDigit(c))) continue;
        return false;
    }
    return true;
}

fn scanTag(source: []const u8, start: usize) RenderError!usize {
    if (start + 1 >= source.len) return error.InvalidTemplate;
    const first = source[start + 1];
    if (!(std.ascii.isAlphabetic(first) or first == '/' or first == '!')) return error.InvalidTemplate;
    var quote: u8 = 0;
    var j = start + 1;
    while (j < source.len) : (j += 1) {
        const c = source[j];
        if (std.mem.startsWith(u8, source[j..], "{{")) return error.UnsupportedContext;
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') {
            return j + 1;
        } else if (c == '<') {
            return error.InvalidTemplate;
        }
    }
    return error.InvalidTemplate;
}

fn openingTag(tag: []const u8, name: []const u8) bool {
    if (tag.len < name.len + 2 or !std.ascii.eqlIgnoreCase(tag[1 .. 1 + name.len], name)) return false;
    const next = tag[1 + name.len];
    return next == '>' or next == '/' or std.ascii.isWhitespace(next);
}

fn startsClosingTag(source: []const u8, name: []const u8) bool {
    if (source.len < name.len + 3 or !std.mem.startsWith(u8, source, "</")) return false;
    if (!std.ascii.eqlIgnoreCase(source[2 .. 2 + name.len], name)) return false;
    const next = source[2 + name.len];
    return next == '>' or std.ascii.isWhitespace(next);
}

fn appendField(out: *std.ArrayList(u8), res: *response.Response, name: []const u8, data: anytype, trusted: bool) RenderError!void {
    inline for (@typeInfo(@TypeOf(data)).@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, name, field_name)) {
            const value = @field(data, field_name);
            if (@TypeOf(value) == TrustedHtml) {
                if (!trusted) return error.UnsupportedFieldType;
                return appendBounded(out, res, value.bytes);
            }
            if (trusted) return error.UntrustedRawHtml;
            const V = @TypeOf(value);
            switch (@typeInfo(V)) {
                .pointer => |p| {
                    if (p.size == .slice and p.child == u8) return appendEscaped(out, res, value);
                    if (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8)
                        return appendEscaped(out, res, value);
                },
                .array => |a| if (a.child == u8) return appendEscaped(out, res, &value),
                .int, .comptime_int, .float, .comptime_float, .bool => {
                    const printed = try std.fmt.allocPrint(res.allocator, "{any}", .{value});
                    defer res.allocator.free(printed);
                    return appendEscaped(out, res, printed);
                },
                else => {},
            }
            return error.UnsupportedFieldType;
        }
    }
    return error.MissingField;
}

fn appendEscaped(out: *std.ArrayList(u8), res: *response.Response, bytes: []const u8) RenderError!void {
    for (bytes) |c| {
        const replacement: []const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            else => &.{c},
        };
        try appendBounded(out, res, replacement);
    }
}

/// Bounded variant for response generators that share template text escaping.
pub fn appendEscapedTextBounded(out: *std.ArrayList(u8), res: *response.Response, bytes: []const u8) RenderError!void {
    try appendEscaped(out, res, bytes);
}

test "embedded page escapes hostile text and permits explicit trusted markup" {
    var res = response.Response.init(std.testing.allocator);
    defer res.deinit();
    try render(&res, 200, "<h1>{{title}}</h1><p>{{count}}</p><div>{{{content}}}</div>", .{
        .title = "<script>alert('x') & \"y\"</script>",
        .count = @as(u32, 3),
        .content = TrustedHtml.fromTrusted("<strong>safe</strong>"),
    });
    try std.testing.expectEqualStrings("<h1>&lt;script&gt;alert(&#39;x&#39;) &amp; &quot;y&quot;&lt;/script&gt;</h1><p>3</p><div><strong>safe</strong></div>", res.body);
    try std.testing.expectEqualStrings("text/html; charset=utf-8", res.content_type);
    try std.testing.expectEqual(@as(u16, 200), res.status_code);
}

test "HTML text escapes all five special characters" {
    var res = response.Response.init(std.testing.allocator);
    defer res.deinit();
    try render(&res, 200, "<p>{{value}}</p>", .{ .value = "&<>\"'" });
    try std.testing.expectEqualStrings("<p>&amp;&lt;&gt;&quot;&#39;</p>", res.body);
}

test "hostile HTML remains text while trusted markup is explicit" {
    var res = response.Response.init(std.testing.allocator);
    defer res.deinit();
    const hostile = "<img src=x onerror=alert(1)><script>alert(2)</script>";
    try render(&res, 200, "<main>{{input}}</main>", .{ .input = hostile });
    try std.testing.expectEqualStrings("<main>&lt;img src=x onerror=alert(1)&gt;&lt;script&gt;alert(2)&lt;/script&gt;</main>", res.body);
    try std.testing.expectError(error.UntrustedRawHtml, render(&res, 200, "{{{input}}}", .{ .input = hostile }));
    try std.testing.expectEqualStrings("<main>&lt;img src=x onerror=alert(1)&gt;&lt;script&gt;alert(2)&lt;/script&gt;</main>", res.body);
    try render(&res, 200, "<main>{{{content}}}</main>", .{
        .content = TrustedHtml.fromTrusted("<strong>reviewed</strong>"),
    });
    try std.testing.expectEqualStrings("<main><strong>reviewed</strong></main>", res.body);
}

test "template errors preserve previous response" {
    var res = response.Response.init(std.testing.allocator);
    defer res.deinit();
    try res.text(201, "previous");
    try std.testing.expectError(error.MissingField, render(&res, 200, "{{absent}}", .{ .name = "x" }));
    try std.testing.expectError(error.InvalidTemplate, render(&res, 200, "{{name", .{ .name = "x" }));
    try std.testing.expectError(error.UntrustedRawHtml, render(&res, 200, "{{{name}}}", .{ .name = "<b>x</b>" }));
    try std.testing.expectEqualStrings("previous", res.body);
    try std.testing.expectEqual(@as(u16, 201), res.status_code);
}

test "interpolation is rejected outside text nodes" {
    var res = response.Response.init(std.testing.allocator);
    defer res.deinit();
    const data = .{ .x = "evil" };
    try std.testing.expectError(error.UnsupportedContext, render(&res, 200, "<a href='{{x}}'>a</a>", data));
    try std.testing.expectError(error.UnsupportedContext, render(&res, 200, "<a href='https://example.test/{{x}}'>a</a>", data));
    try std.testing.expectError(error.UnsupportedContext, render(&res, 200, "<img src={{x}}>", data));
    try std.testing.expectError(error.UnsupportedContext, render(&res, 200, "<p data-x={{x}}>a</p>", data));
    try std.testing.expectError(error.UnsupportedContext, render(&res, 200, "<script>{{x}}</script>", data));
    try std.testing.expectError(error.UnsupportedContext, render(&res, 200, "<SCRIPT/x>{{x}}</SCRIPT>", data));
    try std.testing.expectError(error.UnsupportedContext, render(&res, 200, "<style>{{x}}</style>", data));
    try std.testing.expectError(error.UnsupportedContext, render(&res, 200, "<!-- {{x}} -->", data));
    try std.testing.expectError(error.InvalidTemplate, render(&res, 200, "<a href='broken>", data));
    try std.testing.expectError(error.InvalidTemplate, render(&res, 200, "{{bad-name}}", data));
    try std.testing.expectError(error.InvalidTemplate, render(&res, 200, "<script>unterminated", data));
}

test "render stays within response body limit" {
    var res = response.Response.initWithLimits(std.testing.allocator, .{ .max_body_bytes = 3 });
    defer res.deinit();
    try std.testing.expectError(error.BodyTooLarge, render(&res, 200, "{{x}}", .{ .x = "<" }));
    try std.testing.expect(!res.handled);
}

test "confined runtime template owns parsed source and renders typed fields" {
    if (!static.supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "views");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "views/page.html", .data = "<h1>{{title}}</h1><p>{{count}}</p><b>{{{safe}}}</b>" });
    const loaded = try Template.load(std.testing.allocator, tmp.dir, "views/page.html", default_max_source_bytes);
    var tmpl = switch (loaded) {
        .template => |value| value,
        .parse_error => return error.ExpectedTemplate,
    };
    defer tmpl.deinit();

    var res = response.Response.init(std.testing.allocator);
    defer res.deinit();
    try tmpl.render(&res, 200, .{
        .title = "<Ada>",
        .count = @as(u8, 7),
        .safe = TrustedHtml.fromTrusted("<em>ok</em>"),
    });
    try std.testing.expectEqualStrings("<h1>&lt;Ada&gt;</h1><p>7</p><b><em>ok</em></b>", res.body);
}

test "runtime template loader reports source offsets and refuses escapes and oversize files" {
    if (!static.supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bad.html", .data = "<p title='{{x}}'>bad</p>" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "large.html", .data = "12345" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside.html", .data = "outside" });
    try tmp.dir.symLink(std.testing.io, "outside.html", "link.html", .{});

    const bad = try Template.load(std.testing.allocator, tmp.dir, "bad.html", 64);
    try std.testing.expectEqual(@as(usize, 10), bad.parse_error.offset);
    try std.testing.expectEqual(ParseErrorKind.unsupported_context, bad.parse_error.kind);
    try std.testing.expectError(error.InvalidPath, Template.load(std.testing.allocator, tmp.dir, "../bad.html", 64));
    try std.testing.expectError(error.FileTooLarge, Template.load(std.testing.allocator, tmp.dir, "large.html", 4));
    try std.testing.expectError(error.FileNotFound, Template.load(std.testing.allocator, tmp.dir, "missing.html", 64));
    try std.testing.expectError(error.SymlinkRefused, Template.load(std.testing.allocator, tmp.dir, "link.html", 64));
}

test "runtime template contexts and render errors preserve prior responses" {
    if (!static.supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "page.html", .data = "<p>{{name}}</p>" });
    const loaded = try Template.load(std.testing.allocator, tmp.dir, "page.html", 64);
    var tmpl = switch (loaded) {
        .template => |value| value,
        .parse_error => return error.ExpectedTemplate,
    };
    defer tmpl.deinit();

    var res = response.Response.init(std.testing.allocator);
    defer res.deinit();
    try res.text(201, "previous");
    try std.testing.expectError(error.MissingField, tmpl.render(&res, 200, .{ .other = "x" }));
    try std.testing.expectEqualStrings("previous", res.body);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "raw.html", .data = "{{{name}}}" });
    const raw_loaded = try Template.load(std.testing.allocator, tmp.dir, "raw.html", 64);
    var raw_tmpl = switch (raw_loaded) {
        .template => |value| value,
        .parse_error => return error.ExpectedTemplate,
    };
    defer raw_tmpl.deinit();
    try std.testing.expectError(error.UntrustedRawHtml, raw_tmpl.render(&res, 200, .{ .name = "<b>unsafe</b>" }));
    try std.testing.expectEqualStrings("previous", res.body);
}
