//! A workspace member as the other members pin it: at its published revision,
//! the tag of its own `.version` on its remote, as `go work sync` writes a
//! workspace's selection back into each module. A member is built from its
//! directory inside the workspace whatever it is pinned at; the pin is what
//! everyone outside sees, so it names the newest release there is. A member
//! whose version has no tag yet has unreleased work, and its pins stay. A
//! repository's newest release is also what `bay add` pins and `bay install`
//! builds when given the repository's URL.
const std = @import("std");
const intake = @import("intake.zig");
const Io = std.Io;
const manifest = @import("manifest.zig");
const remotes = @import("remote.zig");
const fetch = @import("fetch.zig");
const git = @import("git.zig");
const say = @import("say.zig");
const select = @import("select.zig");
const network = @import("network.zig");
const store = @import("store.zig");
const policy = @import("policy.zig");
const dirs = @import("dirs.zig");
const aegis = @import("aegis");

/// A manifest the workspace owns, where it is.
pub const Owned = struct { directory: []const u8, parsed: manifest.Manifest };

/// The pins, across `owners` (the manifests the workspace owns, as they stand
/// in memory), that name a member by an older version than the member's
/// published one. `members` are every member's directory; `scratch` is where
/// Zig fetches.
pub fn syncs(io: Io, a: std.mem.Allocator, zig: []const u8, packages: *store.Store, scratch: []const u8, owned: []const Owned, members: []const []const u8) ![]const manifest.Repin {
    const versioned = try a.alloc(manifest.Manifest, members.len);
    for (versioned, members) |*parsed, directory| parsed.* = try read(io, a, directory);
    var remote: Remote = .{ .io = io, .a = a, .zig = zig, .packages = packages, .scratch = scratch };
    return plan(a, owned, versioned, &remote);
}

/// What `syncs` decides, with `releases.find(url, name, version)` giving a
/// member's release at a version as Zig records it, or null when there is none.
pub fn plan(a: std.mem.Allocator, owners: []const Owned, members: []const manifest.Manifest, releases: anytype) ![]const manifest.Repin {
    const Member = struct { version: std.SemanticVersion, fingerprint: u64, released: ?manifest.Dependency = null, looked: bool = false };
    var versions: std.array_hash_map.String(Member) = .empty;
    for (members) |parsed| {
        // A member whose version is no semantic version has no release to re-pin.
        const version = remotes.semantic(parsed.version) orelse continue;
        try versions.put(a, parsed.name, .{ .version = version, .fingerprint = parsed.fingerprint });
    }
    var list: std.ArrayList(manifest.Repin) = .empty;
    for (owners) |owner| {
        for (manifest.Kind.graph) |kind| for (owner.parsed.list(kind)) |dependency| {
            const remote = switch (dependency.source) {
                .remote => |remote| remote,
                .path => continue,
            };
            const pinned = manifest.named(remote.hash) orelse continue;
            const member = versions.getPtr(pinned.name) orelse continue;
            if (std.mem.eql(u8, pinned.name, owner.parsed.name)) continue;
            // Only ever up: a pin is a minimum.
            if (pinned.version.order(member.version) != .lt) continue;
            // Only a git remote has tags: an archive URL names one file, and its pin stays there.
            if (!std.mem.startsWith(u8, remote.url, "git+")) continue;
            if (!member.looked) {
                member.looked = true;
                // A name is not what a package is: a release of another package of that name is not the member's.
                const release = try releases.find(remote.url, pinned.name, member.version);
                if (release) |found| {
                    if (found.fingerprint == member.fingerprint) member.released = found.dependency else try releases.foreign(pinned.name);
                }
            }
            var to = member.released orelse continue;
            to.name = dependency.name;
            to.lazy = dependency.lazy;
            try list.append(a, .{ .directory = owner.directory, .kind = kind, .from = dependency, .to = to });
        };
    }
    return list.toOwnedSlice(a);
}

/// A package's newest release, and the versions its manifest retracts: as Go
/// reads `retract` from a module's latest version, not from the build graph.
pub const Newest = struct { version: std.SemanticVersion, tag: []const u8, retracted: []const []const u8 };

/// What asking a remote for its newest release came to.
pub const Latest = union(enum) {
    release: Newest,
    /// The remote has no release, or the URL names no remote that could have one.
    none,
    /// It has releases, and the package's policy waits for each to be older.
    young,
    /// The remote, or the newest release it lists, could not be read, which has been said:
    /// whether there is a newer release, and what it retracts, is not known.
    unread: enum { remote, release },
};

/// Which releases a question is about: those the package's policy lets bay choose, or every one,
/// for what a release says of the versions before it.
pub const Among = enum { offered, all };

/// The tags of the repository `url` names, and those of them the package's policy lets bay choose
/// a release from: with a `.release_age`, the ones made that long ago (`git.tagDates`). A version
/// left out is said, once. `packages` keeps what was read.
pub fn offered(io: Io, a: std.mem.Allocator, packages: *store.Store, url: []const u8) !remotes.Offered {
    if (packages.offered.get(url)) |known| return known;
    const all = try remotes.tags(io, a, packages.environ, url);
    var seen: remotes.Offered = .{ .all = all, .aged = all };
    if (packages.policy.release_age) |wait| if (all.len != 0) {
        const repository = remotes.repository(url) orelse return seen;
        // Kept by what the URL is, and never by the URL itself, which may name its reader.
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(repository, &digest, .{});
        const directory = try std.Io.Dir.path.join(a, &.{ try dirs.data(io, a, packages.environ), "tags", try a.print("{x}.git", .{digest[0..16]}) });
        const dates = git.tagDates(io, a, packages.environ, directory, repository) catch |err| switch (err) {
            error.FetchFailed => try say.fail(io, "{s}: could not read when its releases were tagged, which .policy's .release_age asks", .{try network.shown(a, repository)}),
            else => |e| return e,
        };
        seen.aged = try aged(a, all, dates, wait, .fromTimestamp(std.Io.Clock.real.now(io), .exact));
        var young: std.ArrayList([]const u8) = .empty;
        for (all) |tag| if (remotes.versionOf(tag) != null and !named(seen.aged, tag.name)) try young.append(a, tag.name);
        if (young.items.len != 0) try say.note(io, "{s}: left out until its tag is {f} old, as .policy's .release_age asks: {s}", .{ try network.shown(a, repository), wait, try std.mem.join(a, ", ", young.items) });
    };
    try packages.offered.put(a, try a.dupe(u8, url), seen);
    return seen;
}

/// A moment on the clock a tag's date is written by.
const Moment = aegis.units.Instant(.real, .nanosecond, i96);

/// The tags of `all` whose date in `dates` is `wait` or more before `now`. One with no date, or one
/// made since the dates were read, is not known to be old.
fn aged(a: std.mem.Allocator, all: []const remotes.Tag, dates: []const git.Dated, wait: policy.Days, now: Moment) ![]const remotes.Tag {
    var made: std.array_hash_map.String(Moment) = .empty;
    for (dates) |dated| try made.put(a, dated.tag, dated.made.convert(.nanosecond, i96, .exact));
    var old: std.ArrayList(remotes.Tag) = .empty;
    for (all) |tag| {
        const at = made.get(tag.name) orelse continue;
        if (at.saturatingAdd(wait.convert(.nanosecond, i96, .exact)).compare(now) != .gt) try old.append(a, tag);
    }
    return old.items;
}

fn named(tags: []const remotes.Tag, name: []const u8) bool {
    for (tags) |tag| if (std.mem.eql(u8, tag.name, name)) return true;
    return false;
}

test "a release is offered once its tag is as old as the policy asks, to the second, and one with no date never" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = [_]remotes.Tag{ .{ .name = "v0.1.0", .commit = "1" }, .{ .name = "v0.2.0", .commit = "2" }, .{ .name = "v0.3.0", .commit = "3" }, .{ .name = "v0.4.0", .commit = "4" } };
    // Two days before the moment asked at, a second less, and a day after it.
    const dates = [_]git.Dated{ .{ .tag = "v0.1.0", .made = .fromRaw(1_700_000_000) }, .{ .tag = "v0.2.0", .made = .fromRaw(1_700_000_001) }, .{ .tag = "v0.3.0", .made = .fromRaw(1_700_259_200) } };
    const now: Moment = .fromRaw(1_700_172_800 * 1_000_000_000);
    const two = try aged(a, &all, &dates, .literal("2d"), now);
    try std.testing.expectEqual(1, two.len);
    try std.testing.expectEqualStrings("v0.1.0", two[0].name);
    try std.testing.expectEqual(2, (try aged(a, &all, &dates, .literal("1d"), now)).len);
    try std.testing.expectEqual(0, (try aged(a, &all, &.{}, .literal("1d"), now)).len);
}

/// The newest release on the remote `url` names, of those `among` asks for, fetched to read what
/// it retracts.
pub fn newest(io: Io, a: std.mem.Allocator, zig: []const u8, packages: *store.Store, scratch: []const u8, url: []const u8, among: Among) !Latest {
    // Only a git remote has tags: an archive URL names one file and nothing newer.
    if (!std.mem.startsWith(u8, url, "git+")) return .none;
    const repository = remotes.repository(url) orelse return .none;
    const listed = tagsAmong(io, a, packages, url, among) catch |err| switch (err) {
        error.Reported => return .{ .unread = .remote },
        else => |e| return e,
    };
    const found = remotes.newestVersion(listed) orelse {
        if (among == .all) return .none;
        return if (remotes.newestVersion((try offered(io, a, packages, url)).all) == null) .none else .young;
    };
    // Its name is not read; the fetch only needs one.
    const fetched = fetch.fetch(io, a, packages.environ, zig, scratch, try a.print("git+{s}#{s}", .{ repository, found.tag.name }), "release") catch |err| switch (err) {
        error.Reported => return .{ .unread = .release },
        else => |e| return e,
    };
    const release = fetched orelse {
        try say.note(io, "{s} at {s} is not a package bay can read: what it retracts is not known", .{ repository, found.tag.name });
        return .{ .unread = .release };
    };
    const place: select.Place.Remote = .{ .url = release.source.remote.url, .hash = release.source.remote.hash };
    const revision = try store.revisionAt(io, a, try packages.directoryOf(place), .{ .remote = place });
    return .{ .release = .{ .version = found.version, .tag = found.tag.name, .retracted = revision.retracted } };
}

fn tagsAmong(io: Io, a: std.mem.Allocator, packages: *store.Store, url: []const u8, among: Among) ![]const remotes.Tag {
    return switch (among) {
        .all => try remotes.tags(io, a, packages.environ, url),
        .offered => (try offered(io, a, packages, url)).aged,
    };
}

/// `url` (`git+<repo>#<ref>`) at the newest release on its line when the ref is
/// a release tag, leaving out what the package's newest release retracts; as it
/// is otherwise: a branch follows itself. What `bay update` moves a pin to, and
/// `bay install --update` an install.
pub fn releaseOnLine(io: Io, a: std.mem.Allocator, zig: []const u8, packages: *store.Store, scratch: []const u8, url: []const u8) ![]const u8 {
    try packages.policy.from(io, a, url);
    const hash = std.mem.findScalarLast(u8, url, '#') orelse return url;
    const pinned = remotes.versionOf(.{ .name = git.tagIn(url[hash + 1 ..]), .commit = "" }) orelse return url;
    const repository = remotes.repository(url) orelse return url;
    const latest = switch (try newest(io, a, zig, packages, scratch, url, .offered)) {
        .release => |found| found,
        .none, .young, .unread => return url,
    };
    const on_line = remotes.newestOnLine((try offered(io, a, packages, url)).aged, pinned, latest.retracted) orelse return url;
    if (on_line.version.order(pinned) != .gt) return url;
    return a.print("git+{s}#{s}", .{ repository, on_line.tag.name });
}

/// A member's release as the remote has it, and the fingerprint its manifest names.
pub const Release = struct { dependency: manifest.Dependency, fingerprint: u64 };

/// Releases as the remote has them: a tag of the version, fetched by Zig.
const Remote = struct {
    io: Io,
    a: std.mem.Allocator,
    zig: []const u8,
    packages: *store.Store,
    scratch: []const u8,

    fn find(r: *Remote, url: []const u8, name: []const u8, version: std.SemanticVersion) !?Release {
        try r.packages.policy.from(r.io, r.a, url);
        const repository = remotes.repository(url) orelse return null;
        const tag = remotes.tagOf(try remotes.tags(r.io, r.a, r.packages.environ, url), version) orelse {
            try say.note(r.io, "{s} {f} is not released yet; its pins stay", .{ name, version });
            return null;
        };
        const dependency = try fetch.fetch(r.io, r.a, r.packages.environ, r.zig, r.scratch, try r.a.print("git+{s}#{s}", .{ repository, tag.name }), name) orelse
            try say.fail(r.io, "could not fetch {s} at {s}", .{ name, tag.name });
        const place: select.Place.Remote = .{ .url = dependency.source.remote.url, .hash = dependency.source.remote.hash };
        const released = try store.revisionAt(r.io, r.a, try r.packages.directoryOf(place), .{ .remote = place });
        if (released.version.order(version) != .eq)
            try say.fail(r.io, "{s}'s tag {s} holds a manifest of another version: a tag names the version it releases", .{ name, tag.name });
        return .{ .dependency = dependency, .fingerprint = released.identity.fingerprint };
    }

    fn foreign(r: *Remote, name: []const u8) !void {
        try say.note(r.io, "{s}'s release is another package of that name; pins to it stay", .{name});
    }
};

fn read(io: Io, a: std.mem.Allocator, directory: []const u8) !manifest.Manifest {
    const text = (try intake.readFile(io, Io.Dir.cwd(), try std.Io.Dir.path.join(a, &.{ directory, "build.zig.zon" }), a, .fromRaw(1 << 20))).readForParse();
    return manifest.parse(a, try a.dupeSentinel(u8, text, 0)) catch |err| switch (err) {
        error.InvalidManifest => try say.fail(io, "{s}/build.zig.zon is not a manifest bay can read", .{directory}),
        error.AbsolutePath, error.NamedTwice => |refused| try say.fail(io, "{s}/build.zig.zon: {s}", .{ directory, manifest.why(refused) }),
        else => |e| return e,
    };
}

test "a member pinned below its release moves up to it, in either list, never down" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash = struct {
        fn of(comptime name: []const u8, comptime version: []const u8, comptime fill: u8) []const u8 {
            return name ++ "-" ++ version ++ "-" ++ &@as([44]u8, @splat(fill));
        }
    }.of;
    const pin = struct {
        fn of(name: []const u8, h: []const u8) manifest.Dependency {
            return .{ .name = name, .source = .{ .remote = .{ .url = "git+https://example.org/x?ref=v0.1.0#0000", .hash = h } } };
        }
    }.of;
    const Releases = struct {
        asked: usize = 0,
        foreigners: usize = 0,
        fn find(r: *@This(), url: []const u8, name: []const u8, version: std.SemanticVersion) !?Release {
            _ = url;
            r.asked += 1;
            if (std.mem.eql(u8, name, "core") and version.minor == 2) return .{ .dependency = pin("core", hash("core", "0.2.0", 'R')), .fingerprint = 0 };
            // tool 0.3.0 is released, by another package of that name.
            if (std.mem.eql(u8, name, "tool")) return .{ .dependency = pin("tool", hash("tool", "0.3.0", 'X')), .fingerprint = 99 };
            return null;
        }
        fn foreign(r: *@This(), name: []const u8) !void {
            _ = name;
            r.foreigners += 1;
        }
    };
    const core: manifest.Manifest = .{ .name = "core", .version = "0.2.0", .minimum_zig_version = null, .normal = &.{}, .dev = &.{pin("tool", hash("tool", "0.1.0", 'T'))} };
    const tool: manifest.Manifest = .{ .name = "tool", .version = "0.3.0", .minimum_zig_version = null, .normal = &.{pin("core", hash("core", "0.1.0", 'A'))}, .dev = &.{} };
    const app: manifest.Manifest = .{ .name = "app", .version = "1.0.0", .minimum_zig_version = null, .normal = &.{pin("core", hash("core", "0.1.0", 'A'))}, .dev = &.{pin("ahead", hash("core", "0.3.0", 'B'))} };
    var releases: Releases = .{};
    const owners = [_]Owned{ .{ .directory = "core", .parsed = core }, .{ .directory = "tool", .parsed = tool }, .{ .directory = "app", .parsed = app } };
    const pins = try plan(a, &owners, &.{ core, tool, app }, &releases);
    // core 0.1.0 rises to its release in tool and app; tool 0.3.0 is released only by another
    // package of that name, so core's dev pin stays; a pin above the member's version is never lowered.
    try std.testing.expectEqual(2, pins.len);
    try std.testing.expectEqualStrings("tool", pins[0].directory);
    try std.testing.expectEqualStrings("app", pins[1].directory);
    try std.testing.expectEqualStrings(hash("core", "0.2.0", 'R'), pins[1].to.source.remote.hash);
    // Each member's release is looked up once.
    try std.testing.expectEqual(2, releases.asked);
    try std.testing.expectEqual(1, releases.foreigners);
    // A pin at an archive's URL asks nothing and stays, and the next owner's git pin still moves.
    var at_archive = pin("core", hash("core", "0.1.0", 'A'));
    at_archive.source.remote.url = "https://example.org/x/archive/refs/tags/v0.1.0.tar.gz";
    const site: manifest.Manifest = .{ .name = "site", .version = "1.0.0", .minimum_zig_version = null, .normal = &.{at_archive}, .dev = &.{} };
    var later: Releases = .{};
    const with_archive = [_]Owned{ .{ .directory = "site", .parsed = site }, .{ .directory = "app", .parsed = app } };
    const moved = try plan(a, &with_archive, &.{ core, site, app }, &later);
    try std.testing.expectEqual(1, moved.len);
    try std.testing.expectEqualStrings("app", moved[0].directory);
    try std.testing.expectEqual(1, later.asked);
    var none: Releases = .{};
    try std.testing.expectEqual(0, (try plan(a, with_archive[0..1], &.{ core, site }, &none)).len);
    try std.testing.expectEqual(0, none.asked);
}

/// What `bay add` and `bay install` fetch for `where`: a repository's page URL
/// (`https://host/owner/repo`, as a browser shows it) is the git repository there,
/// and a git URL that names no ref is taken at its newest release, as `go get`
/// takes `@latest`, whether Zig or git fetches it; with no release it is the
/// default branch, as Zig fetches it. A repository whose tags could not be listed
/// is refused, as it may have one, and so is one whose newest release could not be
/// fetched: its default branch is no release of it. An archive URL and a URL with a
/// ref or commit stay as given.
pub fn fetchable(io: Io, a: std.mem.Allocator, zig: []const u8, packages: *store.Store, scratch: []const u8, where: []const u8) ![]const u8 {
    const url = try repositoryUrl(a, where);
    try packages.policy.from(io, a, try recorded(a, where, url));
    if (!std.mem.startsWith(u8, url, "git+")) return url;
    const p = git.parts(url);
    if (p.ref != null or p.fragment != null) return url;
    switch (try newest(io, a, zig, packages, scratch, url, .offered)) {
        .release => |latest| return a.print("{s}#{s}", .{ url, latest.tag }),
        .none => return url,
        // Its default branch is younger still, or as young.
        .young => try say.fail(io, "every release of {s} is younger than .policy's .release_age: name one to take it all the same ({s}#<tag, branch or commit>)", .{ url, url }),
        .unread => |what| return switch (what) {
            .remote => error.Reported,
            .release => try say.fail(io, "{s}'s newest release could not be read, as said above: try again, or name what to take ({s}#<tag, branch or commit>)", .{ url, url }),
        },
    }
}

/// `where` as a git URL fetched with the scheme it names. An SSH remote, as
/// git names one (`ssh://host/path`, or `[user@]host:path` with no `/` before
/// the `:`), is `git+ssh://`, which bay fetches with git over SSH (`git.zig`):
/// the scp form's path is read from the root, as Go's `cmd/go` reads it, which
/// is where GitHub and the like keep every repository. An http(s) URL of a
/// repository rather than of an archive is `git+` that URL: Zig fetches a
/// plain https URL as a file, and a repository's page is HTML, which it
/// refuses by its Content-Type.
fn repositoryUrl(a: std.mem.Allocator, where: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, where, "ssh://")) return a.print("git+{s}", .{where});
    if (scpPath(where)) |colon| {
        const path = where[colon + 1 ..];
        return a.print("git+ssh://{s}{s}{s}", .{ where[0..colon], if (std.mem.startsWith(u8, path, "/")) "" else "/", path });
    }
    if (!std.mem.startsWith(u8, where, "https://") and !std.mem.startsWith(u8, where, "http://")) return where;
    const path = where[0 .. std.mem.findAny(u8, where, "?#") orelse where.len];
    for ([_][]const u8{ ".tar.gz", ".tgz", ".tar.xz", ".txz", ".tar.zst", ".tzst", ".tar", ".zip" }) |suffix| {
        if (std.mem.endsWith(u8, path, suffix)) return where;
    }
    return a.print("git+{s}", .{std.mem.trimEnd(u8, where, "/")});
}

/// The URL `bay add` records for `url`, the pin it fetched for `where`: an SSH remote as git
/// names one (`ssh://`, or scp's `[user@]host:path`) on a forge is recorded by its public
/// `git+https://` URL (`git.public`), so every consumer and hosted job fetches the pin without
/// the keys that fetched it here, as Go records a module's path whatever transport fetched it.
/// A `git+ssh://` URL is the manifest's own form, given as the pin, and recorded as given: a
/// private repository, which no one fetches anonymously, is pinned so.
pub fn recorded(a: std.mem.Allocator, where: []const u8, url: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, where, "ssh://") and scpPath(where) == null) return url;
    return git.public(a, url);
}

test "an SSH remote as git names it is recorded by its forge's public URL; a git+ssh pin as given" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pin = "git+ssh://git@github.com/o/r?ref=v1.0.0#5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    const public = "git+https://github.com/o/r?ref=v1.0.0#5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    try std.testing.expectEqualStrings(public, try recorded(a, "git@github.com:o/r", pin));
    try std.testing.expectEqualStrings(public, try recorded(a, "ssh://git@github.com/o/r", pin));
    try std.testing.expectEqualStrings(pin, try recorded(a, "git+ssh://git@github.com/o/r", pin));
    const elsewhere = "git+ssh://git@example.org/o/r#5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    try std.testing.expectEqualStrings(elsewhere, try recorded(a, "git@example.org:o/r", elsewhere));
}

/// The `:` of git's scp form, `[user@]host:path`, as git tells it from a path:
/// no `://`, a host before the `:` with no `/` in it, and not one letter, which
/// is a Windows drive (`C:\x`). `file:` is no host: it names a file here, as
/// `fetch.zig` reads it and Zig writes one on a drive (`file:C:/x.tar`).
fn scpPath(where: []const u8) ?usize {
    if (std.mem.find(u8, where, "://") != null or std.mem.startsWith(u8, where, "file:")) return null;
    const colon = std.mem.findScalar(u8, where, ':') orelse return null;
    const host = where[0..colon];
    if (std.mem.findAny(u8, host, "/\\") != null) return null;
    const name = host[if (std.mem.findScalar(u8, host, '@')) |at| at + 1 else 0..];
    if (name.len < 2 or colon + 1 == where.len) return null;
    return colon;
}

test "an SSH remote as git names one is fetched as git+ssh, its path from the root" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("git+ssh://git@github.com/o/r.git", try repositoryUrl(a, "git@github.com:o/r.git"));
    try std.testing.expectEqualStrings("git+ssh://git@github.com/o/r#v1.0.0", try repositoryUrl(a, "git@github.com:o/r#v1.0.0"));
    try std.testing.expectEqualStrings("git+ssh://host/srv/r.git", try repositoryUrl(a, "host:/srv/r.git"));
    try std.testing.expectEqualStrings("git+ssh://git@example.org:2222/o/r", try repositoryUrl(a, "ssh://git@example.org:2222/o/r"));
    try std.testing.expectEqualStrings("git+ssh://git@example.org/o/r", try repositoryUrl(a, "git+ssh://git@example.org/o/r"));
    // A path, a drive's or one with a `:` after a `/`, is no remote, nor is a file's URL.
    for ([_][]const u8{ "C:\\pkgs\\r", "C:/pkgs/r", "file:C:/pkgs/t.tar", "file:t.tar", "./a:b", "dir/x:y", "git@host:", "name" }) |path| try std.testing.expectEqualStrings(path, try repositoryUrl(a, path));
}

test "a repository's page URL is fetched as its git repository, an archive as a file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("git+https://github.com/o/r", try repositoryUrl(a, "https://github.com/o/r"));
    try std.testing.expectEqualStrings("git+https://github.com/o/r", try repositoryUrl(a, "https://github.com/o/r/"));
    try std.testing.expectEqualStrings("git+https://codeberg.org/o/r.git", try repositoryUrl(a, "https://codeberg.org/o/r.git"));
    try std.testing.expectEqualStrings("https://example.org/r-1.0.tar.gz", try repositoryUrl(a, "https://example.org/r-1.0.tar.gz"));
    try std.testing.expectEqualStrings("https://example.org/r.zip?x=1", try repositoryUrl(a, "https://example.org/r.zip?x=1"));
    try std.testing.expectEqualStrings("git+https://github.com/o/r#v1.0.0", try repositoryUrl(a, "git+https://github.com/o/r#v1.0.0"));
}
