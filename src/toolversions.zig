const std = @import("std");
const mem = std.mem;

const Context = @import("Context.zig");
const files = @import("files.zig");
const layout = @import("layout.zig");

pub const tool_versions_file = ".tool-versions";
pub const global_tool_versions_file = "tool-versions";

pub const ToolSelection = struct {
    name: []const u8,
    versions: []const []const u8,
    directory: []const u8 = "",
    source: []const u8 = tool_versions_file,
};

pub const Document = struct {
    path: []const u8,
    selections: []const ToolSelection,
};

pub fn parseContent(ctx: *Context, content: []const u8, directory: []const u8, source: []const u8) ![]ToolSelection {
    var selections: std.ArrayList(ToolSelection) = .empty;
    var lines = mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const body = line[0 .. mem.findScalar(u8, line, '#') orelse line.len];
        var fields: std.ArrayList([]const u8) = .empty;
        var tokens = mem.tokenizeAny(u8, body, " \t\r\x0b\x0c");
        while (tokens.next()) |token| try fields.append(ctx.arena, token);
        if (fields.items.len < 2) continue;
        try selections.append(ctx.arena, .{
            .name = fields.items[0],
            .versions = fields.items[1..],
            .directory = directory,
            .source = source,
        });
    }
    return selections.items;
}

pub fn readToolVersions(ctx: *Context, path: []const u8) ![]ToolSelection {
    return parseContent(ctx, try files.readFile(ctx, path), files.parentDir(path), path);
}

/// The .tool-versions files from start_dir up to the root, nearest first,
/// then the global file in config_dir (by default the config root).
pub fn discover(ctx: *Context, start_dir: []const u8, config_dir: []const u8) ![]Document {
    var documents: std.ArrayList(Document) = .empty;
    var directory = try files.absolute(ctx, start_dir);
    while (true) {
        const path = try ctx.join(&.{ directory, tool_versions_file });
        if (files.fileExists(ctx, path))
            try documents.append(ctx.arena, .{ .path = path, .selections = try readToolVersions(ctx, path) });
        const parent = files.parentDir(directory);
        if (parent.len == 0 or files.pathsEqual(parent, directory)) break;
        directory = try ctx.arena.dupe(u8, parent);
    }

    const global_root = if (config_dir.len > 0)
        try files.absolute(ctx, config_dir)
    else
        try layout.configRoot(ctx);
    const global_path = try ctx.join(&.{ global_root, global_tool_versions_file });
    if (files.fileExists(ctx, global_path))
        try documents.append(ctx.arena, .{ .path = global_path, .selections = try readToolVersions(ctx, global_path) });
    return documents.items;
}

/// The first selection of every tool across the discovered files.
pub fn visibleSelections(ctx: *Context, start_dir: []const u8, config_dir: []const u8) ![]ToolSelection {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var selections: std.ArrayList(ToolSelection) = .empty;
    for (try discover(ctx, start_dir, config_dir)) |document| {
        for (document.selections) |selection| {
            const entry = try seen.getOrPut(ctx.arena, selection.name);
            if (!entry.found_existing) try selections.append(ctx.arena, selection);
        }
    }
    return selections.items;
}

pub fn findSelection(selections: []const ToolSelection, name: []const u8) ?usize {
    for (selections, 0..) |selection, index| {
        if (mem.eql(u8, selection.name, name)) return index;
    }
    return null;
}

pub fn resolveSelection(ctx: *Context, name: []const u8, start_dir: []const u8, config_dir: []const u8) !ToolSelection {
    const selections = try visibleSelections(ctx, start_dir, config_dir);
    const index = findSelection(selections, name) orelse
        return ctx.invalid("no version configured for {s} in tool version files", .{name});
    return selections[index];
}
