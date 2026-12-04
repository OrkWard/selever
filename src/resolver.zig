const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const Value = std.json.Value;

const Context = @import("Context.zig");
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const json = @import("jsonutil.zig");
const layout = @import("layout.zig");
const msvc = @import("msvc.zig");
const transport = @import("transport.zig");
const ToolId = catalog.ToolId;

const native_os = builtin.os.tag;

const node_index_url = "https://nodejs.org/dist/index.json";
pub const go_index_url = "https://go.dev/dl/?mode=json&include=all";
pub const java_api_base = "https://api.adoptium.net/v3";
pub const java_page_size = 50;
pub const zig_index_url = "https://ziglang.org/download/index.json";
pub const zls_index_url = "https://releases.zigtools.org/v1/zls/index.json";

/// The executable that shows a runtime is installed; empty for msvc.
pub fn runtimeExecutable(ctx: *Context, tool: ToolId, root: []const u8) ![]const u8 {
    const suffix = files.exe_suffix;
    return switch (tool.kind) {
        .nodejs => if (native_os == .windows)
            ctx.join(&.{ root, "node.exe" })
        else
            ctx.join(&.{ root, "bin", "node" }),
        .golang => ctx.join(&.{ root, "bin", "go" ++ suffix }),
        .java => ctx.join(&.{ root, "bin", "java" ++ suffix }),
        .zig => ctx.join(&.{ root, "zig" ++ suffix }),
        .zls => ctx.join(&.{ root, "zls" ++ suffix }),
        .gcc => ctx.join(&.{ root, "bin", "gcc" ++ suffix }),
        .llvm_mingw => ctx.join(&.{ root, "bin", "clang" ++ suffix }),
        else => "",
    };
}

pub fn runtimeComplete(ctx: *Context, tool: ToolId, version: []const u8) !bool {
    const root = try layout.runtimeInstallDir(ctx, tool, version);
    if (tool.kind == .msvc) return msvc.complete(ctx, root);
    const executable = try runtimeExecutable(ctx, tool, root);
    if (executable.len == 0 or !files.isExecutableFile(ctx, executable)) return false;
    if (tool.kind == .java)
        return files.isExecutableFile(ctx, try ctx.join(&.{ root, "bin", "javac" ++ files.exe_suffix }));
    return true;
}

fn javaPlatform(ctx: *Context) ![]const u8 {
    return switch (native_os) {
        .windows => "windows",
        .macos => "mac",
        .linux => "linux",
        else => ctx.invalid("unsupported Java platform", .{}),
    };
}

fn javaArchitecture(ctx: *Context) ![]const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "x64",
        .aarch64 => "aarch64",
        else => ctx.invalid("unsupported Java architecture: {t}", .{builtin.cpu.arch}),
    };
}

pub fn javaFeatureReleasesUrl(ctx: *Context, feature: i64, page: usize) ![]const u8 {
    return ctx.fmt(java_api_base ++ "/assets/feature_releases/{d}/ga" ++
        "?architecture={s}&heap_size=normal&image_type=jdk&jvm_impl=hotspot&os={s}" ++
        "&page={d}&page_size={d}&project=jdk&sort_order=DESC&vendor=eclipse", .{
        feature, try javaArchitecture(ctx), try javaPlatform(ctx), page, java_page_size,
    });
}

/// The concrete version of an Adoptium release, e.g. 21.0.8+9.
pub fn javaVersion(ctx: *Context, release: Value) ![]const u8 {
    const version = json.get(release, "version_data") orelse json.get(release, "version");
    var result: std.ArrayList(u8) = .empty;
    try result.print(ctx.arena, "{d}", .{json.integer(json.get(version, "major"))});
    if (json.has(version, "minor"))
        try result.print(ctx.arena, ".{d}", .{json.integer(json.get(version, "minor"))});
    if (json.has(version, "security"))
        try result.print(ctx.arena, ".{d}", .{json.integer(json.get(version, "security"))});
    const patch = json.integer(json.get(version, "patch"));
    if (patch > 0) try result.print(ctx.arena, ".{d}", .{patch});
    if (json.has(version, "build"))
        try result.print(ctx.arena, "+{d}", .{json.integer(json.get(version, "build"))});
    return result.items;
}

pub fn packageComplete(ctx: *Context, tool: ToolId, version: []const u8, parent_version: []const u8) !bool {
    const bin = try ctx.join(&.{ try layout.packageInstallDir(ctx, tool, version, parent_version), "bin" });
    for (try files.list(ctx, bin)) |entry| {
        if ((entry.kind == .file or entry.kind == .link_to_file) and files.isExecutableFile(ctx, entry.path))
            return true;
    }
    return false;
}

/// The version a selector link in versions_root points at; empty when path
/// is no such link.
fn resolvedLinkVersion(ctx: *Context, path: []const u8, versions_root: []const u8) ![]const u8 {
    if (!files.symlinkExists(ctx, path)) return "";
    const stored = try files.readLink(ctx, path);
    const target = try std.fs.path.resolve(ctx.arena, &.{ files.parentDir(path), stored });
    const root = try files.absolute(ctx, versions_root);
    if (!files.pathsEqual(files.parentDir(target), root)) return "";
    return layout.unfsComponent(ctx, std.fs.path.basename(target));
}

/// The installed version a runtime selector refers to, without network;
/// empty when there is none.
pub fn resolveRuntimeLocal(ctx: *Context, tool: ToolId, selector: []const u8) ![]const u8 {
    const path = try layout.runtimeSelectorPath(ctx, tool, selector);
    var result: []const u8 = "";
    if (files.symlinkExists(ctx, path)) {
        result = try resolvedLinkVersion(ctx, path, try layout.runtimeRoot(ctx, tool));
    } else if (files.dirExists(ctx, path)) {
        result = try tool.storedSelector(ctx, selector);
    }
    if (result.len > 0 and !try runtimeComplete(ctx, tool, result)) return "";
    // The toolset alone is not enough when the selector asks for components.
    if (result.len > 0 and tool.kind == .msvc and !try msvc.completeWith(
        ctx,
        try layout.runtimeInstallDir(ctx, tool, result),
        try catalog.parseMsvcSelector(ctx, selector),
    )) return "";
    return result;
}

pub fn resolvePackageLocal(ctx: *Context, tool: ToolId, selector: []const u8, parent_version: []const u8) ![]const u8 {
    const result = try resolvedLinkVersion(
        ctx,
        try layout.packageSelectorPath(ctx, tool, selector, parent_version),
        try layout.packageVersionsRoot(ctx, tool, parent_version),
    );
    if (result.len > 0 and !try packageComplete(ctx, tool, result, parent_version)) return "";
    return result;
}

/// The dotted numbers before any - or +; empty unless every part is one.
fn numericParts(ctx: *Context, value: []const u8) ![]u64 {
    const core = value[0 .. mem.findAny(u8, value, "-+") orelse value.len];
    var parts: std.ArrayList(u64) = .empty;
    var fields = mem.splitScalar(u8, core, '.');
    while (fields.next()) |field| {
        if (field.len == 0) return &.{};
        const number = std.fmt.parseUnsigned(u64, field, 10) catch return &.{};
        try parts.append(ctx.arena, number);
    }
    return parts.items;
}

pub fn isConcreteVersion(ctx: *Context, value: []const u8) !bool {
    return (try numericParts(ctx, value)).len >= 3;
}

fn compareVersions(ctx: *Context, a: []const u8, b: []const u8) !std.math.Order {
    const left = try numericParts(ctx, a);
    const right = try numericParts(ctx, b);
    if (left.len == 0 or right.len == 0) return mem.order(u8, a, b);
    for (0..@max(left.len, right.len)) |index| {
        const l = if (index < left.len) left[index] else 0;
        const r = if (index < right.len) right[index] else 0;
        if (l != r) return std.math.order(l, r);
    }
    const left_prerelease = mem.findScalar(u8, a, '-') != null;
    const right_prerelease = mem.findScalar(u8, b, '-') != null;
    if (left_prerelease != right_prerelease) return if (left_prerelease) .lt else .gt;
    return mem.order(u8, a, b);
}

/// 1 and 1.2 for 1.2.3.
fn numericPrefixes(ctx: *Context, version: []const u8) ![]const []const u8 {
    const parts = try numericParts(ctx, version);
    if (parts.len < 2) return &.{};
    var prefixes: std.ArrayList([]const u8) = .empty;
    for (1..parts.len) |count| {
        var prefix: std.ArrayList(u8) = .empty;
        for (parts[0..count], 0..) |part, index| {
            if (index > 0) try prefix.append(ctx.arena, '.');
            try prefix.print(ctx.arena, "{d}", .{part});
        }
        try prefixes.append(ctx.arena, prefix.items);
    }
    return prefixes.items;
}

fn replaceLink(ctx: *Context, path: []const u8, target: []const u8) !void {
    const directory = files.parentDir(path);
    try files.createDir(ctx, directory);
    var random: [4]u8 = undefined;
    ctx.io.random(&random);
    const temporary = try ctx.fmt("{s}.tmp-{x}", .{ path, random });
    try files.removeFile(ctx, temporary);
    try files.createSymlink(ctx, try files.relative(ctx, target, directory), temporary);
    if ((files.fileExists(ctx, path) or files.dirExists(ctx, path)) and !files.symlinkExists(ctx, path)) {
        try files.removeFile(ctx, temporary);
        return ctx.invalid("refusing to replace non-link selector: {s}", .{path});
    }
    try files.rename(ctx, temporary, path);
}

fn updateNumericLink(ctx: *Context, tool: ToolId, selector: []const u8, concrete: []const u8) !void {
    const existing = try resolveRuntimeLocal(ctx, tool, selector);
    if (existing.len > 0 and try compareVersions(ctx, existing, concrete) != .lt) return;
    try replaceLink(
        ctx,
        try layout.runtimeSelectorPath(ctx, tool, selector),
        try layout.runtimeInstallDir(ctx, tool, concrete),
    );
}

/// Points the selector, and the numeric prefixes of concrete unless they
/// already reach something newer, at the concrete install.
pub fn createRuntimeLinks(ctx: *Context, tool: ToolId, selector: []const u8, concrete: []const u8) !void {
    for (try numericPrefixes(ctx, concrete)) |prefix| try updateNumericLink(ctx, tool, prefix, concrete);
    if (!mem.eql(u8, selector, concrete)) {
        try replaceLink(
            ctx,
            try layout.runtimeSelectorPath(ctx, tool, selector),
            try layout.runtimeInstallDir(ctx, tool, concrete),
        );
    }
}

pub fn createPackageLink(ctx: *Context, tool: ToolId, selector: []const u8, concrete: []const u8, parent_version: []const u8) !void {
    try replaceLink(
        ctx,
        try layout.packageSelectorPath(ctx, tool, selector, parent_version),
        try layout.packageInstallDir(ctx, tool, concrete, parent_version),
    );
}

fn matchesNumericSelector(ctx: *Context, version: []const u8, selector: []const u8) !bool {
    const query = try numericParts(ctx, selector);
    const candidate = try numericParts(ctx, version);
    if (query.len == 0 or query.len > candidate.len) return false;
    return mem.eql(u64, query, candidate[0..query.len]);
}

fn resolveNode(ctx: *Context, selector: []const u8) ![]const u8 {
    if (mem.startsWith(u8, selector, "v"))
        return ctx.invalid("nodejs selectors must not use a leading v: {s}", .{selector});
    if (try isConcreteVersion(ctx, selector)) return selector;

    const index = try json.parse(ctx, try transport.fetchText(ctx, node_index_url), node_index_url);
    const lower = try std.ascii.allocLowerString(ctx.arena, selector);
    for (json.items(index)) |release| {
        var version = json.string(json.get(release, "version"));
        if (mem.startsWith(u8, version, "v")) version = version[1..];
        if (mem.findScalar(u8, version, '-') != null) continue;
        const lts = json.get(release, "lts");
        const matches = if (mem.eql(u8, lower, "latest"))
            true
        else if (mem.eql(u8, lower, "lts"))
            json.isString(lts)
        else if (mem.startsWith(u8, lower, "lts/"))
            json.isString(lts) and std.ascii.eqlIgnoreCase(json.string(lts), selector[4..])
        else
            try matchesNumericSelector(ctx, version, selector);
        if (matches) return version;
    }
    return ctx.invalid("nodejs release not found: {s}", .{selector});
}

/// The first stable release matching latest or a version prefix. The index
/// lists release candidates and betas ahead of the releases they precede.
pub fn newestGoRelease(ctx: *Context, index: Value, selector: []const u8) ![]const u8 {
    for (json.items(index)) |release| {
        if (!json.boolean(json.get(release, "stable"))) continue;
        var version = json.string(json.get(release, "version"));
        if (mem.startsWith(u8, version, "go")) version = version[2..];
        if (mem.eql(u8, selector, "latest") or try matchesNumericSelector(ctx, version, selector))
            return version;
    }
    return ctx.invalid("golang release not found: {s}", .{selector});
}

fn resolveGo(ctx: *Context, selector: []const u8) ![]const u8 {
    if (mem.startsWith(u8, selector, "go"))
        return ctx.invalid("golang selectors must not use a leading go: {s}", .{selector});
    if (try isConcreteVersion(ctx, selector)) return selector;
    const index = try json.parse(ctx, try transport.fetchText(ctx, go_index_url), go_index_url);
    return newestGoRelease(ctx, index, selector);
}

fn normalizedJavaSelector(selector: []const u8) []const u8 {
    for ([_][]const u8{ "temurin-", "jdk-" }) |prefix| {
        if (mem.startsWith(u8, selector, prefix)) return selector[prefix.len..];
    }
    return selector;
}

fn isLatestOrLts(selector: []const u8) bool {
    return std.ascii.eqlIgnoreCase(selector, "latest") or std.ascii.eqlIgnoreCase(selector, "lts");
}

fn javaFeature(ctx: *Context, selector: []const u8) !i64 {
    if (isLatestOrLts(selector)) {
        const url = java_api_base ++ "/info/available_releases";
        const info = try json.parse(ctx, try transport.fetchText(ctx, url), url);
        const key = if (std.ascii.eqlIgnoreCase(selector, "lts")) "most_recent_lts" else "most_recent_feature_release";
        return json.integer(json.get(info, key));
    }
    const parts = try numericParts(ctx, selector);
    if (parts.len == 0) return ctx.invalid("invalid Java selector: {s}", .{selector});
    return @intCast(parts[0]);
}

fn resolveJava(ctx: *Context, selector: []const u8) ![]const u8 {
    const normalized = normalizedJavaSelector(selector);
    if (mem.findScalar(u8, normalized, '+') != null) return normalized;
    const feature = try javaFeature(ctx, normalized);
    for (0..100) |page| {
        const url = try javaFeatureReleasesUrl(ctx, feature, page);
        const releases = json.items(try json.parse(ctx, try transport.fetchText(ctx, url), url));
        if (releases.len == 0) break;
        for (releases) |release| {
            const version = try javaVersion(ctx, release);
            if (isLatestOrLts(normalized) or try matchesNumericSelector(ctx, version, normalized))
                return version;
        }
        if (releases.len < java_page_size) break;
    }
    return ctx.invalid("Java release not found: {s}", .{selector});
}

/// The newest release matching latest or a version prefix. master is a
/// development build, installable only by its exact version.
pub fn newestZigStyleRelease(ctx: *Context, index: Value, selector: []const u8) ![]const u8 {
    var newest: []const u8 = "";
    for (json.keys(index)) |name| {
        if (mem.eql(u8, name, "master")) continue;
        if (!mem.eql(u8, selector, "latest") and !try matchesNumericSelector(ctx, name, selector)) continue;
        if (newest.len == 0 or try compareVersions(ctx, name, newest) == .gt) newest = name;
    }
    if (newest.len == 0) return ctx.invalid("release not found: {s}", .{selector});
    return newest;
}

fn resolveZigStyle(ctx: *Context, selector: []const u8, index_url: []const u8) ![]const u8 {
    if (try isConcreteVersion(ctx, selector)) return selector;
    const index = try json.parse(ctx, try transport.fetchText(ctx, index_url), index_url);
    return newestZigStyleRelease(ctx, index, selector);
}

/// The concrete version to install for a selector; may use the network.
pub fn resolveInstallVersion(ctx: *Context, tool: ToolId, selector: []const u8) ![]const u8 {
    if (selector.len == 0) return ctx.invalid("empty version selector for {s}", .{tool.name});
    return switch (tool.kind) {
        .nodejs => resolveNode(ctx, selector),
        .golang => resolveGo(ctx, selector),
        .java => resolveJava(ctx, selector),
        .zig => resolveZigStyle(ctx, selector, zig_index_url),
        .zls => resolveZigStyle(ctx, selector, zls_index_url),
        // Full names only: no latest, no prefixes, nothing to look up.
        .msvc, .gcc, .llvm_mingw => tool.storedSelector(ctx, selector),
        else => ctx.invalid("not a runtime: {s}", .{tool.name}),
    };
}
