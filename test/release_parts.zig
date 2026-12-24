//! The three fixed parts of bay release's end-to-end tests, which the nightly tier runs as
//! jobs of their own (`release_parts_list` in build.zig, handed here as `parts`): every test
//! of release.zig, train.zig, train_plan.zig, workspace.zig, install.zig and prebuilt.zig is in one part, once, and each name a part
//! lists is a test there. A test added to those files and to no part would run in no job.
const std = @import("std");
/// Each part's tests, `<part>\t<root>\t<name>`.
const listed = @import("parts").tests;

const sources = [_]struct { root: []const u8, text: []const u8 }{
    .{ .root = "test/release.zig", .text = @embedFile("release.zig") },
    .{ .root = "test/train.zig", .text = @embedFile("train.zig") },
    .{ .root = "test/train_plan.zig", .text = @embedFile("train_plan.zig") },
    .{ .root = "test/workspace.zig", .text = @embedFile("workspace.zig") },
    .{ .root = "test/install.zig", .text = @embedFile("install.zig") },
    .{ .root = "test/prebuilt.zig", .text = @embedFile("prebuilt.zig") },
};

/// How many parts list `name` of `root`.
fn partsListing(root: []const u8, name: []const u8) usize {
    var found: usize = 0;
    for (listed) |entry| {
        var fields = std.mem.splitScalar(u8, entry, '\t');
        _ = fields.next();
        if (!std.mem.eql(u8, fields.next() orelse "", root)) continue;
        found += @intFromBool(std.mem.eql(u8, fields.rest(), name));
    }
    return found;
}

test "every test of the heavy leg's six binaries is in one part of the nightly leg, and each part's names are tests" {
    for (sources) |source| {
        var lines = std.mem.splitScalar(u8, source.text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "test \"") or !std.mem.endsWith(u8, line, "\" {")) continue;
            const name = line["test \"".len .. line.len - "\" {".len];
            const found = partsListing(source.root, name);
            if (found != 1) {
                std.log.err("{s}: \"{s}\" is in {d} parts of the nightly leg (build.zig's release_parts_list), not one", .{ source.root, name, found });
                return error.UnevenParts;
            }
        }
    }
    for (listed) |entry| {
        var fields = std.mem.splitScalar(u8, entry, '\t');
        _ = fields.next();
        const root = fields.next() orelse return error.MalformedPart;
        const name = fields.rest();
        const text = for (sources) |source| {
            if (std.mem.eql(u8, source.root, root)) break source.text;
        } else return error.UnknownRoot;
        const quoted = try std.mem.concat(std.testing.allocator, u8, &.{ "\ntest \"", name, "\" {" });
        defer std.testing.allocator.free(quoted);
        if (std.mem.find(u8, text, quoted) == null) {
            std.log.err("{s}: \"{s}\" names no test there", .{ root, name });
            return error.UnevenParts;
        }
    }
}
