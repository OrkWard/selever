const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;

const Context = @import("Context.zig");
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const layout = @import("layout.zig");
const namemap = @import("namemap.zig");
const processutil = @import("processutil.zig");
const resolver = @import("resolver.zig");
const toolversions = @import("toolversions.zig");
const ToolId = catalog.ToolId;

const native_os = builtin.os.tag;

pub const ResolvedCommand = struct {
    executable: []const u8,
    arguments: []const []const u8 = &.{},
    tool: []const u8,
    version: []const u8,
};

/// The command a shim was invoked as.
pub fn invocationName(ctx: *Context, path: []const u8) ![]const u8 {
    if (native_os == .windows) return std.ascii.allocLowerString(ctx.arena, std.fs.path.stem(path));
    return std.fs.path.basename(path);
}

/// The executable named command in directory; empty when there is none.
pub fn executableIn(ctx: *Context, directory: []const u8, command: []const u8) ![]const u8 {
    if (native_os == .windows) {
        for ([_][]const u8{ ".exe", ".com" }) |extension| {
            const candidate = try ctx.join(&.{ directory, try ctx.fmt("{s}{s}", .{ command, extension }) });
            if (files.isExecutableFile(ctx, candidate)) return candidate;
        }
        return "";
    }
    const candidate = try ctx.join(&.{ directory, command });
    return if (files.isExecutableFile(ctx, candidate)) candidate else "";
}

fn isOwnDispatcher(ctx: *Context, path: []const u8) bool {
    const self = std.process.executablePathAlloc(ctx.io, ctx.arena) catch return false;
    return files.sameFile(ctx, path, self) catch false;
}

/// The command found on PATH outside selever's shims.
pub fn systemExecutable(ctx: *Context, command: []const u8) ![]const u8 {
    const own_shims = try std.fs.path.resolve(ctx.arena, &.{try layout.shimDir(ctx)});
    var directories = mem.splitScalar(u8, ctx.env("PATH"), files.path_list_separator);
    while (directories.next()) |directory| {
        if (directory.len == 0) continue;
        if (files.pathsEqual(try std.fs.path.resolve(ctx.arena, &.{directory}), own_shims)) continue;
        const candidate = try executableIn(ctx, directory, command);
        if (candidate.len > 0 and !isOwnDispatcher(ctx, candidate)) return candidate;
    }
    return "";
}

fn oneOf(value: []const u8, candidates: []const []const u8) bool {
    for (candidates) |candidate| if (mem.eql(u8, value, candidate)) return true;
    return false;
}

fn handlesBuiltinCommand(tool: ToolId, command: []const u8) bool {
    return switch (tool.kind) {
        .nodejs => oneOf(command, &.{ "node", "npm", "npx", "corepack" }),
        .golang => oneOf(command, &.{ "go", "gofmt" }),
        .zig => mem.eql(u8, command, "zig"),
        .zls => mem.eql(u8, command, "zls"),
        else => false,
    };
}

fn nodeScript(ctx: *Context, root: []const u8, command: []const u8) ![]const u8 {
    const module_root = if (native_os == .windows)
        try ctx.join(&.{ root, "node_modules" })
    else
        try ctx.join(&.{ root, "lib", "node_modules" });
    if (mem.eql(u8, command, "npm")) return ctx.join(&.{ module_root, "npm", "bin", "npm-cli.js" });
    if (mem.eql(u8, command, "npx")) return ctx.join(&.{ module_root, "npm", "bin", "npx-cli.js" });
    if (mem.eql(u8, command, "corepack")) return ctx.join(&.{ module_root, "corepack", "dist", "corepack.js" });
    return "";
}

fn installedBuiltin(ctx: *Context, tool: ToolId, version: []const u8, command: []const u8) !?ResolvedCommand {
    const root = try layout.runtimeInstallDir(ctx, tool, version);
    if (tool.kind == .nodejs and oneOf(command, &.{ "npm", "npx", "corepack" })) {
        const script = try nodeScript(ctx, root, command);
        const node = try resolver.runtimeExecutable(ctx, tool, root);
        if (files.isExecutableFile(ctx, node) and files.fileExists(ctx, script)) {
            return .{
                .executable = node,
                .arguments = try ctx.arena.dupe([]const u8, &.{script}),
                .tool = tool.name,
                .version = version,
            };
        }
    }
    for (try layout.executableDirs(ctx, tool, version, "")) |directory| {
        const executable = try executableIn(ctx, directory, command);
        if (executable.len > 0) return .{ .executable = executable, .tool = tool.name, .version = version };
    }
    return null;
}

/// command in a path:<directory> selection, or in its bin directory.
pub fn pathExecutable(ctx: *Context, path_value: []const u8, command: []const u8) ![]const u8 {
    const expanded = try files.expandTilde(ctx, path_value);
    const direct = try executableIn(ctx, expanded, command);
    if (direct.len > 0) return direct;
    return executableIn(ctx, try ctx.join(&.{ expanded, "bin" }), command);
}

/// The interpreter arguments after env's own options and assignments.
fn stripEnvArguments(ctx: *Context, fields: []const []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (index < fields.len) {
        const field = fields[index];
        if (mem.eql(u8, field, "-S") or mem.eql(u8, field, "--split-string") or mem.findScalar(u8, field, '=') != null) {
            index += 1;
        } else if (mem.startsWith(u8, field, "-S") and field.len > 2) {
            try result.append(ctx.arena, field[2..]);
            index += 1;
            break;
        } else break;
    }
    try result.appendSlice(ctx.arena, fields[index..]);
    return result.items;
}

/// The node arguments of a `#!... node` script; null for anything else.
fn nodeShebang(ctx: *Context, path: []const u8) !?[]const []const u8 {
    const file = std.Io.Dir.cwd().openFile(ctx.io, path, .{}) catch return null;
    defer file.close(ctx.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(ctx.io, &.{});
    const length = reader.interface.readSliceShort(&buffer) catch return null;
    const head = buffer[0..length];
    const line = head[0 .. mem.findScalar(u8, head, '\n') orelse head.len];
    if (!mem.startsWith(u8, line, "#!")) return null;
    var fields: std.ArrayList([]const u8) = .empty;
    var tokens = mem.tokenizeAny(u8, line[2..], " \t\r");
    while (tokens.next()) |token| try fields.append(ctx.arena, try ctx.arena.dupe(u8, token));
    if (fields.items.len == 0) return null;
    var interpreter: []const []const u8 = fields.items;
    if (mem.eql(u8, std.fs.path.stem(interpreter[0]), "env")) interpreter = try stripEnvArguments(ctx, interpreter[1..]);
    if (interpreter.len == 0 or !mem.eql(u8, std.fs.path.stem(interpreter[0]), "node")) return null;
    return interpreter[1..];
}

fn resolvePackageCommand(ctx: *Context, command: []const u8, start_dir: []const u8, entry: namemap.Entry) !ResolvedCommand {
    const selections = try toolversions.visibleSelections(ctx, start_dir, "");
    const index = toolversions.findSelection(selections, entry.tool) orelse
        return ctx.invalid("{s}: {s} is not configured in tool version files", .{ command, entry.tool });
    const selection = selections[index];
    if (selection.versions.len != 1)
        return ctx.invalid("{s} requires exactly one <runtime>:<package> pair", .{entry.tool});
    const pair = try catalog.parsePackagePair(ctx, selection.versions[0]);
    const tool = ToolId.parse(entry.tool);
    const parent = tool.parent();
    const parent_version = try resolver.resolveRuntimeLocal(ctx, parent, pair.runtime);
    if (parent_version.len == 0)
        return ctx.invalid("{s}: runtime is not installed: {s} {s}", .{ command, parent.name, pair.runtime });
    const package_version = try resolver.resolvePackageLocal(ctx, tool, pair.package, parent_version);
    if (package_version.len == 0)
        return ctx.invalid("{s}: package is not installed: {s} {s}", .{ command, entry.tool, pair.package });

    const package_dir = try layout.packageInstallDir(ctx, tool, package_version, parent_version);
    // Locators use / on every platform.
    const locator = try ctx.arena.dupe(u8, entry.locator);
    mem.replaceScalar(u8, locator, '/', std.fs.path.sep);
    var executable: []const u8 = try ctx.join(&.{ package_dir, locator });
    if (native_os == .windows and !files.isExecutableFile(ctx, executable))
        executable = try executableIn(ctx, files.parentDir(executable), command);
    if (!files.isExecutableFile(ctx, executable))
        return ctx.invalid("{s}: package does not provide this command for the selected version", .{command});

    if (tool.kind == .npm) {
        if (try nodeShebang(ctx, executable)) |node_arguments| {
            const node = try resolver.runtimeExecutable(ctx, parent, try layout.runtimeInstallDir(ctx, parent, parent_version));
            return .{
                .executable = node,
                .arguments = try mem.concat(ctx.arena, []const u8, &.{ node_arguments, &.{executable} }),
                .tool = tool.name,
                .version = pair.package,
            };
        }
    }
    return .{ .executable = executable, .tool = tool.name, .version = pair.package };
}

/// What a shim named command runs from start_dir, without network.
pub fn resolveCommand(ctx: *Context, command: []const u8, start_dir: []const u8) !ResolvedCommand {
    if (try namemap.lookup(ctx, command)) |entry| return resolvePackageCommand(ctx, command, start_dir, entry);

    for (try toolversions.visibleSelections(ctx, start_dir, "")) |selection| {
        const tool = ToolId.parse(selection.name);
        if (!tool.isRuntime() or !handlesBuiltinCommand(tool, command)) continue;
        for (selection.versions) |selector| {
            if (mem.eql(u8, selector, "system")) {
                const executable = try systemExecutable(ctx, command);
                if (executable.len > 0) return .{ .executable = executable, .tool = selection.name, .version = selector };
                continue;
            }
            if (mem.startsWith(u8, selector, "path:")) {
                const executable = try pathExecutable(ctx, selector[5..], command);
                if (executable.len > 0 and !isOwnDispatcher(ctx, executable))
                    return .{ .executable = executable, .tool = selection.name, .version = selector };
                continue;
            }
            const concrete = try resolver.resolveRuntimeLocal(ctx, tool, selector);
            if (concrete.len == 0) continue;
            if (try installedBuiltin(ctx, tool, concrete, command)) |found| {
                var resolved = found;
                resolved.version = selector;
                return resolved;
            }
        }
    }
    return ctx.invalid("{s}: no matching installed version in tool version files", .{command});
}

/// Runs the resolved command and returns its exit status. POSIX replaces
/// this process instead.
pub fn runResolved(ctx: *Context, resolved: ResolvedCommand, arguments: []const []const u8) !u32 {
    if (native_os == .windows) {
        try processutil.ignoreConsoleInterrupts(ctx);
        return processutil.runCommand(ctx, resolved.executable, try mem.concat(ctx.arena, []const u8, &.{
            resolved.arguments, arguments,
        }), null);
    }
    const argv = try mem.concat(ctx.arena, []const u8, &.{ &.{resolved.executable}, resolved.arguments, arguments });
    const err = std.process.replace(ctx.io, .{ .argv = argv });
    return ctx.fail("could not run {s}: {t}", .{ resolved.executable, err });
}
