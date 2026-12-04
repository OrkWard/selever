//! File system helpers. Failures come back as error.Failed with a message
//! naming the path.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const fs_path = std.fs.path;

const Context = @import("Context.zig");

const native_os = builtin.os.tag;

pub const exe_suffix = if (native_os == .windows) ".exe" else "";
pub const path_list_separator: u8 = fs_path.delimiter;

fn kindOf(ctx: *Context, path: []const u8, follow_symlinks: bool) ?Io.File.Kind {
    if (path.len == 0) return null;
    const info = Dir.cwd().statFile(ctx.io, path, .{
        .follow_symlinks = follow_symlinks,
    }) catch return null;
    return info.kind;
}

/// Anything but a directory, following symlinks.
pub fn fileExists(ctx: *Context, path: []const u8) bool {
    const kind = kindOf(ctx, path, true) orelse return false;
    return kind != .directory;
}

pub fn dirExists(ctx: *Context, path: []const u8) bool {
    return kindOf(ctx, path, true) == .directory;
}

pub fn symlinkExists(ctx: *Context, path: []const u8) bool {
    return kindOf(ctx, path, false) == .sym_link;
}

/// A file this user may execute. Windows only needs the file to exist.
pub fn isExecutableFile(ctx: *Context, path: []const u8) bool {
    if (!fileExists(ctx, path)) return false;
    if (native_os == .windows) return true;
    Dir.cwd().access(ctx.io, path, .{ .execute = true }) catch return false;
    return true;
}

pub fn stat(ctx: *Context, path: []const u8) !Io.File.Stat {
    return Dir.cwd().statFile(ctx.io, path, .{}) catch |err|
        ctx.fail("could not stat {s}: {t}", .{ path, err });
}

pub fn readFile(ctx: *Context, path: []const u8) ![]u8 {
    return Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .unlimited) catch |err|
        ctx.fail("could not read {s}: {t}", .{ path, err });
}

pub fn writeFile(ctx: *Context, path: []const u8, data: []const u8) !void {
    Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data }) catch |err|
        return ctx.fail("could not write {s}: {t}", .{ path, err });
}

/// Creates the directory and its parents.
pub fn createDir(ctx: *Context, path: []const u8) !void {
    if (path.len == 0) return;
    Dir.cwd().createDirPath(ctx.io, path) catch |err|
        return ctx.fail("could not create directory {s}: {t}", .{ path, err });
}

/// Removes a file or a symlink. A missing path is not an error.
pub fn removeFile(ctx: *Context, path: []const u8) !void {
    Dir.cwd().deleteFile(ctx.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        // Windows removes directory symlinks as directories.
        error.IsDir => if (symlinkExists(ctx, path)) {
            Dir.cwd().deleteDir(ctx.io, path) catch |dir_err|
                return ctx.fail("could not remove {s}: {t}", .{ path, dir_err });
        } else return ctx.fail("could not remove {s}: it is a directory", .{path}),
        else => return ctx.fail("could not remove {s}: {t}", .{ path, err }),
    };
}

/// Removes a directory tree, or only the link when path is a symlink. A
/// missing path is not an error.
pub fn removeDir(ctx: *Context, path: []const u8) !void {
    Dir.cwd().deleteTree(ctx.io, path) catch |err|
        return ctx.fail("could not remove {s}: {t}", .{ path, err });
}

/// Renames a file or directory, replacing a file at the destination.
pub fn rename(ctx: *Context, from: []const u8, to: []const u8) !void {
    Dir.rename(Dir.cwd(), from, Dir.cwd(), to, ctx.io) catch |err|
        return ctx.fail("could not move {s} to {s}: {t}", .{ from, to, err });
}

pub fn copyFile(ctx: *Context, from: []const u8, to: []const u8) !void {
    Dir.copyFile(Dir.cwd(), from, Dir.cwd(), to, ctx.io, .{}) catch |err|
        return ctx.fail("could not copy {s} to {s}: {t}", .{ from, to, err });
}

pub fn hardLink(ctx: *Context, from: []const u8, to: []const u8) !void {
    Dir.hardLink(Dir.cwd(), from, Dir.cwd(), to, ctx.io, .{}) catch |err|
        return ctx.fail("could not link {s} to {s}: {t}", .{ to, from, err });
}

pub fn readLink(ctx: *Context, path: []const u8) ![]u8 {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const len = Dir.cwd().readLink(ctx.io, path, &buffer) catch |err|
        return ctx.fail("could not read link {s}: {t}", .{ path, err });
    return ctx.arena.dupe(u8, buffer[0..len]);
}

/// Creates link pointing at target, which is relative to the link's
/// directory unless absolute.
pub fn createSymlink(ctx: *Context, target: []const u8, link: []const u8) !void {
    const resolved = if (fs_path.isAbsolute(target))
        target
    else
        try fs_path.resolve(ctx.arena, &.{ fs_path.dirname(link) orelse ".", target });
    Dir.cwd().symLink(ctx.io, target, link, .{
        .is_directory = dirExists(ctx, resolved),
    }) catch |err|
        return ctx.fail("could not link {s} to {s}: {t}", .{ link, target, err });
}

const FileId = struct { device: i128, index: i128 };

const ByHandleFileInformation = extern struct {
    attributes: u32,
    creation_time: [2]u32,
    last_access_time: [2]u32,
    last_write_time: [2]u32,
    volume_serial_number: u32,
    size_high: u32,
    size_low: u32,
    links: u32,
    index_high: u32,
    index_low: u32,
};

extern "kernel32" fn GetFileInformationByHandle(
    file: std.os.windows.HANDLE,
    information: *ByHandleFileInformation,
) callconv(.winapi) std.os.windows.BOOL;

fn fileId(ctx: *Context, path: []const u8) !FileId {
    switch (native_os) {
        .windows => {
            const file = try Dir.cwd().openFile(ctx.io, path, .{});
            defer file.close(ctx.io);
            var information: ByHandleFileInformation = undefined;
            if (!GetFileInformationByHandle(file.handle, &information).toBool())
                return error.Unexpected;
            return .{
                .device = information.volume_serial_number,
                .index = (@as(u64, information.index_high) << 32) | information.index_low,
            };
        },
        .linux => {
            const linux = std.os.linux;
            const path_z = try ctx.arena.dupeSentinel(u8, path, 0);
            var statx: linux.Statx = undefined;
            const rc = linux.statx(linux.AT.FDCWD, path_z, 0, .{ .INO = true }, &statx);
            if (linux.errno(rc) != .SUCCESS) return error.FileNotFound;
            return .{
                .device = (@as(u64, statx.dev_major) << 32) | statx.dev_minor,
                .index = statx.ino,
            };
        },
        else => {
            const path_z = try ctx.arena.dupeSentinel(u8, path, 0);
            var buffer: std.c.Stat = undefined;
            if (std.c.stat(path_z, &buffer) != 0) return error.FileNotFound;
            return .{ .device = buffer.dev, .index = buffer.ino };
        },
    }
}

/// Whether both paths, after following symlinks, are the same file. An
/// error means one of them could not be examined.
pub fn sameFile(ctx: *Context, a: []const u8, b: []const u8) !bool {
    const left = try fileId(ctx, a);
    const right = try fileId(ctx, b);
    return left.device == right.device and left.index == right.index;
}

pub const EntryKind = enum { file, directory, link_to_file, link_to_directory, other };

pub const Entry = struct {
    name: []const u8,
    path: []const u8,
    kind: EntryKind,
};

/// The entries of a directory; none when it does not exist.
pub fn list(ctx: *Context, directory: []const u8) ![]Entry {
    var dir = Dir.cwd().openDir(ctx.io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => return ctx.fail("could not open {s}: {t}", .{ directory, err }),
    };
    defer dir.close(ctx.io);
    var entries: std.ArrayList(Entry) = .empty;
    var iterator = dir.iterate();
    while (iterator.next(ctx.io) catch |err|
        return ctx.fail("could not list {s}: {t}", .{ directory, err })) |entry|
    {
        const path = try ctx.join(&.{ directory, entry.name });
        try entries.append(ctx.arena, .{
            .name = try ctx.arena.dupe(u8, entry.name),
            .path = path,
            .kind = switch (entry.kind) {
                .file => .file,
                .directory => .directory,
                .sym_link => if (dirExists(ctx, path)) .link_to_directory else .link_to_file,
                else => .other,
            },
        });
    }
    return entries.items;
}

/// Paths below root, relative to it: files, and directories when asked.
/// Symlinks are neither listed nor followed.
pub fn walk(ctx: *Context, root: []const u8, include_directories: bool) ![]const []const u8 {
    var dir = Dir.cwd().openDir(ctx.io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => return ctx.fail("could not open {s}: {t}", .{ root, err }),
    };
    defer dir.close(ctx.io);
    var walker = try dir.walk(ctx.arena);
    defer walker.deinit(ctx.io);
    var paths: std.ArrayList([]const u8) = .empty;
    while (walker.next(ctx.io) catch |err|
        return ctx.fail("could not walk {s}: {t}", .{ root, err })) |entry|
    {
        if (entry.kind == .file or (include_directories and entry.kind == .directory))
            try paths.append(ctx.arena, try ctx.arena.dupe(u8, entry.path));
    }
    return paths.items;
}

pub fn homeDir(ctx: *Context) []const u8 {
    return ctx.env(if (native_os == .windows) "USERPROFILE" else "HOME");
}

/// The absolute, normalized form of path.
pub fn absolute(ctx: *Context, path: []const u8) ![]u8 {
    if (fs_path.isAbsolute(path)) return fs_path.resolve(ctx.arena, &.{path});
    return fs_path.resolve(ctx.arena, &.{ try ctx.currentDir(), path });
}

pub fn expandTilde(ctx: *Context, path: []const u8) ![]const u8 {
    if (path.len == 0 or path[0] != '~') return path;
    if (path.len == 1) return homeDir(ctx);
    if (!fs_path.isSep(path[1])) return path;
    return ctx.join(&.{ homeDir(ctx), path[2..] });
}

/// The path from base to target.
pub fn relative(ctx: *Context, target: []const u8, base: []const u8) ![]u8 {
    return fs_path.relative(ctx.arena, try ctx.currentDir(), ctx.environ, base, target);
}

pub fn parentDir(path: []const u8) []const u8 {
    return fs_path.dirname(path) orelse "";
}

/// Compares paths the way the platform's file systems usually do.
pub fn pathsEqual(a: []const u8, b: []const u8) bool {
    return switch (native_os) {
        .windows, .macos => std.ascii.eqlIgnoreCase(a, b),
        else => std.mem.eql(u8, a, b),
    };
}
