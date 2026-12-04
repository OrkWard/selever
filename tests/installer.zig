const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const selever = @import("selever");
const files = selever.files;
const installer = selever.installer;
const json = selever.json;
const layout = selever.layout;
const lockfile = selever.lockfile;
const namemap = selever.namemap;
const resolver = selever.resolver;
const shims = selever.shims;
const transport = selever.transport;
const ToolId = selever.catalog.ToolId;
const support = @import("support.zig");
const executableName = support.executableName;

const is_windows = builtin.os.tag == .windows;

fn createRuntime(f: *support.Fixture, tool: ToolId, version: []const u8) ![]const u8 {
    const root = try layout.runtimeInstallDir(&f.ctx, tool, version);
    try f.writeExecutable(try resolver.runtimeExecutable(&f.ctx, tool, root), "");
    return root;
}

fn createJdk(f: *support.Fixture, version: []const u8) ![]const u8 {
    const root = try layout.runtimeInstallDir(&f.ctx, ToolId.parse("java"), version);
    try f.writeExecutable(try f.ctx.join(&.{ root, "bin", executableName("java") }), "");
    try f.writeExecutable(try f.ctx.join(&.{ root, "bin", executableName("javac") }), "");
    return root;
}

fn lookupTool(f: *support.Fixture, command: []const u8) !?[]const u8 {
    const entry = try namemap.lookup(&f.ctx, command) orelse return null;
    return entry.tool;
}

test "an existing runtime is reused without network" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    _ = try createRuntime(&f, ToolId.parse("nodejs"), "0.0.0-test");

    const installed = try installer.installAll(&f.ctx, &.{
        .{ .name = "nodejs", .versions = &.{"0.0.0-test"} },
    }, .{});
    try testing.expectEqual(1, installed.len);
    try testing.expectEqualStrings("0.0.0-test", installed[0].version);
}

test "an existing JDK is reused without network" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    _ = try createJdk(&f, "21.0.8+9");

    const installed = try installer.installAll(&f.ctx, &.{
        .{ .name = "java", .versions = &.{"21.0.8+9"} },
    }, .{});
    try testing.expectEqual(1, installed.len);
    try testing.expectEqualStrings("21.0.8+9", installed[0].version);
}

test "Adoptium metadata has a stable concrete version" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const feature_release = try json.parse(&f.ctx,
        \\{"version_data":{"major":25,"minor":0,"security":4,"patch":1,"build":1}}
    , "test");
    const latest_release = try json.parse(&f.ctx,
        \\{"version":{"major":21,"minor":0,"security":8,"build":9}}
    , "test");
    try testing.expectEqualStrings("25.0.4.1+1", try resolver.javaVersion(&f.ctx, feature_release));
    try testing.expectEqualStrings("21.0.8+9", try resolver.javaVersion(&f.ctx, latest_release));
    try testing.expectEqualStrings("21.0.8+9", try resolver.resolveInstallVersion(&f.ctx, ToolId.parse("java"), "temurin-21.0.8+9"));
}

test "install names keep plus signs" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqualStrings("21.0.13+9", try layout.fsComponent(&f.ctx, "21.0.13+9"));
    try testing.expectEqualStrings("lts%2Firon", try layout.fsComponent(&f.ctx, "lts/iron"));
    try testing.expectEqualStrings("lts/iron", try layout.unfsComponent(&f.ctx, "lts%2Firon"));
}

test "zig latest and prefixes skip master" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const index = try json.parse(&f.ctx,
        \\{"master": {"version": "0.18.0-dev.1+abc"}, "0.17.0": {}, "0.16.1": {}}
    , "test");
    try testing.expectEqualStrings("0.17.0", try resolver.newestZigStyleRelease(&f.ctx, index, "latest"));
    try testing.expectEqualStrings("0.16.1", try resolver.newestZigStyleRelease(&f.ctx, index, "0.16"));
    try testing.expectError(error.Invalid, resolver.newestZigStyleRelease(&f.ctx, index, "0.18"));
}

test "go latest and prefixes skip unstable releases" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const index = try json.parse(&f.ctx,
        \\[{"version": "go1.28rc1", "stable": false},
        \\ {"version": "go1.27.3", "stable": true},
        \\ {"version": "go1.27rc3", "stable": false},
        \\ {"version": "go1.26.9", "stable": true}]
    , "test");
    try testing.expectEqualStrings("1.27.3", try resolver.newestGoRelease(&f.ctx, index, "latest"));
    try testing.expectEqualStrings("1.26.9", try resolver.newestGoRelease(&f.ctx, index, "1.26"));
    try testing.expectError(error.Invalid, resolver.newestGoRelease(&f.ctx, index, "1.28"));
}

test "a package requires exactly one explicit pair" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    try testing.expectError(error.Invalid, installer.installAll(&f.ctx, &.{
        .{ .name = "npm:typescript", .versions = &.{ "22:5.9.3", "20:5.8.3" } },
    }, .{}));
    try testing.expectError(error.Invalid, installer.installAll(&f.ctx, &.{
        .{ .name = "npm:typescript", .versions = &.{"5.9.3"} },
    }, .{}));
}

test "a package runtime remains private without a runtime selection" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    _ = try createRuntime(&f, ToolId.parse("nodejs"), "22.14.0");

    const package = ToolId.parse("npm:example");
    const package_root = try layout.packageInstallDir(&f.ctx, package, "1.0.0", "22.14.0");
    try f.writeExecutable(try f.ctx.join(&.{ package_root, "bin", "example" }), "");
    try resolver.createPackageLink(&f.ctx, package, "1.0.0", "1.0.0", "22.14.0");

    const installed = try installer.installAll(&f.ctx, &.{
        .{ .name = package.name, .versions = &.{"22.14.0:1.0.0"} },
    }, .{});
    try testing.expectEqual(1, installed.len);
    try testing.expect(installed[0].tool.eql(package));
}

test "dry-run does not create a missing concrete runtime" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const tool = ToolId.parse("nodejs");
    _ = try installer.installAll(&f.ctx, &.{
        .{ .name = tool.name, .versions = &.{"99.99.99"} },
    }, .{ .dry_run = true });
    try testing.expect(!files.dirExists(&f.ctx, try layout.runtimeInstallDir(&f.ctx, tool, "99.99.99")));
}

test "package identity includes runtime and concrete package version" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const tool = ToolId.parse("npm:typescript");
    try testing.expect(!std.mem.eql(
        u8,
        try layout.packageInstallDir(&f.ctx, tool, "5.9.3", "20.0.0"),
        try layout.packageInstallDir(&f.ctx, tool, "5.9.3", "22.0.0"),
    ));
    try testing.expect(!std.mem.eql(
        u8,
        try layout.packageInstallDir(&f.ctx, ToolId.parse("npm:a-b"), "c", "20.0.0"),
        try layout.packageInstallDir(&f.ctx, ToolId.parse("npm:a"), "b-c", "20.0.0"),
    ));
}

test "runtime links resolve locally" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const tool = ToolId.parse("nodejs");
    _ = try createRuntime(&f, tool, "22.14.0");
    try resolver.createRuntimeLinks(&f.ctx, tool, "lts/iron", "22.14.0");
    try testing.expectEqualStrings("22.14.0", try resolver.resolveRuntimeLocal(&f.ctx, tool, "22"));
    try testing.expectEqualStrings("22.14.0", try resolver.resolveRuntimeLocal(&f.ctx, tool, "22.14"));
    try testing.expectEqualStrings("22.14.0", try resolver.resolveRuntimeLocal(&f.ctx, tool, "lts/iron"));
}

test "a newer install moves numeric links forward" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const tool = ToolId.parse("nodejs");
    _ = try createRuntime(&f, tool, "22.14.0");
    _ = try createRuntime(&f, tool, "22.15.1");
    try resolver.createRuntimeLinks(&f.ctx, tool, "22", "22.14.0");
    try resolver.createRuntimeLinks(&f.ctx, tool, "22", "22.15.1");
    try testing.expectEqualStrings("22.15.1", try resolver.resolveRuntimeLocal(&f.ctx, tool, "22"));
    try testing.expectEqualStrings("22.14.0", try resolver.resolveRuntimeLocal(&f.ctx, tool, "22.14"));
    try resolver.createRuntimeLinks(&f.ctx, tool, "22.14.0", "22.14.0");
    try testing.expectEqualStrings("22.15.1", try resolver.resolveRuntimeLocal(&f.ctx, tool, "22"));
}

test "runtime completeness requires execute permission" {
    if (is_windows) return error.SkipZigTest;
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const tool = ToolId.parse("nodejs");
    const node = try resolver.runtimeExecutable(&f.ctx, tool, try layout.runtimeInstallDir(&f.ctx, tool, "1.0.0"));
    try f.writeFile(node, "");
    try testing.expect(!try resolver.runtimeComplete(&f.ctx, tool, "1.0.0"));
    try f.writeExecutable(node, "");
    try testing.expect(try resolver.runtimeComplete(&f.ctx, tool, "1.0.0"));
}

test "name-map ignores non-executable package files" {
    if (is_windows) return error.SkipZigTest;
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const tool = ToolId.parse("gopkg:example.invalid/modes");
    const bin = try f.ctx.join(&.{ try layout.packageInstallDir(&f.ctx, tool, "v1.0.0", "1.24.0"), "bin" });
    try f.writeFile(try f.ctx.join(&.{ bin, "disabled" }), "");
    try f.writeExecutable(try f.ctx.join(&.{ bin, "enabled" }), "");
    try namemap.registerPackageCommands(&f.ctx, tool);

    try testing.expectEqual(null, try lookupTool(&f, "disabled"));
    try testing.expectEqualStrings(tool.name, (try lookupTool(&f, "enabled")).?);
}

test "name-map lets packages own Java command names" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const tool = ToolId.parse("npm:example");
    const bin = try f.ctx.join(&.{ try layout.packageInstallDir(&f.ctx, tool, "1.0.0", "22.0.0"), "bin" });
    try f.writeExecutable(try f.ctx.join(&.{ bin, "javac" }), "");
    try namemap.registerPackageCommands(&f.ctx, tool);
    try testing.expectEqualStrings(tool.name, (try lookupTool(&f, "javac")).?);
}

test "name-map reservation blocks takeover and permits recovery" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const ctx = &f.ctx;

    const first = ToolId.parse("gopkg:example.invalid/one");
    const first_staging = try f.path(&.{"first-staging"});
    try f.writeExecutable(try ctx.join(&.{ first_staging, "bin", "shared" }), "");

    var rolled_back = try namemap.Transaction.begin(ctx);
    try rolled_back.reservePackageCommands(ctx, first, first_staging);
    try rolled_back.finish(ctx);
    try testing.expectEqual(null, try lookupTool(&f, "shared"));

    var reserved = try namemap.Transaction.begin(ctx);
    try reserved.reservePackageCommands(ctx, first, first_staging);
    try reserved.commit(ctx);
    try reserved.finish(ctx);
    try testing.expectEqualStrings(first.name, (try lookupTool(&f, "shared")).?);

    const second = ToolId.parse("gopkg:example.invalid/two");
    const second_staging = try f.path(&.{"second-staging"});
    try f.writeExecutable(try ctx.join(&.{ second_staging, "bin", "shared" }), "");
    var conflict = try namemap.Transaction.begin(ctx);
    try testing.expectError(error.Invalid, conflict.reservePackageCommands(ctx, second, second_staging));
    try conflict.finish(ctx);

    const installed_bin = try ctx.join(&.{ try layout.packageInstallDir(ctx, first, "v1.0.0", "1.24.0"), "bin" });
    try f.writeExecutable(try ctx.join(&.{ installed_bin, "shared" }), "");
    var recovery = try namemap.Transaction.begin(ctx);
    try recovery.reservePackageCommands(ctx, first, first_staging);
    try recovery.registerPackageCommands(ctx, first);
    try recovery.commit(ctx);
    try recovery.finish(ctx);
    try testing.expectEqualStrings(first.name, (try lookupTool(&f, "shared")).?);
}

test "name-map rejects command ownership conflicts" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const ctx = &f.ctx;

    const first = ToolId.parse("gopkg:example.invalid/one");
    const first_bin = try ctx.join(&.{ try layout.packageInstallDir(ctx, first, "v1.0.0", "1.24.0"), "bin" });
    try f.writeExecutable(try ctx.join(&.{ first_bin, "shared" }), "");
    try namemap.registerPackageCommands(ctx, first);
    try testing.expectEqualStrings(first.name, (try lookupTool(&f, "shared")).?);

    const second = ToolId.parse("gopkg:example.invalid/two");
    const second_bin = try ctx.join(&.{ try layout.packageInstallDir(ctx, second, "v1.0.0", "1.24.0"), "bin" });
    try f.writeExecutable(try ctx.join(&.{ second_bin, "shared" }), "");
    try testing.expectError(error.Invalid, namemap.registerPackageCommands(ctx, second));
}

test "name-map unions commands from every installed version" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const ctx = &f.ctx;
    const tool = ToolId.parse("npm:example");
    const old_bin = try ctx.join(&.{ try layout.packageInstallDir(ctx, tool, "1.0.0", "20.0.0"), "bin" });
    const new_bin = try ctx.join(&.{ try layout.packageInstallDir(ctx, tool, "2.0.0", "22.0.0"), "bin" });
    try f.writeExecutable(try ctx.join(&.{ old_bin, "old-command" }), "");
    try f.writeExecutable(try ctx.join(&.{ new_bin, "new-command" }), "");
    try namemap.registerPackageCommands(ctx, tool);
    try testing.expectEqualStrings(tool.name, (try lookupTool(&f, "old-command")).?);
    try testing.expectEqualStrings(tool.name, (try lookupTool(&f, "new-command")).?);
}

test "name-map parsing rejects malformed lines" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ctx = &f.ctx;
    const entries = try namemap.parse(ctx, "a npm:x bin/a\r\nb gopkg:y bin/b\n");
    try testing.expectEqual(2, entries.len);
    for ([_][]const u8{
        "a npm:x\n",
        "a npm:x bin/b\n",
        "a nodejs bin/a\n",
        "b npm:x bin/b\na npm:x bin/a\n",
        "a npm:x bin/a\na npm:x bin/a\n",
    }) |content| try testing.expectError(error.Invalid, namemap.parse(ctx, content));
}

test "install locks are exclusive and reusable" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const path = try f.path(&.{"tool.lock"});
    var first = try lockfile.InstallLock.acquire(&f.ctx, path, lockfile.InstallLock.default_timeout_ms);
    try testing.expectError(error.Failed, lockfile.InstallLock.acquire(&f.ctx, path, 50));
    first.release(f.ctx.io);
    var second = try lockfile.InstallLock.acquire(&f.ctx, path, 50);
    second.release(f.ctx.io);
}

test "SHA-256 verification rejects mismatches" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const path = try f.path(&.{"payload"});
    try f.writeFile(path, "abc");
    const expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    try testing.expectEqualStrings(expected, &try transport.sha256File(&f.ctx, path));
    try transport.verifySha256(&f.ctx, path, expected);
    try transport.verifySha256(&f.ctx, path, "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD");
    try testing.expectError(error.Invalid, transport.verifySha256(&f.ctx, path, "0000000000000000000000000000000000000000000000000000000000000000"));
}

test "sync creates no Java shims" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const tool = ToolId.parse("java");
    _ = try createJdk(&f, "21.0.8+9");
    const dispatcher = try f.path(&.{executableName("selever")});
    try f.writeFile(dispatcher, "dispatcher");
    try shims.syncShims(&f.ctx, &.{
        .{ .tool = tool, .request = "21", .version = "21.0.8+9" },
    }, dispatcher);
    const shim_dir = try layout.shimDir(&f.ctx);
    for ([_][]const u8{ executableName("java"), executableName("javac") }) |name|
        try testing.expect(!files.fileExists(&f.ctx, try f.ctx.join(&.{ shim_dir, name })));
}

test "Windows shims target a selever-owned dispatcher copy" {
    if (!is_windows) return error.SkipZigTest;
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const ctx = &f.ctx;
    const tool = ToolId.parse("nodejs");
    _ = try createRuntime(&f, tool, "0.0.0-test");
    const installed = [_]installer.InstalledSelection{
        .{ .tool = tool, .request = "0.0.0-test", .version = "0.0.0-test" },
    };

    const dispatcher = try f.path(&.{ "opt", "selever", "2.2.1", "selever.exe" });
    try f.writeFile(dispatcher, "old");
    try shims.syncShims(ctx, &installed, dispatcher);
    const shim = try ctx.join(&.{ try layout.shimDir(ctx), "node.exe" });
    try testing.expect(files.symlinkExists(ctx, shim));
    try testing.expect(try files.sameFile(ctx, try layout.dispatcherPath(ctx), shim));
    try testing.expect(!try files.sameFile(ctx, dispatcher, shim));
    try testing.expectEqualStrings("old", try files.readFile(ctx, shim));

    const upgraded = try f.path(&.{ "opt", "selever", "2.2.2", "selever.exe" });
    try f.writeFile(upgraded, "upgraded");
    try testing.expectEqualStrings(try layout.dispatcherPath(ctx), try shims.stageDispatcher(ctx, upgraded));
    try testing.expectEqualStrings("upgraded", try files.readFile(ctx, shim));
    try testing.expectEqualStrings("old", try files.readFile(ctx, dispatcher));

    // An unchanged build is not copied again.
    const staged = try files.stat(ctx, try layout.dispatcherPath(ctx));
    _ = try shims.stageDispatcher(ctx, upgraded);
    try testing.expectEqual(staged.inode, (try files.stat(ctx, try layout.dispatcherPath(ctx))).inode);
}

test "sync creates a native dispatcher shim" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const ctx = &f.ctx;
    const tool = ToolId.parse("nodejs");
    _ = try createRuntime(&f, tool, "0.0.0-test");
    const dispatcher = try f.path(&.{executableName("selever")});
    try f.writeFile(dispatcher, "dispatcher");
    try shims.syncShims(ctx, &.{
        .{ .tool = tool, .request = "0.0.0-test", .version = "0.0.0-test" },
    }, dispatcher);
    const shim = try ctx.join(&.{ try layout.shimDir(ctx), executableName("node") });
    try testing.expect(files.fileExists(ctx, shim));
    try testing.expect(files.symlinkExists(ctx, shim));
    const expected = if (is_windows) try layout.dispatcherPath(ctx) else dispatcher;
    try testing.expect(try files.sameFile(ctx, expected, shim));

    // A second sync keeps the shim, and unmanaged files are left alone.
    try shims.syncShims(ctx, &.{
        .{ .tool = tool, .request = "0.0.0-test", .version = "0.0.0-test" },
    }, dispatcher);
    try testing.expect(files.symlinkExists(ctx, shim));
    const go = ToolId.parse("golang");
    _ = try createRuntime(&f, go, "1.24.1");
    try f.writeFile(try ctx.join(&.{ try layout.shimDir(ctx), executableName("go") }), "mine");
    try testing.expectError(error.Invalid, shims.syncShims(ctx, &.{
        .{ .tool = go, .request = "1.24.1", .version = "1.24.1" },
    }, dispatcher));
}
