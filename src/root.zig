//! zigbunk: assigns camp participants and staff to rooms.

const std = @import("std");

/// Program version as shown to users (e.g. "1.2"), from build.zig.zon.
pub const version: []const u8 = @import("build_options").version;

pub const model = @import("model.zig");
pub const csv = @import("csv.zig");
pub const check = @import("check.zig");
pub const score = @import("score.zig");
pub const solve = @import("solve.zig");
pub const improve = @import("improve.zig");
pub const report = @import("report.zig");

test {
    std.testing.refAllDecls(@This());
}
