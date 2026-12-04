const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;

const Context = @import("Context.zig");

pub const ToolKind = enum {
    unknown,
    nodejs,
    golang,
    java,
    zig,
    zls,
    msvc,
    gcc,
    llvm_mingw,
    npm,
    go_package,
};

pub const ToolId = struct {
    kind: ToolKind = .unknown,
    name: []const u8,
    package: []const u8 = "",

    pub fn parse(name: []const u8) ToolId {
        const builtins = [_]struct { []const u8, ToolKind }{
            .{ "nodejs", .nodejs },
            .{ "golang", .golang },
            .{ "java", .java },
            .{ "zig", .zig },
            .{ "zls", .zls },
            .{ "msvc", .msvc },
            .{ "gcc", .gcc },
            .{ "llvm-mingw", .llvm_mingw },
        };
        for (builtins) |entry| {
            if (mem.eql(u8, name, entry[0])) return .{ .kind = entry[1], .name = name };
        }
        if (mem.startsWith(u8, name, "npm:") and name.len > 4)
            return .{ .kind = .npm, .name = name, .package = name[4..] };
        if (mem.startsWith(u8, name, "gopkg:") and name.len > 6)
            return .{ .kind = .go_package, .name = name, .package = name[6..] };
        return .{ .name = name };
    }

    pub fn eql(a: ToolId, b: ToolId) bool {
        return a.kind == b.kind and mem.eql(u8, a.name, b.name);
    }

    /// The runtime a package installs with.
    pub fn parentTool(tool: ToolId) []const u8 {
        return switch (tool.kind) {
            .npm => "nodejs",
            .go_package => "golang",
            else => "",
        };
    }

    pub fn parent(tool: ToolId) ToolId {
        return parse(tool.parentTool());
    }

    pub fn isSupported(tool: ToolId) bool {
        return tool.kind != .unknown;
    }

    pub fn isPackage(tool: ToolId) bool {
        return tool.kind == .npm or tool.kind == .go_package;
    }

    pub fn isCToolchain(tool: ToolId) bool {
        return switch (tool.kind) {
            .msvc, .gcc, .llvm_mingw => true,
            else => false,
        };
    }

    pub fn isRuntime(tool: ToolId) bool {
        return switch (tool.kind) {
            .nodejs, .golang, .java, .zig, .zls => true,
            else => tool.isCToolchain(),
        };
    }

    /// The install directory name a selector refers to.
    pub fn storedSelector(tool: ToolId, ctx: *Context, selector: []const u8) ![]const u8 {
        if (tool.kind == .msvc) return (try parseMsvcSelector(ctx, selector)).toolset;
        return selector;
    }
};

pub const PackagePair = struct {
    runtime: []const u8,
    package: []const u8,
};

pub const MsvcSelector = struct {
    toolset: []const u8,
    target: []const u8,
    atl: bool = false,
    mfc: bool = false,
    mbcs: bool = false,
    /// Windows SDK build, e.g. 26100; empty for the default.
    sdk: []const u8 = "",
};

pub const msvc_targets = [_][]const u8{ "x64", "x86", "arm64" };

pub fn nativeArchitecture(ctx: *Context) ![]const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "x64",
        .aarch64 => "arm64",
        .x86 => "x86",
        else => ctx.invalid("unsupported architecture: {t}", .{builtin.cpu.arch}),
    };
}

fn allDigits(value: []const u8) bool {
    for (value) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// <toolset>[-<target>][+<option>...], e.g. 14.44, 14.44-arm64 or
/// 14.44+mfc+sdk=26100; no target means native. Options: atl, mfc (with
/// ATL), mbcs (MFC's multibyte libraries, with MFC) and sdk=<build>.
pub fn parseMsvcSelector(ctx: *Context, selector: []const u8) !MsvcSelector {
    var options = mem.splitScalar(u8, selector, '+');
    const base = options.first();
    var result: MsvcSelector = undefined;
    if (mem.findScalar(u8, base, '-')) |separator| {
        result = .{ .toolset = base[0..separator], .target = base[separator + 1 ..] };
    } else {
        result = .{ .toolset = base, .target = try nativeArchitecture(ctx) };
    }
    const toolset_ok = ok: {
        const dot = mem.findScalar(u8, result.toolset, '.') orelse break :ok false;
        const major = result.toolset[0..dot];
        const minor = result.toolset[dot + 1 ..];
        break :ok major.len > 0 and minor.len > 0 and allDigits(major) and allDigits(minor);
    };
    if (!toolset_ok) return ctx.invalid(
        "msvc expects <toolset>[-<target>][+<option>...] such as 14.44, " ++
            "14.44-arm64 or 14.44+mfc, got {s}",
        .{selector},
    );
    for (msvc_targets) |target| {
        if (mem.eql(u8, result.target, target)) break;
    } else return ctx.invalid(
        "msvc target must be one of x64, x86, arm64, got {s}",
        .{result.target},
    );
    while (options.next()) |option| {
        if (mem.eql(u8, option, "atl")) {
            result.atl = true;
        } else if (mem.eql(u8, option, "mfc")) {
            result.atl = true;
            result.mfc = true;
        } else if (mem.eql(u8, option, "mbcs")) {
            result.atl = true;
            result.mfc = true;
            result.mbcs = true;
        } else if (mem.startsWith(u8, option, "sdk=") and option.len > 4 and allDigits(option[4..])) {
            result.sdk = option[4..];
        } else return ctx.invalid(
            "msvc options are atl, mfc, mbcs and sdk=<build>, got {s} in {s}",
            .{ option, selector },
        );
    }
    return result;
}

pub fn parsePackagePair(ctx: *Context, value: []const u8) !PackagePair {
    const separator = mem.findScalar(u8, value, ':') orelse 0;
    if (separator == 0 or separator == value.len - 1)
        return ctx.invalid("expected <runtime-selector>:<package-selector>, got {s}", .{value});
    const pair: PackagePair = .{
        .runtime = value[0..separator],
        .package = value[separator + 1 ..],
    };
    const blanks = " \t\r\n";
    if (mem.findAny(u8, pair.runtime, blanks) != null or mem.findAny(u8, pair.package, blanks) != null)
        return ctx.invalid("invalid package selector: {s}", .{value});
    return pair;
}
