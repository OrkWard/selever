const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const files = @import("files.zig");

/// Variables to set and list entries to prepend, in priority order.
pub const Changes = struct {
    variables: std.array_hash_map.String([]const u8) = .empty,
    prepends: std.array_hash_map.String(std.ArrayList([]const u8)) = .empty,

    pub fn setVariable(changes: *Changes, gpa: Allocator, name: []const u8, value: []const u8) !void {
        try changes.variables.put(gpa, name, value);
    }

    /// Earlier entries end up first.
    pub fn prepend(changes: *Changes, gpa: Allocator, name: []const u8, entries: []const []const u8) !void {
        const slot = try changes.prepends.getOrPut(gpa, name);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.appendSlice(gpa, entries);
    }

    /// Lower priority: other's lists go after ours, and its variables only
    /// fill names we don't set.
    pub fn merge(changes: *Changes, gpa: Allocator, other: Changes) !void {
        var variables = other.variables.iterator();
        while (variables.next()) |entry| {
            if (!changes.variables.contains(entry.key_ptr.*))
                try changes.setVariable(gpa, entry.key_ptr.*, entry.value_ptr.*);
        }
        var prepends = other.prepends.iterator();
        while (prepends.next()) |entry|
            try changes.prepend(gpa, entry.key_ptr.*, entry.value_ptr.items);
    }

    pub fn variable(changes: Changes, name: []const u8) ?[]const u8 {
        return changes.variables.get(name);
    }

    pub fn prepended(changes: Changes, name: []const u8) []const []const u8 {
        const entries = changes.prepends.get(name) orelse return &.{};
        return entries.items;
    }

    pub fn applyTo(changes: Changes, gpa: Allocator, environ: *Environ.Map) !void {
        var prepends = changes.prepends.iterator();
        while (prepends.next()) |entry| {
            var value: std.ArrayList(u8) = .empty;
            for (entry.value_ptr.items) |item| {
                if (value.items.len > 0) try value.append(gpa, files.path_list_separator);
                try value.appendSlice(gpa, item);
            }
            const existing = environ.get(entry.key_ptr.*) orelse "";
            if (existing.len > 0) {
                try value.append(gpa, files.path_list_separator);
                try value.appendSlice(gpa, existing);
            }
            try environ.put(entry.key_ptr.*, value.items);
        }
        var variables = changes.variables.iterator();
        while (variables.next()) |entry| try environ.put(entry.key_ptr.*, entry.value_ptr.*);
    }
};
