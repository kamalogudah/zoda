//! Verifies that a local Dunga checkout's git HEAD matches `dunga-pin.json`.
//!
//! Invoked by `build.zig` as a `Run` step with `has_side_effects = true` when
//! `-Ddunga-verify-pin=true` is passed, so Zig's configure-phase build-graph
//! cache (`.zig-cache/c/`) cannot serve a stale verification result when
//! either `dunga-pin.json` or the Dunga checkout's `HEAD` changes.
const std = @import("std");
const Io = std.Io;

const DungaPin = struct {
    repository: []const u8,
    revision: []const u8,
};

fn isHexSha40(s: []const u8) bool {
    if (s.len != 40) return false;
    for (s) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.log.err(fmt, args);
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        fail("usage: verify-dunga-pin <dunga-pin.json> <dunga-path>", .{});
    }
    const pin_path = args[1];
    const dunga_path = args[2];

    const raw = Io.Dir.cwd().readFileAlloc(io, pin_path, arena, .limited(16 * 1024)) catch |err| {
        fail("failed to read '{s}': {s}", .{ pin_path, @errorName(err) });
    };
    const parsed = std.json.parseFromSlice(DungaPin, arena, raw, .{}) catch |err| {
        fail("failed to parse '{s}': {s}", .{ pin_path, @errorName(err) });
    };
    const expected = parsed.value.revision;
    if (!isHexSha40(expected)) {
        fail("{s} revision must be a 40-char lowercase hex SHA, got '{s}'", .{ pin_path, expected });
    }

    const result = std.process.run(arena, io, .{
        .argv = &.{ "git", "-C", dunga_path, "rev-parse", "--verify", "HEAD" },
    }) catch |err| {
        fail("failed to run git to verify Dunga pin: {s}", .{@errorName(err)});
    };
    switch (result.term) {
        .exited => |code| if (code != 0) {
            fail("git rev-parse HEAD failed in '{s}' (exit code {d})", .{ dunga_path, code });
        },
        else => {
            fail("git rev-parse HEAD terminated abnormally in '{s}'", .{dunga_path});
        },
    }

    const actual = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (!std.mem.eql(u8, actual, expected)) {
        fail(
            "Dunga revision mismatch at '{s}': expected pinned {s}, found {s}",
            .{ dunga_path, expected, actual },
        );
    }
}
