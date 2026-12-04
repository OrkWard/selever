//! A sandbox per test: an arena, a copy of the environment, a temporary
//! directory and captured output.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const selever = @import("selever");
const Context = selever.Context;
const files = selever.files;

pub const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    environ: std.process.Environ.Map,
    tmp: testing.TmpDir,
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,
    ctx: Context,
    /// The absolute path of the temporary directory.
    root: []const u8,

    /// Initializes in place, since the context points into the fixture.
    pub fn init(f: *Fixture) !void {
        f.arena_state = .init(testing.allocator);
        const arena = f.arena_state.allocator();
        f.environ = try std.process.Environ.createMap(testing.environ, arena);
        f.tmp = testing.tmpDir(.{});
        f.stdout = .init(arena);
        f.stderr = .init(arena);
        f.ctx = .{
            .arena = arena,
            .io = testing.io,
            .environ = &f.environ,
            .stdout = &f.stdout.writer,
            .stderr = &f.stderr.writer,
        };
        // Nothing may fall back to the real home directory.
        for ([_][]const u8{
            "SELEVER_DATA_DIR",  "SELEVER_CONFIG_DIR", "SELEVER_SHIMS_DIR",
            "SELEVER_CACHE_DIR", "XDG_DATA_HOME",      "XDG_CONFIG_HOME",
            "XDG_CACHE_HOME",
        }) |name| _ = f.environ.swapRemove(name);
        f.root = try files.absolute(&f.ctx, try std.fs.path.join(arena, &.{
            ".zig-cache", "tmp", &f.tmp.sub_path,
        }));
        try f.environ.put(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME", try f.path(&.{"home"}));
    }

    pub fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
        f.arena_state.deinit();
    }

    /// Points the data, config and shim roots into the sandbox.
    pub fn configureRoots(f: *Fixture) !void {
        try f.environ.put("SELEVER_DATA_DIR", try f.path(&.{"data"}));
        try f.environ.put("SELEVER_CONFIG_DIR", try f.path(&.{"config"}));
        try f.environ.put("SELEVER_SHIMS_DIR", try f.path(&.{"shims"}));
    }

    pub fn path(f: *Fixture, parts: []const []const u8) ![]const u8 {
        var result: []const u8 = f.root;
        for (parts) |part| result = try f.ctx.join(&.{ result, part });
        return result;
    }

    pub fn writeFile(f: *Fixture, file: []const u8, content: []const u8) !void {
        try files.createDir(&f.ctx, files.parentDir(file));
        try files.writeFile(&f.ctx, file, content);
    }

    pub fn writeExecutable(f: *Fixture, file: []const u8, content: []const u8) !void {
        try f.writeFile(file, content);
        if (builtin.os.tag != .windows) {
            try std.Io.Dir.cwd().setFilePermissions(f.ctx.io, file, .fromMode(0o755), .{});
        }
    }
};

pub fn executableName(comptime name: []const u8) []const u8 {
    return name ++ files.exe_suffix;
}

pub fn expectStrings(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expectEqualStrings(e, a);
}
