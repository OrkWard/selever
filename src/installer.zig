const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const Value = std.json.Value;

const Context = @import("Context.zig");
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const json = @import("jsonutil.zig");
const layout = @import("layout.zig");
const lockfile = @import("lockfile.zig");
const msvc = @import("msvc.zig");
const namemap = @import("namemap.zig");
const processutil = @import("processutil.zig");
const resolver = @import("resolver.zig");
const toolversions = @import("toolversions.zig");
const transport = @import("transport.zig");
const ToolId = catalog.ToolId;
const ToolSelection = toolversions.ToolSelection;
const InstallLock = lockfile.InstallLock;

const native_os = builtin.os.tag;
const node_index_base = "https://nodejs.org/dist";

/// update refreshes selectors; install reuses every complete local selector.
pub const InstallMode = enum { install, update };

pub const InstallOptions = struct {
    mode: InstallMode = .install,
    dry_run: bool = false,
};

pub const InstalledSelection = struct {
    tool: ToolId,
    request: []const u8,
    version: []const u8,
    parent_version: []const u8 = "",
};

const archive_extension = if (native_os == .windows) ".zip" else ".tar.gz";

fn nodePlatform(ctx: *Context) ![]const u8 {
    return switch (native_os) {
        .windows => "win",
        .macos => "darwin",
        .linux => "linux",
        else => ctx.invalid("unsupported Node.js platform", .{}),
    };
}

fn nodeArchitecture(ctx: *Context) ![]const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "x64",
        .aarch64 => "arm64",
        else => ctx.invalid("unsupported Node.js architecture: {t}", .{builtin.cpu.arch}),
    };
}

fn goPlatform(ctx: *Context) ![]const u8 {
    return switch (native_os) {
        .windows => "windows",
        .macos => "darwin",
        .linux => "linux",
        else => ctx.invalid("unsupported Go platform", .{}),
    };
}

fn goArchitecture(ctx: *Context) ![]const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "amd64",
        .aarch64 => "arm64",
        else => ctx.invalid("unsupported Go architecture: {t}", .{builtin.cpu.arch}),
    };
}

fn zigPlatform(ctx: *Context) ![]const u8 {
    const architecture = switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => return ctx.invalid("unsupported Zig architecture: {t}", .{builtin.cpu.arch}),
    };
    const platform = switch (native_os) {
        .windows => "windows",
        .macos => "macos",
        .linux => "linux",
        else => return ctx.invalid("unsupported Zig platform", .{}),
    };
    return ctx.fmt("{s}-{s}", .{ architecture, platform });
}

fn nodeBin(ctx: *Context, root: []const u8) ![]const u8 {
    return if (native_os == .windows) root else ctx.join(&.{ root, "bin" });
}

fn cachedText(ctx: *Context, url: []const u8, namespace: []const u8, name: []const u8) ![]u8 {
    const path = try ctx.join(&.{ try layout.cacheRoot(ctx), namespace, name });
    try transport.download(ctx, url, path);
    return files.readFile(ctx, path);
}

fn checksumFromLines(ctx: *Context, content: []const u8, archive_name: []const u8) ![]const u8 {
    var lines = mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        var fields: std.ArrayList([]const u8) = .empty;
        var tokens = mem.tokenizeAny(u8, line, " \t\r");
        while (tokens.next()) |token| try fields.append(ctx.arena, token);
        if (fields.items.len >= 2 and mem.eql(u8, mem.trim(u8, fields.items[fields.items.len - 1], "*"), archive_name))
            return fields.items[0];
    }
    return ctx.invalid("checksum not found for {s}", .{archive_name});
}

fn acquireLock(ctx: *Context, install_dir: []const u8) !InstallLock {
    return InstallLock.acquire(ctx, try ctx.fmt("{s}.lock", .{install_dir}), InstallLock.default_timeout_ms);
}

const Archive = struct {
    url: []const u8,
    name: []const u8,
    checksum: []const u8,
    strip_top_dir: bool = true,
    nested_root: []const u8 = "",
};

fn installArchive(ctx: *Context, tool: ToolId, version: []const u8, archive: Archive) ![]const u8 {
    const destination = try layout.runtimeInstallDir(ctx, tool, version);
    if (try resolver.runtimeComplete(ctx, tool, version)) return destination;
    const path = try ctx.join(&.{ try layout.cacheRoot(ctx), tool.name, archive.name });
    try transport.verifiedDownload(ctx, archive.url, path, archive.checksum);
    try files.createDir(ctx, files.parentDir(destination));
    try transport.extractArchive(ctx, path, destination, archive.strip_top_dir, archive.nested_root);
    if (!try resolver.runtimeComplete(ctx, tool, version))
        return ctx.invalid("{s} {s} did not contain its executable", .{ tool.name, version });
    return destination;
}

fn installNode(ctx: *Context, version: []const u8) ![]const u8 {
    const tool = ToolId.parse("nodejs");
    const destination = try layout.runtimeInstallDir(ctx, tool, version);
    if (try resolver.runtimeComplete(ctx, tool, version)) return destination;
    var lock = try acquireLock(ctx, destination);
    defer lock.release(ctx.io);
    if (try resolver.runtimeComplete(ctx, tool, version)) return destination;
    const archive_name = try ctx.fmt("node-v{s}-{s}-{s}" ++ archive_extension, .{
        version, try nodePlatform(ctx), try nodeArchitecture(ctx),
    });
    const checksums = try cachedText(
        ctx,
        try ctx.fmt(node_index_base ++ "/v{s}/SHASUMS256.txt", .{version}),
        "node",
        try ctx.fmt("SHASUMS256-{s}.txt", .{try layout.fsComponent(ctx, version)}),
    );
    return installArchive(ctx, tool, version, .{
        .url = try ctx.fmt(node_index_base ++ "/v{s}/{s}", .{ version, archive_name }),
        .name = archive_name,
        .checksum = try checksumFromLines(ctx, checksums, archive_name),
    });
}

fn goChecksum(ctx: *Context, index: Value, version: []const u8, archive_name: []const u8) ![]const u8 {
    const release_name = try ctx.fmt("go{s}", .{version});
    for (json.items(index)) |release| {
        if (!mem.eql(u8, json.string(json.get(release, "version")), release_name)) continue;
        for (json.items(json.get(release, "files"))) |artifact| {
            if (mem.eql(u8, json.string(json.get(artifact, "filename")), archive_name))
                return json.string(json.get(artifact, "sha256"));
        }
    }
    return ctx.invalid("checksum not found for {s}", .{archive_name});
}

fn installGo(ctx: *Context, version: []const u8) ![]const u8 {
    const tool = ToolId.parse("golang");
    const destination = try layout.runtimeInstallDir(ctx, tool, version);
    if (try resolver.runtimeComplete(ctx, tool, version)) return destination;
    var lock = try acquireLock(ctx, destination);
    defer lock.release(ctx.io);
    if (try resolver.runtimeComplete(ctx, tool, version)) return destination;
    const archive_name = try ctx.fmt("go{s}.{s}-{s}" ++ archive_extension, .{
        version, try goPlatform(ctx), try goArchitecture(ctx),
    });
    const index_text = try cachedText(
        ctx,
        resolver.go_index_url,
        "go",
        try ctx.fmt("index-{s}.json", .{try layout.fsComponent(ctx, version)}),
    );
    const index = try json.parse(ctx, index_text, resolver.go_index_url);
    return installArchive(ctx, tool, version, .{
        .url = try ctx.fmt("https://go.dev/dl/{s}", .{archive_name}),
        .name = archive_name,
        .checksum = try goChecksum(ctx, index, version, archive_name),
    });
}

fn javaArtifact(ctx: *Context, version: []const u8) !Archive {
    const major = version[0 .. mem.findAny(u8, version, ".+") orelse version.len];
    const feature = std.fmt.parseInt(i64, major, 10) catch
        return ctx.invalid("invalid Java version: {s}", .{version});
    for (0..100) |page| {
        const url = try resolver.javaFeatureReleasesUrl(ctx, feature, page);
        const index_text = try cachedText(ctx, url, "java", try ctx.fmt("feature-{d}-{s}-{d}.json", .{
            feature, try layout.fsComponent(ctx, version), page,
        }));
        const releases = json.items(try json.parse(ctx, index_text, url));
        if (releases.len == 0) break;
        for (releases) |release| {
            if (!mem.eql(u8, try resolver.javaVersion(ctx, release), version)) continue;
            const binary = json.get(release, "binary") orelse
                (if (json.items(json.get(release, "binaries")).len > 0) json.items(json.get(release, "binaries"))[0] else null);
            const package = json.get(binary, "package");
            return .{
                .url = json.string(json.get(package, "link")),
                .name = json.string(json.get(package, "name")),
                .checksum = json.string(json.get(package, "checksum")),
                .nested_root = if (native_os == .macos) "Contents/Home" else "",
            };
        }
        if (releases.len < resolver.java_page_size) break;
    }
    return ctx.invalid("Java release not found: {s}", .{version});
}

fn installJava(ctx: *Context, version: []const u8) ![]const u8 {
    const tool = ToolId.parse("java");
    const destination = try layout.runtimeInstallDir(ctx, tool, version);
    if (try resolver.runtimeComplete(ctx, tool, version)) return destination;
    var lock = try acquireLock(ctx, destination);
    defer lock.release(ctx.io);
    if (try resolver.runtimeComplete(ctx, tool, version)) return destination;
    return installArchive(ctx, tool, version, try javaArtifact(ctx, version));
}

fn zigArtifact(ctx: *Context, index: Value, version: []const u8, platform: []const u8) !Archive {
    const release = json.get(index, version) orelse release: {
        const master = json.get(index, "master");
        if (master != null and mem.eql(u8, json.string(json.get(master, "version")), version)) break :release master.?;
        return ctx.invalid("release not found: {s}", .{version});
    };
    const artifact = json.get(release, platform) orelse
        return ctx.invalid("release {s} has no artifact for {s}", .{ version, platform });
    const url = json.string(json.get(artifact, "tarball"));
    return .{
        .url = url,
        .name = url[if (mem.findScalarLast(u8, url, '/')) |slash| slash + 1 else 0..],
        .checksum = json.string(json.get(artifact, "shasum")),
    };
}

fn installZigStyle(ctx: *Context, tool_name: []const u8, version: []const u8, index_url: []const u8, strip_top_dir: bool) ![]const u8 {
    const tool = ToolId.parse(tool_name);
    const destination = try layout.runtimeInstallDir(ctx, tool, version);
    if (try resolver.runtimeComplete(ctx, tool, version)) return destination;
    var lock = try acquireLock(ctx, destination);
    defer lock.release(ctx.io);
    if (try resolver.runtimeComplete(ctx, tool, version)) return destination;
    const index_text = try cachedText(ctx, index_url, tool_name, try ctx.fmt("index-{s}.json", .{
        try layout.fsComponent(ctx, version),
    }));
    var archive = try zigArtifact(ctx, try json.parse(ctx, index_text, index_url), version, try zigPlatform(ctx));
    archive.strip_top_dir = strip_top_dir;
    return installArchive(ctx, tool, version, archive);
}

/// Percent-encodes everything but unreserved URL characters.
fn encodeUrlComponent(ctx: *Context, value: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (value) |ch| {
        if (std.ascii.isAlphanumeric(ch) or mem.findScalar(u8, "-._~", ch) != null) {
            try result.append(ctx.arena, ch);
        } else {
            try result.print(ctx.arena, "%{X:0>2}", .{ch});
        }
    }
    return result.items;
}

/// The single asset of a release accepted by matches, with the SHA-256
/// digest GitHub publishes for it.
fn githubReleaseAsset(ctx: *Context, repository: []const u8, tag: []const u8, matches: *const fn ([]const u8, []const u8) bool, expected: []const u8) !Archive {
    const url = try ctx.fmt("https://api.github.com/repos/{s}/releases/tags/{s}", .{
        repository, try encodeUrlComponent(ctx, tag),
    });
    const response = try transport.fetchText(ctx, url);
    if (response.len == 0) return ctx.invalid("{s} has no release {s}", .{ repository, tag });
    var result: ?Archive = null;
    for (json.items(json.get(try json.parse(ctx, response, url), "assets"))) |asset| {
        const name = json.string(json.get(asset, "name"));
        if (!matches(name, expected)) continue;
        if (result != null) return ctx.invalid("{s} {s} has more than one matching asset", .{ repository, tag });
        const digest = json.string(json.get(asset, "digest"));
        if (!mem.startsWith(u8, digest, "sha256:")) return ctx.invalid("{s} has no SHA-256 digest", .{name});
        result = .{
            .url = json.string(json.get(asset, "browser_download_url")),
            .name = name,
            .checksum = digest[7..],
        };
    }
    return result orelse ctx.invalid("{s} {s} has no asset for this platform", .{ repository, tag });
}

fn isWinlibsAsset(name: []const u8, _: []const u8) bool {
    return mem.startsWith(u8, name, "winlibs-x86_64-") and mem.endsWith(u8, name, ".zip") and
        mem.find(u8, name, "-llvm-") == null;
}

fn isExpectedAsset(name: []const u8, expected: []const u8) bool {
    return mem.eql(u8, name, expected);
}

/// A winlibs release, named by its tag; the plain x86_64 build.
fn installGcc(ctx: *Context, tag: []const u8) ![]const u8 {
    if (!mem.eql(u8, try catalog.nativeArchitecture(ctx), "x64"))
        return ctx.invalid("gcc (winlibs) supports only x64 hosts", .{});
    const tool = ToolId.parse("gcc");
    const destination = try layout.runtimeInstallDir(ctx, tool, tag);
    if (try resolver.runtimeComplete(ctx, tool, tag)) return destination;
    var lock = try acquireLock(ctx, destination);
    defer lock.release(ctx.io);
    if (try resolver.runtimeComplete(ctx, tool, tag)) return destination;
    const asset = try githubReleaseAsset(ctx, "brechtsanders/winlibs_mingw", tag, isWinlibsAsset, "");
    return installArchive(ctx, tool, tag, asset);
}

/// An llvm-mingw release, named by its tag; always the ucrt build.
fn installLlvmMingw(ctx: *Context, tag: []const u8) ![]const u8 {
    const tool = ToolId.parse("llvm-mingw");
    const destination = try layout.runtimeInstallDir(ctx, tool, tag);
    if (try resolver.runtimeComplete(ctx, tool, tag)) return destination;
    var lock = try acquireLock(ctx, destination);
    defer lock.release(ctx.io);
    if (try resolver.runtimeComplete(ctx, tool, tag)) return destination;
    const native = try catalog.nativeArchitecture(ctx);
    const architecture = if (mem.eql(u8, native, "x64"))
        "x86_64"
    else if (mem.eql(u8, native, "arm64"))
        "aarch64"
    else
        "i686";
    const expected = try ctx.fmt("llvm-mingw-{s}-ucrt-{s}.zip", .{ tag, architecture });
    const asset = try githubReleaseAsset(ctx, "mstorsjo/llvm-mingw", tag, isExpectedAsset, expected);
    return installArchive(ctx, tool, tag, asset);
}

fn installRuntime(ctx: *Context, tool: ToolId, version: []const u8, selector: []const u8) ![]const u8 {
    if (tool.isCToolchain() and native_os != .windows)
        return ctx.invalid("{s} is only supported on Windows", .{tool.name});
    return switch (tool.kind) {
        .nodejs => installNode(ctx, version),
        .golang => installGo(ctx, version),
        .java => installJava(ctx, version),
        .zig => installZigStyle(ctx, "zig", version, resolver.zig_index_url, true),
        .zls => installZigStyle(ctx, "zls", version, resolver.zls_index_url, false),
        // msvc options (ATL, MFC, SDK) live in the selector, not the version.
        .msvc => msvc.install(ctx, selector),
        .gcc => installGcc(ctx, version),
        .llvm_mingw => installLlvmMingw(ctx, version),
        else => ctx.invalid("not a runtime: {s}", .{tool.name}),
    };
}

fn validatePackageName(ctx: *Context, package: []const u8) !void {
    if (package.len == 0 or std.fs.path.isAbsolute(package) or mem.findAny(u8, package, " \t\r\n") != null)
        return ctx.invalid("invalid package name: {s}", .{package});
    var parts = mem.splitAny(u8, package, "/\\");
    while (parts.next()) |part| {
        if (part.len == 0 or mem.eql(u8, part, ".") or mem.eql(u8, part, ".."))
            return ctx.invalid("invalid package name: {s}", .{package});
    }
}

fn environmentWithPath(ctx: *Context, directory: []const u8) !std.process.Environ.Map {
    var environ = try processutil.currentEnvironment(ctx);
    try environ.put("PATH", try ctx.fmt("{s}{c}{s}", .{ directory, files.path_list_separator, ctx.env("PATH") }));
    return environ;
}

const Bin = struct { name: []const u8, script: []const u8 };

fn packageBins(ctx: *Context, package: Value) ![]Bin {
    var bins: std.ArrayList(Bin) = .empty;
    const bin = json.get(package, "bin") orelse return bins.items;
    switch (bin) {
        .string => |script| {
            const package_name = json.string(json.get(package, "name"));
            const name = package_name[if (mem.findScalarLast(u8, package_name, '/')) |slash| slash + 1 else 0..];
            try bins.append(ctx.arena, .{ .name = name, .script = script });
        },
        .object => |object| {
            for (object.keys(), object.values()) |name, script| {
                if (script == .string) try bins.append(ctx.arena, .{ .name = name, .script = script.string });
            }
        },
        else => {},
    }
    return bins.items;
}

fn validBinName(name: []const u8) bool {
    return name.len > 0 and mem.findAny(u8, name, " \t\r\n/\\") == null;
}

fn safeScriptPath(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
    var parts = mem.splitAny(u8, path, "/\\");
    while (parts.next()) |part| if (mem.eql(u8, part, "..")) return false;
    return true;
}

fn createNpmBinLinks(ctx: *Context, staging: []const u8, package_dir: []const u8, bins: []const Bin) !void {
    const bin_dir = try ctx.join(&.{ staging, "bin" });
    try files.createDir(ctx, bin_dir);
    for (bins) |bin| {
        if (!validBinName(bin.name) or !safeScriptPath(bin.script))
            return ctx.invalid("invalid npm executable mapping: {s}", .{bin.name});
        const source = try ctx.join(&.{ package_dir, bin.script });
        if (!files.fileExists(ctx, source)) return ctx.invalid("npm executable does not exist: {s}", .{source});
        try files.createSymlink(ctx, try files.relative(ctx, source, bin_dir), try ctx.join(&.{ bin_dir, bin.name }));
    }
}

/// Moves a finished staging directory into place under the name-map lock.
fn publishPackage(ctx: *Context, tool: ToolId, staging: []const u8, query: []const u8, actual: []const u8, parent_version: []const u8) !void {
    const destination = try layout.packageInstallDir(ctx, tool, actual, parent_version);
    var name_map = try namemap.Transaction.begin(ctx);
    defer name_map.finish(ctx) catch {};
    try name_map.reservePackageCommands(ctx, tool, staging);
    try files.createDir(ctx, files.parentDir(destination));
    if (files.dirExists(ctx, destination)) {
        try files.removeDir(ctx, staging);
    } else {
        try files.rename(ctx, staging, destination);
    }
    try name_map.registerPackageCommands(ctx, tool);
    try resolver.createPackageLink(ctx, tool, query, actual, parent_version);
    try name_map.commit(ctx);
}

fn installNpm(ctx: *Context, tool: ToolId, query: []const u8, node_version: []const u8, force: bool) ![]const u8 {
    try validatePackageName(ctx, tool.package);
    const node_tool = ToolId.parse("nodejs");
    const node_root = try layout.runtimeInstallDir(ctx, node_tool, node_version);
    if (!try resolver.runtimeComplete(ctx, node_tool, node_version))
        return ctx.invalid("Node.js is not installed: {s}", .{node_version});

    const parent_root = try layout.packageParentRoot(ctx, tool, node_version);
    var lock = try InstallLock.acquire(ctx, try ctx.join(&.{ parent_root, ".install.lock" }), InstallLock.default_timeout_ms);
    defer lock.release(ctx.io);
    const existing = try resolver.resolvePackageLocal(ctx, tool, query, node_version);
    if (existing.len > 0 and !force) return existing;

    const staging = try ctx.join(&.{ parent_root, try ctx.fmt(".staging-{s}", .{try layout.fsComponent(ctx, query)}) });
    try files.removeDir(ctx, staging);
    try files.createDir(ctx, staging);
    errdefer files.removeDir(ctx, staging) catch {};
    try files.writeFile(ctx, try ctx.join(&.{ staging, "package.json" }), "{\"private\":true}\n");

    const npm_cli = if (native_os == .windows)
        try ctx.join(&.{ node_root, "node_modules", "npm", "bin", "npm-cli.js" })
    else
        try ctx.join(&.{ node_root, "lib", "node_modules", "npm", "bin", "npm-cli.js" });
    var environ = try environmentWithPath(ctx, try nodeBin(ctx, node_root));
    try processutil.runChecked(ctx, try resolver.runtimeExecutable(ctx, node_tool, node_root), &.{
        npm_cli,
        "install",
        "--no-audit",
        "--no-fund",
        "--no-save",
        "--prefix",
        staging,
        try ctx.fmt("{s}@{s}", .{ tool.package, query }),
    }, &environ);

    const package_dir = try ctx.join(&.{ staging, "node_modules", tool.package });
    const package_json = try ctx.join(&.{ package_dir, "package.json" });
    const document = try json.parse(ctx, try files.readFile(ctx, package_json), package_json);
    const actual = json.string(json.get(document, "version"));
    if (actual.len == 0) return ctx.invalid("{s} did not report an installed version", .{tool.package});
    const bins = try packageBins(ctx, document);
    if (bins.len == 0) return ctx.invalid("{s} declares no executables", .{tool.package});
    try createNpmBinLinks(ctx, staging, package_dir, bins);
    try files.removeFile(ctx, try ctx.join(&.{ staging, "package.json" }));
    try files.removeFile(ctx, try ctx.join(&.{ staging, "package-lock.json" }));
    try publishPackage(ctx, tool, staging, query, actual, node_version);
    return actual;
}

fn goInstalledVersion(ctx: *Context, go: []const u8, executable: []const u8, environ: *const std.process.Environ.Map) ![]const u8 {
    const output = try processutil.captureCommand(ctx, go, &.{ "version", "-m", executable }, environ);
    var lines = mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        var fields = mem.tokenizeAny(u8, line, " \t\r");
        const first = fields.next() orelse continue;
        if (!mem.eql(u8, first, "mod")) continue;
        _ = fields.next() orelse continue;
        return fields.next() orelse continue;
    }
    return ctx.invalid("could not determine Go module version for {s}", .{executable});
}

fn installGoPackage(ctx: *Context, tool: ToolId, query: []const u8, go_version: []const u8, force: bool) ![]const u8 {
    try validatePackageName(ctx, tool.package);
    const go_tool = ToolId.parse("golang");
    const go_root = try layout.runtimeInstallDir(ctx, go_tool, go_version);
    if (!try resolver.runtimeComplete(ctx, go_tool, go_version))
        return ctx.invalid("Go is not installed: {s}", .{go_version});

    const parent_root = try layout.packageParentRoot(ctx, tool, go_version);
    var lock = try InstallLock.acquire(ctx, try ctx.join(&.{ parent_root, ".install.lock" }), InstallLock.default_timeout_ms);
    defer lock.release(ctx.io);
    const existing = try resolver.resolvePackageLocal(ctx, tool, query, go_version);
    if (existing.len > 0 and !force) return existing;

    const staging = try ctx.join(&.{ parent_root, try ctx.fmt(".staging-{s}", .{try layout.fsComponent(ctx, query)}) });
    const staging_bin = try ctx.join(&.{ staging, "bin" });
    try files.removeDir(ctx, staging);
    try files.createDir(ctx, staging_bin);
    errdefer files.removeDir(ctx, staging) catch {};
    var environ = try environmentWithPath(ctx, try ctx.join(&.{ go_root, "bin" }));
    try environ.put("GOBIN", staging_bin);

    const go = try resolver.runtimeExecutable(ctx, go_tool, go_root);
    try processutil.runChecked(ctx, go, &.{ "install", try ctx.fmt("{s}@{s}", .{ tool.package, query }) }, &environ);
    var actual: []const u8 = "";
    for (try files.list(ctx, staging_bin)) |entry| {
        if (entry.kind != .file) continue;
        const version = try goInstalledVersion(ctx, go, entry.path, &environ);
        if (actual.len == 0) {
            actual = version;
        } else if (!mem.eql(u8, actual, version)) {
            return ctx.invalid("{s} produced binaries from different module versions", .{tool.package});
        }
    }
    if (actual.len == 0) return ctx.invalid("{s} produced no executables", .{tool.package});
    try publishPackage(ctx, tool, staging, query, actual, go_version);
    return actual;
}

fn report(ctx: *Context, action: []const u8, tool: []const u8, request: []const u8, resolved: []const u8) !void {
    if (resolved.len > 0 and !mem.eql(u8, resolved, request)) {
        try ctx.print("{s} {s} {s} -> {s}", .{ action, tool, request, resolved });
    } else {
        try ctx.print("{s} {s} {s}", .{ action, tool, request });
    }
}

const Installer = struct {
    ctx: *Context,
    options: InstallOptions,
    /// Concrete versions by tool name and selector, joined by \x1f.
    resolved: std.StringHashMapUnmanaged([]const u8) = .empty,
    installed: std.ArrayList(InstalledSelection) = .empty,

    fn ensureRuntime(installer: *Installer, tool: ToolId, selector: []const u8, expose: bool) ![]const u8 {
        const ctx = installer.ctx;
        const key = try ctx.fmt("{s}\x1f{s}", .{ tool.name, selector });
        if (installer.resolved.get(key)) |version| return version;

        if (mem.eql(u8, selector, "system") or mem.startsWith(u8, selector, "path:")) {
            if (tool.isCToolchain())
                return ctx.invalid("{s} accepts only full toolchain names, got {s}", .{ tool.name, selector });
            try installer.resolved.put(ctx.arena, key, selector);
            try installer.installed.append(ctx.arena, .{ .tool = tool, .request = selector, .version = selector });
            return selector;
        }

        const local = try resolver.resolveRuntimeLocal(ctx, tool, selector);
        // C toolchain names are full names, so an installed one is never refreshed.
        const refresh = installer.options.mode == .update and local.len > 0 and
            !mem.eql(u8, local, selector) and !tool.isCToolchain();
        var result = local;
        if (local.len > 0 and !refresh) {
            try report(ctx, "skip", tool.name, selector, local);
        } else {
            result = try resolver.resolveInstallVersion(ctx, tool, selector);
            const action = if (local.len > 0) "update" else "install";
            try report(ctx, if (installer.options.dry_run) try ctx.fmt("would-{s}", .{action}) else action, tool.name, selector, result);
            if (!installer.options.dry_run) {
                _ = try installRuntime(ctx, tool, result, selector);
                if (!tool.isCToolchain()) {
                    const lock_path = try ctx.join(&.{ try layout.runtimeRoot(ctx, tool), ".selectors.lock" });
                    var selector_lock = try InstallLock.acquire(ctx, lock_path, InstallLock.default_timeout_ms);
                    defer selector_lock.release(ctx.io);
                    try resolver.createRuntimeLinks(ctx, tool, selector, result);
                }
            }
        }

        try installer.resolved.put(ctx.arena, key, result);
        if (expose) try installer.installed.append(ctx.arena, .{ .tool = tool, .request = selector, .version = result });
        return result;
    }

    fn ensurePackage(installer: *Installer, tool: ToolId, selection: ToolSelection) !void {
        const ctx = installer.ctx;
        if (selection.versions.len != 1)
            return ctx.invalid("{s} requires exactly one <runtime>:<package> pair", .{selection.name});
        const pair = try catalog.parsePackagePair(ctx, selection.versions[0]);
        if (mem.eql(u8, pair.runtime, "system") or mem.startsWith(u8, pair.runtime, "path:"))
            return ctx.invalid("{s} requires a managed {s} runtime", .{ selection.name, tool.parentTool() });

        const parent_version = try installer.ensureRuntime(tool.parent(), pair.runtime, false);
        const local = try resolver.resolvePackageLocal(ctx, tool, pair.package, parent_version);
        const refresh = installer.options.mode == .update and local.len > 0 and !mem.eql(u8, local, pair.package);
        var actual = local;
        if (local.len > 0 and !refresh) {
            try report(ctx, "skip", tool.name, selection.versions[0], local);
        } else if (installer.options.dry_run) {
            try report(ctx, if (local.len > 0) "would-update" else "would-install", tool.name, selection.versions[0], "");
            actual = if (local.len > 0) local else pair.package;
        } else {
            try report(ctx, if (local.len > 0) "update" else "install", tool.name, selection.versions[0], "");
            actual = switch (tool.kind) {
                .npm => try installNpm(ctx, tool, pair.package, parent_version, refresh),
                .go_package => try installGoPackage(ctx, tool, pair.package, parent_version, refresh),
                else => actual,
            };
        }

        if (!installer.options.dry_run) try namemap.registerPackageCommands(ctx, tool);
        try installer.installed.append(ctx.arena, .{
            .tool = tool,
            .request = pair.package,
            .version = actual,
            .parent_version = parent_version,
        });
    }
};

/// Installs runtimes first, then packages, and returns what the shims
/// should expose.
pub fn installAll(ctx: *Context, selections: []const ToolSelection, options: InstallOptions) ![]InstalledSelection {
    var installer: Installer = .{ .ctx = ctx, .options = options };
    for (selections) |selection| {
        const tool = ToolId.parse(selection.name);
        if (!tool.isRuntime()) continue;
        for (selection.versions) |selector| _ = try installer.ensureRuntime(tool, selector, true);
    }
    for (selections) |selection| {
        const tool = ToolId.parse(selection.name);
        if (tool.isPackage()) try installer.ensurePackage(tool, selection);
    }
    return installer.installed.items;
}
