//! A build's steps as `zig build -l` lists them.
const std = @import("std");

/// Whether `zig build -l` lists `name`: each step is a line of two spaces, the name, then spaces.
pub fn listed(listing: []const u8, name: []const u8) bool {
    var each: Names = .init(listing);
    while (each.next()) |one| if (std.mem.eql(u8, one, name)) return true;
    return false;
}

/// Each step's name, in the order Zig lists them.
pub const Names = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    pub fn init(listing: []const u8) Names {
        return .{ .lines = std.mem.splitScalar(u8, listing, '\n') };
    }

    pub fn next(names: *Names) ?[]const u8 {
        while (names.lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "  ")) continue;
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            return words.next() orelse continue;
        }
        return null;
    }

    /// The names in a sentence.
    pub fn format(names: Names, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var left = names;
        var first = true;
        while (left.next()) |name| : (first = false) try w.print("{s}{s}", .{ if (first) "" else ", ", name });
    }
};

test "a step is found in zig build -l's listing" {
    const listing =
        \\  install (default)            Copy build artifacts to prefix path
        \\  uninstall                    Remove build artifacts from prefix path
        \\  test                         Run the tests
        \\
    ;
    try std.testing.expect(listed(listing, "test"));
    try std.testing.expect(listed(listing, "install"));
    try std.testing.expect(!listed(listing, "preflight"));
    try std.testing.expectFmt("install, uninstall, test", "{f}", .{Names.init(listing)});
}
