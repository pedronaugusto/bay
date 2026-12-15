//! A git remote's tags, read as git reads them over smart HTTP: the ref
//! advertisement that `GET <repo>/info/refs?service=git-upload-pack` answers,
//! in pkt-lines. Nothing is cloned or fetched beyond that listing.
const std = @import("std");
const Io = std.Io;
const download = @import("download.zig");
const say = @import("say.zig");
const select = @import("select.zig");
const git = @import("git.zig");

pub const Tag = struct {
    /// The name after `refs/tags/`.
    name: []const u8,
    /// The object id in hex: an annotated tag's target (its peeled `^{}`
    /// entry), a lightweight tag's own.
    commit: []const u8,
};

/// The tags of the repository `url` names, in the order the remote lists them.
/// `url` is any form bay pins: `git+https://host/owner/repo?ref=x#commit`,
/// `git+https://host/owner/repo#commit`, a plain `https://` URL, or one git
/// fetches (`git.handles`), whose tags git lists.
pub fn tags(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, url: []const u8) ![]const Tag {
    if (git.handles(url)) return listed(a, try git.tagListing(io, a, environ, url));
    const repo = repository(url) orelse try say.fail(io, "{s} is not a git+https URL", .{url});
    const refs_url = try a.print("{s}/info/refs?service=git-upload-pack", .{repo});
    var client: download.Client = try .init(a, io, environ);
    defer client.deinit();
    const body = try download.getAlloc(&client, a, refs_url, .{ .limit = 64 << 20 });
    return parse(a, body) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidAdvertisement => try say.fail(io, "{s} did not answer as a smart HTTP git server", .{repo}),
    };
}

/// What is untrue of a pin that names a version tag beside its commit (`git.taggedPin`), the
/// package named: its repository has no such tag, or has it at another commit. Null where the
/// tag is at the commit, and for a pin that names none.
pub fn untrueTag(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, name: []const u8, url: []const u8, hash: []const u8) !?[]const u8 {
    const pin = git.taggedPin(url) orelse return null;
    for (try tags(io, a, environ, url)) |tag| if (std.mem.eql(u8, tag.name, pin.tag) and std.mem.eql(u8, tag.commit, pin.commit)) return null;
    const package = !std.mem.startsWith(u8, hash, "N-V-");
    return try a.print("{s} ({s}{s} is no tag at {s} on its repository)", .{ name, if (package) "a Zig package: " else "", pin.tag, pin.commit[0..12] });
}

/// The tags in a `git ls-remote --tags` listing: `<id>\t<ref>` per line, an
/// annotated tag followed by `<id>\t<ref>^{}`, the commit it peels to.
pub fn listed(a: std.mem.Allocator, listing: []const u8) ![]const Tag {
    var list: std.ArrayList(Tag) = .empty;
    var peeled: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer peeled.deinit(a);
    var lines = std.mem.tokenizeScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.findScalar(u8, line, '\t') orelse continue;
        const ref = std.mem.trimEnd(u8, line[tab + 1 ..], "\r");
        if (!std.mem.startsWith(u8, ref, "refs/tags/")) continue;
        const name = ref["refs/tags/".len..];
        if (std.mem.endsWith(u8, name, "^{}")) try peeled.put(a, name[0 .. name.len - "^{}".len], line[0..tab]) else try list.append(a, .{ .name = name, .commit = line[0..tab] });
    }
    for (list.items) |*tag| if (peeled.get(tag.name)) |target| {
        tag.commit = target;
    };
    return list.toOwnedSlice(a);
}

/// The repository a pinned URL names: `git+` dropped, and the query (`?ref=`)
/// and fragment (`#commit`) after it. Null for anything but http(s) with a
/// host, or a URL git fetches (`git.handles`).
pub fn repository(url: []const u8) ?[]const u8 {
    if (git.handles(url)) return git.parts(url).repository;
    const rest = if (std.mem.startsWith(u8, url, "git+")) url["git+".len..] else url;
    if (!std.mem.startsWith(u8, rest, "https://") and !std.mem.startsWith(u8, rest, "http://")) return null;
    const repo = std.mem.trimEnd(u8, rest[0 .. std.mem.findAny(u8, rest, "?#") orelse rest.len], "/");
    const uri = std.Uri.parse(repo) catch return null;
    const host = uri.host orelse return null;
    if (host.isEmpty()) return null;
    return repo;
}

pub const ParseError = error{ InvalidAdvertisement, OutOfMemory };

/// The tags in a ref advertisement: the service line and a flush, then one
/// pkt-line per ref, `<id> <ref>`, the first carrying capabilities after a NUL,
/// and an annotated tag followed by `<id> <ref>^{}`, the object it peels to.
/// The list is allocated with `a`; its strings point into `body`.
pub fn parse(a: std.mem.Allocator, body: []const u8) ParseError![]const Tag {
    var rest = body;
    const service = try packet(&rest) orelse return error.InvalidAdvertisement;
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, service, "\n"), "# service=git-upload-pack")) return error.InvalidAdvertisement;
    if (try packet(&rest) != null) return error.InvalidAdvertisement;
    var list: std.ArrayList(Tag) = .empty;
    errdefer list.deinit(a);
    var peeled: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer peeled.deinit(a);
    while (try packet(&rest)) |data| {
        var text = std.mem.trimEnd(u8, data, "\n");
        if (std.mem.findScalar(u8, text, 0)) |capabilities| text = text[0..capabilities];
        // Protocol v1 says so first; its listing is v0's.
        if (std.mem.eql(u8, text, "version 1")) continue;
        const space = std.mem.findScalar(u8, text, ' ') orelse return error.InvalidAdvertisement;
        const id = text[0..space];
        if (!objectId(id)) return error.InvalidAdvertisement;
        const ref = text[space + 1 ..];
        if (!std.mem.startsWith(u8, ref, "refs/tags/")) continue;
        const name = ref["refs/tags/".len..];
        if (std.mem.endsWith(u8, name, "^{}"))
            try peeled.put(a, name[0 .. name.len - "^{}".len], id)
        else
            try list.append(a, .{ .name = name, .commit = id });
    }
    if (rest.len != 0) return error.InvalidAdvertisement;
    for (list.items) |*tag| if (peeled.get(tag.name)) |target| {
        tag.commit = target;
    };
    return list.toOwnedSlice(a);
}

/// The next pkt-line's data, or null at a flush (`0000`); `rest` moves past it.
fn packet(rest: *[]const u8) error{InvalidAdvertisement}!?[]const u8 {
    if (rest.len < 4) return error.InvalidAdvertisement;
    const length = std.fmt.parseUnsigned(u16, rest.*[0..4], 16) catch return error.InvalidAdvertisement;
    if (length == 0) {
        rest.* = rest.*[4..];
        return null;
    }
    // 1 to 3 are v2's delimiters, which a v0 listing has none of.
    if (length < 4 or length > rest.len) return error.InvalidAdvertisement;
    const data = rest.*[4..length];
    rest.* = rest.*[length..];
    return data;
}

/// A SHA-1 or SHA-256 object id in lowercase hex.
fn objectId(id: []const u8) bool {
    if (id.len != 40 and id.len != 64) return false;
    for (id) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

pub const Newest = struct { tag: Tag, version: std.SemanticVersion };

/// The tag naming the highest semantic version, with or without a leading
/// `v`. A release is newer than every pre-release, as Go's `latest` takes it:
/// a pre-release is newest only where there is no release. Null when no tag is
/// a version.
pub fn newestVersion(list: []const Tag) ?Newest {
    return newestWhere(list, null, &.{});
}

/// The newest version, as `newestVersion` picks one, leaving out each version
/// `retracted` names.
pub fn newestKept(list: []const Tag, retracted: []const []const u8) ?Newest {
    return newestWhere(list, null, retracted);
}

/// The newest version on `line`'s line (`sameLine`), as `newestVersion` picks
/// one, leaving out each version `retracted` names.
pub fn newestOnLine(list: []const Tag, line: std.SemanticVersion, retracted: []const []const u8) ?Newest {
    return newestWhere(list, line, retracted);
}

/// The tag that names `version` exactly, with or without a leading `v`.
pub fn tagOf(list: []const Tag, version: std.SemanticVersion) ?Tag {
    for (list) |tag| {
        const named = versionOf(tag) orelse continue;
        if (named.order(version) == .eq) return tag;
    }
    return null;
}

/// The version a tag names: `v1.2.0` or `1.2.0`; null for any other tag.
pub fn versionOf(tag: Tag) ?std.SemanticVersion {
    return semantic(if (std.mem.startsWith(u8, tag.name, "v")) tag.name[1..] else tag.name);
}

/// `text` as a semantic version, or null when it is none: `parse` fails only for text that is no
/// version, or one whose numbers do not fit, and either is no version a pin or a release names.
pub fn semantic(text: []const u8) ?std.SemanticVersion {
    return std.SemanticVersion.parse(text) catch null;
}

fn newestWhere(list: []const Tag, line: ?std.SemanticVersion, retracted: []const []const u8) ?Newest {
    var newest: ?Newest = null;
    var newest_release: ?Newest = null;
    for (list) |tag| {
        const version = versionOf(tag) orelse continue;
        if (line) |wanted| if (!select.sameLine(version, wanted)) continue;
        if (isRetracted(retracted, version)) continue;
        const candidate: Newest = .{ .tag = tag, .version = version };
        if (newest == null or version.order(newest.?.version) == .gt) newest = candidate;
        if (version.pre == null and (newest_release == null or version.order(newest_release.?.version) == .gt)) newest_release = candidate;
    }
    return newest_release orelse newest;
}

/// Whether `version` is one of the versions `retracted` names.
pub fn isRetracted(retracted: []const []const u8, version: std.SemanticVersion) bool {
    for (retracted) |text| {
        // A malformed entry retracts nothing.
        const named = semantic(text) orelse continue;
        if (named.order(version) == .eq) return true;
    }
    return false;
}

const testing = std.testing;

/// Part of what github.com/jedisct1/minisign's info/refs answered on
/// 2026-10-11, each pkt-line as it came: the service line, HEAD with its
/// capabilities, a branch, and three annotated tags with their peeled entries.
const recorded =
    "001e# service=git-upload-pack\n" ++
    "0000" ++
    "015bb6de4fe31b4c519887cef8b080eb1816b18795ae HEAD\x00multi_ack thin-pack side-band side-band-64k ofs-delta shallow deepen-since deepen-not deepen-relative no-progress include-tag multi_ack_detailed allow-tip-sha1-in-want allow-reachable-sha1-in-want no-done symref=HEAD:refs/heads/master filter object-format=sha1 agent=git/github-e0611d5c1305-Linux\n" ++
    "003fb6de4fe31b4c519887cef8b080eb1816b18795ae refs/heads/master\n" ++
    "003b3731e5c84b07a0b2174342d7d041492e1484200a refs/tags/0.1\n" ++
    "003e7ff02530f810f2138866b089b807d6e5b6bc41d7 refs/tags/0.1^{}\n" ++
    "003c03ebc0dafb08a77e0548e9cbc4668a3588128de5 refs/tags/0.12\n" ++
    "003fb85e15d45ac9eab34e44596fd309f5b07db9545c refs/tags/0.12^{}\n" ++
    "003d80df910969e193e0cde7cf8871fb55f7f4ffae89 refs/tags/0.7.4\n" ++
    "0040709fed6b739422f62dafce048669430fbc956770 refs/tags/0.7.4^{}\n" ++
    "0000";

/// A pkt-line of `data`, its length in four hex digits first.
fn pkt(comptime data: []const u8) []const u8 {
    return std.fmt.comptimePrint("{x:0>4}", .{data.len + 4}) ++ data;
}

test "a recorded advertisement gives each tag and the commit an annotated one peels to" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const list = try parse(arena.allocator(), recorded);
    try testing.expectEqual(3, list.len);
    try testing.expectEqualStrings("0.1", list[0].name);
    try testing.expectEqualStrings("7ff02530f810f2138866b089b807d6e5b6bc41d7", list[0].commit);
    try testing.expectEqualStrings("0.7.4", list[2].name);
    try testing.expectEqualStrings("709fed6b739422f62dafce048669430fbc956770", list[2].commit);
}

test "a lightweight tag is its own commit; v1 and SHA-256 listings read the same" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sha256: [64]u8 = @splat('c');
    const body = comptime pkt("# service=git-upload-pack\n") ++ "0000" ++ pkt("version 1\n") ++
        pkt(sha256 ++ " HEAD\x00object-format=sha256\n") ++ pkt(sha256 ++ " refs/tags/v1.2.0\n") ++ "0000";
    const list = try parse(arena.allocator(), body);
    try testing.expectEqual(1, list.len);
    try testing.expectEqualStrings("v1.2.0", list[0].name);
    try testing.expectEqualStrings(&sha256, list[0].commit);
    // An empty repository advertises no refs, only its capabilities.
    try testing.expectEqual(0, (try parse(arena.allocator(), comptime pkt("# service=git-upload-pack\n") ++ "0000" ++ pkt(@as([40]u8, @splat('0')) ++ " capabilities^{}\x00agent=git\n") ++ "0000")).len);
}

test "what is not a smart HTTP listing is refused" {
    const a = testing.allocator;
    try testing.expectError(error.InvalidAdvertisement, parse(a, "<!DOCTYPE html><html>"));
    try testing.expectError(error.InvalidAdvertisement, parse(a, ""));
    try testing.expectError(error.InvalidAdvertisement, parse(a, recorded[0 .. recorded.len - 10]));
    try testing.expectError(error.InvalidAdvertisement, parse(a, comptime pkt("# service=git-upload-pack\n") ++ "0000" ++ pkt("not-an-id refs/tags/v1\n") ++ "0000"));
    try testing.expectError(error.InvalidAdvertisement, parse(a, recorded ++ "trailing"));
}

test "a pinned URL names its repository" {
    try testing.expectEqualStrings("https://github.com/pedronaugusto/aegis", repository("git+https://github.com/pedronaugusto/aegis?ref=main#5d2a92141f0298d76dc5fd602526d55a62b4e11a").?);
    try testing.expectEqualStrings("https://github.com/pedronaugusto/aegis", repository("git+https://github.com/pedronaugusto/aegis#5d2a92141f0298d76dc5fd602526d55a62b4e11a").?);
    try testing.expectEqualStrings("https://example.org/x.git", repository("https://example.org/x.git/").?);
    try testing.expectEqualStrings("http://example.org/x", repository("git+http://example.org/x").?);
    try testing.expectEqualStrings("ssh://example.org/x", repository("git+ssh://example.org/x#main").?);
    try testing.expectEqual(null, repository("git+https://"));
    try testing.expectEqual(null, repository("../a/directory"));
}

test "the newest version is the highest release, a pre-release only when there is none" {
    const at = struct {
        fn tag(name: []const u8) Tag {
            return .{ .name = name, .commit = &@as([40]u8, @splat('0')) };
        }
    }.tag;
    const list = [_]Tag{ at("v0.9.0"), at("0.10.0"), at("v0.10.1-rc.1"), at("latest"), at("v0.2"), at("v0.10.0-rc.2") };
    try testing.expectEqualStrings("0.10.0", newestVersion(&list).?.tag.name);
    try testing.expectEqual(10, newestVersion(&list).?.version.minor);
    const pre = [_]Tag{ at("v1.0.0-rc.1"), at("v1.0.0-rc.10"), at("v1.0.0-rc.2") };
    try testing.expectEqualStrings("v1.0.0-rc.10", newestVersion(&pre).?.tag.name);
    try testing.expectEqual(null, newestVersion(&[_]Tag{ at("latest"), at("0.1") }));
    try testing.expectEqual(null, newestVersion(&.{}));
}

test "the newest on a line stays on it; a version's tag is found with or without v" {
    const at = struct {
        fn tag(name: []const u8) Tag {
            return .{ .name = name, .commit = &@as([40]u8, @splat('0')) };
        }
    }.tag;
    const list = [_]Tag{ at("v0.2.0"), at("v0.2.3"), at("v0.3.0"), at("1.4.0"), at("v1.9.2"), at("v2.0.0") };
    try testing.expectEqualStrings("v0.2.3", newestOnLine(&list, .{ .major = 0, .minor = 2, .patch = 0 }, &.{}).?.tag.name);
    try testing.expectEqualStrings("v1.9.2", newestOnLine(&list, .{ .major = 1, .minor = 0, .patch = 0 }, &.{}).?.tag.name);
    try testing.expectEqual(null, newestOnLine(&list, .{ .major = 0, .minor = 1, .patch = 0 }, &.{}));
    // A retracted release is passed over for the newest one that is not.
    try testing.expectEqualStrings("v0.2.0", newestOnLine(&list, .{ .major = 0, .minor = 2, .patch = 0 }, &.{"0.2.3"}).?.tag.name);
    try testing.expectEqualStrings("1.4.0", tagOf(&list, .{ .major = 1, .minor = 4, .patch = 0 }).?.name);
    try testing.expectEqual(null, tagOf(&list, .{ .major = 1, .minor = 4, .patch = 1 }));
}

test "a git ls-remote listing gives each tag and the commit an annotated one peels to" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = "1111111111111111111111111111111111111111";
    const b = "2222222222222222222222222222222222222222";
    const c = "3333333333333333333333333333333333333333";
    const list = try listed(arena.allocator(), a ++ "\trefs/tags/v0.1.0\n" ++ b ++ "\trefs/tags/v0.2.0\n" ++ c ++ "\trefs/tags/v0.2.0^{}\n");
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings(a, list[0].commit);
    try testing.expectEqualStrings("v0.2.0", list[1].name);
    try testing.expectEqualStrings(c, list[1].commit);
}
