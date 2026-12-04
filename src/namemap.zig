//! name-map: which package owns each package command. One sorted line per
//! command: <command> <tool> bin/<command>.

const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;

const Context = @import("Context.zig");
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const layout = @import("layout.zig");
const lockfile = @import("lockfile.zig");
const ToolId = catalog.ToolId;

pub const Entry = struct {
    command: []const u8,
    tool: []const u8,
    locator: []const u8,
};

const reserved_commands = [_][]const u8{
    "node", "npm", "npx", "corepack", "go", "gofmt", "zig", "zls", "selever",
};

fn validCommand(command: []const u8) bool {
    return command.len > 0 and mem.findAny(u8, command, " \t\r\n/\\") == null;
}

pub fn parse(ctx: *Context, content: []const u8) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    var lines = mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        var fields: std.ArrayList([]const u8) = .empty;
        var split = mem.splitScalar(u8, line, ' ');
        while (split.next()) |field| try fields.append(ctx.arena, field);
        const valid_shape = fields.items.len == 3 and for (fields.items) |field| {
            if (field.len == 0) break false;
        } else true;
        if (!valid_shape) return ctx.invalid("invalid name-map line: {s}", .{line});
        const command = fields.items[0];
        if (!validCommand(command)) return ctx.invalid("invalid command in name-map: {s}", .{command});
        if (!ToolId.parse(fields.items[1]).isPackage())
            return ctx.invalid("invalid package in name-map: {s}", .{fields.items[1]});
        if (!mem.startsWith(u8, fields.items[2], "bin/") or !mem.eql(u8, fields.items[2][4..], command))
            return ctx.invalid("invalid locator in name-map: {s}", .{fields.items[2]});
        if (entries.items.len > 0) switch (mem.order(u8, entries.items[entries.items.len - 1].command, command)) {
            .lt => {},
            .eq => return ctx.invalid("duplicate command in name-map: {s}", .{command}),
            .gt => return ctx.invalid("name-map is not sorted at: {s}", .{command}),
        };
        try entries.append(ctx.arena, .{ .command = command, .tool = fields.items[1], .locator = fields.items[2] });
    }
    return entries.items;
}

pub fn load(ctx: *Context) ![]Entry {
    const path = try layout.nameMapPath(ctx);
    if (!files.fileExists(ctx, path)) return &.{};
    if ((try files.stat(ctx, path)).size > 4 * 1024 * 1024)
        return ctx.invalid("name-map is too large: {s}", .{path});
    return parse(ctx, try files.readFile(ctx, path));
}

fn lessByCommand(_: void, a: Entry, b: Entry) bool {
    return mem.lessThan(u8, a.command, b.command);
}

fn save(ctx: *Context, entries: []const Entry) !void {
    const sorted = try ctx.arena.dupe(Entry, entries);
    mem.sort(Entry, sorted, {}, lessByCommand);
    var content: std.ArrayList(u8) = .empty;
    for (sorted) |entry| try content.print(ctx.arena, "{s} {s} {s}\n", .{ entry.command, entry.tool, entry.locator });
    try files.createDir(ctx, try layout.dataRoot(ctx));
    const path = try layout.nameMapPath(ctx);
    const temporary = try ctx.fmt("{s}.tmp", .{path});
    try files.writeFile(ctx, temporary, content.items);
    try files.rename(ctx, temporary, path);
}

pub fn lookup(ctx: *Context, command: []const u8) !?Entry {
    for (try load(ctx)) |entry| {
        switch (mem.order(u8, entry.command, command)) {
            .lt => {},
            .eq => return entry,
            .gt => return null,
        }
    }
    return null;
}

pub fn allCommands(ctx: *Context) ![]const []const u8 {
    var commands: std.ArrayList([]const u8) = .empty;
    for (try load(ctx)) |entry| try commands.append(ctx.arena, entry.command);
    return commands.items;
}

fn contains(items: []const []const u8, value: []const u8) bool {
    for (items) |item| if (mem.eql(u8, item, value)) return true;
    return false;
}

/// The commands an install's bin directory provides.
fn commandsInInstall(ctx: *Context, root: []const u8) ![]const []const u8 {
    var commands: std.ArrayList([]const u8) = .empty;
    for (try files.list(ctx, try ctx.join(&.{ root, "bin" }))) |entry| {
        if (entry.kind != .file and entry.kind != .link_to_file) continue;
        if (!files.isExecutableFile(ctx, entry.path)) continue;
        var name = entry.name;
        if (builtin.os.tag == .windows) {
            const extension = std.fs.path.extension(entry.name);
            const allowed = for ([_][]const u8{ ".exe", ".cmd", "" }) |candidate| {
                if (std.ascii.eqlIgnoreCase(extension, candidate)) break true;
            } else false;
            if (!allowed) continue;
            name = std.fs.path.stem(entry.name);
        }
        if (validCommand(name) and !contains(commands.items, name)) try commands.append(ctx.arena, name);
    }
    return commands.items;
}

/// The commands of every installed version of a package.
fn installedPackageCommands(ctx: *Context, tool: ToolId) ![]const []const u8 {
    var commands: std.ArrayList([]const u8) = .empty;
    for (try files.list(ctx, try layout.packageRoot(ctx, tool))) |parent| {
        if (parent.kind != .directory) continue;
        for (try files.list(ctx, try ctx.join(&.{ parent.path, "versions" }))) |version| {
            if (version.kind != .directory) continue;
            for (try commandsInInstall(ctx, version.path)) |command| {
                if (!contains(commands.items, command)) try commands.append(ctx.arena, command);
            }
        }
    }
    return commands.items;
}

fn validateCommands(ctx: *Context, tool: ToolId, commands: []const []const u8, existing: []const Entry) !void {
    if (commands.len == 0) return ctx.invalid("{s} provides no commands", .{tool.name});
    for (commands) |command| {
        if (contains(&reserved_commands, command))
            return ctx.invalid("{s}: command is reserved by a built-in tool", .{command});
        for (existing) |entry| {
            if (mem.eql(u8, entry.command, command) and !mem.eql(u8, entry.tool, tool.name))
                return ctx.invalid("{s}: command already belongs to {s}", .{ command, entry.tool });
        }
    }
}

/// Holds the name-map lock; restores the original map unless committed.
pub const Transaction = struct {
    lock: lockfile.InstallLock,
    original: []const Entry,
    active: bool,
    committed: bool,

    pub fn begin(ctx: *Context) !Transaction {
        const lock_path = try ctx.join(&.{ try layout.dataRoot(ctx), "name-map.lock" });
        var lock = try lockfile.InstallLock.acquire(ctx, lock_path, lockfile.InstallLock.default_timeout_ms);
        errdefer lock.release(ctx.io);
        return .{ .lock = lock, .original = try load(ctx), .active = true, .committed = false };
    }

    pub fn finish(transaction: *Transaction, ctx: *Context) !void {
        if (!transaction.active) return;
        defer {
            transaction.lock.release(ctx.io);
            transaction.active = false;
        }
        if (!transaction.committed) try save(ctx, transaction.original);
    }

    pub fn commit(transaction: *Transaction, ctx: *Context) !void {
        if (!transaction.active) return ctx.invalid("name-map transaction is not active", .{});
        transaction.committed = true;
    }

    /// Claims the commands in install_root before the install is published.
    pub fn reservePackageCommands(transaction: *Transaction, ctx: *Context, tool: ToolId, install_root: []const u8) !void {
        if (!transaction.active) return ctx.invalid("name-map transaction is not active", .{});
        const commands = try commandsInInstall(ctx, install_root);
        const existing = try load(ctx);
        try validateCommands(ctx, tool, commands, existing);
        var updated: std.ArrayList(Entry) = .empty;
        try updated.appendSlice(ctx.arena, existing);
        for (commands) |command| {
            for (existing) |entry| {
                if (mem.eql(u8, entry.command, command)) break;
            } else try updated.append(ctx.arena, .{
                .command = command,
                .tool = tool.name,
                .locator = try ctx.fmt("bin/{s}", .{command}),
            });
        }
        try save(ctx, updated.items);
    }

    /// Replaces the package's entries with the commands of all its installs.
    pub fn registerPackageCommands(transaction: *Transaction, ctx: *Context, tool: ToolId) !void {
        if (!transaction.active) return ctx.invalid("name-map transaction is not active", .{});
        if (!tool.isPackage()) return ctx.invalid("not a package: {s}", .{tool.name});
        const commands = try installedPackageCommands(ctx, tool);
        const existing = try load(ctx);
        try validateCommands(ctx, tool, commands, existing);
        var updated: std.ArrayList(Entry) = .empty;
        for (existing) |entry| {
            if (!mem.eql(u8, entry.tool, tool.name)) try updated.append(ctx.arena, entry);
        }
        for (commands) |command| try updated.append(ctx.arena, .{
            .command = command,
            .tool = tool.name,
            .locator = try ctx.fmt("bin/{s}", .{command}),
        });
        try save(ctx, updated.items);
    }
};

pub fn registerPackageCommands(ctx: *Context, tool: ToolId) !void {
    var transaction = try Transaction.begin(ctx);
    defer transaction.finish(ctx) catch {};
    try transaction.registerPackageCommands(ctx, tool);
    try transaction.commit(ctx);
}
