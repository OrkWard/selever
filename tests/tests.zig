const std = @import("std");
const selever = @import("selever");

test {
    // Analyze every module's declarations, including code no test reaches.
    inline for (comptime std.meta.declarations(selever)) |name| {
        std.testing.refAllDecls(@field(selever, name));
    }
    _ = @import("cli.zig");
    _ = @import("dispatch.zig");
    _ = @import("execenv.zig");
    _ = @import("installer.zig");
    _ = @import("toolversions.zig");
}
