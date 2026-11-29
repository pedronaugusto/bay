//! The allowance of development pins at a commit (one way to release, step 1): until the
//! development tools below are released, a family package is developed against their
//! unreleased heads. A release reads it for the development pins it takes at a commit; a
//! train reads it for its order, a tool whose release is still to come going after the
//! members it is developed with, since its own development pins have no allowance.
const std = @import("std");

/// A development tool and the release of it that ends the allowance, tagged `v<release>`.
pub const Tool = struct { name: []const u8, release: std.SemanticVersion };

/// The development tools whose releases end the allowance.
pub const until = [_]Tool{
    .{ .name = "preflight", .release = .{ .major = 0, .minor = 19, .patch = 0 } },
    .{ .name = "shakedown", .release = .{ .major = 0, .minor = 7, .patch = 0 } },
};

/// Whether the package `name` at `version` is a tool of `until` below the release that ends
/// its allowance: one a train in its workspace has still to release.
pub fn pending(name: []const u8, version: []const u8) bool {
    for (until) |tool| if (std.mem.eql(u8, tool.name, name)) {
        // A version bay cannot read is no release below the tool's: the order is the authored one.
        const at = std.SemanticVersion.parse(version) catch return false;
        return at.order(tool.release) == .lt;
    };
    return false;
}

test "a tool is pending below the release that ends its allowance, and no other package is" {
    try std.testing.expect(pending("shakedown", "0.6.0"));
    try std.testing.expect(!pending("shakedown", "0.7.0"));
    try std.testing.expect(!pending("preflight", "0.19.0"));
    try std.testing.expect(pending("preflight", "0.18.6"));
    try std.testing.expect(!pending("airlock", "0.1.0"));
}
