const std = @import("std");
const mcp = @import("mcp");

const overview =
    "Zoda is a small Zig web toolkit inspired by Roda. It provides an imperative " ++
    "router, composable plugins, JSON and HTML responses, and a hardened HTTP/1.1 " ++
    "server. The project targets Zig 0.17.1. See README.md, SUPPORTED_API.md, " ++
    "and examples/contract.zig in the Zoda repository for usage and API details.";

pub fn main(init: std.process.Init) void {
    run(init.io, init.gpa) catch |err| mcp.reportError(err);
}

fn run(io: std.Io, allocator: std.mem.Allocator) !void {
    var server: mcp.Server = .init(allocator, .{
        .name = "zoda",
        .version = "0.17.1",
    });
    defer server.deinit();

    try server.addTool(.{
        .name = "zoda_overview",
        .description = "Get an overview of Zoda, its supported runtime, and where to find its API documentation.",
        .handler = overviewHandler,
    });
    try server.addResource(.{
        .uri = "zoda://overview",
        .name = "Zoda overview",
        .mimeType = "text/plain",
        .description = "Project overview and pointers to Zoda API documentation.",
        .handler = overviewResource,
    });

    try server.run(io, allocator, .stdio);
}

fn overviewHandler(
    _: ?*anyopaque,
    _: std.Io,
    allocator: std.mem.Allocator,
    _: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return mcp.tools.textResult(allocator, overview);
}

fn overviewResource(
    _: ?*anyopaque,
    _: std.Io,
    _: std.mem.Allocator,
    uri: []const u8,
) mcp.resources.ResourceError!mcp.resources.ResourceContent {
    return .{ .uri = uri, .mimeType = "text/plain", .text = overview };
}
