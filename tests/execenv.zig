const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const selever = @import("selever");
const catalog = selever.catalog;
const environment = selever.environment;
const execenv = selever.execenv;
const files = selever.files;
const installer = selever.installer;
const layout = selever.layout;
const resolver = selever.resolver;
const ToolId = catalog.ToolId;
const support = @import("support.zig");
const executableName = support.executableName;

/// A fake MSVC install with Windows SDK 26100.
fn createMsvc(f: *support.Fixture, toolset: []const u8, targets: []const []const u8) ![]const u8 {
    const ctx = &f.ctx;
    const root = try layout.runtimeInstallDir(ctx, ToolId.parse("msvc"), toolset);
    const host = try catalog.nativeArchitecture(ctx);
    for (targets) |target| {
        try f.writeExecutable(try ctx.join(&.{
            root, "VC", "Tools", "MSVC", "14.44.35207", "bin", try ctx.fmt("Host{s}", .{host}), target, "cl.exe",
        }), "");
    }
    try f.writeFile(try ctx.join(&.{ root, "winsdk" }), "26100\n");
    try f.writeFile(try ctx.join(&.{
        try layout.windowsSdkInstallDir(ctx, "26100"), "Windows Kits", "10", "Include", "10.0.26100.0", "um", "windows.h",
    }), "");
    return root;
}

fn setUp(f: *support.Fixture, tool_versions: []const u8) !void {
    try f.init();
    try f.configureRoots();
    try f.writeFile(try f.path(&.{".tool-versions"}), tool_versions);
}

test "msvc selectors carry an optional target" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ctx = &f.ctx;
    const native = try catalog.parseMsvcSelector(ctx, "14.44");
    try testing.expectEqualStrings("14.44", native.toolset);
    try testing.expectEqualStrings(try catalog.nativeArchitecture(ctx), native.target);
    try testing.expectEqualStrings("arm64", (try catalog.parseMsvcSelector(ctx, "14.44-arm64")).target);
    for ([_][]const u8{ "latest", "14", "14.44.35207", "14.44-arm", "14.44-" }) |invalid|
        try testing.expectError(error.Invalid, catalog.parseMsvcSelector(ctx, invalid));
}

test "msvc selectors carry optional components" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ctx = &f.ctx;
    const plain = try catalog.parseMsvcSelector(ctx, "14.44-arm64");
    try testing.expect(!plain.atl and !plain.mfc);
    try testing.expectEqualStrings("", plain.sdk);
    const mfc = try catalog.parseMsvcSelector(ctx, "14.44-arm64+mfc+sdk=26100");
    try testing.expectEqualStrings("14.44", mfc.toolset);
    try testing.expectEqualStrings("arm64", mfc.target);
    try testing.expect(mfc.atl and mfc.mfc and !mfc.mbcs);
    try testing.expectEqualStrings("26100", mfc.sdk);
    try testing.expect((try catalog.parseMsvcSelector(ctx, "14.44+mbcs")).atl);
    try testing.expectEqualStrings("14.44", try ToolId.parse("msvc").storedSelector(ctx, "14.44+atl"));
    for ([_][]const u8{ "14.44+", "14.44+foo", "14.44+sdk=", "14.44+sdk=10.0", "14.44+atl-x64" }) |invalid|
        try testing.expectError(error.Invalid, catalog.parseMsvcSelector(ctx, invalid));
}

test "the JDK is exposed through JAVA_HOME and PATH" {
    var f: support.Fixture = undefined;
    try setUp(&f, "java 21\n");
    defer f.deinit();
    const ctx = &f.ctx;
    const tool = ToolId.parse("java");
    const install = try layout.runtimeInstallDir(ctx, tool, "21.0.8+9");
    try f.writeExecutable(try ctx.join(&.{ install, "bin", executableName("java") }), "");
    try f.writeExecutable(try ctx.join(&.{ install, "bin", executableName("javac") }), "");
    try resolver.createRuntimeLinks(ctx, tool, "21", "21.0.8+9");

    const changes = try execenv.execEnvironment(ctx, f.root);
    try testing.expectEqualStrings(install, changes.variable("JAVA_HOME").?);
    try support.expectStrings(&.{try ctx.join(&.{ install, "bin" })}, changes.prepended("PATH"));
}

test "a path JDK is found through its java" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const ctx = &f.ctx;
    const jdk = try f.path(&.{"jdk"});
    try f.writeExecutable(try ctx.join(&.{ jdk, "bin", executableName("java") }), "");
    try f.writeFile(try f.path(&.{".tool-versions"}), try ctx.fmt("java path:{s}\n", .{jdk}));

    const changes = try execenv.execEnvironment(ctx, f.root);
    try testing.expectEqualStrings(jdk, changes.variable("JAVA_HOME").?);
}

test "the first toolchain wins PATH, CC and CXX" {
    var f: support.Fixture = undefined;
    try setUp(&f, "llvm-mingw 20261020\ngcc 16.2.0posix-14.0.0-ucrt-r1\n");
    defer f.deinit();
    const ctx = &f.ctx;
    const gcc = try layout.runtimeInstallDir(ctx, ToolId.parse("gcc"), "16.2.0posix-14.0.0-ucrt-r1");
    try f.writeExecutable(try ctx.join(&.{ gcc, "bin", executableName("gcc") }), "");
    const clang = try layout.runtimeInstallDir(ctx, ToolId.parse("llvm-mingw"), "20261020");
    try f.writeExecutable(try ctx.join(&.{ clang, "bin", executableName("clang") }), "");

    const changes = try execenv.execEnvironment(ctx, f.root);
    try support.expectStrings(&.{ try ctx.join(&.{ clang, "bin" }), try ctx.join(&.{ gcc, "bin" }) }, changes.prepended("PATH"));
    try testing.expectEqualStrings(try ctx.join(&.{ clang, "bin", executableName("clang") }), changes.variable("CC").?);
    try testing.expectEqualStrings(try ctx.join(&.{ clang, "bin", executableName("clang++") }), changes.variable("CXX").?);
}

test "msvc targets the selected architecture" {
    var f: support.Fixture = undefined;
    try setUp(&f, "msvc 14.44-arm64\n");
    defer f.deinit();
    const ctx = &f.ctx;
    const native = try catalog.nativeArchitecture(ctx);
    const install = try createMsvc(&f, "14.44", &.{ native, "arm64" });
    try testing.expectEqualStrings("14.44", try resolver.resolveRuntimeLocal(ctx, ToolId.parse("msvc"), "14.44-arm64"));

    const changes = try execenv.execEnvironment(ctx, f.root);
    const tools = try ctx.join(&.{ install, "VC", "Tools", "MSVC", "14.44.35207" });
    const host_bin = try ctx.join(&.{ tools, "bin", try ctx.fmt("Host{s}", .{native}) });
    try testing.expectEqualStrings(try ctx.join(&.{ host_bin, "arm64", "cl.exe" }), changes.variable("CC").?);
    try testing.expectEqualStrings("arm64", changes.variable("VSCMD_ARG_TGT_ARCH").?);
    try testing.expectEqualStrings("14.44.35207", changes.variable("VCToolsVersion").?);
    try testing.expectEqualStrings(try ctx.join(&.{ host_bin, "arm64" }), changes.prepended("PATH")[0]);
    try testing.expectEqualStrings(try ctx.join(&.{ tools, "lib", "arm64" }), changes.prepended("LIB")[0]);
}

test "msvc options must be installed" {
    var f: support.Fixture = undefined;
    try setUp(&f, "msvc 14.44+atl\n");
    defer f.deinit();
    const ctx = &f.ctx;
    const tool = ToolId.parse("msvc");
    const native = try catalog.nativeArchitecture(ctx);
    const install = try createMsvc(&f, "14.44", &.{native});
    try testing.expectEqualStrings("14.44", try resolver.resolveRuntimeLocal(ctx, tool, "14.44"));
    try testing.expectEqualStrings("", try resolver.resolveRuntimeLocal(ctx, tool, "14.44+atl"));
    try testing.expectEqualStrings("", try resolver.resolveRuntimeLocal(ctx, tool, "14.44+sdk=22621"));
    try testing.expectError(error.Invalid, execenv.execEnvironment(ctx, f.root));

    const atlmfc = try ctx.join(&.{ install, "VC", "Tools", "MSVC", "14.44.35207", "atlmfc" });
    try f.writeFile(try ctx.join(&.{ atlmfc, "include", "atlbase.h" }), "");
    for (catalog.msvc_targets) |target|
        try f.writeFile(try ctx.join(&.{ atlmfc, "lib", target, "atls.lib" }), "");
    try testing.expectEqualStrings("14.44", try resolver.resolveRuntimeLocal(ctx, tool, "14.44+atl"));
    try testing.expectEqualStrings("", try resolver.resolveRuntimeLocal(ctx, tool, "14.44+mfc"));
    const changes = try execenv.execEnvironment(ctx, f.root);
    try testing.expectEqualStrings(try ctx.join(&.{ atlmfc, "include" }), changes.prepended("INCLUDE")[1]);
    try testing.expectEqualStrings(try ctx.join(&.{ atlmfc, "lib", native }), changes.prepended("LIB")[0]);
}

test "a missing msvc target is an error" {
    var f: support.Fixture = undefined;
    try setUp(&f, "msvc 14.44-x86\n");
    defer f.deinit();
    _ = try createMsvc(&f, "14.44", &.{try catalog.nativeArchitecture(&f.ctx)});
    try testing.expectError(error.Invalid, execenv.execEnvironment(&f.ctx, f.root));
}

test "C toolchains reject system and path selectors" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    try testing.expectError(error.Invalid, installer.installAll(&f.ctx, &.{
        .{ .name = "gcc", .versions = &.{"system"} },
    }, .{}));
}

test "changes prepend lists and override variables" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const gpa = f.ctx.arena;
    var changes: environment.Changes = .{};
    try changes.prepend(gpa, "PATH", &.{ "first", "second" });
    try changes.setVariable(gpa, "CC", "cl");
    var environ: std.process.Environ.Map = .init(gpa);
    try environ.put("PATH", "old");
    try environ.put("CC", "gcc");
    try changes.applyTo(gpa, &environ);
    const sep = files.path_list_separator;
    try testing.expectEqualStrings(try f.ctx.fmt("first{c}second{c}old", .{ sep, sep }), environ.get("PATH").?);
    try testing.expectEqualStrings("cl", environ.get("CC").?);
}

test "merged changes keep the earlier variables first" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const gpa = f.ctx.arena;
    var first: environment.Changes = .{};
    try first.prepend(gpa, "PATH", &.{"a"});
    try first.setVariable(gpa, "CC", "first");
    var second: environment.Changes = .{};
    try second.prepend(gpa, "PATH", &.{"b"});
    try second.setVariable(gpa, "CC", "second");
    try second.setVariable(gpa, "JAVA_HOME", "jdk");
    try first.merge(gpa, second);
    try support.expectStrings(&.{ "a", "b" }, first.prepended("PATH"));
    try testing.expectEqualStrings("first", first.variable("CC").?);
    try testing.expectEqualStrings("jdk", first.variable("JAVA_HOME").?);
}

test "commands are found on the new PATH" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const executable = try f.path(&.{executableName("tool")});
    try f.writeExecutable(executable, "");
    try testing.expectEqualStrings(executable, try execenv.findCommand(&f.ctx, "tool", f.root));
    try testing.expectEqualStrings("missing", try execenv.findCommand(&f.ctx, "missing", f.root));
}
