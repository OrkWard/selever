//! MSVC and the Windows SDK from the Visual Studio installer manifest.
//!
//! The VS 18 stable channel lists every MSVC toolset from 14.29 on as
//! side-by-side packages, plus the current Windows SDKs. MSVC payloads are
//! VSIX (zip) files; Windows SDK payloads are MSIs with external CABs.

const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const Value = std.json.Value;

const Context = @import("Context.zig");
const catalog = @import("catalog.zig");
const environment = @import("environment.zig");
const files = @import("files.zig");
const json = @import("jsonutil.zig");
const layout = @import("layout.zig");
const lockfile = @import("lockfile.zig");
const processutil = @import("processutil.zig");
const transport = @import("transport.zig");
const MsvcSelector = catalog.MsvcSelector;
const msvc_targets = catalog.msvc_targets;

const vs_channel_url = "https://aka.ms/vs/18/stable/channel";
const vs_manifest_item = "Microsoft.VisualStudio.Manifests.VisualStudio";
const windows_sdk_record = "winsdk";
const sdk_header_architectures = [_][]const u8{ "x64", "x86", "arm64", "arm" };
const error_install_already_running = 1618;

const VsManifest = struct {
    /// Packages by lowercase id.
    packages: std.array_hash_map.String(std.ArrayList(Value)) = .empty,

    /// Prefers the language-neutral package, then en-US.
    fn lookup(manifest: VsManifest, ctx: *Context, id: []const u8) !?Value {
        const candidates = manifest.packages.get(try std.ascii.allocLowerString(ctx.arena, id)) orelse return null;
        var result: ?Value = null;
        for (candidates.items) |package| {
            const language = json.string(json.get(package, "language"));
            if (language.len == 0) return package;
            if (std.ascii.eqlIgnoreCase(language, "en-US")) result = package;
        }
        return result;
    }
};

const VsPayload = struct {
    file_name: []const u8,
    url: []const u8,
    sha256: []const u8,

    fn eql(a: VsPayload, b: VsPayload) bool {
        return mem.eql(u8, a.file_name, b.file_name) and mem.eql(u8, a.url, b.url) and
            mem.eql(u8, a.sha256, b.sha256);
    }
};

/// The dotted numbers of version; empty unless every part is one.
fn versionParts(ctx: *Context, version: []const u8) ![]u64 {
    var parts: std.ArrayList(u64) = .empty;
    var fields = mem.splitScalar(u8, version, '.');
    while (fields.next()) |field| {
        if (field.len == 0) return &.{};
        try parts.append(ctx.arena, std.fmt.parseUnsigned(u64, field, 10) catch return &.{});
    }
    return parts.items;
}

fn isNewer(ctx: *Context, candidate: []const u8, current: []const u8) !bool {
    const left = try versionParts(ctx, candidate);
    const right = try versionParts(ctx, current);
    for (0..@max(left.len, right.len)) |index| {
        const l = if (index < left.len) left[index] else 0;
        const r = if (index < right.len) right[index] else 0;
        if (l != r) return l > r;
    }
    return false;
}

fn vsCacheDir(ctx: *Context) ![]const u8 {
    return ctx.join(&.{ try layout.cacheRoot(ctx), "msvc" });
}

fn loadVsManifest(ctx: *Context) !VsManifest {
    const channel = try json.parse(ctx, try transport.fetchText(ctx, vs_channel_url), vs_channel_url);
    var item: ?Value = null;
    for (json.items(json.get(channel, "channelItems"))) |candidate| {
        if (mem.eql(u8, json.string(json.get(candidate, "id")), vs_manifest_item))
            item = json.items(json.get(candidate, "payloads"))[0];
    }
    if (item == null)
        return ctx.invalid(vs_manifest_item ++ " is missing from the Visual Studio channel", .{});
    // The served manifest does not match its declared hash, so the hash only
    // names the cache file.
    const cache = try vsCacheDir(ctx);
    const name = try ctx.fmt("{s}.vsman", .{
        try std.ascii.allocLowerString(ctx.arena, json.string(json.get(item, "sha256"))),
    });
    const path = try ctx.join(&.{ cache, name });
    try transport.download(ctx, json.string(json.get(item, "url")), path);
    for (try files.list(ctx, cache)) |old| {
        if (old.kind == .file and mem.endsWith(u8, old.name, ".vsman") and !mem.eql(u8, old.name, name))
            try files.removeFile(ctx, old.path);
    }
    const document = try json.parse(ctx, try files.readFile(ctx, path), path);
    var manifest: VsManifest = .{};
    for (json.items(json.get(document, "packages"))) |package| {
        const id = try std.ascii.allocLowerString(ctx.arena, json.string(json.get(package, "id")));
        const slot = try manifest.packages.getOrPut(ctx.arena, id);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(ctx.arena, package);
    }
    return manifest;
}

fn payloads(ctx: *Context, package: Value) ![]VsPayload {
    var result: std.ArrayList(VsPayload) = .empty;
    for (json.items(json.get(package, "payloads"))) |payload| {
        try result.append(ctx.arena, .{
            .file_name = json.string(json.get(payload, "fileName")),
            .url = json.string(json.get(payload, "url")),
            .sha256 = try std.ascii.allocLowerString(ctx.arena, json.string(json.get(payload, "sha256"))),
        });
    }
    return result.items;
}

fn baseName(file_name: []const u8) []const u8 {
    const separator = mem.findLastAny(u8, file_name, "/\\") orelse return file_name;
    return file_name[separator + 1 ..];
}

/// Payload names repeat across packages, so the cache is keyed by hash.
fn downloadPayloads(ctx: *Context, items: []const VsPayload) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    var downloads: std.ArrayList(transport.Download) = .empty;
    for (items) |payload| {
        const path = try ctx.join(&.{ try vsCacheDir(ctx), "payloads", payload.sha256, baseName(payload.file_name) });
        try paths.append(ctx.arena, path);
        try downloads.append(ctx.arena, .{ .url = payload.url, .destination = path, .sha256 = payload.sha256 });
    }
    try transport.verifiedDownloadAll(ctx, downloads.items);
    return paths.items;
}

// ---------------------------------------------------------------- MSVC

/// The newest component (e.g. 14.44.17.14) of a toolset with a native compiler.
fn msvcComponent(ctx: *Context, manifest: VsManifest, toolset: []const u8, host: []const u8) ![]const u8 {
    const prefix = "microsoft.vc.";
    const toolset_prefix = try ctx.fmt(prefix ++ "{s}.", .{toolset});
    const suffix = try ctx.fmt(".tools.host{s}.target{s}.base", .{ host, host });
    var result: []const u8 = "";
    for (manifest.packages.keys()) |id| {
        if (!mem.startsWith(u8, id, toolset_prefix) or !mem.endsWith(u8, id, suffix)) continue;
        if (id.len < prefix.len + suffix.len) continue;
        const component = id[prefix.len .. id.len - suffix.len];
        if ((try versionParts(ctx, component)).len > 0 and
            (result.len == 0 or try isNewer(ctx, component, result))) result = component;
    }
    if (result.len == 0)
        return ctx.invalid("MSVC toolset {s} is not in the Visual Studio manifest", .{toolset});
    return result;
}

fn packagePayloads(ctx: *Context, manifest: VsManifest, component: []const u8, required: []const []const u8, optional: []const []const u8) ![]VsPayload {
    var result: std.ArrayList(VsPayload) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for ([_][]const []const u8{ required, optional }, 0..) |ids, group| {
        for (ids) |id| {
            const package = try manifest.lookup(ctx, id) orelse {
                if (group == 0) return ctx.invalid("MSVC {s} is missing package {s}", .{ component, id });
                continue;
            };
            for (try payloads(ctx, package)) |payload| {
                if ((try seen.getOrPut(ctx.arena, payload.sha256)).found_existing) continue;
                try result.append(ctx.arena, payload);
            }
        }
    }
    return result.items;
}

/// ATL and MFC for every target, Spectre variants excluded. MFC's redist
/// also holds the debug DLLs that /MDd programs load.
fn atlmfcPackages(ctx: *Context, component: []const u8, request: MsvcSelector) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    const prefix = try ctx.fmt("microsoft.vc.{s}.", .{component});
    if (request.atl) try result.append(ctx.arena, try ctx.fmt("{s}atl.headers.base", .{prefix}));
    if (request.mfc) try result.append(ctx.arena, try ctx.fmt("{s}mfc.headers.base", .{prefix}));
    for (msvc_targets) |target| {
        if (request.atl) try result.append(ctx.arena, try ctx.fmt("{s}atl.{s}.base", .{ prefix, target }));
        if (request.mfc) try result.appendSlice(ctx.arena, &.{
            try ctx.fmt("{s}mfc.{s}.base", .{ prefix, target }),
            try ctx.fmt("{s}mfc.{s}.debug.base", .{ prefix, target }),
            try ctx.fmt("{s}mfc.redist.{s}.base", .{ prefix, target }),
        });
        if (request.mbcs) {
            // The x86 MBCS packages carry no architecture.
            const mbcs = if (mem.eql(u8, target, "x86"))
                try ctx.fmt("{s}mfc.mbcs", .{prefix})
            else
                try ctx.fmt("{s}mfc.mbcs.{s}", .{ prefix, target });
            try result.appendSlice(ctx.arena, &.{
                try ctx.fmt("{s}.base", .{mbcs}),
                try ctx.fmt("{s}.debug.base", .{mbcs}),
            });
        }
    }
    return result.items;
}

fn msvcPayloads(ctx: *Context, manifest: VsManifest, component: []const u8, host: []const u8, request: MsvcSelector) ![]VsPayload {
    const prefix = try ctx.fmt("microsoft.vc.{s}.", .{component});
    var required: std.ArrayList([]const u8) = .empty;
    try required.append(ctx.arena, try ctx.fmt("{s}crt.headers.base", .{prefix}));
    try required.appendSlice(ctx.arena, try atlmfcPackages(ctx, component, request));
    var optional: std.ArrayList([]const u8) = .empty;
    try optional.appendSlice(ctx.arena, &.{
        try ctx.fmt("{s}asan.headers.base", .{prefix}),
        try ctx.fmt("{s}pgo.headers.base", .{prefix}),
    });
    for (msvc_targets) |target| {
        const tools = try ctx.fmt("tools.host{s}.target{s}", .{ host, target });
        try required.appendSlice(ctx.arena, &.{
            try ctx.fmt("{s}{s}.base", .{ prefix, tools }),
            try ctx.fmt("{s}crt.{s}.desktop.base", .{ prefix, target }),
            // Also holds msvcrt.lib, oldnames.lib and the other import libraries.
            try ctx.fmt("{s}crt.{s}.store.base", .{ prefix, target }),
        });
        try optional.appendSlice(ctx.arena, &.{
            try ctx.fmt("{s}{s}.res.base", .{ prefix, tools }),
            try ctx.fmt("{s}premium.{s}.base", .{ prefix, tools }),
            try ctx.fmt("{s}pgo.{s}.base", .{ prefix, target }),
            try ctx.fmt("{s}asan.{s}.base", .{ prefix, target }),
            try ctx.fmt("{s}crt.redist.{s}.base", .{ prefix, target }),
        });
    }
    return packagePayloads(ctx, manifest, component, required.items, optional.items);
}

fn lessByLengthDescending(_: void, a: []const u8, b: []const u8) bool {
    return a.len > b.len;
}

/// VSIX entries are URL-encoded and tar keeps them literally. Renames
/// deepest-first so parent paths stay valid.
fn decodeNames(ctx: *Context, root: []const u8) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    for (try files.walk(ctx, root, true)) |relative| {
        if (mem.findScalar(u8, std.fs.path.basename(relative), '%') != null)
            try paths.append(ctx.arena, try ctx.join(&.{ root, relative }));
    }
    mem.sort([]const u8, paths.items, {}, lessByLengthDescending);
    for (paths.items) |path| {
        const decoded = std.Uri.percentDecodeInPlace(try ctx.arena.dupe(u8, std.fs.path.basename(path)));
        try files.rename(ctx, path, try ctx.join(&.{ files.parentDir(path), decoded }));
    }
}

/// VC/Tools/MSVC/<version> holding the compiler for host and target; empty
/// when there is none.
pub fn msvcToolsDir(ctx: *Context, root: []const u8, host: []const u8, target: []const u8) ![]const u8 {
    var result: []const u8 = "";
    const host_dir = try ctx.fmt("Host{s}", .{host});
    for (try files.list(ctx, try ctx.join(&.{ root, "VC", "Tools", "MSVC" }))) |entry| {
        if (entry.kind != .directory) continue;
        if (!files.fileExists(ctx, try ctx.join(&.{ entry.path, "bin", host_dir, target, "cl.exe" }))) continue;
        if (result.len == 0 or try isNewer(ctx, entry.name, std.fs.path.basename(result))) result = entry.path;
    }
    return result;
}

pub fn complete(ctx: *Context, root: []const u8) !bool {
    const native = try catalog.nativeArchitecture(ctx);
    return files.fileExists(ctx, try ctx.join(&.{ root, windows_sdk_record })) and
        (try msvcToolsDir(ctx, root, native, native)).len > 0;
}

/// Files that show the requested ATL and MFC libraries are in place.
fn atlmfcMarkers(ctx: *Context, tools: []const u8, request: MsvcSelector) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    const atlmfc = try ctx.join(&.{ tools, "atlmfc" });
    if (request.atl) try result.append(ctx.arena, try ctx.join(&.{ atlmfc, "include", "atlbase.h" }));
    if (request.mfc) try result.append(ctx.arena, try ctx.join(&.{ atlmfc, "include", "afx.h" }));
    for (msvc_targets) |target| {
        const lib = try ctx.join(&.{ atlmfc, "lib", target });
        if (request.atl) try result.append(ctx.arena, try ctx.join(&.{ lib, "atls.lib" }));
        if (request.mfc) try result.appendSlice(ctx.arena, &.{
            try ctx.join(&.{ lib, "mfc140u.lib" }),
            try ctx.join(&.{ lib, "mfc140ud.lib" }),
        });
        if (request.mbcs) try result.appendSlice(ctx.arena, &.{
            try ctx.join(&.{ lib, "mfc140.lib" }),
            try ctx.join(&.{ lib, "mfc140d.lib" }),
        });
    }
    return result.items;
}

// ---------------------------------------------------------------- Windows SDK

const component_prefix = "microsoft.visualstudio.component.windows1";

fn windowsSdkPackage(ctx: *Context, manifest: VsManifest, build: []const u8) !Value {
    const suffix = try ctx.fmt("sdk.{s}", .{build});
    for (manifest.packages.keys(), manifest.packages.values()) |id, packages| {
        if (!mem.startsWith(u8, id, component_prefix) or !mem.endsWith(u8, id, suffix)) continue;
        const dependencies = json.get(packages.items[0], "dependencies") orelse continue;
        for (json.keys(dependencies)) |dependency| {
            const package = try manifest.lookup(ctx, dependency) orelse continue;
            if ((try payloads(ctx, package)).len > 0) return package;
        }
    }
    return ctx.invalid("Windows SDK {s} is not in the Visual Studio manifest", .{build});
}

/// The SDK the C++ Build Tools workload marks as recommended.
fn defaultWindowsSdk(ctx: *Context, manifest: VsManifest) ![]const u8 {
    const workload = try manifest.lookup(ctx, "microsoft.visualstudio.workload.vctools");
    const dependencies = json.get(workload, "dependencies");
    for (json.keys(dependencies), json.values(dependencies)) |dependency, details| {
        const id = try std.ascii.allocLowerString(ctx.arena, dependency);
        if (mem.startsWith(u8, id, component_prefix) and details == .object and
            mem.eql(u8, json.string(json.get(details, "type")), "Recommended"))
        {
            return id[mem.findScalarLast(u8, id, '.').? + 1 ..];
        }
    }
    return ctx.invalid("the Visual Studio manifest recommends no Windows SDK", .{});
}

const PayloadsByName = std.array_hash_map.String(VsPayload);

fn windowsSdkInstallers(ctx: *Context, by_name: PayloadsByName) ![]VsPayload {
    var required: std.ArrayList([]const u8) = .empty;
    try required.appendSlice(ctx.arena, &.{
        "Windows SDK for Windows Store Apps Tools-x86_en-us.msi",
        "Windows SDK for Windows Store Apps Headers-x86_en-us.msi",
        "Windows SDK for Windows Store Apps Headers OnecoreUap-x86_en-us.msi",
        "Windows SDK for Windows Store Apps Libs-x86_en-us.msi",
        "Universal CRT Headers Libraries and Sources-x86_en-us.msi",
    });
    for (msvc_targets) |target|
        try required.append(ctx.arena, try ctx.fmt("Windows SDK Desktop Libs {s}-x86_en-us.msi", .{target}));
    var result: std.ArrayList(VsPayload) = .empty;
    for (required.items) |name| {
        const payload = by_name.get(try std.ascii.allocLowerString(ctx.arena, name)) orelse
            return ctx.invalid("Windows SDK payload not found: {s}", .{name});
        try result.append(ctx.arena, payload);
    }
    // Desktop headers are split by architecture; take every one that exists.
    for (sdk_header_architectures) |architecture| {
        for ([_][]const u8{
            try ctx.fmt("windows sdk desktop headers {s}-x86_en-us.msi", .{architecture}),
            try ctx.fmt("windows sdk onecoreuap headers {s}-x86_en-us.msi", .{architecture}),
        }) |name| {
            if (by_name.get(name)) |payload| try result.append(ctx.arena, payload);
        }
    }
    return result.items;
}

/// External CABs an MSI refers to: 32 hex digits + ".cab", stored as ASCII.
fn cabinetNames(ctx: *Context, msi: []const u8) ![]const []const u8 {
    const data = try files.readFile(ctx, msi);
    var result: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (mem.findPos(u8, data, index, ".cab")) |found| {
        index = found + 4;
        if (found < 32) continue;
        const digits = data[found - 32 .. found];
        for (digits) |ch| {
            if (!std.ascii.isHex(ch)) break;
        } else {
            const name = try ctx.fmt("{s}.cab", .{try std.ascii.allocLowerString(ctx.arena, digits)});
            for (result.items) |existing| {
                if (mem.eql(u8, existing, name)) break;
            } else try result.append(ctx.arena, name);
        }
    }
    return result.items;
}

/// Quotes an argument for a Windows command line when it needs it.
fn quoteWindows(ctx: *Context, argument: []const u8) ![]const u8 {
    if (argument.len > 0 and mem.findAny(u8, argument, " \t\"") == null) return argument;
    var result: std.ArrayList(u8) = .empty;
    try result.append(ctx.arena, '"');
    var backslashes: usize = 0;
    for (argument) |ch| {
        if (ch == '\\') {
            backslashes += 1;
            continue;
        }
        const count = if (ch == '"') backslashes * 2 + 1 else backslashes;
        try result.appendNTimes(ctx.arena, '\\', count);
        backslashes = 0;
        try result.append(ctx.arena, ch);
    }
    try result.appendNTimes(ctx.arena, '\\', backslashes * 2);
    try result.append(ctx.arena, '"');
    return result.items;
}

/// Unpacks an MSI with an administrative install: no elevation and nothing
/// registered. External CABs must sit next to the MSI.
fn extractMsi(ctx: *Context, msi: []const u8, destination: []const u8) !void {
    if (builtin.os.tag != .windows) {
        return ctx.invalid("msiexec is only available on Windows", .{});
    } else {
        const system_root = if (ctx.env("SystemRoot").len > 0) ctx.env("SystemRoot") else "C:\\Windows";
        const msiexec = try ctx.join(&.{ system_root, "System32", "msiexec.exe" });
        const command_line = try ctx.fmt("{s} /a {s} /quiet /qn TARGETDIR={s}", .{
            try quoteWindows(ctx, msiexec), try quoteWindows(ctx, msi), try quoteWindows(ctx, destination),
        });
        const name = std.fs.path.basename(msi);
        for (0..20) |_| {
            const status = try processutil.runCommandLine(ctx, msiexec, command_line);
            if (status == 0) return;
            if (status != error_install_already_running)
                return ctx.fail("msiexec {s} exited with status {d}", .{ name, status });
            try ctx.io.sleep(.fromSeconds(3), .awake);
        }
        return ctx.fail("msiexec {s}: Windows Installer stayed busy", .{name});
    }
}

/// The Include/<version> directory holding the Windows headers; empty when
/// there is none.
pub fn windowsSdkVersion(ctx: *Context, root: []const u8) ![]const u8 {
    var result: []const u8 = "";
    for (try files.list(ctx, try ctx.join(&.{ root, "Windows Kits", "10", "Include" }))) |entry| {
        if (entry.kind != .directory) continue;
        if (!files.fileExists(ctx, try ctx.join(&.{ entry.path, "um", "windows.h" }))) continue;
        if (result.len == 0 or try isNewer(ctx, entry.name, result)) result = entry.name;
    }
    return result;
}

/// The toolset plus the optional components the selector asks for.
pub fn completeWith(ctx: *Context, root: []const u8, request: MsvcSelector) !bool {
    if (!try complete(ctx, root)) return false;
    if (request.sdk.len > 0 and
        (try windowsSdkVersion(ctx, try layout.windowsSdkInstallDir(ctx, request.sdk))).len == 0) return false;
    const native = try catalog.nativeArchitecture(ctx);
    for (try atlmfcMarkers(ctx, try msvcToolsDir(ctx, root, native, native), request)) |marker| {
        if (!files.fileExists(ctx, marker)) return false;
    }
    return true;
}

fn installWindowsSdk(ctx: *Context, manifest: VsManifest, build: []const u8) !void {
    const root = try layout.windowsSdkInstallDir(ctx, build);
    if ((try windowsSdkVersion(ctx, root)).len > 0) return;
    var lock = try lockfile.InstallLock.acquire(ctx, try ctx.fmt("{s}.lock", .{root}), lockfile.InstallLock.default_timeout_ms);
    defer lock.release(ctx.io);
    if ((try windowsSdkVersion(ctx, root)).len > 0) return;

    var by_name: PayloadsByName = .empty;
    for (try payloads(ctx, try windowsSdkPackage(ctx, manifest, build))) |payload|
        try by_name.put(ctx.arena, try std.ascii.allocLowerString(ctx.arena, baseName(payload.file_name)), payload);
    const installers = try downloadPayloads(ctx, try windowsSdkInstallers(ctx, by_name));
    var cabinet_payloads: std.ArrayList(VsPayload) = .empty;
    for (installers) |installer| {
        for (try cabinetNames(ctx, installer)) |name| {
            const payload = by_name.get(name) orelse continue;
            for (cabinet_payloads.items) |existing| {
                if (existing.eql(payload)) break;
            } else try cabinet_payloads.append(ctx.arena, payload);
        }
    }
    const cabinets = try downloadPayloads(ctx, cabinet_payloads.items);

    const staging = try ctx.fmt("{s}.staging", .{root});
    const work = try ctx.fmt("{s}.work", .{root});
    try files.removeDir(ctx, staging);
    try files.removeDir(ctx, work);
    try files.createDir(ctx, staging);
    try files.createDir(ctx, work);
    defer {
        files.removeDir(ctx, work) catch {};
        files.removeDir(ctx, staging) catch {};
    }
    for ([_][]const []const u8{ installers, cabinets }) |group| {
        for (group) |file| {
            const linked = try ctx.join(&.{ work, std.fs.path.basename(file) });
            files.hardLink(ctx, file, linked) catch try files.copyFile(ctx, file, linked);
        }
    }
    for (installers) |installer| {
        const name = std.fs.path.basename(installer);
        try ctx.print("extract winsdk {s} {s}", .{ build, name });
        try extractMsi(ctx, try ctx.join(&.{ work, name }), staging);
        // An administrative install also copies the MSI itself.
        try files.removeFile(ctx, try ctx.join(&.{ staging, name }));
    }
    if ((try windowsSdkVersion(ctx, staging)).len == 0)
        return ctx.invalid("Windows SDK {s} did not contain windows.h", .{build});
    try files.removeDir(ctx, root);
    try files.rename(ctx, staging, root);
}

// ---------------------------------------------------------------- install

/// Unpacks VSIX payloads into staging and returns their Contents directory.
fn extractVsix(ctx: *Context, items: []const VsPayload, staging: []const u8) ![]const u8 {
    for (try downloadPayloads(ctx, items)) |archive|
        try processutil.runChecked(ctx, "tar", &.{ "-xf", archive, "-C", staging }, null);
    const contents = try ctx.join(&.{ staging, "Contents" });
    try decodeNames(ctx, contents);
    return contents;
}

/// The ATL/MFC markers relative to an MSVC tree.
fn atlmfcMarkersIn(ctx: *Context, root: []const u8, request: MsvcSelector) ![]const []const u8 {
    const native = try catalog.nativeArchitecture(ctx);
    var result: std.ArrayList([]const u8) = .empty;
    for (try atlmfcMarkers(ctx, try msvcToolsDir(ctx, root, native, native), request)) |marker|
        try result.append(ctx.arena, try files.relative(ctx, marker, root));
    return result.items;
}

fn checkAtlmfc(ctx: *Context, contents: []const u8, component: []const u8, markers: []const []const u8) !void {
    for (markers) |marker| {
        if (!files.fileExists(ctx, try ctx.join(&.{ contents, marker })))
            return ctx.invalid("MSVC {s} did not contain {s}", .{ component, marker });
    }
}

/// Merges ATL and MFC into an installed toolset. The markers move last, so
/// an interrupted merge does not count as installed.
fn addAtlmfc(ctx: *Context, root: []const u8, manifest: VsManifest, component: []const u8, request: MsvcSelector) !void {
    const markers = try atlmfcMarkersIn(ctx, root, request);
    for (markers) |marker| {
        if (!files.fileExists(ctx, try ctx.join(&.{ root, marker }))) break;
    } else return;
    const items = try packagePayloads(ctx, manifest, component, try atlmfcPackages(ctx, component, request), &.{});
    const staging = try ctx.fmt("{s}.staging", .{root});
    try files.removeDir(ctx, staging);
    try files.createDir(ctx, staging);
    defer files.removeDir(ctx, staging) catch {};
    const contents = try extractVsix(ctx, items, staging);
    try checkAtlmfc(ctx, contents, component, markers);
    var deferred: std.ArrayList([]const u8) = .empty;
    for (try files.walk(ctx, contents, false)) |path| {
        const is_marker = for (markers) |marker| {
            if (files.pathsEqual(marker, path)) break true;
        } else false;
        if (is_marker) {
            try deferred.append(ctx.arena, path);
            continue;
        }
        try moveInto(ctx, contents, root, path);
    }
    for (deferred.items) |path| try moveInto(ctx, contents, root, path);
}

fn moveInto(ctx: *Context, from_root: []const u8, to_root: []const u8, path: []const u8) !void {
    const destination = try ctx.join(&.{ to_root, path });
    try files.createDir(ctx, files.parentDir(destination));
    try files.rename(ctx, try ctx.join(&.{ from_root, path }), destination);
}

/// Installs the toolset, or adds the selector's optional components to an
/// installed one.
pub fn install(ctx: *Context, selector: []const u8) ![]const u8 {
    const request = try catalog.parseMsvcSelector(ctx, selector);
    const root = try layout.runtimeInstallDir(ctx, catalog.ToolId.parse("msvc"), request.toolset);
    if (try completeWith(ctx, root, request)) return root;
    var lock = try lockfile.InstallLock.acquire(ctx, try ctx.fmt("{s}.lock", .{root}), lockfile.InstallLock.default_timeout_ms);
    defer lock.release(ctx.io);
    if (try completeWith(ctx, root, request)) return root;

    const manifest = try loadVsManifest(ctx);
    const host = try catalog.nativeArchitecture(ctx);
    const component = try msvcComponent(ctx, manifest, request.toolset, host);
    if (request.sdk.len > 0) try installWindowsSdk(ctx, manifest, request.sdk);
    if (try complete(ctx, root)) {
        try addAtlmfc(ctx, root, manifest, component, request);
        return root;
    }
    const sdk_build = if (request.sdk.len > 0) request.sdk else try defaultWindowsSdk(ctx, manifest);
    try installWindowsSdk(ctx, manifest, sdk_build);

    const staging = try ctx.fmt("{s}.staging", .{root});
    try files.removeDir(ctx, staging);
    try files.createDir(ctx, staging);
    defer files.removeDir(ctx, staging) catch {};
    const contents = try extractVsix(ctx, try msvcPayloads(ctx, manifest, component, host, request), staging);
    // cl.exe starts vctip.exe to send telemetry; it outlives the build and
    // locks the toolset's files. cl works without it.
    const tools_root = try ctx.join(&.{ contents, "VC", "Tools", "MSVC" });
    for (try files.walk(ctx, tools_root, false)) |path| {
        if (std.ascii.eqlIgnoreCase(std.fs.path.basename(path), "vctip.exe"))
            try files.removeFile(ctx, try ctx.join(&.{ tools_root, path }));
    }
    if ((try msvcToolsDir(ctx, contents, host, host)).len == 0)
        return ctx.invalid("MSVC {s} did not contain cl.exe", .{component});
    try checkAtlmfc(ctx, contents, component, try atlmfcMarkersIn(ctx, contents, request));
    try files.writeFile(ctx, try ctx.join(&.{ contents, windows_sdk_record }), try ctx.fmt("{s}\n", .{sdk_build}));
    try files.removeDir(ctx, root);
    try files.createDir(ctx, files.parentDir(root));
    try files.rename(ctx, contents, root);
    return root;
}

// ---------------------------------------------------------------- environment

/// What vcvarsall sets for a native host and the selector's target.
pub fn msvcEnvironment(ctx: *Context, root: []const u8, request: MsvcSelector) !environment.Changes {
    const gpa = ctx.arena;
    const host = try catalog.nativeArchitecture(ctx);
    const target = request.target;
    const tools = try msvcToolsDir(ctx, root, host, target);
    if (tools.len == 0)
        return ctx.invalid("msvc in {s} has no compiler for target {s}", .{ root, target });
    const sdk_build = if (request.sdk.len > 0)
        request.sdk
    else
        mem.trim(u8, try files.readFile(ctx, try ctx.join(&.{ root, windows_sdk_record })), &std.ascii.whitespace);
    const sdk_root = try layout.windowsSdkInstallDir(ctx, sdk_build);
    const sdk_version = try windowsSdkVersion(ctx, sdk_root);
    if (sdk_version.len == 0)
        return ctx.invalid("Windows SDK {s} is not installed; run selever install", .{sdk_build});
    const kits = try ctx.join(&.{ sdk_root, "Windows Kits", "10" });
    const host_bin = try ctx.join(&.{ tools, "bin", try ctx.fmt("Host{s}", .{host}) });
    const sdk_include = try ctx.join(&.{ kits, "Include", sdk_version });
    const sdk_lib = try ctx.join(&.{ kits, "Lib", sdk_version });
    const sdk_bin = try ctx.join(&.{ kits, "bin", sdk_version });

    var changes: environment.Changes = .{};
    try changes.prepend(gpa, "PATH", &.{try ctx.join(&.{ host_bin, target })});
    if (!mem.eql(u8, target, host)) try changes.prepend(gpa, "PATH", &.{try ctx.join(&.{ host_bin, host })});
    // Host SDK tools (rc, mt), then the debug CRTs that /MDd programs load.
    try changes.prepend(gpa, "PATH", &.{
        try ctx.join(&.{ sdk_bin, host }),
        try ctx.join(&.{ sdk_bin, target, "ucrt" }),
    });
    for (try files.list(ctx, try ctx.join(&.{ root, "VC", "Redist", "MSVC" }))) |redist| {
        if (redist.kind != .directory and redist.kind != .link_to_directory) continue;
        for (try files.list(ctx, try ctx.join(&.{ redist.path, "debug_nonredist", target }))) |crt| {
            if (crt.kind == .directory or crt.kind == .link_to_directory)
                try changes.prepend(gpa, "PATH", &.{crt.path});
        }
    }
    try changes.prepend(gpa, "INCLUDE", &.{try ctx.join(&.{ tools, "include" })});
    if (request.atl) try changes.prepend(gpa, "INCLUDE", &.{try ctx.join(&.{ tools, "atlmfc", "include" })});
    for ([_][]const u8{ "ucrt", "shared", "um", "winrt", "cppwinrt" }) |part|
        try changes.prepend(gpa, "INCLUDE", &.{try ctx.join(&.{ sdk_include, part })});
    if (request.atl) {
        const atlmfc_lib = try ctx.join(&.{ tools, "atlmfc", "lib", target });
        try changes.prepend(gpa, "LIB", &.{atlmfc_lib});
        try changes.prepend(gpa, "LIBPATH", &.{atlmfc_lib});
    }
    try changes.prepend(gpa, "LIB", &.{
        try ctx.join(&.{ tools, "lib", target }),
        try ctx.join(&.{ sdk_lib, "ucrt", target }),
        try ctx.join(&.{ sdk_lib, "um", target }),
    });
    try changes.prepend(gpa, "LIBPATH", &.{try ctx.join(&.{ tools, "lib", target })});

    const sep = std.fs.path.sep_str;
    try changes.setVariable(gpa, "VCINSTALLDIR", try ctx.fmt("{s}" ++ sep, .{try ctx.join(&.{ root, "VC" })}));
    try changes.setVariable(gpa, "VCToolsInstallDir", try ctx.fmt("{s}" ++ sep, .{tools}));
    try changes.setVariable(gpa, "VCToolsVersion", std.fs.path.basename(tools));
    try changes.setVariable(gpa, "VSCMD_ARG_HOST_ARCH", host);
    try changes.setVariable(gpa, "VSCMD_ARG_TGT_ARCH", target);
    try changes.setVariable(gpa, "WindowsSdkDir", try ctx.fmt("{s}" ++ sep, .{kits}));
    try changes.setVariable(gpa, "WindowsSDKVersion", try ctx.fmt("{s}" ++ sep, .{sdk_version}));
    try changes.setVariable(gpa, "WindowsSDKLibVersion", try ctx.fmt("{s}" ++ sep, .{sdk_version}));
    try changes.setVariable(gpa, "WindowsSdkBinPath", try ctx.fmt("{s}" ++ sep, .{try ctx.join(&.{ kits, "bin" })}));
    try changes.setVariable(gpa, "WindowsSdkVerBinPath", try ctx.fmt("{s}" ++ sep, .{sdk_bin}));
    try changes.setVariable(gpa, "UniversalCRTSdkDir", try ctx.fmt("{s}" ++ sep, .{kits}));
    try changes.setVariable(gpa, "UCRTVersion", sdk_version);
    const compiler = try ctx.join(&.{ host_bin, target, "cl.exe" });
    try changes.setVariable(gpa, "CC", compiler);
    try changes.setVariable(gpa, "CXX", compiler);
    return changes;
}
