//! The environment `selever exec` gives a command: Java and the C toolchains
//! have no shims, so their selections only take effect through it.

const std = @import("std");
const mem = std.mem;

const Context = @import("Context.zig");
const catalog = @import("catalog.zig");
const dispatch = @import("dispatch.zig");
const environment = @import("environment.zig");
const files = @import("files.zig");
const layout = @import("layout.zig");
const msvc = @import("msvc.zig");
const resolver = @import("resolver.zig");
const toolversions = @import("toolversions.zig");
const ToolId = catalog.ToolId;
const ToolSelection = toolversions.ToolSelection;
const Changes = environment.Changes;

fn javaHome(ctx: *Context, executable: []const u8) ![]const u8 {
    var path = try files.absolute(ctx, executable);
    for (0..16) |_| {
        if (!files.symlinkExists(ctx, path)) break;
        const target = try files.readLink(ctx, path);
        path = try std.fs.path.resolve(ctx.arena, &.{ files.parentDir(path), target });
    }
    const bin = files.parentDir(path);
    if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(bin), "bin"))
        return ctx.invalid("selected java executable is not inside a JDK bin directory: {s}", .{executable});
    return files.parentDir(bin);
}

fn javaEnvironment(ctx: *Context, selection: ToolSelection) !Changes {
    const tool = ToolId.parse("java");
    var home: []const u8 = "";
    for (selection.versions) |selector| {
        if (mem.eql(u8, selector, "system")) {
            const executable = try dispatch.systemExecutable(ctx, "java");
            if (executable.len > 0) home = try javaHome(ctx, executable);
        } else if (mem.startsWith(u8, selector, "path:")) {
            const executable = try dispatch.pathExecutable(ctx, selector[5..], "java");
            if (executable.len > 0) home = try javaHome(ctx, executable);
        } else {
            const concrete = try resolver.resolveRuntimeLocal(ctx, tool, selector);
            if (concrete.len > 0) home = try layout.runtimeInstallDir(ctx, tool, concrete);
        }
        if (home.len > 0) break;
    }
    if (home.len == 0) return ctx.invalid("java: no matching installed version in tool version files", .{});
    var changes: Changes = .{};
    try changes.prepend(ctx.arena, "PATH", &.{try ctx.join(&.{ home, "bin" })});
    try changes.setVariable(ctx.arena, "JAVA_HOME", home);
    return changes;
}

fn compilerEnvironment(ctx: *Context, root: []const u8, comptime cc: []const u8, comptime cxx: []const u8) !Changes {
    const bin = try ctx.join(&.{ root, "bin" });
    var changes: Changes = .{};
    try changes.prepend(ctx.arena, "PATH", &.{bin});
    try changes.setVariable(ctx.arena, "CC", try ctx.join(&.{ bin, cc ++ files.exe_suffix }));
    try changes.setVariable(ctx.arena, "CXX", try ctx.join(&.{ bin, cxx ++ files.exe_suffix }));
    return changes;
}

fn toolchainEnvironment(ctx: *Context, tool: ToolId, selection: ToolSelection) !Changes {
    for (selection.versions) |selector| {
        const concrete = try resolver.resolveRuntimeLocal(ctx, tool, selector);
        if (concrete.len == 0) continue;
        const root = try layout.runtimeInstallDir(ctx, tool, concrete);
        switch (tool.kind) {
            .msvc => return msvc.msvcEnvironment(ctx, root, try catalog.parseMsvcSelector(ctx, selector)),
            .gcc => return compilerEnvironment(ctx, root, "gcc", "g++"),
            .llvm_mingw => return compilerEnvironment(ctx, root, "clang", "clang++"),
            else => {},
        }
    }
    return ctx.invalid("{s}: no matching installed version in tool version files", .{tool.name});
}

/// Earlier selections come first on PATH and the other lists.
pub fn execEnvironment(ctx: *Context, start_dir: []const u8) !Changes {
    var changes: Changes = .{};
    for (try toolversions.visibleSelections(ctx, start_dir, "")) |selection| {
        const tool = ToolId.parse(selection.name);
        if (tool.kind == .java) {
            try changes.merge(ctx.arena, try javaEnvironment(ctx, selection));
        } else if (tool.isCToolchain()) {
            try changes.merge(ctx.arena, try toolchainEnvironment(ctx, tool, selection));
        }
    }
    return changes;
}

/// The command as found on path_value, which is not this process's PATH.
pub fn findCommand(ctx: *Context, command: []const u8, path_value: []const u8) ![]const u8 {
    if (mem.findAny(u8, command, "/\\") != null) return command;
    var directories = mem.splitScalar(u8, path_value, files.path_list_separator);
    while (directories.next()) |directory| {
        if (directory.len == 0) continue;
        const candidate = try dispatch.executableIn(ctx, directory, command);
        if (candidate.len > 0) return candidate;
    }
    return command;
}
