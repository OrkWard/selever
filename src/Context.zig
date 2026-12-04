//! What every operation needs: memory, I/O, the environment, the output
//! streams and the message of the error being returned.

const Context = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// selever runs briefly, so everything it allocates lives until it exits.
arena: Allocator,
io: Io,
environ: *std.process.Environ.Map,
stdout: *Io.Writer,
stderr: *Io.Writer,
/// Describes the error.Invalid or error.Failed being returned.
message: ?[]const u8 = null,

/// error.Invalid is a bad request: configuration, selectors or arguments.
/// error.Failed is everything else that went wrong.
pub const Error = error{ Invalid, Failed };

pub fn invalid(ctx: *Context, comptime format: []const u8, args: anytype) error{Invalid} {
    ctx.message = std.fmt.allocPrint(ctx.arena, format, args) catch "out of memory";
    return error.Invalid;
}

pub fn fail(ctx: *Context, comptime format: []const u8, args: anytype) error{Failed} {
    ctx.message = std.fmt.allocPrint(ctx.arena, format, args) catch "out of memory";
    return error.Failed;
}

/// The message for err, which may have come without one.
pub fn describe(ctx: *const Context, err: anyerror) []const u8 {
    return switch (err) {
        error.Invalid, error.Failed => ctx.message orelse @errorName(err),
        else => @errorName(err),
    };
}

/// The variable's value; empty when unset.
pub fn env(ctx: *const Context, name: []const u8) []const u8 {
    return ctx.environ.get(name) orelse "";
}

pub fn fmt(ctx: *const Context, comptime format: []const u8, args: anytype) Allocator.Error![]u8 {
    return std.fmt.allocPrint(ctx.arena, format, args);
}

/// Joins path components with the native separator.
pub fn join(ctx: *const Context, parts: []const []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(ctx.arena, parts);
}

/// Writes a line to stdout and flushes it, so it stays ordered with the
/// output of child processes.
pub fn print(ctx: *Context, comptime format: []const u8, args: anytype) !void {
    try ctx.stdout.print(format ++ "\n", args);
    try ctx.stdout.flush();
}

pub fn eprint(ctx: *Context, comptime format: []const u8, args: anytype) !void {
    try ctx.stderr.print(format ++ "\n", args);
    try ctx.stderr.flush();
}

pub fn currentDir(ctx: *const Context) ![]u8 {
    return std.process.currentPathAlloc(ctx.io, ctx.arena);
}
