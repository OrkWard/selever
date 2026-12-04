//! Lenient access to parsed JSON: missing or mistyped values read as empty.

const std = @import("std");
const Value = std.json.Value;

const Context = @import("Context.zig");

pub fn parse(ctx: *Context, text: []const u8, source: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, ctx.arena, text, .{
        .duplicate_field_behavior = .use_last,
        .max_value_len = std.math.maxInt(usize),
    }) catch |err| ctx.fail("invalid JSON from {s}: {t}", .{ source, err });
}

pub fn get(value: ?Value, key: []const u8) ?Value {
    const present = value orelse return null;
    return switch (present) {
        .object => |object| object.get(key),
        else => null,
    };
}

pub fn has(value: ?Value, key: []const u8) bool {
    return get(value, key) != null;
}

pub fn string(value: ?Value) []const u8 {
    const present = value orelse return "";
    return switch (present) {
        .string => |s| s,
        else => "",
    };
}

pub fn isString(value: ?Value) bool {
    const present = value orelse return false;
    return present == .string;
}

pub fn integer(value: ?Value) i64 {
    const present = value orelse return 0;
    return switch (present) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

pub fn boolean(value: ?Value) bool {
    const present = value orelse return false;
    return switch (present) {
        .bool => |b| b,
        else => false,
    };
}

pub fn items(value: ?Value) []Value {
    const present = value orelse return &.{};
    return switch (present) {
        .array => |array| array.items,
        else => &.{},
    };
}

pub fn keys(value: ?Value) []const []const u8 {
    const present = value orelse return &.{};
    return switch (present) {
        .object => |object| object.keys(),
        else => &.{},
    };
}

pub fn values(value: ?Value) []Value {
    const present = value orelse return &.{};
    return switch (present) {
        .object => |object| object.values(),
        else => &.{},
    };
}
