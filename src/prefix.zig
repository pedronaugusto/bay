//! The start of a URL, as a package's policy names the sources it takes and a mirror's setting the
//! hosts it stands for: a scheme, a host and as many steps of a path as are given. It covers a URL
//! at a whole step: `https://example.org/owner` covers `https://example.org/owner/repo.git` and not
//! `https://example.org/owner-two`. Where the two could be read apart it covers nothing: a URL
//! whose path climbs, or hides a separator, is in no place its text says.
const std = @import("std");

pub const Prefix = struct {
    /// As given, but for a `/` at its end.
    text: []const u8,
    /// What it is made of.
    parts: Parts,

    /// `text` as a prefix; null where it names no place: no scheme, no host (but for `file:`), a
    /// user before the host, a query or a fragment, or a path that climbs.
    pub fn init(text: []const u8) ?Prefix {
        if (std.mem.startsWith(u8, text, "git+") or std.mem.startsWith(u8, text, "bay+")) return null;
        const own = std.mem.trimEnd(u8, text, "/");
        const parts = Parts.of(own) orelse return null;
        if (parts.user or parts.path_end != own.len) return null;
        return .{ .text = own, .parts = parts };
    }

    /// Whether `url`, as a manifest pins it (`git+` or `bay+` before it or not), lies under this.
    pub fn covers(prefix: Prefix, url: []const u8) bool {
        return prefix.after(url) != null;
    }

    /// What of `url` follows this, its query and fragment with it: empty, or from a `/`, a `?` or
    /// a `#`. Null where `url` does not lie under it.
    pub fn after(prefix: Prefix, url: []const u8) ?[]const u8 {
        const given = bare(url);
        const inside = Parts.of(given) orelse return null;
        const own = prefix.parts;
        if (!std.ascii.eqlIgnoreCase(own.scheme, inside.scheme) or !std.ascii.eqlIgnoreCase(own.host, inside.host)) return null;
        if (!std.mem.startsWith(u8, inside.path, own.path)) return null;
        const rest = inside.path[own.path.len..];
        if (rest.len != 0 and rest[0] != '/') return null;
        return given[inside.path_end - rest.len ..];
    }
};

/// `url` without the word before its scheme by which a manifest says how it is fetched.
pub fn bare(url: []const u8) []const u8 {
    for ([_][]const u8{ "git+", "bay+" }) |word| if (std.mem.cutPrefix(u8, url, word)) |rest| return rest;
    return url;
}

/// What a URL is made of, as far as its place goes.
pub const Parts = struct {
    /// Before the `:`.
    scheme: []const u8,
    /// With its port, and without a user; empty for a `file:` URL of this machine.
    host: []const u8,
    /// Whether a user stands before the host.
    user: bool,
    path: []const u8,
    /// Where the path ends in the text, and a query or a fragment begins.
    path_end: usize,

    /// The parts of `text`; null where it is no URL with a place in it.
    pub fn of(text: []const u8) ?Parts {
        for (text) |byte| if (byte <= ' ' or byte >= 0x7f or byte == '\\') return null;
        const colon = std.mem.findScalar(u8, text, ':') orelse return null;
        const scheme = text[0..colon];
        if (scheme.len == 0 or !std.ascii.isAlphabetic(scheme[0])) return null;
        for (scheme) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "+-.", byte) == null) return null;
        const file = std.ascii.eqlIgnoreCase(scheme, "file");
        var at = colon + 1;
        var authority: []const u8 = "";
        if (std.mem.startsWith(u8, text[at..], "//")) {
            at += 2;
            const end = std.mem.findAnyPos(u8, text, at, "/?#") orelse text.len;
            authority = text[at..end];
            at = end;
        } else if (!file) return null;
        const path_end = std.mem.findAnyPos(u8, text, at, "?#") orelse text.len;
        const user = std.mem.findScalar(u8, authority, '@');
        const host = if (user) |sign| authority[sign + 1 ..] else authority;
        // Two of them: which one ends the user is read differently by one reader and the next.
        if (std.mem.findScalar(u8, host, '@') != null) return null;
        if (host.len == 0 and !file) return null;
        const path = text[at..path_end];
        if (climbs(path)) return null;
        return .{ .scheme = scheme, .host = host, .user = user != null, .path = path, .path_end = path_end };
    }

    /// Whether a step of `path` is `.` or `..`, or a `.`, `/` or `\` in it is written as a
    /// percent-encoded byte, which what serves it may read as either.
    fn climbs(path: []const u8) bool {
        var steps = std.mem.splitScalar(u8, path, '/');
        while (steps.next()) |step| if (std.mem.eql(u8, step, ".") or std.mem.eql(u8, step, "..")) return true;
        for ([_][]const u8{ "%2e", "%2f", "%5c" }) |hidden| if (std.ascii.findIgnoreCase(path, hidden) != null) return true;
        return false;
    }
};

test "a prefix covers a URL at a whole step of its path, on its host alone" {
    const owner = Prefix.init("https://github.com/owner").?;
    for ([_][2][]const u8{
        .{ "https://github.com/owner", "" },
        .{ "git+https://github.com/owner/repo?ref=v1.0.0#0123", "/repo?ref=v1.0.0#0123" },
        .{ "bay+https://GitHub.com/owner/repo/releases/download/v1/a.tar.gz", "/repo/releases/download/v1/a.tar.gz" },
        .{ "HTTPS://github.com/owner#main", "#main" },
        .{ "https://me@github.com/owner/repo", "/repo" },
    }) |case| try std.testing.expectEqualStrings(case[1], owner.after(case[0]).?);
    for ([_][]const u8{
        "https://github.com/owner-two/repo",
        "https://github.com/Owner/repo",
        "https://github.com",
        "http://github.com/owner/repo",
        "git+ssh://git@github.com/owner/repo",
        "https://github.com:8443/owner/repo",
        "https://github.com.example.org/owner/repo",
        "https://example.org/github.com/owner/repo",
        "https://github.com@example.org/owner/repo",
        // Read two ways, or leading out again.
        "https://a@github.com@example.org/owner/repo",
        "https://example.org\\@github.com/owner/repo",
        "https://github.com/owner/../other/repo",
        "https://github.com/owner/%2E%2e/other/repo",
        "https://github.com/owner/..%2fother",
        "https://github.com/owner/ repo",
        "github.com/owner/repo",
        "",
    }) |url| try std.testing.expect(!owner.covers(url));
}

test "a prefix may be a host alone, a disk's folder, or end in a slash" {
    const host = Prefix.init("https://github.com/").?;
    try std.testing.expectEqualStrings("https://github.com", host.text);
    try std.testing.expectEqualStrings("/owner/repo", host.after("https://github.com/owner/repo").?);
    try std.testing.expect(!host.covers("https://github.community/owner/repo"));
    const folder = Prefix.init("file:///srv/packages/").?;
    try std.testing.expectEqualStrings("/lib.git", folder.after("git+file:///srv/packages/lib.git").?);
    try std.testing.expect(!folder.covers("git+file:///srv/packages-two/lib.git"));
    const disk = Prefix.init("file:///").?;
    try std.testing.expect(disk.covers("git+file:///srv/packages/lib.git"));
    try std.testing.expect(!disk.covers("https://github.com/owner/repo"));
    for ([_][]const u8{ "", "github.com/owner", "https://", "https:///owner", "https:github.com", "https://github.com/?q", "https://github.com/o#r", "https://me@github.com", "https://github.com/a/../b", "git+https://github.com", "bay+https://github.com", "https://git hub.com" }) |text|
        try std.testing.expectEqual(null, Prefix.init(text));
}

test "any text is read as a URL or as none, and a prefix covers itself" {
    const prefix = Prefix.init("https://a/b").?;
    const pieces = [_][]const u8{ "https:", "file:", "//", "/", "a", "b", "@", "?", "#", "..", "%2f", "\\", "git+" };
    var picked: [5]usize = @splat(0);
    while (true) {
        var buffer: [picked.len * "https:".len]u8 = undefined;
        var length: usize = 0;
        for (picked) |index| {
            @memcpy(buffer[length..][0..pieces[index].len], pieces[index]);
            length += pieces[index].len;
        }
        const text = buffer[0..length];
        if (prefix.after(text)) |rest| try std.testing.expect(std.mem.endsWith(u8, text, rest));
        if (Prefix.init(text)) |own| {
            try std.testing.expectEqualStrings("", own.after(own.text).?);
            try std.testing.expect(own.covers(text));
        }
        // The next five of the pieces.
        for (&picked) |*index| {
            index.* += 1;
            if (index.* < pieces.len) break;
            index.* = 0;
        } else return;
    }
}
