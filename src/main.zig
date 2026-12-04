const std = @import("std");
const builtin = @import("builtin");
const selever = @import("selever");
const Context = selever.Context;
const cli = selever.cli;
const dispatch = selever.dispatch;
const files = selever.files;
const layout = selever.layout;
const processutil = selever.processutil;
const shims = selever.shims;

/// Running selever directly picks up upgrades without a reinstall.
fn refreshDispatcher(ctx: *Context) !void {
    if (builtin.os.tag != .windows) return;
    if (!files.fileExists(ctx, try layout.dispatcherPath(ctx))) return;
    const self = try std.process.executablePathAlloc(ctx.io, ctx.arena);
    _ = shims.stageDispatcher(ctx, self) catch |err| {
        try ctx.eprint("selever: could not refresh dispatcher: {s}", .{ctx.describe(err)});
    };
}

fn run(ctx: *Context, arguments: []const []const u8) !u32 {
    const name = try dispatch.invocationName(ctx, arguments[0]);
    if (std.mem.eql(u8, name, "selever")) {
        try refreshDispatcher(ctx);
        return cli.run(ctx, arguments[1..]);
    }
    const resolved = try dispatch.resolveCommand(ctx, name, try ctx.currentDir());
    return dispatch.runResolved(ctx, resolved, arguments[1..]);
}

pub fn main(init: std.process.Init) void {
    const io = init.io;
    var stdout_buffer: [4096]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    var stderr = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);
    var ctx: Context = .{
        .arena = init.arena.allocator(),
        .io = io,
        .environ = init.environ_map,
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
    };
    const status: u32 = status: {
        const arguments = init.minimal.args.toSlice(ctx.arena) catch |err| {
            ctx.eprint("selever: {t}", .{err}) catch {};
            break :status cli.exit_failure;
        };
        break :status run(&ctx, arguments) catch |err| {
            ctx.eprint("selever: {s}", .{ctx.describe(err)}) catch {};
            break :status cli.exit_failure;
        };
    };
    ctx.stdout.flush() catch {};
    ctx.stderr.flush() catch {};
    processutil.exit(status);
}
