//! The two fixed halves of bay release's end-to-end tests, which the nightly tier runs as
//! jobs of their own (`release_halves_list` in build.zig, handed here as `halves`): every test
//! of release.zig, train.zig, train_plan.zig, workspace.zig, install.zig and prebuilt.zig is in one half, once, and each name a half
//! lists is a test there. A test added to those files and to no half would run in no job.
const std = @import("std");
/// Each half's tests, `<half>\t<root>\t<name>`.
const listed = @import("halves").tests;

const sources = [_]struct { root: []const u8, text: []const u8 }{
    .{ .root = "test/release.zig", .text = @embedFile("release.zig") },
    .{ .root = "test/train.zig", .text = @embedFile("train.zig") },
    .{ .root = "test/train_plan.zig", .text = @embedFile("train_plan.zig") },
    .{ .root = "test/workspace.zig", .text = @embedFile("workspace.zig") },
    .{ .root = "test/install.zig", .text = @embedFile("install.zig") },
    .{ .root = "test/prebuilt.zig", .text = @embedFile("prebuilt.zig") },
};

/// How many halves list `name` of `root`.
fn halvesListing(root: []const u8, name: []const u8) usize {
    var found: usize = 0;
    for (listed) |entry| {
        var fields = std.mem.splitScalar(u8, entry, '\t');
        _ = fields.next();
        if (!std.mem.eql(u8, fields.next() orelse "", root)) continue;
        found += @intFromBool(std.mem.eql(u8, fields.rest(), name));
    }
    return found;
}

test "every test of the heavy leg's six binaries is in one half of the nightly leg, and each half's names are tests" {
    for (sources) |source| {
        var lines = std.mem.splitScalar(u8, source.text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "test \"") or !std.mem.endsWith(u8, line, "\" {")) continue;
            const name = line["test \"".len .. line.len - "\" {".len];
            const found = halvesListing(source.root, name);
            if (found != 1) {
                std.log.err("{s}: \"{s}\" is in {d} halves of the nightly leg (build.zig's release_halves_list), not one", .{ source.root, name, found });
                return error.UnevenHalves;
            }
        }
    }
    for (listed) |entry| {
        var fields = std.mem.splitScalar(u8, entry, '\t');
        _ = fields.next();
        const root = fields.next() orelse return error.MalformedHalf;
        const name = fields.rest();
        const text = for (sources) |source| {
            if (std.mem.eql(u8, source.root, root)) break source.text;
        } else return error.UnknownRoot;
        const quoted = try std.mem.concat(std.testing.allocator, u8, &.{ "\ntest \"", name, "\" {" });
        defer std.testing.allocator.free(quoted);
        if (std.mem.find(u8, text, quoted) == null) {
            std.log.err("{s}: \"{s}\" names no test there", .{ root, name });
            return error.UnevenHalves;
        }
    }
}
