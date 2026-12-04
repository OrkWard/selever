const std = @import("std");
const builtin = @import("builtin");

const Context = @import("Context.zig");
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const ToolId = catalog.ToolId;

/// $explicit if set, else $xdg or ~/<fallback...>, plus "selever".
fn root(ctx: *Context, explicit: []const u8, xdg: []const u8, fallback: []const []const u8) ![]const u8 {
    const value = ctx.env(explicit);
    if (value.len > 0) return files.absolute(ctx, value);
    var base = ctx.env(xdg);
    if (base.len == 0) {
        base = files.homeDir(ctx);
        for (fallback) |part| base = try ctx.join(&.{ base, part });
    }
    return ctx.join(&.{ base, "selever" });
}

pub fn dataRoot(ctx: *Context) ![]const u8 {
    return root(ctx, "SELEVER_DATA_DIR", "XDG_DATA_HOME", &.{ ".local", "share" });
}

pub fn cacheRoot(ctx: *Context) ![]const u8 {
    return root(ctx, "SELEVER_CACHE_DIR", "XDG_CACHE_HOME", &.{".cache"});
}

pub fn configRoot(ctx: *Context) ![]const u8 {
    return root(ctx, "SELEVER_CONFIG_DIR", "XDG_CONFIG_HOME", &.{".config"});
}

pub fn shimDir(ctx: *Context) ![]const u8 {
    const explicit = ctx.env("SELEVER_SHIMS_DIR");
    if (explicit.len > 0) return files.absolute(ctx, explicit);
    return ctx.join(&.{ files.homeDir(ctx), ".local", "bin" });
}

pub fn dispatcherPath(ctx: *Context) ![]const u8 {
    return ctx.join(&.{ try dataRoot(ctx), "bin", "selever" ++ files.exe_suffix });
}

/// Escapes value into a single path component.
pub fn fsComponent(ctx: *Context, value: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (value) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "-_.+", ch) != null) {
            try result.append(ctx.arena, ch);
        } else {
            try result.print(ctx.arena, "%{X:0>2}", .{ch});
        }
    }
    return result.items;
}

pub fn unfsComponent(ctx: *Context, value: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < value.len) {
        if (value[index] == '%' and index + 2 < value.len) {
            const high = std.fmt.charToDigit(value[index + 1], 16) catch null;
            const low = std.fmt.charToDigit(value[index + 2], 16) catch null;
            if (high != null and low != null) {
                try result.append(ctx.arena, (high.? << 4) | low.?);
                index += 3;
                continue;
            }
        }
        try result.append(ctx.arena, value[index]);
        index += 1;
    }
    return result.items;
}

pub fn storageName(tool: ToolId) []const u8 {
    return switch (tool.kind) {
        .nodejs => "node",
        .golang => "go",
        .java => "java",
        .zig => "zig",
        .zls => "zls",
        .msvc => "msvc",
        .gcc => "gcc",
        .llvm_mingw => "llvm-mingw",
        .npm => "npm",
        .go_package => "gopkg",
        .unknown => "unknown",
    };
}

pub fn runtimeRoot(ctx: *Context, tool: ToolId) ![]const u8 {
    if (!tool.isRuntime()) return ctx.invalid("not a runtime: {s}", .{tool.name});
    return ctx.join(&.{ try dataRoot(ctx), storageName(tool) });
}

pub fn runtimeInstallDir(ctx: *Context, tool: ToolId, version: []const u8) ![]const u8 {
    return ctx.join(&.{ try runtimeRoot(ctx, tool), try fsComponent(ctx, version) });
}

pub fn runtimeSelectorPath(ctx: *Context, tool: ToolId, selector: []const u8) ![]const u8 {
    const stored = try tool.storedSelector(ctx, selector);
    return ctx.join(&.{ try runtimeRoot(ctx, tool), try fsComponent(ctx, stored) });
}

pub fn windowsSdkInstallDir(ctx: *Context, build: []const u8) ![]const u8 {
    return ctx.join(&.{ try dataRoot(ctx), "winsdk", try fsComponent(ctx, build) });
}

pub fn packageRoot(ctx: *Context, tool: ToolId) ![]const u8 {
    if (!tool.isPackage()) return ctx.invalid("not a package: {s}", .{tool.name});
    return ctx.join(&.{ try dataRoot(ctx), storageName(tool), try fsComponent(ctx, tool.package) });
}

pub fn packageParentRoot(ctx: *Context, tool: ToolId, parent_version: []const u8) ![]const u8 {
    return ctx.join(&.{ try packageRoot(ctx, tool), try fsComponent(ctx, parent_version) });
}

pub fn packageVersionsRoot(ctx: *Context, tool: ToolId, parent_version: []const u8) ![]const u8 {
    return ctx.join(&.{ try packageParentRoot(ctx, tool, parent_version), "versions" });
}

pub fn packageSelectorsRoot(ctx: *Context, tool: ToolId, parent_version: []const u8) ![]const u8 {
    return ctx.join(&.{ try packageParentRoot(ctx, tool, parent_version), "selectors" });
}

pub fn packageInstallDir(ctx: *Context, tool: ToolId, version: []const u8, parent_version: []const u8) ![]const u8 {
    return ctx.join(&.{ try packageVersionsRoot(ctx, tool, parent_version), try fsComponent(ctx, version) });
}

pub fn packageSelectorPath(ctx: *Context, tool: ToolId, selector: []const u8, parent_version: []const u8) ![]const u8 {
    return ctx.join(&.{ try packageSelectorsRoot(ctx, tool, parent_version), try fsComponent(ctx, selector) });
}

pub fn nameMapPath(ctx: *Context) ![]const u8 {
    return ctx.join(&.{ try dataRoot(ctx), "name-map" });
}

pub fn installDir(ctx: *Context, tool: ToolId, version: []const u8, parent_version: []const u8) ![]const u8 {
    if (tool.isPackage()) {
        if (parent_version.len == 0)
            return ctx.invalid("{s} requires a {s} version", .{ tool.name, tool.parentTool() });
        return packageInstallDir(ctx, tool, version, parent_version);
    }
    return runtimeInstallDir(ctx, tool, version);
}

pub fn executableDirs(ctx: *Context, tool: ToolId, version: []const u8, parent_version: []const u8) ![]const []const u8 {
    const install = try installDir(ctx, tool, version, parent_version);
    const bin = try ctx.join(&.{ install, "bin" });
    return switch (tool.kind) {
        .nodejs => try ctx.arena.dupe([]const u8, &.{if (builtin.os.tag == .windows) install else bin}),
        .golang, .go_package, .npm, .java => try ctx.arena.dupe([]const u8, &.{bin}),
        .zig, .zls => try ctx.arena.dupe([]const u8, &.{install}),
        .msvc, .gcc, .llvm_mingw, .unknown => &.{},
    };
}
