const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;

const Context = @import("Context.zig");
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const installer = @import("installer.zig");
const json = @import("jsonutil.zig");
const layout = @import("layout.zig");
const lockfile = @import("lockfile.zig");
const namemap = @import("namemap.zig");
const InstalledSelection = installer.InstalledSelection;

const native_os = builtin.os.tag;

fn runtimeCommands(ctx: *Context, installed: InstalledSelection) ![]const []const u8 {
    var commands: std.ArrayList([]const u8) = .empty;
    switch (installed.tool.kind) {
        .nodejs => {
            try commands.append(ctx.arena, "node");
            if (mem.eql(u8, installed.version, "system") or mem.startsWith(u8, installed.version, "path:")) {
                try commands.appendSlice(ctx.arena, &.{ "npm", "npx", "corepack" });
                return commands.items;
            }
            const root = try layout.runtimeInstallDir(ctx, installed.tool, installed.version);
            const module_root = if (native_os == .windows)
                try ctx.join(&.{ root, "node_modules" })
            else
                try ctx.join(&.{ root, "lib", "node_modules" });
            if (files.fileExists(ctx, try ctx.join(&.{ module_root, "npm", "bin", "npm-cli.js" })))
                try commands.appendSlice(ctx.arena, &.{ "npm", "npx" });
            if (files.fileExists(ctx, try ctx.join(&.{ module_root, "corepack", "dist", "corepack.js" })))
                try commands.append(ctx.arena, "corepack");
        },
        .golang => try commands.appendSlice(ctx.arena, &.{ "go", "gofmt" }),
        .zig => try commands.append(ctx.arena, "zig"),
        .zls => try commands.append(ctx.arena, "zls"),
        else => {},
    }
    return commands.items;
}

fn managedShimsPath(ctx: *Context) ![]const u8 {
    return ctx.join(&.{ try layout.configRoot(ctx), "managed-shims.json" });
}

const Names = std.StringArrayHashMapUnmanaged(void);

fn loadManagedShims(ctx: *Context) !Names {
    var names: Names = .empty;
    const path = try managedShimsPath(ctx);
    if (!files.fileExists(ctx, path)) return names;
    const document = try json.parse(ctx, try files.readFile(ctx, path), path);
    if (document != .array) return ctx.invalid("invalid managed shim registry: {s}", .{path});
    for (document.array.items) |item| {
        if (item != .string) return ctx.invalid("invalid managed shim registry: {s}", .{path});
        try names.put(ctx.arena, item.string, {});
    }
    return names;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return mem.lessThan(u8, a, b);
}

fn saveManagedShims(ctx: *Context, managed: Names) !void {
    try files.createDir(ctx, try layout.configRoot(ctx));
    const names = try ctx.arena.dupe([]const u8, managed.keys());
    mem.sort([]const u8, names, {}, lessThan);
    const path = try managedShimsPath(ctx);
    const temporary = try ctx.fmt("{s}.tmp", .{path});
    try files.writeFile(ctx, temporary, try ctx.fmt("{f}\n", .{std.json.fmt(names, .{})}));
    try files.rename(ctx, temporary, path);
}

fn isLegacyManaged(ctx: *Context, command: []const u8) !bool {
    const marker = try ctx.join(&.{ try layout.shimDir(ctx), try ctx.fmt("{s}.shim", .{command}) });
    if (!files.fileExists(ctx, marker)) return false;
    return mem.find(u8, try files.readFile(ctx, marker), "# globver-managed") != null;
}

fn sameBuild(ctx: *Context, a: []const u8, b: []const u8) !bool {
    const left = try files.stat(ctx, a);
    const right = try files.stat(ctx, b);
    return left.size == right.size and left.mtime.nanoseconds == right.mtime.nanoseconds;
}

/// Windows has no exec, so every running shim keeps its dispatcher image
/// locked. Shims link to a copy owned by selever; an upgrade renames the
/// busy copy aside and moves the new one in, which Windows allows.
pub fn stageDispatcher(ctx: *Context, dispatcher: []const u8) ![]const u8 {
    const result = try layout.dispatcherPath(ctx);
    if (files.fileExists(ctx, result)) {
        const current = (files.sameFile(ctx, dispatcher, result) catch false) or
            (sameBuild(ctx, dispatcher, result) catch false);
        if (current) return result;
    }
    const directory = files.parentDir(result);
    var lock = try lockfile.InstallLock.acquire(ctx, try ctx.join(&.{ directory, "selever.lock" }), lockfile.InstallLock.default_timeout_ms);
    defer lock.release(ctx.io);
    const name = std.fs.path.basename(result);
    const old_prefix = try ctx.fmt("{s}.old-", .{name});
    const new_prefix = try ctx.fmt("{s}.new-", .{name});
    for (try files.list(ctx, directory)) |entry| {
        if (entry.kind == .file and (mem.startsWith(u8, entry.name, old_prefix) or mem.startsWith(u8, entry.name, new_prefix)))
            files.removeFile(ctx, entry.path) catch {};
    }
    if (files.fileExists(ctx, result) and (sameBuild(ctx, dispatcher, result) catch false)) return result;
    var random: [4]u8 = undefined;
    ctx.io.random(&random);
    const now = std.Io.Clock.real.now(ctx.io).toSeconds();
    const suffix = try ctx.fmt("{d}-{x}", .{ now, random });
    const staged = try ctx.fmt("{s}.new-{s}", .{ result, suffix });
    // Keeps the modification time, which sameBuild compares.
    _ = std.Io.Dir.updateFile(std.Io.Dir.cwd(), ctx.io, dispatcher, std.Io.Dir.cwd(), staged, .{}) catch |err|
        return ctx.fail("could not copy {s} to {s}: {t}", .{ dispatcher, staged, err });
    if (files.fileExists(ctx, result)) try files.rename(ctx, result, try ctx.fmt("{s}.old-{s}", .{ result, suffix }));
    try files.rename(ctx, staged, result);
    return result;
}

/// What shims link to.
fn dispatcherTarget(ctx: *Context, dispatcher: []const u8) ![]const u8 {
    if (native_os == .windows) return stageDispatcher(ctx, dispatcher);
    // The executable path resolves symlinks, so a Homebrew install yields a
    // versioned Cellar path that vanishes on upgrade. Prefer the stable PATH
    // entry that reaches the same binary, e.g. /opt/homebrew/bin/selever.
    const own_shims = try std.fs.path.resolve(ctx.arena, &.{try layout.shimDir(ctx)});
    var directories = mem.splitScalar(u8, ctx.env("PATH"), files.path_list_separator);
    while (directories.next()) |directory| {
        if (directory.len == 0) continue;
        if (files.pathsEqual(try std.fs.path.resolve(ctx.arena, &.{directory}), own_shims)) continue;
        const candidate = try ctx.join(&.{ directory, "selever" });
        if (files.fileExists(ctx, candidate) and (files.sameFile(ctx, candidate, dispatcher) catch false))
            return candidate;
    }
    return dispatcher;
}

fn ensureShim(ctx: *Context, command: []const u8, source: []const u8, already_managed: bool) !void {
    if (command.len == 0 or std.ascii.eqlIgnoreCase(command, "selever") or mem.findAny(u8, command, "/\\") != null)
        return ctx.invalid("invalid shim command: {s}", .{command});

    const shim_dir = try layout.shimDir(ctx);
    try files.createDir(ctx, shim_dir);
    const destination = try ctx.join(&.{ shim_dir, try ctx.fmt("{s}" ++ files.exe_suffix, .{command}) });

    if (files.fileExists(ctx, destination) or files.symlinkExists(ctx, destination)) {
        if (files.sameFile(ctx, source, destination) catch false) return;
        if (already_managed or try isLegacyManaged(ctx, command)) {
            try files.removeFile(ctx, destination);
            try files.removeFile(ctx, try ctx.join(&.{ shim_dir, try ctx.fmt("{s}.shim", .{command}) }));
        } else {
            return ctx.invalid("refusing to replace unmanaged shim: {s}", .{destination});
        }
    }
    try files.createSymlink(ctx, source, destination);
}

/// Links a shim to the dispatcher for every package command and every
/// runtime command the installed selections provide.
pub fn syncShims(ctx: *Context, installed: []const InstalledSelection, dispatcher: []const u8) !void {
    var lock = try lockfile.InstallLock.acquire(ctx, try ctx.join(&.{ try layout.configRoot(ctx), "managed-shims.lock" }), lockfile.InstallLock.default_timeout_ms);
    defer lock.release(ctx.io);
    var managed = try loadManagedShims(ctx);
    const source = try dispatcherTarget(ctx, dispatcher);
    var commands: std.ArrayList([]const u8) = .empty;
    try commands.appendSlice(ctx.arena, try namemap.allCommands(ctx));
    for (installed) |selection| {
        if (selection.tool.isRuntime()) try commands.appendSlice(ctx.arena, try runtimeCommands(ctx, selection));
    }
    for (commands.items) |command| {
        try ensureShim(ctx, command, source, managed.contains(command));
        try managed.put(ctx.arena, command, {});
    }
    try saveManagedShims(ctx, managed);
}
