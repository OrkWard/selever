//! Downloads with curl, archives with tar.
//!
//! TODO: move to std.http.Client and std.zip/std.tar once they are
//! dependable; curl and tar handle proxies and archive quirks today.

const std = @import("std");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

const Context = @import("Context.zig");
const files = @import("files.zig");
const processutil = @import("processutil.zig");

pub const Download = struct {
    url: []const u8,
    destination: []const u8,
    sha256: []const u8,
};

const parallel_downloads = 8;

const curl_arguments = [_][]const u8{
    "--disable",
    "--fail",
    "--location",
    "--proto",
    "=https",
    "--proto-redir",
    "=https",
    "--retry",
    "3",
    "--show-error",
    "--silent",
};

fn curlArguments(ctx: *Context, extra: []const []const u8) ![]const []const u8 {
    return std.mem.concat(ctx.arena, []const u8, &.{ &curl_arguments, extra });
}

/// The response body. curl reports its own errors on stderr.
pub fn fetchText(ctx: *Context, url: []const u8) ![]u8 {
    const result = try processutil.capture(ctx, "curl", try curlArguments(ctx, &.{url}), null);
    if (result.status != 0)
        return ctx.fail("could not fetch {s}: curl exited with status {d}", .{ url, result.status });
    return result.output;
}

pub fn download(ctx: *Context, url: []const u8, destination: []const u8) !void {
    if (files.fileExists(ctx, destination)) return;
    try files.createDir(ctx, files.parentDir(destination));
    const partial = try ctx.fmt("{s}.part", .{destination});
    try files.removeFile(ctx, partial);
    errdefer files.removeFile(ctx, partial) catch {};
    try processutil.runChecked(ctx, "curl", try curlArguments(ctx, &.{ "--output", partial, url }), null);
    try files.rename(ctx, partial, destination);
}

fn isSha256(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

pub fn sha256File(ctx: *Context, path: []const u8) ![64]u8 {
    const file = Io.Dir.cwd().openFile(ctx.io, path, .{}) catch |err|
        return ctx.fail("could not open {s}: {t}", .{ path, err });
    defer file.close(ctx.io);
    var reader = file.readerStreaming(ctx.io, &.{});
    var hasher: Sha256 = .init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    while (true) {
        const len = reader.interface.readSliceShort(&buffer) catch
            return ctx.fail("could not read {s}: {t}", .{ path, reader.err.? });
        hasher.update(buffer[0..len]);
        if (len < buffer.len) break;
    }
    return std.fmt.bytesToHex(hasher.finalResult(), .lower);
}

/// error.Invalid on a mismatch.
pub fn verifySha256(ctx: *Context, path: []const u8, expected: []const u8) !void {
    if (!isSha256(expected)) return ctx.invalid("invalid expected SHA-256 for {s}", .{path});
    const actual = try sha256File(ctx, path);
    if (!std.ascii.eqlIgnoreCase(&actual, expected)) {
        return ctx.invalid("SHA-256 mismatch for {s}: got {s}, expected {s}", .{
            path, &actual, try std.ascii.allocLowerString(ctx.arena, expected),
        });
    }
}

/// Downloads once more when the checksum does not match.
pub fn verifiedDownload(ctx: *Context, url: []const u8, destination: []const u8, expected: []const u8) !void {
    for (0..2) |attempt| {
        try download(ctx, url, destination);
        if (verifySha256(ctx, destination, expected)) |_| {
            return;
        } else |err| switch (err) {
            error.Invalid => {
                try files.removeFile(ctx, destination);
                if (attempt == 1) return err;
            },
            else => return err,
        }
    }
}

const Running = struct {
    child: std.process.Child,
    item: Download,
    retried: bool,
    partial: []const u8,
};

/// verifiedDownload for many files, parallel_downloads at a time.
pub fn verifiedDownloadAll(ctx: *Context, downloads: []const Download) !void {
    const Queued = struct { item: Download, retried: bool };
    var queue: std.ArrayList(Queued) = .empty;
    outer: for (downloads) |item| {
        if (files.fileExists(ctx, item.destination)) {
            if (verifySha256(ctx, item.destination, item.sha256)) |_| {
                continue;
            } else |err| switch (err) {
                error.Invalid => try files.removeFile(ctx, item.destination),
                else => return err,
            }
        }
        for (queue.items) |entry| {
            if (std.mem.eql(u8, entry.item.destination, item.destination)) continue :outer;
        }
        try queue.append(ctx.arena, .{ .item = item, .retried = false });
    }

    // curl processes finish in roughly the order they start, so the oldest
    // is the one to wait for.
    var running: std.ArrayList(Running) = .empty;
    var failures: std.ArrayList(u8) = .empty;
    var next: usize = 0;
    while (next < queue.items.len or running.items.len > 0) {
        while (next < queue.items.len and running.items.len < parallel_downloads) : (next += 1) {
            const queued = queue.items[next];
            try files.createDir(ctx, files.parentDir(queued.item.destination));
            const partial = try ctx.fmt("{s}.part", .{queued.item.destination});
            try files.removeFile(ctx, partial);
            const child = try processutil.spawn(ctx, "curl", try curlArguments(ctx, &.{
                "--output", partial, queued.item.url,
            }), null, .inherit);
            try running.append(ctx.arena, .{
                .child = child,
                .item = queued.item,
                .retried = queued.retried,
                .partial = partial,
            });
        }

        var finished = running.orderedRemove(0);
        const status = try processutil.wait(ctx, &finished.child);
        if (status != 0) {
            try files.removeFile(ctx, finished.partial);
            try failures.print(ctx.arena, "\n{s}: curl exited with status {d}", .{ finished.item.url, status });
            continue;
        }
        if (verifySha256(ctx, finished.partial, finished.item.sha256)) |_| {
            try files.rename(ctx, finished.partial, finished.item.destination);
        } else |err| switch (err) {
            error.Invalid => {
                try files.removeFile(ctx, finished.partial);
                if (finished.retried) {
                    try failures.print(ctx.arena, "\n{s}", .{ctx.message.?});
                } else {
                    try queue.append(ctx.arena, .{ .item = finished.item, .retried = true });
                }
            },
            else => return err,
        }
    }

    if (failures.items.len > 0) return ctx.fail("download failed:{s}", .{failures.items});
}

pub fn extractArchive(ctx: *Context, archive: []const u8, destination: []const u8, strip_top_dir: bool, nested_root: []const u8) !void {
    const staging = try ctx.fmt("{s}.staging", .{destination});
    const publication = try ctx.fmt("{s}.publication", .{destination});
    try files.removeDir(ctx, staging);
    try files.removeDir(ctx, publication);
    try files.createDir(ctx, staging);
    errdefer {
        files.removeDir(ctx, staging) catch {};
        files.removeDir(ctx, publication) catch {};
    }

    var arguments: std.ArrayList([]const u8) = .empty;
    try arguments.appendSlice(ctx.arena, &.{ "-xf", archive, "-C", staging });
    if (strip_top_dir) try arguments.appendSlice(ctx.arena, &.{ "--strip-components", "1" });
    try processutil.runChecked(ctx, "tar", arguments.items, null);

    if (files.dirExists(ctx, destination)) {
        try files.removeDir(ctx, staging);
        return;
    }
    if (nested_root.len > 0) {
        const nested = try ctx.join(&.{ staging, nested_root });
        if (!files.dirExists(ctx, nested))
            return ctx.invalid("archive does not contain expected directory: {s}", .{nested_root});
        try files.rename(ctx, nested, publication);
        try files.removeDir(ctx, staging);
        try files.rename(ctx, publication, destination);
    } else {
        try files.rename(ctx, staging, destination);
    }
}
