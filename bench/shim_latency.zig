//! Compares the launch latency of a command run directly and through a shim.

const std = @import("std");
const Io = std.Io;

const usage = "usage: shim-latency <direct> <shim> [iterations] [arguments ...]";

fn measure(io: Io, argv: []const []const u8) !i96 {
    const started = Io.Clock.awake.now(io);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const term = try child.wait(io);
    if (!term.eql(.success)) {
        std.debug.print("{s} {f}\n", .{ argv[0], term });
        return error.CommandFailed;
    }
    return started.durationTo(Io.Clock.awake.now(io)).nanoseconds;
}

fn percentile(samples: []i96, percent: usize) i96 {
    std.mem.sort(i96, samples, {}, std.sort.asc(i96));
    return samples[(samples.len - 1) * percent / 100];
}

fn milliseconds(nanoseconds: i96) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_ms;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const parameters = (try init.minimal.args.toSlice(arena))[1..];
    if (parameters.len < 2) {
        std.debug.print("{s}\n", .{usage});
        return 2;
    }
    const iterations = if (parameters.len >= 3) try std.fmt.parseUnsigned(usize, parameters[2], 10) else 200;
    if (iterations < 10) {
        std.debug.print("iterations must be at least 10\n", .{});
        return 2;
    }
    const arguments: []const []const u8 = if (parameters.len >= 4) parameters[3..] else &.{"--version"};
    const direct = try std.mem.concat(arena, []const u8, &.{ &.{parameters[0]}, arguments });
    const shim = try std.mem.concat(arena, []const u8, &.{ &.{parameters[1]}, arguments });

    for (0..10) |_| {
        _ = try measure(io, direct);
        _ = try measure(io, shim);
    }

    const direct_samples = try arena.alloc(i96, iterations);
    const shim_samples = try arena.alloc(i96, iterations);
    for (0..iterations) |index| {
        // Alternate the order so neither side always runs on a warmer cache.
        if (index % 2 == 0) {
            direct_samples[index] = try measure(io, direct);
            shim_samples[index] = try measure(io, shim);
        } else {
            shim_samples[index] = try measure(io, shim);
            direct_samples[index] = try measure(io, direct);
        }
    }

    const direct_median = percentile(direct_samples, 50);
    const shim_median = percentile(shim_samples, 50);
    const direct_p95 = percentile(direct_samples, 95);
    const shim_p95 = percentile(shim_samples, 95);
    var buffer: [1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("{f}\n", .{std.json.fmt(.{
        .iterations = iterations,
        .directMedianMs = milliseconds(direct_median),
        .shimMedianMs = milliseconds(shim_median),
        .overheadMedianMs = milliseconds(shim_median - direct_median),
        .directP95Ms = milliseconds(direct_p95),
        .shimP95Ms = milliseconds(shim_p95),
        .overheadP95Ms = milliseconds(shim_p95 - direct_p95),
    }, .{})});
    try stdout.interface.flush();
    return 0;
}
