const std = @import("std");
const Io = std.Io;

const Context = @import("Context.zig");
const files = @import("files.zig");

/// An exclusive advisory lock on a file, held across processes.
pub const InstallLock = struct {
    file: ?Io.File,

    pub const default_timeout_ms = 30_000;

    pub fn acquire(ctx: *Context, path: []const u8, timeout_ms: i64) !InstallLock {
        try files.createDir(ctx, files.parentDir(path));
        const file = Io.Dir.cwd().createFile(ctx.io, path, .{ .truncate = false }) catch |err|
            return ctx.fail("could not open install lock {s}: {t}", .{ path, err });
        errdefer file.close(ctx.io);

        const deadline: Io.Clock.Timestamp = .fromNow(ctx.io, .{
            .raw = .fromMilliseconds(timeout_ms),
            .clock = .awake,
        });
        while (true) {
            const locked = file.tryLock(ctx.io, .exclusive) catch |err|
                return ctx.fail("could not lock {s}: {t}", .{ path, err });
            if (locked) return .{ .file = file };
            if (deadline.durationFromNow(ctx.io).raw.nanoseconds <= 0)
                return ctx.fail("timed out acquiring install lock: {s}", .{path});
            try ctx.io.sleep(.fromMilliseconds(100), .awake);
        }
    }

    pub fn release(lock: *InstallLock, io: Io) void {
        const file = lock.file orelse return;
        file.unlock(io);
        file.close(io);
        lock.file = null;
    }
};
