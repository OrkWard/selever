const std = @import("std");
const testing = std.testing;
const selever = @import("selever");
const cli = selever.cli;
const support = @import("support.zig");

fn run(arguments: []const []const u8) !u32 {
    var f: support.Fixture = undefined;
    try f.init();
    defer f.deinit();
    return cli.run(&f.ctx, arguments);
}

test "bare invocation displays help successfully" {
    try testing.expectEqual(cli.exit_success, try run(&.{}));
}

test "help displays successfully" {
    try testing.expectEqual(cli.exit_success, try run(&.{"--help"}));
}

test "help documents supported tools and selectors" {
    for ([_][]const u8{ "nodejs", "golang", "java", "zig", "zls", "npm:<package>", "gopkg:<module>" }) |tool|
        try testing.expect(std.mem.find(u8, cli.usage, tool) != null);
    try testing.expect(std.mem.find(u8, cli.usage, "system and path:<directory>") != null);
    try testing.expect(std.mem.find(u8, cli.usage, "<node-selector>:<package-selector>") != null);
}

test "exec requires its delimiter and a command" {
    try testing.expectEqual(cli.exit_usage, try run(&.{"exec"}));
    try testing.expectEqual(cli.exit_usage, try run(&.{ "exec", "java" }));
    try testing.expectEqual(cli.exit_usage, try run(&.{ "exec", "--" }));
}

test "unknown arguments are usage errors" {
    try testing.expectEqual(cli.exit_usage, try run(&.{"--unknown"}));
    try testing.expectEqual(cli.exit_usage, try run(&.{ "install", "--force" }));
    try testing.expectEqual(cli.exit_usage, try run(&.{ "list", "extra" }));
}
