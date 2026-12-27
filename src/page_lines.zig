//! The install lines of a package's pages (`isPage`): each URL that names its own repository at a
//! release, `<repository>#v<major.minor.patch>`, in prose or in a block of code. A release moves
//! them onto the version it makes, so what a reader copies installs that release. The release
//! writes them with `at` and the proof of its version commit reads them with it (`proof.notCut`),
//! so the two cannot differ.
//!
//! The tag is the URL's fragment, where Zig reads a ref. Zig takes no `?ref=`: `zig fetch --save`
//! of one pins the default branch's head and records the tag beside it. So `?ref=v1.2.3` alone is
//! no install line, and `?ref=v1.2.3#<commit>` is a manifest's pin.
const std = @import("std");

/// Whether `path`, from the package's directory and parted by `/`, is a page whose install lines a
/// release moves: the README beside the manifest, and each Markdown file below `docs/` there.
pub fn isPage(path: []const u8) bool {
    return std.mem.eql(u8, path, readme) or (std.mem.startsWith(u8, path, docs) and std.mem.endsWith(u8, path, ".md"));
}

/// Where git looks for the pages (`isPage`), from the package's directory.
pub const places = [_][]const u8{ readme, docs };

const readme = "README.md";
const docs = "docs/";

/// `text` with every install line of `repository` (its remote, in any form git takes) naming
/// `version`. Left as they are: another repository's URL, and one of this repository at a branch,
/// a commit, a prerelease or a build, or in the form of a pin (`?ref=v1.2.3#<commit>`).
pub fn at(a: std.mem.Allocator, text: []const u8, repository: []const u8, version: std.SemanticVersion) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const own = place(repository);
    var copied: usize = 0;
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, tag)) |found| {
        const named = found + tag.len;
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

const tag = "#v";

/// The length of the `major.minor.patch` that `text` starts with, null where it starts with none
/// or what follows makes it another ref. A full stop that ends a sentence does not.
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

/// Whether a repository's URL may hold `c`: what stands around one on a page does not.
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
        \\Install it with `bay install git+https://github.com/o/r#v1.2.0`, or
        \\
        \\```sh
        \\zig fetch --save "git+https://github.com/o/r.git#v1.2.0"
        \\```
        \\
        \\[over SSH](git+ssh://git@github.com:22/o/r#v1.2.0), at git+https://GitHub.com/o/r#v1.2.0.
        \\
    ,
        \\Install it with `bay install git+https://github.com/o/r#v1.1.9`, or
        \\
        \\```sh
        \\zig fetch --save "git+https://github.com/o/r.git#v0.10.0"
        \\```
        \\
        \\[over SSH](git+ssh://git@github.com:22/o/r#v1.1.9), at git+https://GitHub.com/o/r#v1.1.9.
        \\
    , "git@github.com:o/r.git");
    for ([_][]const u8{ "git@example.org:o/r.git", "ssh://git@example.org/o/r", "ssh://git@example.org:2222/o/r.git", "https://example.org/o/r/" }) |remote|
        try expectAt("https://example.org/o/r#v1.2.0\n", "https://example.org/o/r#v1.1.9\n", remote);
    try expectAt("git@github.com:o/r#v1.2.0", "git@github.com:o/r#v1.1.9", "git@github.com:o/r.git");
}

test "another repository's install line on the same page stays" {
    for ([_][]const u8{
        "git+https://github.com/o/other#v1.1.9",
        "git+https://github.com/other/r#v1.1.9",
        "git+https://github.com/o/r/deeper#v1.1.9",
        "git+https://example.org/o/r#v1.1.9",
        "r#v1.1.9",
        "o/r#v1.1.9",
        "[what it was](docs/r#v1.1.9)",
    }) |line| try expectAt(line, line, "git@github.com:o/r.git");
    try expectAt("https://h/o/r#v1.2.0 https://h/o/q#v1.1.9 https://h/o/r#v1.2.0", "https://h/o/r#v1.1.9 https://h/o/q#v1.1.9 https://h/o/r#v1.1.9", "h:o/r");
}

test "a branch, a commit, a prerelease, a build, a pin, a tag Zig does not read and a version not given stay" {
    for ([_][]const u8{
        "https://h/o/r",
        "https://h/o/r#main",
        "https://h/o/r#v1",
        "https://h/o/r#v1.1",
        "https://h/o/r#vX.Y.Z",
        "https://h/o/r#v1.1.9-rc.1",
        "https://h/o/r#v1.1.9+build",
        "https://h/o/r#v1.1.9.4",
        "https://h/o/r#v1.1.9x",
        "https://h/o/r#v1.1.9/fixes",
        "https://h/o/r?ref=v1.1.9#0123456789012345678901234567890123456789",
        "https://h/o/r?ref=v1.1.9",
        "https://h/o/r?ref=main#v1.1.9",
        "https://h/o/r#0123456789012345678901234567890123456789",
    }) |line| try expectAt(line, line, "h:o/r");
}

test "a page is the README beside the manifest or a Markdown file below its docs" {
    for ([_][]const u8{ "README.md", "docs/guide.md", "docs/manual/01-start.md" }) |path| try std.testing.expect(isPage(path));
    for ([_][]const u8{ "CHANGELOG.md", "docs.md", "docs/guide.zig", "examples/README.md", "src/docs/guide.md", "docs", "readme.md" }) |path| try std.testing.expect(!isPage(path));
}
