const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Environ = std.process.Environ;
const windows = std.os.windows;

const Context = @import("Context.zig");

const native_os = builtin.os.tag;

extern "kernel32" fn SetConsoleCtrlHandler(
    handler: ?*const fn (ctrl_type: u32) callconv(.winapi) windows.BOOL,
    add: windows.BOOL,
) callconv(.winapi) windows.BOOL;

fn interruptHandler(ctrl_type: u32) callconv(.winapi) windows.BOOL {
    const ctrl_c_event = 0;
    const ctrl_break_event = 1;
    return .fromBool(ctrl_type == ctrl_c_event or ctrl_type == ctrl_break_event);
}

/// Keeps this process alive on Ctrl+C and Ctrl+Break while it waits for a
/// child: the console sends them to the child too, and the child decides.
/// Handlers are not inherited, so the child keeps the default behavior.
pub fn ignoreConsoleInterrupts(ctx: *Context) !void {
    if (native_os != .windows) return;
    if (!SetConsoleCtrlHandler(&interruptHandler, .TRUE).toBool())
        return ctx.fail("could not install the console interrupt handler", .{});
}

/// Exits with the full status; Windows status codes exceed a byte.
pub fn exit(status: u32) noreturn {
    if (native_os == .windows) windows.ntdll.RtlExitUserProcess(status);
    std.process.exit(@truncate(status));
}

/// A copy of the current environment.
pub fn currentEnvironment(ctx: *Context) !Environ.Map {
    return ctx.environ.clone(ctx.arena);
}

pub fn spawn(ctx: *Context, command: []const u8, arguments: []const []const u8, environ: ?*const Environ.Map, stdout: std.process.SpawnOptions.StdIo) !std.process.Child {
    const argv = try std.mem.concat(ctx.arena, []const u8, &.{ &.{command}, arguments });
    return std.process.spawn(ctx.io, .{
        .argv = argv,
        .environ_map = environ,
        .stdout = stdout,
    }) catch |err| ctx.fail("could not run {s}: {t}", .{ command, err });
}

/// Runs a Windows command line verbatim, for programs such as msiexec that
/// parse it their own way.
pub fn runCommandLine(ctx: *Context, application: []const u8, command_line: []const u8) !u32 {
    if (native_os != .windows) {
        return ctx.fail("{s}: command lines run only on Windows", .{application});
    } else {
        const application_w = try std.unicode.wtf8ToWtf16LeAllocZ(ctx.arena, application);
        const command_line_w = try std.unicode.wtf8ToWtf16LeAllocZ(ctx.arena, command_line);
        var startup = std.mem.zeroes(windows.STARTUPINFOW);
        startup.cb = @sizeOf(windows.STARTUPINFOW);
        var information: windows.PROCESS.INFORMATION = undefined;
        if (!windows.kernel32.CreateProcessW(
            application_w,
            command_line_w,
            null,
            null,
            .FALSE,
            .{},
            null,
            null,
            &startup,
            &information,
        ).toBool()) return ctx.fail("could not run {s}: {t}", .{ application, windows.GetLastError() });
        defer windows.CloseHandle(information.hThread);
        defer windows.CloseHandle(information.hProcess);
        _ = windows.ntdll.NtWaitForSingleObject(information.hProcess, .FALSE, null);
        return processExitStatus(information.hProcess);
    }
}

fn processExitStatus(handle: windows.HANDLE) u32 {
    var information: windows.PROCESS.BASIC_INFORMATION = undefined;
    return switch (windows.ntdll.NtQueryInformationProcess(
        handle,
        .BasicInformation,
        &information,
        @sizeOf(windows.PROCESS.BASIC_INFORMATION),
        null,
    )) {
        .SUCCESS => @backingInt(information.ExitStatus),
        else => 1,
    };
}

/// Waits for child and returns its exit status. A signal becomes 128 plus
/// its number, as in shells.
pub fn wait(ctx: *Context, child: *std.process.Child) !u32 {
    if (native_os == .windows) {
        // std truncates the exit status to a byte, so read it first.
        const handle = child.id.?;
        _ = windows.ntdll.NtWaitForSingleObject(handle, .FALSE, null);
        const status = processExitStatus(handle);
        _ = try child.wait(ctx.io);
        return status;
    }
    return switch (try child.wait(ctx.io)) {
        .exited => |code| code,
        .signal, .stopped => |signal| 128 + @as(u32, @backingInt(signal)),
        .unknown => 1,
    };
}

/// Runs command, found on this process's PATH, with stdio inherited.
pub fn runCommand(ctx: *Context, command: []const u8, arguments: []const []const u8, environ: ?*const Environ.Map) !u32 {
    var child = try spawn(ctx, command, arguments, environ, .inherit);
    return wait(ctx, &child);
}

pub fn runChecked(ctx: *Context, command: []const u8, arguments: []const []const u8, environ: ?*const Environ.Map) !void {
    const status = try runCommand(ctx, command, arguments, environ);
    if (status != 0) return ctx.fail("{s} exited with status {d}", .{ command, status });
}

pub const Captured = struct {
    status: u32,
    output: []u8,
};

/// The exit status and standard output of command.
pub fn capture(ctx: *Context, command: []const u8, arguments: []const []const u8, environ: ?*const Environ.Map) !Captured {
    var child = try spawn(ctx, command, arguments, environ, .pipe);
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(ctx.io, &buffer);
    const output = reader.interface.allocRemaining(ctx.arena, .unlimited) catch |err| {
        child.kill(ctx.io);
        return ctx.fail("could not read the output of {s}: {t}", .{ command, err });
    };
    return .{ .status = try wait(ctx, &child), .output = output };
}

/// The standard output of command; its exit status is not checked.
pub fn captureCommand(ctx: *Context, command: []const u8, arguments: []const []const u8, environ: ?*const Environ.Map) ![]u8 {
    return (try capture(ctx, command, arguments, environ)).output;
}
