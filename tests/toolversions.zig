const std = @import("std");
const testing = std.testing;
const selever = @import("selever");
const catalog = selever.catalog;
const files = selever.files;
const toolversions = selever.toolversions;
const support = @import("support.zig");

test "parses comments and runtime fallbacks" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const selections = try toolversions.parseContent(&f.ctx, "nodejs 22 20 # fallback\n# comment\ngolang 1.24\n", "", toolversions.tool_versions_file);
    try testing.expectEqual(2, selections.len);
    try testing.expectEqualStrings("nodejs", selections[0].name);
    try support.expectStrings(&.{ "22", "20" }, selections[0].versions);
    try testing.expectEqualStrings("golang", selections[1].name);
}

test "package selections use one explicit runtime pair" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const pair = try catalog.parsePackagePair(&f.ctx, "lts/iron:latest");
    try testing.expectEqualStrings("lts/iron", pair.runtime);
    try testing.expectEqualStrings("latest", pair.package);
    try testing.expectError(error.Invalid, catalog.parsePackagePair(&f.ctx, "latest"));
}

test "global config provides lowest-priority per-tool fallbacks" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const child = try f.path(&.{ "project", "subdir" });
    const config = try f.path(&.{"config"});
    try files.createDir(&f.ctx, child);
    try f.writeFile(try f.path(&.{".tool-versions"}), "nodejs 20\ngolang 1.24\n");
    try f.writeFile(try f.path(&.{ "project", ".tool-versions" }), "nodejs 22\n");
    try f.writeFile(try f.path(&.{ "config", "tool-versions" }), "nodejs 18\ngolang 1.23\nzig 0.13.0\n");

    const documents = try toolversions.discover(&f.ctx, child, config);
    const global_path = try f.path(&.{ "config", "tool-versions" });
    try testing.expectEqualStrings(global_path, documents[documents.len - 1].path);
    const selections = try toolversions.visibleSelections(&f.ctx, child, config);
    const node = toolversions.findSelection(selections, "nodejs").?;
    const go = toolversions.findSelection(selections, "golang").?;
    const zig = toolversions.findSelection(selections, "zig").?;
    try support.expectStrings(&.{"22"}, selections[node].versions);
    try support.expectStrings(&.{"1.24"}, selections[go].versions);
    try support.expectStrings(&.{"0.13.0"}, selections[zig].versions);
    try testing.expectEqualStrings(global_path, selections[zig].source);
}

test "SELEVER_CONFIG_DIR selects the global file" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const workspace = try f.path(&.{"workspace"});
    try files.createDir(&f.ctx, workspace);
    const global_path = try f.path(&.{ "config", "tool-versions" });
    try f.writeFile(global_path, "zls 0.14.0\n");
    try f.environ.put("SELEVER_CONFIG_DIR", try f.path(&.{"config"}));

    const selection = try toolversions.resolveSelection(&f.ctx, "zls", workspace, "");
    try support.expectStrings(&.{"0.14.0"}, selection.versions);
    try testing.expectEqualStrings(global_path, selection.source);
}

test "nearest duplicate wins" {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const child = try f.path(&.{"child"});
    try f.writeFile(try f.path(&.{".tool-versions"}), "zig 0.13.0\n");
    try f.writeFile(try f.path(&.{ "child", ".tool-versions" }), "zig 0.14.0\nzig 0.15.0\n");

    const selection = try toolversions.resolveSelection(&f.ctx, "zig", child, try f.path(&.{"config"}));
    try support.expectStrings(&.{"0.14.0"}, selection.versions);
}
