//! The install lines of a package's README: each URL that names its own repository at a release,
//! `<repository>?ref=v<major.minor.patch>`, in prose or in a block of code. A release moves them
//! onto the version it makes, so what a reader copies installs that release. The release writes
//! them with `at` and the proof of its version commit reads them with it (`proof.notCut`), so
//! the two cannot differ.
const std = @import("std");

/// `text` with every install line of `repository` (its remote, in any form git takes) naming
/// `version`. Left as they are: another repository's URL, and one of this repository at a branch,
/// a commit, a prerelease or a build, or at a release with its commit after it (`#<commit>`).
pub fn at(a: std.mem.Allocator, text: []const u8, repository: []const u8, version: std.SemanticVersion) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const own = place(repository);
    var copied: usize = 0;
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, ref)) |found| {
        const named = found + ref.len;
        from = named;
        const length = release(text[named..]) orelse continue;
        var start = found;
        while (start > copied and inUrl(text[start - 1])) start -= 1;
        const there = place(text[start..found]) orelse continue;
        if (own == null or !there.is(own.?)) continue;
        try out.writer.print("{s}{d}.{d}.{d}", .{ text[copied..named], version.major, version.minor, version.patch });
        copied = named + length;
        from = copied;
    }
    try out.writer.writeAll(text[copied..]);
    return out.toOwnedSlice();
}

const ref = "?ref=v";

/// The length of the `major.minor.patch` that `text` starts with, null where it starts with none
/// or what follows makes it another ref, or a pin. A full stop that ends a sentence does not.
fn release(text: []const u8) ?usize {
    var end: usize = 0;
    for (0..3) |part| {
        if (part != 0) {
            if (end == text.len or text[end] != '.') return null;
            end += 1;
        }
        const digits = end;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        if (end == digits) return null;
    }
    if (end == text.len) return end;
    return switch (text[end]) {
        '#', '/', '_', 'a'...'z', 'A'...'Z' => null,
        '-', '+', '.' => if (end + 1 < text.len and std.ascii.isAlphanumeric(text[end + 1])) null else end,
        else => end,
    };
}

/// Whether a repository's URL may hold `c`: what stands around one in a README does not.
fn inUrl(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~:/@+%", c) != null;
}

/// A repository by its host and its path there: what its URLs share, over https or SSH.
const Place = struct {
    host: []const u8,
    path: []const u8,

    fn is(one: Place, other: Place) bool {
        return std.ascii.eqlIgnoreCase(one.host, other.host) and std.mem.eql(u8, one.path, other.path);
    }
};

/// The repository `url` names, `scheme://[user@]host[:port]/path` or git's `[user@]host:path`;
/// null for a path on this machine.
fn place(url: []const u8) ?Place {
    const authority: []const u8, const path: []const u8 = if (std.mem.find(u8, url, "://")) |scheme| named: {
        const rest = url[scheme + "://".len ..];
        const slash = std.mem.findScalar(u8, rest, '/') orelse return null;
        break :named .{ rest[0..slash], rest[slash..] };
    } else named: {
        const colon = std.mem.findScalar(u8, url, ':') orelse return null;
        if (std.mem.findScalar(u8, url[0..colon], '/') != null) return null;
        break :named .{ url[0..colon], url[colon + 1 ..] };
    };
    const host = if (std.mem.findScalarLast(u8, authority, '@')) |user| authority[user + 1 ..] else authority;
    const bare = std.mem.trim(u8, path, "/");
    const one: Place = .{
        .host = host[0 .. std.mem.findScalar(u8, host, ':') orelse host.len],
        .path = std.mem.cutSuffix(u8, bare, ".git") orelse bare,
    };
    return if (one.host.len == 0 or one.path.len == 0) null else one;
}

const next: std.SemanticVersion = .{ .major = 1, .minor = 2, .patch = 0 };

fn expectAt(expected: []const u8, text: []const u8, repository: []const u8) !void {
    const a = std.testing.allocator;
    const once = try at(a, text, repository, next);
    defer a.free(once);
    try std.testing.expectEqualStrings(expected, once);
    // A release at the version its lines name already changes nothing.
    const twice = try at(a, once, repository, next);
    defer a.free(twice);
    try std.testing.expectEqualStrings(once, twice);
}

test "every install line of the package's own repository takes the version, in prose and in code, whatever form its URL has" {
    try expectAt(
        \\Install it with `bay install git+https://github.com/o/r?ref=v1.2.0`, or
        \\
        \\```sh
        \\zig fetch --save "git+https://github.com/o/r.git?ref=v1.2.0"
        \\```
        \\
        \\[over SSH](git+ssh://git@github.com:22/o/r?ref=v1.2.0), at git+https://GitHub.com/o/r?ref=v1.2.0.
        \\
    ,
        \\Install it with `bay install git+https://github.com/o/r?ref=v1.1.9`, or
        \\
        \\```sh
        \\zig fetch --save "git+https://github.com/o/r.git?ref=v0.10.0"
        \\```
        \\
        \\[over SSH](git+ssh://git@github.com:22/o/r?ref=v1.1.9), at git+https://GitHub.com/o/r?ref=v1.1.9.
        \\
    , "git@github.com:o/r.git");
    for ([_][]const u8{ "git@example.org:o/r.git", "ssh://git@example.org/o/r", "ssh://git@example.org:2222/o/r.git", "https://example.org/o/r/" }) |remote|
        try expectAt("https://example.org/o/r?ref=v1.2.0\n", "https://example.org/o/r?ref=v1.1.9\n", remote);
}

test "another repository's install line on the same page stays" {
    for ([_][]const u8{
        "git+https://github.com/o/other?ref=v1.1.9",
        "git+https://github.com/other/r?ref=v1.1.9",
        "git+https://github.com/o/r/deeper?ref=v1.1.9",
        "git+https://example.org/o/r?ref=v1.1.9",
        "r?ref=v1.1.9",
    }) |line| try expectAt(line, line, "git@github.com:o/r.git");
    try expectAt("https://h/o/r?ref=v1.2.0 https://h/o/q?ref=v1.1.9 https://h/o/r?ref=v1.2.0", "https://h/o/r?ref=v1.1.9 https://h/o/q?ref=v1.1.9 https://h/o/r?ref=v1.1.9", "h:o/r");
}

test "a branch, a commit, a prerelease, a build, a release with its commit after it and a version not given stay" {
    for ([_][]const u8{
        "https://h/o/r",
        "https://h/o/r?ref=main",
        "https://h/o/r?ref=v1",
        "https://h/o/r?ref=v1.1",
        "https://h/o/r?ref=vX.Y.Z",
        "https://h/o/r?ref=v1.1.9-rc.1",
        "https://h/o/r?ref=v1.1.9+build",
        "https://h/o/r?ref=v1.1.9.4",
        "https://h/o/r?ref=v1.1.9x",
        "https://h/o/r?ref=v1.1.9/fixes",
        "https://h/o/r?ref=v1.1.9#0123456789012345678901234567890123456789",
        "https://h/o/r#0123456789012345678901234567890123456789",
    }) |line| try expectAt(line, line, "h:o/r");
}
