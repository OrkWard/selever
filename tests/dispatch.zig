const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const selever = @import("selever");
const dispatch = selever.dispatch;
const files = selever.files;
const layout = selever.layout;
const namemap = selever.namemap;
const resolver = selever.resolver;
const ToolId = selever.catalog.ToolId;
const support = @import("support.zig");
const executableName = support.executableName;

const is_windows = builtin.os.tag == .windows;

fn createRuntime(f: *support.Fixture, tool: ToolId, version: []const u8) ![]const u8 {
    const root = try layout.runtimeInstallDir(&f.ctx, tool, version);
    try f.writeExecutable(try resolver.runtimeExecutable(&f.ctx, tool, root), "");
    return root;
}

fn setUp(f: *support.Fixture, tool_versions: []const u8) !void {
    try f.init();
    try f.configureRoots();
    try f.writeFile(try f.path(&.{".tool-versions"}), tool_versions);
}

test "missing installation is an error" {
    var f: support.Fixture = undefined;
    try setUp(&f, "nodejs 0.0.0-test\n");
    defer f.deinit();
    try testing.expectError(error.Invalid, dispatch.resolveCommand(&f.ctx, "node", f.root));
}

test "resolves a runtime selector locally" {
    var f: support.Fixture = undefined;
    try setUp(&f, "nodejs 22\n");
    defer f.deinit();
    const tool = ToolId.parse("nodejs");
    const install = try createRuntime(&f, tool, "22.14.0");
    try resolver.createRuntimeLinks(&f.ctx, tool, "22", "22.14.0");

    const resolved = try dispatch.resolveCommand(&f.ctx, "node", f.root);
    try testing.expectEqualStrings(try resolver.runtimeExecutable(&f.ctx, tool, install), resolved.executable);
    try testing.expectEqualStrings("22", resolved.version);
}

test "npm runs through the selected node" {
    var f: support.Fixture = undefined;
    try setUp(&f, "nodejs 22\n");
    defer f.deinit();
    const tool = ToolId.parse("nodejs");
    const install = try createRuntime(&f, tool, "22.14.0");
    try resolver.createRuntimeLinks(&f.ctx, tool, "22", "22.14.0");
    const modules = if (is_windows)
        try f.ctx.join(&.{ install, "node_modules" })
    else
        try f.ctx.join(&.{ install, "lib", "node_modules" });
    const script = try f.ctx.join(&.{ modules, "npm", "bin", "npm-cli.js" });
    try f.writeFile(script, "");

    const resolved = try dispatch.resolveCommand(&f.ctx, "npm", f.root);
    try testing.expectEqualStrings(try resolver.runtimeExecutable(&f.ctx, tool, install), resolved.executable);
    try support.expectStrings(&.{script}, resolved.arguments);
}

test "pins Node for an npm package command" {
    var f: support.Fixture = undefined;
    try setUp(&f, "npm:typescript 22:5.9.3\n");
    defer f.deinit();
    const ctx = &f.ctx;
    const node_tool = ToolId.parse("nodejs");
    const node_root = try createRuntime(&f, node_tool, "22.14.0");
    try resolver.createRuntimeLinks(ctx, node_tool, "22", "22.14.0");

    const tool = ToolId.parse("npm:typescript");
    const package_root = try layout.packageInstallDir(ctx, tool, "5.9.3", "22.14.0");
    const script = try ctx.join(&.{ package_root, "node_modules", "typescript", "bin", "tsc" });
    try f.writeExecutable(script, "#!/usr/bin/env node\n");
    const bin = try ctx.join(&.{ package_root, "bin" });
    try files.createDir(ctx, bin);
    try files.createSymlink(ctx, try files.relative(ctx, script, bin), try ctx.join(&.{ bin, "tsc" }));
    try resolver.createPackageLink(ctx, tool, "5.9.3", "5.9.3", "22.14.0");
    try f.writeFile(try layout.nameMapPath(ctx), "tsc npm:typescript bin/tsc\n");

    const resolved = try dispatch.resolveCommand(ctx, "tsc", f.root);
    try testing.expectEqualStrings(try resolver.runtimeExecutable(ctx, node_tool, node_root), resolved.executable);
    try support.expectStrings(&.{try ctx.join(&.{ bin, "tsc" })}, resolved.arguments);
}

test "resolves a Go package executable through name-map" {
    var f: support.Fixture = undefined;
    try setUp(&f, "gopkg:example.invalid/gopls 1.24:v1.0.0\n");
    defer f.deinit();
    const ctx = &f.ctx;
    const go_tool = ToolId.parse("golang");
    _ = try createRuntime(&f, go_tool, "1.24.1");
    try resolver.createRuntimeLinks(ctx, go_tool, "1.24", "1.24.1");

    const tool = ToolId.parse("gopkg:example.invalid/gopls");
    const package_root = try layout.packageInstallDir(ctx, tool, "v1.0.0", "1.24.1");
    const executable = try ctx.join(&.{ package_root, "bin", executableName("gopls") });
    try f.writeExecutable(executable, "");
    try resolver.createPackageLink(ctx, tool, "v1.0.0", "v1.0.0", "1.24.1");
    try f.writeFile(try layout.nameMapPath(ctx), "gopls gopkg:example.invalid/gopls bin/gopls\n");

    const resolved = try dispatch.resolveCommand(ctx, "gopls", f.root);
    try testing.expectEqualStrings(executable, resolved.executable);
}

test "preserves dots in Unix command names" {
    if (is_windows) return error.SkipZigTest;
    var f: support.Fixture = undefined;
    try setUp(&f, "gopkg:example.invalid/dotted 1.24:v1.0.0\n");
    defer f.deinit();
    const ctx = &f.ctx;
    const go_tool = ToolId.parse("golang");
    _ = try createRuntime(&f, go_tool, "1.24.1");
    try resolver.createRuntimeLinks(ctx, go_tool, "1.24", "1.24.1");

    const tool = ToolId.parse("gopkg:example.invalid/dotted");
    const package_root = try layout.packageInstallDir(ctx, tool, "v1.0.0", "1.24.1");
    const executable = try ctx.join(&.{ package_root, "bin", "tool.js" });
    try f.writeExecutable(executable, "");
    try resolver.createPackageLink(ctx, tool, "v1.0.0", "v1.0.0", "1.24.1");
    try namemap.registerPackageCommands(ctx, tool);

    try testing.expectEqualStrings("tool.js", try dispatch.invocationName(ctx, "/tmp/tool.js"));
    try testing.expectEqualStrings("bin/tool.js", (try namemap.lookup(ctx, "tool.js")).?.locator);
    try testing.expectEqualStrings(executable, (try dispatch.resolveCommand(ctx, "tool.js", f.root)).executable);
}

test "Windows invocation names drop the extension and case" {
    if (!is_windows) return error.SkipZigTest;
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqualStrings("node", try dispatch.invocationName(&f.ctx, "C:\\shims\\Node.EXE"));
    try testing.expectEqualStrings("node", try dispatch.invocationName(&f.ctx, "node"));
}

test "system selection skips non-executable PATH entries" {
    if (is_windows) return error.SkipZigTest;
    var f: support.Fixture = undefined;
    try setUp(&f, "nodejs system\n");
    defer f.deinit();
    const first = try f.path(&.{"first"});
    const second = try f.path(&.{"second"});
    try f.writeFile(try f.ctx.join(&.{ first, "node" }), "");
    try f.writeExecutable(try f.ctx.join(&.{ second, "node" }), "");
    try f.environ.put("PATH", try f.ctx.fmt("{s}:{s}", .{ first, second }));

    try testing.expectEqualStrings(
        try f.ctx.join(&.{ second, "node" }),
        (try dispatch.resolveCommand(&f.ctx, "node", f.root)).executable,
    );
}

test "java commands are not dispatched" {
    var f: support.Fixture = undefined;
    try setUp(&f, "java 21\n");
    defer f.deinit();
    const ctx = &f.ctx;
    const tool = ToolId.parse("java");
    const install = try layout.runtimeInstallDir(ctx, tool, "21.0.8+9");
    try f.writeExecutable(try ctx.join(&.{ install, "bin", executableName("java") }), "");
    try f.writeExecutable(try ctx.join(&.{ install, "bin", executableName("javac") }), "");
    try resolver.createRuntimeLinks(ctx, tool, "21", "21.0.8+9");
    try testing.expectError(error.Invalid, dispatch.resolveCommand(ctx, "javac", f.root));
}

test "path selection does not claim another tool command" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const custom = try f.path(&.{"custom"});
    try f.writeFile(try f.ctx.join(&.{ custom, executableName("go") }), "");
    try f.writeFile(try f.path(&.{".tool-versions"}), try f.ctx.fmt("nodejs path:{s}\n", .{custom}));
    try testing.expectError(error.Invalid, dispatch.resolveCommand(&f.ctx, "go", f.root));
}

test "path selection finds the command in bin" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.configureRoots();
    const custom = try f.path(&.{"custom"});
    const node = try f.ctx.join(&.{ custom, "bin", executableName("node") });
    try f.writeExecutable(node, "");
    try f.writeFile(try f.path(&.{".tool-versions"}), try f.ctx.fmt("nodejs path:{s}\n", .{custom}));
    try testing.expectEqualStrings(node, (try dispatch.resolveCommand(&f.ctx, "node", f.root)).executable);
}
