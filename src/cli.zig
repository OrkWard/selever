const std = @import("std");
const mem = std.mem;

const build_options = @import("build_options");
const Context = @import("Context.zig");
const catalog = @import("catalog.zig");
const execenv = @import("execenv.zig");
const installer = @import("installer.zig");
const processutil = @import("processutil.zig");
const resolver = @import("resolver.zig");
const shims = @import("shims.zig");
const toolversions = @import("toolversions.zig");
const ToolId = catalog.ToolId;
const ToolSelection = toolversions.ToolSelection;

pub const exit_success = 0;
pub const exit_failure = 1;
pub const exit_usage = 2;

pub const usage =
    \\Usage:
    \\  selever install [-n|--dry-run]
    \\  selever update  [-n|--dry-run]
    \\  selever list
    \\  selever ls
    \\  selever exec -- <command> [arguments...]
    \\  selever version
    \\
    \\Supported tools and selectors:
    \\  nodejs        latest | lts | lts/<codename> | <version-prefix>
    \\  golang        latest | <version-prefix>
    \\  java          latest | lts | <feature>[.<minor>[.<security>[.<patch>]]][+<build>]
    \\  zig           latest | <version-prefix>
    \\  zls           latest | <version-prefix>
    \\  msvc          <toolset>[-x64|-x86|-arm64][+<option>...], e.g. 14.44,
    \\                14.44-arm64 or 14.44+mfc+sdk=26100
    \\  gcc           <winlibs release tag>, e.g. 16.2.0posix-14.0.0-ucrt-r1
    \\  llvm-mingw    <llvm-mingw release tag>, e.g. 20261020
    \\  npm:<package> <node-selector>:<package-selector>
    \\  gopkg:<module> <go-selector>:<package-selector>
    \\
    \\nodejs, golang, java, zig and zls also accept system and path:<directory>.
    \\msvc, gcc and llvm-mingw are Windows-only and accept only full names.
    \\msvc options: atl, mfc (with ATL), mbcs (MFC multibyte libraries, with MFC)
    \\and sdk=<build> (Windows SDK, default the one Visual Studio recommends).
    \\Install adds missing options to an installed toolset; exec requires them.
    \\Version prefixes select the latest matching release; exact versions are immutable.
    \\Package selectors are passed unchanged to npm or go install.
    \\Install reuses complete local selectors. Update refreshes mutable selectors.
    \\Shim execution never installs or accesses the network.
    \\java, msvc, gcc and llvm-mingw have no shims. Exec runs a command with their
    \\environment: JAVA_HOME, CC, CXX, PATH and, for msvc, what vcvarsall sets.
;

fn parseDryRun(ctx: *Context, arguments: []const []const u8) !bool {
    if (arguments.len == 0) return false;
    if (arguments.len == 1 and (mem.eql(u8, arguments[0], "-n") or mem.eql(u8, arguments[0], "--dry-run")))
        return true;
    return ctx.invalid("expected only -n or --dry-run", .{});
}

fn runInstall(ctx: *Context, mode: installer.InstallMode, dry_run: bool) !u32 {
    const selections = try toolversions.visibleSelections(ctx, try ctx.currentDir(), "");
    if (selections.len == 0) {
        try ctx.eprint("selever: no tool version selections found", .{});
        return exit_failure;
    }
    const installed = try installer.installAll(ctx, selections, .{ .mode = mode, .dry_run = dry_run });
    if (!dry_run) {
        const dispatcher = std.process.executablePathAlloc(ctx.io, ctx.arena) catch |err|
            return ctx.fail("could not locate the selever executable: {t}", .{err});
        try shims.syncShims(ctx, installed, dispatcher);
    }
    return exit_success;
}

fn runExec(ctx: *Context, arguments: []const []const u8) !u32 {
    if (arguments.len < 2 or !mem.eql(u8, arguments[0], "--"))
        return ctx.invalid("expected exec -- <command> [arguments...]", .{});
    var environ = try processutil.currentEnvironment(ctx);
    const changes = try execenv.execEnvironment(ctx, try ctx.currentDir());
    try changes.applyTo(ctx.arena, &environ);
    try processutil.ignoreConsoleInterrupts(ctx);
    const command = try execenv.findCommand(ctx, arguments[1], environ.get("PATH") orelse "");
    return processutil.runCommand(ctx, command, arguments[2..], &environ);
}

fn selectionStatus(ctx: *Context, selection: ToolSelection) ![]const u8 {
    const tool = ToolId.parse(selection.name);
    if (!tool.isSupported()) return "unsupported";
    if (tool.isRuntime()) {
        var states: std.ArrayList(u8) = .empty;
        for (selection.versions, 0..) |selector, index| {
            if (index > 0) try states.appendSlice(ctx.arena, ", ");
            if (mem.eql(u8, selector, "system") or mem.startsWith(u8, selector, "path:")) {
                try states.print(ctx.arena, "{s} external", .{selector});
                continue;
            }
            const concrete = try resolver.resolveRuntimeLocal(ctx, tool, selector);
            if (concrete.len == 0) {
                try states.print(ctx.arena, "{s} missing", .{selector});
            } else if (mem.eql(u8, concrete, selector)) {
                try states.print(ctx.arena, "{s} installed", .{selector});
            } else {
                try states.print(ctx.arena, "{s} -> {s} installed", .{ selector, concrete });
            }
        }
        return states.items;
    }

    if (selection.versions.len != 1) return "invalid: expected one runtime:package pair";
    const pair = try catalog.parsePackagePair(ctx, selection.versions[0]);
    const parent_version = try resolver.resolveRuntimeLocal(ctx, tool.parent(), pair.runtime);
    if (parent_version.len == 0) return ctx.fmt("{s}:{s} missing runtime", .{ pair.runtime, pair.package });
    const package_version = try resolver.resolvePackageLocal(ctx, tool, pair.package, parent_version);
    if (package_version.len == 0)
        return ctx.fmt("{s} -> {s}, {s} missing", .{ pair.runtime, parent_version, pair.package });
    return ctx.fmt("{s} -> {s}, {s} -> {s} installed", .{ pair.runtime, parent_version, pair.package, package_version });
}

fn runList(ctx: *Context) !u32 {
    const current = try ctx.currentDir();
    const documents = try toolversions.discover(ctx, current, "");
    const selections = try toolversions.visibleSelections(ctx, current, "");
    try ctx.print("tool version files", .{});
    if (documents.len == 0) try ctx.print("  (none)", .{});
    for (documents) |document| try ctx.print("  {s}", .{document.path});

    try ctx.print("active", .{});
    if (selections.len == 0) try ctx.print("  (none)", .{});
    for (selections) |selection|
        try ctx.print("  {s}  {s}  [{s}]", .{ selection.name, try selectionStatus(ctx, selection), selection.source });

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var shadowed: std.ArrayList(ToolSelection) = .empty;
    for (documents) |document| {
        for (document.selections) |selection| {
            if ((try seen.getOrPut(ctx.arena, selection.name)).found_existing) try shadowed.append(ctx.arena, selection);
        }
    }
    if (shadowed.items.len > 0) {
        try ctx.print("shadowed", .{});
        for (shadowed.items) |selection| {
            const versions = try mem.join(ctx.arena, " ", selection.versions);
            try ctx.print("  {s} {s}  [{s}]", .{ selection.name, versions, selection.source });
        }
    }
    return exit_success;
}

fn runCommand(ctx: *Context, arguments: []const []const u8) !u32 {
    if (arguments.len == 0) {
        try ctx.print("{s}", .{usage});
        return exit_success;
    }
    const command = arguments[0];
    const rest = arguments[1..];
    if (mem.eql(u8, command, "install")) return runInstall(ctx, .install, try parseDryRun(ctx, rest));
    if (mem.eql(u8, command, "update")) return runInstall(ctx, .update, try parseDryRun(ctx, rest));
    if (mem.eql(u8, command, "list") or mem.eql(u8, command, "ls")) {
        if (rest.len != 0) return ctx.invalid("list accepts no arguments", .{});
        return runList(ctx);
    }
    if (mem.eql(u8, command, "exec")) return runExec(ctx, rest);
    if (mem.eql(u8, command, "version") or mem.eql(u8, command, "-V") or mem.eql(u8, command, "--version")) {
        if (rest.len != 0) return ctx.invalid("version accepts no arguments", .{});
        try ctx.print("selever {s}", .{build_options.version});
        return exit_success;
    }
    if (mem.eql(u8, command, "-h") or mem.eql(u8, command, "--help")) {
        if (rest.len != 0) return ctx.invalid("help accepts no arguments", .{});
        try ctx.print("{s}", .{usage});
        return exit_success;
    }
    try ctx.eprint("{s}", .{usage});
    return exit_usage;
}

/// Runs a selever subcommand. Invalid requests exit with exit_usage; other
/// errors are the caller's to report.
pub fn run(ctx: *Context, arguments: []const []const u8) !u32 {
    return runCommand(ctx, arguments) catch |err| switch (err) {
        error.Invalid => {
            try ctx.eprint("selever: {s}", .{ctx.describe(err)});
            return exit_usage;
        },
        else => return err,
    };
}
