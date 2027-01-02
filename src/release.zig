//! `bay release`: the one way a package releases. The version is the one its
//! CHANGELOG's `[Unreleased]` section makes; the section becomes the release,
//! the manifest takes the version, and both are committed as `Release vX.Y.Z`,
//! the version commit. A release goes only to the remote's default branch.
//!
//! A package on GitHub whose `ci/plan.json` plans a release tier is proved by the runs of
//! the head its release is cut from, its base: the default branch's head on the
//! remote, on which every job of its release tier must have run green, in any run
//! (`proof.proving`): its ci run and nightly run where they hold them between them,
//! else its release run. They are read through GitHub's API with the person's own
//! login (`gh auth token`, or GITHUB_TOKEN) before anything is made. Its version commit must be that head cut (`proof.notCut`): the
//! same tree but the `.version`, the CHANGELOG's cut, the version its pages' install
//! lines name and, in a train, the batch's pins moved onto their version commits. It is configured and built here (`bay
//! fetch`, `bay check`), then lands on the default branch with its annotated tag,
//! whose `Proved-by:` lines name those runs. No run is made for a release, and
//! nothing is tagged that its runs did not run. A package with no such tiers on
//! GitHub is gated here instead, and on each of the person's machines, by its own
//! `gate` step, and then landed and tagged.
//!
//! git is the record of a release under way: a version commit that fails here puts
//! the branch back where it was; a version CHANGELOG.md releases and no tag names is
//! a release under way, its version commit landed or not, and the next run takes it
//! up at HEAD, never cutting it again (a fix lands on it, its line in that version's
//! section). A commit gated green whose landing did not go is recorded in bay's data
//! directory on this machine, so the next run lands it without gating it again.
const std = @import("std");
const strand = @import("strand");
const aegis = @import("aegis");
const child = @import("child.zig");
const almanac = @import("almanac");
const airlock = @import("airlock");
const own = @import("own");
const page_lines = @import("page_lines.zig");
const intake = @import("intake.zig");
const Io = std.Io;
const changelog = @import("changelog.zig");
const manifest = @import("manifest.zig");
const machines = @import("machines.zig");
const say = @import("say.zig");
const workspace = @import("workspace.zig");
const each = @import("each.zig");
const tidying = @import("tidy.zig");
const select = @import("select.zig");
const store = @import("store.zig");
const nuget_signature = @import("nuget_signature.zig");
const prebuilt = @import("prebuilt.zig");
const toolchain = @import("toolchain.zig");
const fetch = @import("fetch.zig");
const lock = @import("lock.zig");
const resolve = @import("resolve.zig");
const dirs = @import("dirs.zig");
const git_source = @import("git.zig");
const advertised = @import("remote.zig");
const github = @import("github.zig");
const download = @import("download.zig");
const proof = @import("proof.zig");
const plan_file = @import("plan.zig");
const runners = @import("runners.zig");
const archives = @import("archive.zig");

pub const Context = struct {
    io: Io,
    a: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    /// The package's directory.
    package: []const u8,
};

pub const Options = struct {
    /// Print the version, the section and the plan; change nothing.
    dry_run: bool = false,
    /// With an empty section and commits the remote has not (a train's development
    /// pins), gate them and push the branch with no tag.
    push_unreleased: bool = false,
    /// Commit and check (or gate), and push nothing: the commit waits, recorded, for a later
    /// `bay release` (another person's, it may be) to land it without checking it again. A
    /// train's: every version commit of the batch, each pinned at those before it (`Hold`).
    no_push: bool = false,
    /// With `push_unreleased`, push the commits with no tag whatever the section holds: a
    /// re-pin by `bay pin` alone, its entry left for the next release.
    no_tag: bool = false,
    /// A train's landing: the version commit checked in the release copy, where the train's
    /// plan built it (`releaseCopy`), so the landing finds what the plan compiled. Zig keys a
    /// development build's package by its directory, and a check in the tree compiled it all
    /// again.
    as_planned: bool = false,
    /// A train's builds at once, at most (`each.jobsAtOnce`): its plan's member builds share them,
    /// each built with its share. Read by a train alone.
    jobs: usize = 1,
};

pub const Outcome = union(enum) {
    /// Nothing to release, and nothing pushed.
    nothing,
    /// The branch pushed with no release.
    pushed,
    /// Gated green and held here, for a later run to push.
    held: std.SemanticVersion,
    released: std.SemanticVersion,
};

/// A git command's outcome, its output trimmed, and as git wrote it (`raw`).
const Ran = struct { ok: bool, out: []const u8, raw: []const u8, err: []const u8 };

fn git(c: Context, args: []const []const u8) !Ran {
    const argv = try std.mem.concat(c.a, []const u8, &.{ &.{"git"}, args });
    // A git that reaches a remote (fetch, push, ls-remote) is stopped at its deadline and run
    // again while it never reached the remote, as every git bay runs (`git_source.run`).
    const result = git_source.run(c.a, c.io, c.environ, c.package, argv) catch |err| switch (err) {
        // Said already (`git_source.run`).
        error.Reported => return error.Reported,
        else => try say.fail(c.io, "could not run git: {t}", .{err}),
    };
    return .{
        .ok = result.term == .exited and result.term.exited == 0,
        .out = std.mem.trim(u8, result.stdout.readForParse(), " \r\n"),
        .raw = result.stdout.readForParse(),
        .err = std.mem.trim(u8, result.stderr.readForParse(), " \r\n"),
    };
}

/// `git <args>`, which must succeed; a failure is reported with what git said.
fn must(c: Context, args: []const []const u8) ![]const u8 {
    const ran = try git(c, args);
    if (!ran.ok) try say.fail(c.io, "git {s}: {s}", .{ args[0], ran.err });
    return ran.out;
}

/// Whether git pushes to `url` over SSH: `ssh://` (or `git+ssh://`), or the
/// `[user@]host:path` form, which a local path (`/x`, `C:\x`) is not.
pub fn isSsh(url: []const u8) bool {
    if (std.mem.startsWith(u8, url, "ssh://") or std.mem.startsWith(u8, url, "git+ssh://") or std.mem.startsWith(u8, url, "ssh+git://")) return true;
    if (std.mem.find(u8, url, "://") != null) return false;
    const colon = std.mem.findScalar(u8, url, ':') orelse return false;
    // A drive letter is a path; a host is more than one character.
    if (colon < 2) return false;
    return std.mem.findAny(u8, url[0..colon], "/\\") == null;
}

test "a push URL is SSH in either form, and a path or https is not" {
    for ([_][]const u8{ "git@github.com:o/r.git", "ssh://git@github.com/o/r", "host:/srv/r.git", "git+ssh://h/r" }) |url| try std.testing.expect(isSsh(url));
    for ([_][]const u8{ "https://github.com/o/r", "/srv/r.git", "C:\\r", "C:/r", "file:///srv/r", "./r:x", "git://h/r" }) |url| try std.testing.expect(!isSsh(url));
}

/// Where a release goes: the branch checked out, and its upstream.
const Upstream = struct {
    branch: []const u8,
    remote: []const u8,
    url: []const u8,
    /// The branch on the remote, `refs/heads/<name>`.
    merge: []const u8,
    /// Its remote-tracking ref here.
    tracking: []const u8,
    /// The branch on the remote as people name it, `<remote>/<name>`.
    onto: []const u8,
    /// The branch had no upstream: the push makes this its upstream, as `git push -u` does.
    set: bool,
    /// The branch is an older line's (`maintenanceBranch`), not the remote's default: it
    /// releases that line's patches, and its release is not the repository's latest.
    maintenance: bool = false,
};

/// The branch a line's patches are released from once the default branch has moved past it:
/// `line/0.8` for 0.8.x below 1.0, where a new minor is a new line, and `line/2` for 2.x.y.
/// Never a tag's name, which is `v` and a whole version.
fn maintenanceBranch(a: std.mem.Allocator, version: std.SemanticVersion) ![]const u8 {
    return if (version.major == 0) a.print("line/0.{d}", .{version.minor}) else a.print("line/{d}", .{version.major});
}

/// A maintenance line takes its own patches: a change that makes another release is the
/// default branch's, and refused here.
fn patchOnly(c: Context, up: Upstream, current: std.SemanticVersion, version: std.SemanticVersion) !void {
    if (version.major == current.major and version.minor == current.minor) return;
    const default = try defaultBranch(c, up.remote);
    try say.fail(c.io, "{s} is {s}'s maintenance line, which takes patch releases: [Unreleased] makes {f}, a release of another line, made from {s}'s default branch, {s}", .{ up.branch, (try maintenanceBranch(c.a, current))["line/".len..], version, up.remote, default["refs/heads/".len..] });
}

test "a line's branch is its minor below 1.0 and its major from 1.0" {
    const a = std.testing.allocator;
    const zero = try maintenanceBranch(a, .{ .major = 0, .minor = 8, .patch = 3 });
    defer a.free(zero);
    try std.testing.expectEqualStrings("line/0.8", zero);
    const two = try maintenanceBranch(a, .{ .major = 2, .minor = 4, .patch = 1 });
    defer a.free(two);
    try std.testing.expectEqualStrings("line/2", two);
}

fn upstream(c: Context) !Upstream {
    const branch = (try git(c, &.{ "symbolic-ref", "--short", "-q", "HEAD" })).out;
    if (branch.len == 0) try say.fail(c.io, "HEAD is detached: check out the branch to release", .{});
    const to = try destination(c, branch);
    const remote = switch (to.remote) {
        .one => |name| name,
        .none, .several => try say.fail(c.io, "{s} has no upstream, and {s}: push it once with git push -u <remote> {s}", .{ branch, if (to.remote == .none) "there is no remote" else "more than one remote could take it", branch }),
    };
    const set = to.merge == null;
    const merge = to.merge orelse try c.a.print("refs/heads/{s}", .{branch});
    const url = try must(c, &.{ "remote", "get-url", "--push", remote });
    if (!isSsh(url)) try say.fail(c.io, "{s} pushes to {s}, which is not SSH: a release goes over SSH (git remote set-url --push {s} <user>@<host>:<path>)", .{ remote, url, remote });
    const name = if (std.mem.startsWith(u8, merge, "refs/heads/")) merge["refs/heads/".len..] else merge;
    return .{ .branch = branch, .remote = remote, .url = url, .merge = merge, .tracking = try c.a.print("refs/remotes/{s}/{s}", .{ remote, name }), .onto = try c.a.print("{s}/{s}", .{ remote, name }), .set = set };
}

/// Where a push of a branch goes: the remote, and the branch there where it has an upstream.
const Destination = struct {
    remote: union(enum) { one: []const u8, none, several },
    merge: ?[]const u8 = null,
};

/// Where `branch` is pushed: its upstream; one with none goes where `git push -u` would send it,
/// its own name on the remote git pushes to by default, or on the one remote there is.
fn destination(c: Context, branch: []const u8) !Destination {
    const remote = (try git(c, &.{ "config", "--get", try c.a.print("branch.{s}.remote", .{branch}) })).out;
    const merge = (try git(c, &.{ "config", "--get", try c.a.print("branch.{s}.merge", .{branch}) })).out;
    if (remote.len != 0 and merge.len != 0 and !std.mem.eql(u8, remote, ".")) return .{ .remote = .{ .one = remote }, .merge = merge };
    const default = (try git(c, &.{ "config", "--get", "remote.pushDefault" })).out;
    if (default.len != 0) return .{ .remote = .{ .one = default } };
    const remotes = try must(c, &.{"remote"});
    if (remotes.len == 0) return .{ .remote = .none };
    return .{ .remote = if (std.mem.findScalar(u8, remotes, '\n') == null) .{ .one = remotes } else .several };
}

/// The URL the package's releases are pushed to, which its install lines name in a form of their
/// own; null where its clone does not say. A workspace member's clone may have no branch checked
/// out, and its commits are read all the same.
fn repositoryOf(c: Context) !?[]const u8 {
    const branch = (try git(c, &.{ "symbolic-ref", "--short", "-q", "HEAD" })).out;
    return switch ((try destination(c, branch)).remote) {
        .one => |remote| try must(c, &.{ "remote", "get-url", "--push", remote }),
        .none, .several => null,
    };
}

/// The commit a tag names here, or null.
fn localTag(c: Context, name: []const u8) !?[]const u8 {
    const ran = try git(c, &.{ "rev-parse", "-q", "--verify", try c.a.print("refs/tags/{s}^{{commit}}", .{name}) });
    return if (ran.ok and ran.out.len != 0) ran.out else null;
}

/// The commit each tag on the remote names, an annotated one peeled.
const RemoteTags = std.StringHashMapUnmanaged([]const u8);

fn remoteTags(c: Context, remote: []const u8) !RemoteTags {
    const listing = try must(c, &.{ "ls-remote", "--tags", remote });
    var tags: RemoteTags = .empty;
    var lines = std.mem.tokenizeScalar(u8, listing, '\n');
    while (lines.next()) |raw| {
        const line_text = std.mem.trimEnd(u8, raw, "\r");
        const tab = std.mem.findScalar(u8, line_text, '\t') orelse continue;
        var ref = line_text[tab + 1 ..];
        if (!std.mem.startsWith(u8, ref, "refs/tags/")) continue;
        ref = ref["refs/tags/".len..];
        const peeled = std.mem.endsWith(u8, ref, "^{}");
        if (peeled) ref = ref[0 .. ref.len - 3];
        // The peeled line names the commit, and comes after the tag's own.
        if (peeled or !tags.contains(ref)) try tags.put(c.a, ref, line_text[0..tab]);
    }
    return tags;
}

/// What a package has released before: CHANGELOG.md's newest release, and the tag of its
/// manifest's version, with the commit it names here and on the remote.
const History = struct {
    newest: ?std.SemanticVersion,
    /// The name it is tagged by: `v1.2.0`, or `1.2.0` where that is what is there.
    tag: []const u8,
    here: ?[]const u8,
    there: ?[]const u8,

    /// Nothing released and nothing tagged: the release to come is the first.
    fn first(h: History) bool {
        return h.newest == null and h.here == null and h.there == null;
    }
};

/// `History` read as a release and a train's plan both read it, from the package in `c`.
fn historyOf(c: Context, log: []const u8, current: std.SemanticVersion, tags: RemoteTags) !History {
    const tag = try taggedAs(c, current, tags) orelse try tagName(c, current);
    return .{ .newest = changelog.newestReleased(log), .tag = tag, .here = try localTag(c, tag), .there = tags.get(tag) };
}

/// The tag that names `version`, on the remote or, where none does, here: `v1.2.0`, or `1.2.0`
/// as `bay add` reads a version tag too. Null where neither is.
fn taggedAs(c: Context, version: std.SemanticVersion, tags: RemoteTags) !?[]const u8 {
    const prefixed = try tagName(c, version);
    const names = [_][]const u8{ prefixed, prefixed["v".len..] };
    for (names) |name| if (tags.contains(name)) return name;
    for (names) |name| if (try localTag(c, name) != null) return name;
    return null;
}

/// The version a release takes, the one rule `bay release` and a train's dry run both follow:
/// the first release is the version the manifest names, as nothing came before it; any other
/// is the next one `change` asks for.
fn nextVersion(current: std.SemanticVersion, change: changelog.Change, history: History) std.SemanticVersion {
    return if (history.first()) current else changelog.next(current, change);
}

/// The tag bay makes of `version`.
fn tagName(c: Context, version: std.SemanticVersion) ![]const u8 {
    return c.a.print("v{f}", .{version});
}

/// Where this machine records the commit `bay release` gated green for `tag` and has not
/// pushed: `<data>/gated/<repository>/<tag>`, the repository named by the SHA-256 of its git
/// directory's path. Only bay writes it, and nothing carries it: a ref would travel with a
/// fetch, a bundle or a mirror clone, and a record made anywhere but in this machine's gate
/// would push a commit no gate here passed.
fn gatedRecord(c: Context, tag: []const u8) ![]const u8 {
    return gatedPath(c.a, try dirs.data(c.io, c.a, c.environ), try must(c, &.{ "rev-parse", "--absolute-git-dir" }), tag);
}

fn gatedPath(a: std.mem.Allocator, data: []const u8, git_dir: []const u8, tag: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(git_dir, &digest, .{});
    return std.Io.Dir.path.join(a, &.{ data, "gated", &std.fmt.bytesToHex(digest, .lower), tag });
}

/// What a record holds: a commit gated or checked green here and, where a train holds it
/// (`Hold`), the hash Zig gives its package.
const Recorded = struct { commit: []const u8, hash: ?[]const u8 };

/// What the record at `path` holds; null where there is none.
fn recorded(io: Io, a: std.mem.Allocator, path: []const u8) !?Recorded {
    const text = if (intake.readFile(io, Io.Dir.cwd(), path, a, .fromRaw(4096))) |taken| taken.readForParse() else |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    return .{ .commit = lines.next() orelse return null, .hash = lines.next() };
}

/// A version commit a train holds here (`bay --workspace release --no-push`) until a later one
/// lands it: the record its check left (`gatedRecord`), with the hash Zig gives its package, by
/// which the members after it pin it while no remote has it.
const Hold = struct {
    path: []const u8,
    tag: []const u8,
    version: std.SemanticVersion,
    commit: []const u8,
    hash: []const u8,

    /// Whether `url` and `hash` pin what is held: its version's tag, its commit and its package.
    fn is(hold: Hold, url: []const u8, hash: []const u8) bool {
        const pin = git_source.releasePin(url) orelse return false;
        return pin.version.order(hold.version) == .eq and std.mem.eql(u8, pin.commit, hold.commit) and std.mem.eql(u8, hash, hold.hash);
    }
};

test "a pin is of what is held by its version, its commit and its hash, each of them" {
    const at = "5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    const hold: Hold = .{ .path = "", .tag = "v0.2.0", .version = .{ .major = 0, .minor = 2, .patch = 0 }, .commit = at, .hash = "lib-0.2.0-x" };
    try std.testing.expect(hold.is("git+https://example.org/lib?ref=v0.2.0#" ++ at, "lib-0.2.0-x"));
    try std.testing.expect(!hold.is("git+https://example.org/lib?ref=v0.2.0#" ++ at, "lib-0.2.0-y"));
    try std.testing.expect(!hold.is("git+https://example.org/lib?ref=v0.2.1#" ++ at, "lib-0.2.0-x"));
    try std.testing.expect(!hold.is("git+https://example.org/lib?ref=v0.2.0#cfcf9dceb3ab6d5e5a198a0ac0784e2108251b9f", "lib-0.2.0-x"));
    try std.testing.expect(!hold.is("git+https://example.org/lib#" ++ at, "lib-0.2.0-x"));
}

/// The version commits a train holds of the package in `c`, by its records; none where it holds
/// none. A record of a check alone, which a landing that failed leaves, is none.
fn holdsOf(c: Context) ![]const Hold {
    const directory = std.Io.Dir.path.dirname(try gatedRecord(c, "v")).?; // safe: joined under bay's data directory
    var dir = Io.Dir.cwd().openDir(c.io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(c.io);
    var holds: std.ArrayList(Hold) = .empty;
    var entries = dir.iterate();
    while (try entries.next(c.io)) |entry| {
        const tag = try c.a.dupe(u8, entry.name);
        const version = advertised.versionOf(.{ .name = tag, .commit = "" }) orelse continue;
        const path = try std.Io.Dir.path.join(c.a, &.{ directory, tag });
        const found = try recorded(c.io, c.a, path) orelse continue;
        try holds.append(c.a, .{ .path = path, .tag = tag, .version = version, .commit = found.commit, .hash = found.hash orelse continue });
    }
    return holds.items;
}

/// Whether `version` of the package is tagged: here, as bay leaves the tag of each release it
/// makes, or on its remote.
fn isTagged(c: Context, version: std.SemanticVersion) !bool {
    if (try taggedAs(c, version, .empty) != null) return true;
    const up = try upstream(c);
    return try taggedAs(c, version, try remoteTags(c, up.remote)) != null;
}

/// The global caches the members' Zigs read packages from, each once.
fn cachesOf(c: Context, cars: []const each.Car) ![]const []const u8 {
    var zigs: std.array_hash_map.String(void) = .empty;
    for (cars) |car| try zigs.put(c.a, try toolchain.forPackage(c.io, c.a, c.environ, car.directory), {});
    var caches: std.array_hash_map.String(void) = .empty;
    for (zigs.keys()) |zig| try caches.put(c.a, try toolchain.globalCache(c.io, c.a, zig), {});
    return caches.keys();
}

/// The package at `commit` of `member`'s own clone in each of `caches` that has it not as `hash`,
/// or in all of them where that is null: the hash it has.
fn keepIn(member: Context, caches: []const []const u8, commit: []const u8, hash: ?[]const u8) ![]const u8 {
    const scratch = try std.Io.Dir.path.join(member.a, &.{ member.package, ".zig-cache", "bay", "held" });
    const repository = try must(member, &.{ "rev-parse", "--absolute-git-dir" });
    var kept = hash;
    for (caches) |cache| {
        if (hash) |wanted| {
            if (Io.Dir.cwd().access(member.io, try std.Io.Dir.path.join(member.a, &.{ cache, "p", try member.a.print("{s}.tar.gz", .{wanted}) }), .{})) |_| continue else |err| switch (err) {
                error.FileNotFound => {},
                else => |e| return e,
            }
        }
        const made = try git_source.placeFrom(member.io, member.a, member.environ, cache, scratch, repository, commit);
        if (kept) |wanted| if (!std.mem.eql(u8, made, wanted))
            try say.fail(member.io, "{s} at {s} is held as {s}, and hashes to {s} now: hold the batch again (bay --workspace release --no-push)", .{ member.package, commit[0..12], wanted, made });
        kept = made;
    }
    return kept.?; // safe: a workspace's members have a Zig, and it a cache
}

/// What the workspace holds as a train begins, a list for each member, looked at together before
/// anything is out, and each package held there for Zig to find (`keepIn`), as a cache is only a
/// copy. A version tagged since is held no longer. Refused, every fault named, where the batch is
/// not the one that was held: a commit its branch no longer has, or a pin on a version of a member
/// that no tag names and that is not what is held of it. A train that holds (`no_push`) makes
/// each record anew instead, so it drops the first and re-pins the second.
fn heldBatch(c: Context, cars: []const each.Car, options: Options) ![]const []const Hold {
    const holds = try c.a.alloc([]const Hold, cars.len);
    var wrong: std.ArrayList([]const u8) = .empty;
    var any = false;
    for (cars, holds) |car, *held| {
        const member = inMember(c, car);
        var standing: std.ArrayList(Hold) = .empty;
        for (try holdsOf(member)) |hold| {
            const tagged = try isTagged(member, hold.version);
            if (!tagged and (try git(member, &.{ "merge-base", "--is-ancestor", hold.commit, "HEAD" })).ok) {
                try standing.append(c.a, hold);
            } else if (tagged or options.no_push) {
                if (!options.dry_run) try forget(c.io, hold.path);
            } else try wrong.append(c.a, try c.a.print("{s}'s {s} was held at {s}, which its branch no longer has", .{ car.name, hold.tag, hold.commit[0..12] }));
        }
        held.* = standing.items;
        if (standing.items.len != 0) any = true;
    }
    if (!options.no_push) for (cars) |car| {
        const parsed = try manifest.parse(c.a, try read(inMember(c, car), "build.zig.zon") orelse try say.fail(c.io, "no build.zig.zon in {s}", .{car.directory}));
        for (parsed.lists(&manifest.Kind.graph)) |list| for (list) |dependency| {
            const at = switch (dependency.source) {
                .remote => |remote| remote,
                .path => continue,
            };
            const pin = git_source.releasePin(at.url) orelse continue;
            for (cars, holds) |other, held| {
                if (!std.mem.eql(u8, other.name, dependency.name)) continue;
                const is_held = for (held) |hold| {
                    if (hold.is(at.url, at.hash)) break true;
                } else false;
                if (!is_held and !try isTagged(inMember(c, other), pin.version))
                    try wrong.append(c.a, try c.a.print("{s} pins {s} {f} at {s}, which no tag names and which is not what is held of it here", .{ car.name, other.name, pin.version, pin.commit[0..@min(12, pin.commit.len)] }));
            }
        };
    };
    if (wrong.items.len != 0) try say.fail(c.io, "{s}: nothing moved; hold the batch again (bay --workspace release --no-push), which makes its version commits and their records agree, then release it", .{try listed(c.a, wrong.items)});
    if (!any) return holds;
    const caches = try cachesOf(c, cars);
    for (cars, holds) |car, held| for (held) |hold| {
        _ = try keepIn(inMember(c, car), caches, hold.commit, hold.hash);
    };
    if (!options.no_push) try datedBefore(c, cars, holds);
    return holds;
}

/// Names the held members whose version is dated another day than today, before any is out: a
/// version's date is the day its commit was made, and only whoever releases can say it matters.
fn datedBefore(c: Context, cars: []const each.Car, holds: []const []const Hold) !void {
    const day = try today(c.a, c.io);
    var dated: std.ArrayList([]const u8) = .empty;
    for (cars, holds) |car, held| {
        if (held.len == 0) continue;
        const log = try read(inMember(c, car), "CHANGELOG.md") orelse continue;
        for (held) |hold| {
            const on = changelog.releasedOn(log, hold.version) orelse continue;
            if (!std.mem.eql(u8, on, day)) try dated.append(c.a, try c.a.print("{s} {f} is dated {s}", .{ car.name, hold.version, on }));
        }
    }
    if (dated.items.len != 0) try say.note(c.io, "{s}, the day it was held, and today is {s}: it goes out so; to date one today, take its version commit back and hold the batch again", .{ try listed(c.a, dated.items), day });
}

/// The version commit `made` of `member` held: its package in `caches`, its hash recorded beside
/// the commit, and no other version of it held. What the members after it pin.
fn holdPackage(member: Context, caches: []const []const u8, made: Made) !Made {
    const path = try gatedRecord(member, made.tag);
    const known: ?[]const u8 = if (try recorded(member.io, member.a, path)) |found| (if (std.mem.eql(u8, found.commit, made.commit)) found.hash else null) else null;
    var held = made;
    held.hash = try keepIn(member, caches, made.commit, known);
    for (try holdsOf(member)) |hold| if (!std.mem.eql(u8, hold.tag, made.tag)) try forget(member.io, hold.path);
    try record(member.io, path, try member.a.print("{s}\n{s}\n", .{ made.commit, held.hash.? })); // safe: set above
    return held;
}

/// `c` in a member's directory.
fn inMember(c: Context, car: each.Car) Context {
    var member = c;
    member.package = car.directory;
    return member;
}

/// Records `text` at `path`: the commit, and below it, for one a train holds, its package's hash.
fn record(io: Io, path: []const u8, text: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, std.Io.Dir.path.dirname(path).?);
    _ = try airlock.writeFile(io, Io.Dir.cwd(), path, text, .{});
}

fn forget(io: Io, path: []const u8) !void {
    Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn read(c: Context, name: []const u8) !?[:0]const u8 {
    var dir = try Io.Dir.cwd().openDir(c.io, c.package, .{});
    defer dir.close(c.io);
    const text = if (intake.readFile(c.io, dir, name, c.a, .fromRaw(16 << 20))) |taken| taken.readForParse() else |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return try c.a.dupeSentinel(u8, text, 0);
}

fn write(c: Context, name: []const u8, text: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(c.io, c.package, .{});
    defer dir.close(c.io);
    _ = try airlock.writeFile(c.io, dir, name, text, .{});
}

fn section(c: Context, text: []const u8) !changelog.Section {
    var problem: changelog.Problem = undefined;
    return changelog.unreleased(c.a, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoUnreleased => try say.fail(c.io, "CHANGELOG.md has no `## [Unreleased]` section: a release is written from it", .{}),
        error.Malformed => try say.fail(c.io, "CHANGELOG.md:{d}: {s}", .{ problem.line, problem.what }),
    };
}

/// What this run releases: a version cut from the section now, or a release
/// commit an earlier run made at HEAD, to gate and push.
const Plan = struct {
    version: std.SemanticVersion,
    tag: []const u8,
    /// The commit before the release: where a red gate puts the branch back.
    start: []const u8,
    /// The section to cut, or null when HEAD is the release commit already.
    cut: ?struct { from: std.SemanticVersion, section: changelog.Section, text: []const u8, manifest: [:0]const u8 },
};

/// `bay release` of one package. A workspace above it would build its other members'
/// trees in place of what the package pins, so the gate would pass on code no release
/// holds: refused. A train's members are gated in their workspace, as it is made for.
pub fn run(c: Context, options: Options) !Outcome {
    try alone(c);
    if (try atTag(c, options)) |outcome| return outcome;
    return releaseOne(c, options);
}

/// HEAD detached at the commit its version's tag names on the remote: that release's GitHub
/// Release finished from the tag alone, wherever the remote's branches stand (a line's patch
/// beside the default branch, or the default branch moved on past the tag), as `publishRelease`
/// finishes one at a branch's head. It is the repository's latest where no tag on the remote
/// names a later version. Null where HEAD is on a branch, or detached at any other commit.
fn atTag(c: Context, options: Options) !?Outcome {
    if ((try git(c, &.{ "symbolic-ref", "-q", "HEAD" })).ok) return null;
    const manifest_text = try read(c, "build.zig.zon") orelse return null;
    const parsed = manifest.parse(c.a, manifest_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidManifest, error.AbsolutePath, error.NamedTwice => return null,
    };
    const version = changelog.parseVersion(parsed.version) orelse return null;
    const remote = (try git(c, &.{ "config", "--get", "remote.pushDefault" })).out;
    const remotes = try must(c, &.{"remote"});
    const named = if (remote.len != 0) remote else if (remotes.len != 0 and std.mem.findScalar(u8, remotes, '\n') == null) remotes else return null;
    const tags = try remoteTags(c, named);
    const tag = try taggedAs(c, version, tags) orelse return null;
    const at = tags.get(tag) orelse return null;
    const head = try must(c, &.{ "rev-parse", "HEAD" });
    if (!std.mem.eql(u8, at, head)) return null;
    if ((try changes(c)).len != 0) try say.fail(c.io, "the tree has changes: {s}'s GitHub Release is built from the tag as it is, so put them away first", .{tag});
    if (options.dry_run) {
        try say.note(c.io, "{s} at HEAD: bay release here finishes its GitHub Release", .{tag});
        return .nothing;
    }
    // The tag as the remote holds it, annotated with its runs.
    _ = try must(c, &.{ "fetch", "--quiet", "--no-tags", named, try c.a.print("refs/tags/{s}:refs/tags/{s}", .{ tag, tag }) });
    var latest = true;
    var names = tags.keyIterator();
    while (names.next()) |name| {
        const other = changelog.parseVersion(std.mem.cutPrefix(u8, name.*, "v") orelse name.*) orelse continue;
        if (other.order(version) == .gt) latest = false;
    }
    _ = try publishRelease(c, try must(c, &.{ "remote", "get-url", "--push", named }), tag, version, latest, .resumed);
    return .nothing;
}

fn alone(c: Context) !void {
    const others = try workspace.members(c.io, c.a, c.package);
    if (others.len == 0) return;
    const names = try c.a.alloc([]const u8, others.len);
    for (names, others) |*name, member| name.* = std.Io.Dir.path.basename(member);
    const file = (try workspace.fileOf(c.io, c.a, c.package)).?; // safe: a workspace has other members only when its file is found
    try say.fail(c.io, "{s} holds this package with {s}: their trees would stand in for the pins, so the gate would not be the release's; release the workspace with bay --workspace release, or this package from a clone outside it", .{ file, try listed(c.a, names) });
}

/// Where a release goes, once the refusals that come before anything is made have passed: the
/// remote's default branch, or the maintenance branch of the line the manifest's version is on
/// (`maintenanceBranch`), from a clean tree that is not behind it; and whether the remote has
/// the branch yet.
fn releasable(c: Context) !struct { Upstream, bool } {
    var up = try upstream(c);
    const default = try defaultBranch(c, up.remote);
    if (!std.mem.eql(u8, up.merge, default)) {
        const manifest_text = try read(c, "build.zig.zon") orelse try say.fail(c.io, "no build.zig.zon in {s}", .{c.package});
        const parsed = manifest.parse(c.a, manifest_text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidManifest => try say.fail(c.io, "build.zig.zon is not a manifest bay can read", .{}),
            error.AbsolutePath, error.NamedTwice => |refused| try say.fail(c.io, "build.zig.zon: {s}", .{manifest.why(refused)}),
        };
        const version = changelog.parseVersion(parsed.version) orelse try say.fail(c.io, "build.zig.zon's .version \"{s}\" is not major.minor.patch", .{parsed.version});
        const line = try maintenanceBranch(c.a, version);
        if (!std.mem.eql(u8, up.merge, try c.a.print("refs/heads/{s}", .{line})))
            try say.fail(c.io, "{s} would go to {s}, and a release goes only to {s}'s default branch, {s}, or to the maintenance line of the version it is on, {s}", .{ up.branch, up.onto, up.remote, default["refs/heads/".len..], line });
        up.maintenance = true;
    }
    try unchanged(c);
    // The remote's tags are read from it (`ls-remote`), never fetched here: a refused release changes nothing.
    _ = try must(c, &.{ "fetch", "--quiet", "--no-tags", up.remote });
    const remote_has_branch = (try git(c, &.{ "rev-parse", "-q", "--verify", up.tracking })).ok;
    if (remote_has_branch and !(try git(c, &.{ "merge-base", "--is-ancestor", up.tracking, "HEAD" })).ok)
        try say.fail(c.io, "{s} is behind {s}: bring it up to date, then release", .{ up.branch, up.tracking["refs/remotes/".len..] });
    return .{ up, remote_has_branch };
}

/// What differs in the repository's tree from its commit, a line each as git's status lists it,
/// empty where nothing does. A file git does not hold is listed whatever the person has their
/// own status leave out (`status.showUntrackedFiles`), as `git add --all` takes it.
fn changes(c: Context) ![]const u8 {
    return must(c, &.{ "status", "--porcelain", "--untracked-files=normal" });
}

/// Refuses a tree with changes.
fn unchanged(c: Context) !void {
    if ((try changes(c)).len != 0) try say.fail(c.io, "the tree has changes: a release tags a commit as it is, so commit them or put them away first", .{});
}

/// The tree put back at its commit where bay's own commands stopped before what they wrote in it
/// was committed. Nothing says which of the files changed since it was clean are theirs and
/// which a person's, saved meanwhile, so what the changed files hold is kept first, as a git
/// tree the note names.
fn putBack(c: Context) !void {
    if ((try changes(c)).len == 0) return;
    _ = try must(c, &.{ "add", "--all" });
    const kept = try must(c, &.{"write-tree"});
    _ = try must(c, &.{ "reset", "--quiet", "--hard" });
    try say.note(c.io, "{s}: its files are back at its commit; as they stood they are kept in the git tree {s} (git show {s}:<path>)", .{ c.package, kept[0..@min(12, kept.len)], kept[0..@min(12, kept.len)] });
}

/// Where a member's turn in a train began: its head, and the commit its remote's branch was at,
/// empty where the remote had none.
const Start = struct { head: []const u8, there: []const u8 };

fn startOf(member: Context, up: Upstream) !Start {
    return .{ .head = try must(member, &.{ "rev-parse", "HEAD" }), .there = try tracked(member, up) };
}

/// The commit the remote's branch was last known at here, empty where it has none.
fn tracked(c: Context, up: Upstream) ![]const u8 {
    const there = try git(c, &.{ "rev-parse", "-q", "--verify", up.tracking });
    return if (there.ok) there.out else "";
}

/// A member whose turn in a train stopped, back at `start`, where its turn began, with `what`
/// of it said not to have landed: the commits the turn made are undone, and what changed in its
/// tree meanwhile is a person's and stays (`git reset --keep`). Where going back would lose
/// some of that, it stays at the commit the turn made, said; and it stays at one the remote
/// took in the turn (`push`), made in it or before it, which is landed however the turn ended,
/// for the next run to take up.
fn backAt(member: Context, up: Upstream, name: []const u8, start: Start, what: []const u8) !void {
    const head = try must(member, &.{ "rev-parse", "HEAD" });
    const there = try tracked(member, up);
    if (std.mem.eql(u8, there, head) and !std.mem.eql(u8, there, start.there)) return say.note(member.io, "{s}: {s} is on {s} and stays here: bay release again takes it up", .{ name, head[0..12], up.onto });
    if (!std.mem.eql(u8, head, start.head)) {
        const back = try git(member, &.{ "reset", "--quiet", "--keep", start.head });
        if (!back.ok) return say.note(member.io, "{s}: {s} landed, and {s} stays at {s}: going back to {s} would lose changes made in its tree meanwhile: {s}", .{ name, what, up.branch, head[0..12], start.head[0..12], back.err });
    }
    try say.note(member.io, "{s}: {s} landed, and it is back at {s}", .{ name, what, start.head[0..12] });
}

/// The package released alone, its pins resolved as wherever it stands resolves them: its
/// version commit proved, landed and tagged.
fn releaseOne(c: Context, options: Options) !Outcome {
    const landed = switch (try land(c, options, &.{}, &.{})) {
        .nothing => return .nothing,
        .pushed => return .pushed,
        .held => |made| return .{ .held = made.version },
        .landed => |landed| landed,
    };
    _ = try tagLanded(landed);
    return .{ .released = landed.version };
}

/// How a version commit is proved: gated here and on the machines, or by the runs of the head
/// it is cut from, their pages.
const Proof = union(enum) { gated, runs: []const []const u8 };

/// A version commit landed on the default branch: the head its tag names, with where it is and
/// how it is proved.
const Landed = struct {
    member: Context,
    up: Upstream,
    version: std.SemanticVersion,
    tag: []const u8,
    commit: []const u8,
    proof: Proof,
};

/// What landing a package did: nothing; its commits pushed with no release (development pins
/// alone); its version commit made and checked and held here (`no_push`); or landed.
const Landing = union(enum) { nothing, pushed, held: Made, landed: Landed };

/// A version commit as the members after it in a train pin it.
const Made = struct {
    version: std.SemanticVersion,
    tag: []const u8,
    commit: []const u8,
    /// Its package's hash, for one held here, which no remote gives yet; null for one landed,
    /// which is pinned as it is fetched.
    hash: ?[]const u8 = null,
};

/// The package's version commit made (its section cut, unless a release under way already
/// made it), proved (where GitHub's runs prove it, by its base's runs and as its base cut;
/// else gated), configured and built here, and landed on the default branch. `batch` names
/// the members of the batch this one pins at their version commits, made by the same train and
/// tagged before it; `members`, the workspace's, whose clones show whether a pin it moves is
/// moved onto a commit cut from the one it pinned.
fn land(c: Context, options: Options, batch: []const Released, members: []const each.Car) !Landing {
    const up, const remote_has_branch = try releasable(c);
    // The head on the remote the release is cut from: what its runs ran.
    const base: ?[]const u8 = if (remote_has_branch) try must(c, &.{ "rev-parse", up.tracking }) else null;
    const head = try must(c, &.{ "rev-parse", "HEAD" });
    const manifest_text = try read(c, "build.zig.zon") orelse try say.fail(c.io, "no build.zig.zon in {s}", .{c.package});
    const parsed = manifest.parse(c.a, manifest_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidManifest => try say.fail(c.io, "build.zig.zon is not a manifest bay can read", .{}),
        error.AbsolutePath, error.NamedTwice => |refused| try say.fail(c.io, "build.zig.zon: {s}", .{manifest.why(refused)}),
    };
    const current = changelog.parseVersion(parsed.version) orelse try say.fail(c.io, "build.zig.zon's .version \"{s}\" is not major.minor.patch", .{parsed.version});
    // Read by every other bay from this release on, which passes over an entry it cannot read.
    for (parsed.retracted) |entry| if (advertised.Retraction.parse(entry) == null)
        try say.fail(c.io, "build.zig.zon's .retracted entry \"{f}\" is no version, range of them (\"0.4.0 - 0.4.3\") or either with a reason (\"0.4.0: why\")", .{std.zig.fmtString(entry)});
    const log = try read(c, "CHANGELOG.md") orelse try say.fail(c.io, "no CHANGELOG.md: a release is written from its `## [Unreleased]` section", .{});
    const tags = try remoteTags(c, up.remote);
    const history = try historyOf(c, log, current, tags);
    const newest = history.newest;
    if (newest) |n| if (n.order(current) != .eq)
        try say.fail(c.io, "build.zig.zon's .version is {f} and CHANGELOG.md's newest release is {f}: a tag names the one the manifest declares, so set them to one release", .{ current, n });
    const current_tag = history.tag;
    const current_here = history.here;
    const current_there = history.there;
    // A release the remote has at HEAD whose read-back this clone never saw: its tag, the one
    // the remote holds (annotated, with its run), fetched here.
    if (current_there) |sha| if (current_here == null and std.mem.eql(u8, sha, head)) {
        _ = try must(c, &.{ "fetch", "--quiet", "--no-tags", up.remote, try c.a.print("refs/tags/{s}:refs/tags/{s}", .{ current_tag, current_tag }) });
        try say.note(c.io, "{s} is on {s} at {s}: tagged here too", .{ current_tag, up.remote, head[0..12] });
    };
    if (current_here != null and current_there == null)
        try say.fail(c.io, "{s} is tagged here and not on {s}: push it (git push {s} {s}) or delete it, then release", .{ current_tag, up.remote, up.remote, current_tag });
    const plan: Plan = plan: {
        // The CHANGELOG has released the version and nothing tags it: a release under way, its
        // version commit made, landed or not, and perhaps fixes on it. It is taken up at HEAD,
        // never cut again: a fix takes its line in the version's own section.
        if (newest != null and current_there == null) {
            if (!(try section(c, log)).empty())
                try say.fail(c.io, "CHANGELOG.md releases {f}, which no tag names yet, and its [Unreleased] section lists entries: a release under way takes its fixes in its own section, so move them under [{f}] and release", .{ current, current });
            try say.note(c.io, "{s} is under way at {s}: landing, proving and tagging it", .{ current_tag, head[0..12] });
            break :plan .{ .version = current, .tag = current_tag, .start = head, .cut = null };
        }
        const unreleased = try section(c, log);
        const change = unreleased.change();
        if (change == .none or options.no_tag) {
            if (options.push_unreleased and (!remote_has_branch or !std.mem.eql(u8, head, try must(c, &.{ "rev-parse", up.tracking })))) {
                try tagsAreTrue(c, parsed, batch);
                return if (try pushUnreleased(c, up, head, options)) .pushed else .nothing;
            }
            // A release this clone pushed, or another's, at HEAD: its GitHub Release finished.
            if (newest != null and current_there != null and std.mem.eql(u8, current_there.?, head) and !options.dry_run) _ = try publishRelease(c, up.url, current_tag, current, !up.maintenance, .resumed);
            if (change == .none) {
                try say.note(c.io, "nothing to release: CHANGELOG.md's [Unreleased] lists nothing", .{});
            } else try say.note(c.io, "nothing pushed: {s} holds every commit here, and [Unreleased] waits for the next release", .{up.onto});
            return .nothing;
        }
        const version = nextVersion(current, change, history);
        if (up.maintenance) try patchOnly(c, up, current, version);
        const tag = try tagName(c, version);
        if (try taggedAs(c, version, tags)) |taken| {
            if (tags.get(taken)) |sha| try say.fail(c.io, "{s} is on {s} already, at {s}: a tag never moves; build.zig.zon's .version is behind the releases", .{ taken, up.remote, sha[0..12] });
            try say.fail(c.io, "{s} is tagged here already, at {s}: a tag never moves; build.zig.zon's .version is behind the releases", .{ taken, (try localTag(c, taken)).?[0..12] }); // safe: `taggedAs` found it here
        }
        break :plan .{ .version = version, .tag = tag, .start = head, .cut = .{ .from = current, .section = unreleased, .text = log, .manifest = manifest_text } };
    };
    try pinsAreReleases(c, parsed, batch);
    const hosted = try hostedOf(c, up);
    // Where GitHub's runs prove it, its base's runs are read before anything is made; a release
    // held here (`no_push`) has them read by the run that lands it.
    const runs: ?[]const []const u8 = if (hosted) |h| if (!options.dry_run and !options.no_push) try baseRuns(c, h, up, base, plan.tag) else null else null;
    const gate_machines = try machines.load(c.io, c.a, c.environ);
    if (options.dry_run) {
        try dryRun(c, up, plan, hosted, gate_machines, options);
        return .nothing;
    }
    if (plan.cut) |cut| try commitCut(c, plan.version, plan.tag, cut, parsed.name);
    const commit = try must(c, &.{ "rev-parse", "HEAD" });
    // Where GitHub's runs prove it, it is the remote's head cut: its runs ran nothing else.
    if (hosted != null) if (if (base) |from| try cutFrom(c, from, commit, members) else "nothing of it is on the remote") |why| {
        _ = try must(c, &.{ "reset", "--quiet", "--keep", plan.start });
        try say.fail(c.io, "{s} at {s} is not {s}'s head cut: {s}. Its runs there ran none of it: land it on {s} first, its runs green there, then release; nothing was landed or tagged, and {s} is back at {s}", .{ plan.tag, commit[0..12], up.onto, why, up.onto, up.branch, plan.start[0..12] });
    };
    const gated = try gatedRecord(c, plan.tag);
    const checked: ?Recorded = if (try recorded(c.io, c.a, gated)) |found| (if (std.mem.eql(u8, found.commit, commit)) found else null) else null;
    if (checked != null) {
        try say.note(c.io, "{s} at {s} was {s} green here{s}", .{ plan.tag, commit[0..12], if (hosted != null) "checked" else "gated", if (options.no_push) "" else "; landing it" });
    } else {
        // Configured and built, as every landing is: what it pins fetched, both builds
        // configured, and its check step built; a train's where its plan built it.
        if (!try checkLanding(c, options.as_planned)) {
            _ = try must(c, &.{ "reset", "--quiet", "--keep", plan.start });
            try say.fail(c.io, "{s} at {s} does not build here (bay fetch, bay check): nothing was landed or tagged, and {s} is back at {s}", .{ plan.tag, commit[0..12], up.branch, plan.start[0..12] });
        }
        // With no runs on GitHub to prove it, gated here and on the machines before it lands.
        if (hosted == null and github.slug(up.url) != null) try say.note(c.io, "{s} is gated here: no {s} with a {s} tier says which runs on GitHub would prove it (bay generate writes one, where preflight's workflow runs its tiers)", .{ plan.tag, plan_file.path, proof.release_tier });
        if (hosted == null) if (try gateEverywhere(c, gate_machines)) |red| {
            _ = try must(c, &.{ "reset", "--quiet", "--keep", plan.start });
            try say.fail(c.io, "the gate is red {s}: nothing was tagged or pushed, and {s} is back at {s}", .{ red, up.branch, plan.start[0..12] });
        };
        try record(c.io, gated, commit);
    }
    if (options.no_push) {
        try say.note(c.io, "{s} at {s} is {s} green and held here: bay release lands it, with no check again", .{ plan.tag, commit[0..12], if (hosted != null) "checked" else "gated" });
        return .{ .held = .{ .version = plan.version, .tag = plan.tag, .commit = commit } };
    }
    if (!remote_has_branch or !std.mem.eql(u8, commit, try must(c, &.{ "rev-parse", up.tracking }))) {
        try push(c, up, commit, null);
        try say.note(c.io, "{s}'s version commit {s} landed on {s}", .{ plan.tag, commit[0..12], up.onto });
    }
    // One a train held is what the pins of it name until its tag is out (`tagLanded`).
    if (checked == null or checked.?.hash == null) try forget(c.io, gated);
    const proved: Proof = if (runs) |pages| .{ .runs = pages } else .gated;
    return .{ .landed = .{ .member = c, .up = up, .version = plan.version, .tag = plan.tag, .commit = commit, .proof = proved } };
}

/// The version commit made: the section `at` holds cut from CHANGELOG.md, the manifest at
/// `version`, its pages' install lines naming it and what the build makes from the manifest made
/// again, committed as `Release <tag>`. Where any
/// of it fails, the tree is put back (`putBack`), so the next release starts from a clean one.
fn commitCut(c: Context, version: std.SemanticVersion, tag: []const u8, at: std.meta.Child(@FieldType(Plan, "cut")), name: []const u8) !void {
    var problem: changelog.Problem = undefined;
    const cut_log = changelog.cut(c.a, at.text, version, try today(c.a, c.io), &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try say.fail(c.io, "CHANGELOG.md:{d}: {s}", .{ problem.line, problem.what }),
    };
    const released = try manifest.setVersion(c.a, at.manifest, version);
    const pages = try pagesAt(c, version);
    // GitHub and the remote were read since the tree was found clean.
    try unchanged(c);
    commitFiles(c, tag, cut_log, released, pages) catch |err| {
        try putBack(c);
        return err;
    };
    try say.note(c.io, "{s} {f} -> {f}: committed as Release {s}", .{ name, at.from, version, tag });
}

/// The version commit's files, written and committed: the CHANGELOG `cut_log`, the manifest
/// `released`, the `pages` whose install lines move, and what the build makes from the
/// manifest.
fn commitFiles(c: Context, tag: []const u8, cut_log: []const u8, released: []const u8, pages: []const Page) !void {
    try write(c, "CHANGELOG.md", cut_log);
    try write(c, "build.zig.zon", released);
    for (pages) |page| try write(c, page.path, page.text);
    // What the build makes from the manifest, made again for the version it names now, in the
    // version commit. A release moves no pin: a tidy that would is refused.
    try bayIn(c, &.{"tidy"});
    if (!std.mem.eql(u8, try read(c, "build.zig.zon") orelse "", released))
        try say.fail(c.io, "build.zig.zon is not tidy: bay tidy moves its pins, which a release does not; tidy and commit it first", .{});
    _ = try must(c, &.{ "add", "--all" });
    _ = try must(c, &.{ "commit", "--quiet", "-m", try c.a.print("Release {s}", .{tag}) });
}

/// A page of the package, its path from the package's directory, with its text.
const Page = struct { path: []const u8, text: []const u8 };

/// The package's pages (`page_lines.isPage`) whose install lines move onto `version`, each with
/// them moved (`page_lines.at`), of the files git has here. A link is left: the file it leads
/// to is not the package's page alone.
fn pagesAt(c: Context, version: std.SemanticVersion) ![]const Page {
    const repository = try repositoryOf(c) orelse return &.{};
    var pages: std.ArrayList(Page) = .empty;
    // Each entry: `<mode> <blob> <stage>`, a tab and the path from here, ended by NUL.
    const listing = try must(c, &([_][]const u8{ "ls-files", "--stage", "-z", "--" } ++ page_lines.places));
    var entries = std.mem.splitScalar(u8, listing, 0);
    while (entries.next()) |entry| {
        const kind, const path = std.mem.cutScalar(u8, entry, '\t') orelse continue;
        if (!std.mem.startsWith(u8, kind, "100") or !page_lines.isPage(path)) continue;
        const text = try read(c, path) orelse continue;
        const page = try page_lines.at(c.a, text, repository, version);
        if (!std.mem.eql(u8, page, text)) try pages.append(c.a, .{ .path = path, .text = page });
    }
    return pages.items;
}

/// Null where `commit` is `base` cut (`proof.notCut`), read in the package's clone; else what is
/// not. A pin it moves must move from a commit of a workspace member (`members`) onto that
/// commit cut, read the same way in that member's clone (`MemberPins`).
fn cutFrom(c: Context, base: []const u8, commit: []const u8, members: []const each.Car) anyerror!?[]const u8 {
    const listing = try must(c, &.{ "diff", "--raw", "--no-renames", "--no-abbrev", "-z", base, commit });
    var changed: std.ArrayList(proof.Changed) = .empty;
    // Each entry: `:<mode> <mode> <blob> <blob> <status>` and the path, each ended by NUL.
    var fields = std.mem.splitScalar(u8, listing, 0);
    while (fields.next()) |entry| {
        if (entry.len == 0) continue;
        const path = fields.next() orelse break;
        var parts = std.mem.tokenizeScalar(u8, std.mem.trimStart(u8, entry, ":"), ' ');
        const modes = [2][]const u8{ parts.next() orelse "", parts.next() orelse "" };
        const blobs = [2][]const u8{ parts.next() orelse "", parts.next() orelse "" };
        var files: [2]?proof.Changed.File = .{ null, null };
        for (modes, blobs, &files) |mode, blob, *file| {
            if (std.mem.allEqual(u8, mode, '0')) continue;
            file.* = .{ .mode = mode, .bytes = try c.a.dupeSentinel(u8, try catBlob(c, blob), 0) };
        }
        try changed.append(c.a, .{ .path = path, .base = files[0], .head = files[1] });
    }
    const prefix = try must(c, &.{ "rev-parse", "--show-prefix" });
    // The version the commit's own manifest names: in a member's clone, its tree is elsewhere.
    const manifest_text = try c.a.dupeSentinel(u8, try catBlob(c, try c.a.print("{s}:{s}build.zig.zon", .{ commit, prefix })), 0);
    const version_text = (manifest.parse(c.a, manifest_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try c.a.print("{s}'s build.zig.zon is not a manifest bay reads", .{commit[0..12]}),
    }).version;
    const version = changelog.parseVersion(version_text) orelse return try c.a.print("{s}'s build.zig.zon's .version \"{s}\" is not major.minor.patch", .{ commit[0..12], version_text });
    return proof.notCut(c.a, changed.items, .{ .version = version, .prefix = prefix, .repository = try repositoryOf(c) }, MemberPins{ .c = c, .members = members });
}

/// Whether a commit of a workspace member is another cut, read in the member's own clone: what
/// `proof.notCut` asks of each pin a version commit moves.
const MemberPins = struct {
    c: Context,
    members: []const each.Car,

    pub fn moved(pins: MemberPins, name: []const u8, from: []const u8, onto: []const u8) anyerror!?[]const u8 {
        const c = pins.c;
        const car = for (pins.members) |m| {
            if (std.mem.eql(u8, m.name, name)) break m;
        } else return try c.a.print("{s} is no member of the workspace, whose clone would show it", .{name});
        var member = c;
        member.package = car.directory;
        for ([_][]const u8{ from, onto }) |sha| if (!(try git(member, &.{ "cat-file", "-e", try c.a.print("{s}^{{commit}}", .{sha}) })).ok)
            return try c.a.print("{s}'s clone, {s}, holds no {s}", .{ name, car.directory, sha[0..12] });
        return cutFrom(member, from, onto, pins.members);
    }
};

/// A blob's bytes, whole: `git cat-file blob`, its output unchanged (`must` trims it).
fn catBlob(c: Context, blob: []const u8) ![]const u8 {
    const result = git_source.run(c.a, c.io, c.environ, c.package, &.{ "git", "cat-file", "blob", blob }) catch |err| try say.fail(c.io, "could not run git: {t}", .{err});
    if (result.term != .exited or result.term.exited != 0) try say.fail(c.io, "git cat-file blob {s} failed: {s}", .{ blob, result.stderr.readForParse() });
    return result.stdout.readForParse();
}

/// The package's builds configured and built, here: `bay fetch`, which fetches what each build
/// takes and configures it, then `bay check` where either build has a `check` step (preflight
/// gives the development build one), else `bay build`, its install step. False where any of
/// it fails, what it said already written.
fn checkBuild(c: Context) !bool {
    return checkBuildOr(c) catch |err| switch (err) {
        error.Reported => false,
        else => err,
    };
}

fn checkBuildOr(c: Context) !bool {
    try runBuild(c, try buildCommands(c));
    return true;
}

/// The commands that build the package here, each its exact argv: `bay fetch`, run already, as
/// the listing that picks the step needs it, then the step. A train's plan keys a copy on them
/// (`Proven.inputs`).
fn buildCommands(c: Context) ![]const []const []const u8 {
    const bay = c.environ.get("BAY").?; // safe: main sets BAY before any command
    try bayIn(c, &.{"fetch"});
    const step: []const []const u8 = if (hasStep(try bayOut(c, &.{ "build", "-l" }), "check"))
        &.{"check"}
    else if (try listedQuietly(c, &.{ "dev", "-l" })) |listing|
        (if (hasStep(listing, "check")) &.{ "dev", "check" } else &.{ "dev", "install" })
    else
        &.{"build"};
    // Each command is the arena's: a list written here around `bay`, which is known as this
    // runs, is this function's own and gone when it returns.
    const commands = try c.a.alloc([]const []const u8, 2);
    for (commands, [_][]const []const u8{ &.{"fetch"}, step }) |*command, words| command.* = try std.mem.concat(c.a, []const u8, &.{ &.{bay}, words });
    return commands;
}

/// `commands`' step run (`buildCommands` ran the fetch): a train's plan with the member's share
/// of the train's jobs (`planBuilds`), a count of what runs at once and nothing of what is built.
fn runBuild(c: Context, commands: []const []const []const u8) !void {
    const step = commands[commands.len - 1];
    const share: []const []const u8 = if (c.environ.get(build_jobs_variable)) |n| &.{try c.a.print("-j{s}", .{n})} else &.{};
    try bayIn(c, try std.mem.concat(c.a, []const u8, &.{ step[1..], share }));
}

/// What `bay <args>` writes to its output, run in the package; null where it fails, which is
/// said nowhere: a package with no development build lists none.
fn listedQuietly(c: Context, args: []const []const u8) !?[]const u8 {
    const bay = c.environ.get("BAY").?; // safe: main sets BAY before any command
    const argv = try std.mem.concat(c.a, []const u8, &.{ &.{bay}, args });
    const result = intake.run(c.a, c.io, .{ .argv = argv, .cwd = c.package, .environ_map = c.environ }) catch return null;
    if (result.term != .exited or result.term.exited != 0) return null;
    return result.stdout.readForParse();
}

/// The pages of `base`'s runs that prove a release of the package cut from it: runs that ran
/// every job of its release tier green between them, as its plan is at `base`
/// (`proof.proving`); else the release is refused before anything is made, each job no green
/// run holds named, with the tiers that would run it and how to dispatch them.
fn baseRuns(c: Context, h: Hosted, up: Upstream, base: ?[]const u8, tag: []const u8) ![]const []const u8 {
    const at = base orelse try say.fail(c.io, "nothing of {s} is on {s} yet: a release is cut from a head landed there, on which every job of its release tier ran green; land it first", .{ h.repository, up.onto });
    const token = try githubToken(c);
    if (token.len == 0) try say.fail(c.io, "{s} is released on the green runs of the head it is cut from, read on GitHub: log in with gh auth login, or set GITHUB_TOKEN", .{h.repository});
    const planned = switch (try planAt(c, at) orelse try say.fail(c.io, "{s} at {s} holds no {s}, which names the jobs that prove a release and the runs that ran them: write it (bay generate), land it, and release once its runs there are green; nothing was made", .{ up.onto, at[0..12], plan_file.path })) {
        .plan => |plan| plan,
        .invalid => |why| try say.fail(c.io, "{s} at {s} is not as bay reads it: {s}; generate it again (bay generate), or release with a newer bay where its preflight is newer", .{ plan_file.path, at[0..12], why }),
    };
    const required = proof.requiredOf(planned) orelse try say.fail(c.io, "{s} at {s} names no job of its {s} tier, so no run would prove {s}; nothing was made", .{ plan_file.path, at[0..12], proof.release_tier, tag });
    var client: download.Client = try .init(c.a, c.io, c.environ);
    defer client.deinit();
    const api_base = c.environ.get("GITHUB_API_URL") orelse "";
    const api: github.Api = .{ .client = &client, .a = c.a, .base = if (api_base.len == 0) github.default_api else api_base, .token = token };
    var problem: github.Problem = .{};
    const found = proof.proving(api, h.repository, at, planned, required, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitHub => try say.fail(c.io, "the runs of {s} at {s} could not be read: {s}", .{ h.repository, at[0..12], problem.what }),
    };
    if (found.missing.len != 0) {
        var said: std.ArrayList([]const u8) = .empty;
        var going = false;
        var names: std.ArrayList([]const u8) = .empty;
        var commands: std.ArrayList([]const u8) = .empty;
        for (found.holding) |n| {
            const tier = found.tiers[n];
            try names.append(c.a, tier.name);
            if (tier.dispatch) try commands.append(c.a, try c.a.print("-f tier={s}", .{tier.name}));
            switch (tier.seen) {
                .going => |page| {
                    going = true;
                    try said.append(c.a, try c.a.print("its {s} run {s} has not ended", .{ tier.name, page }));
                },
                .red => |red| try said.append(c.a, try c.a.print("its {s} run {s} ended {s}", .{ tier.name, red.page, red.conclusion })),
                .green, .none => {},
            }
        }
        const one = found.missing.len == 1;
        const dispatch = if (going or commands.items.len == 0) "" else try c.a.print(" (gh workflow run {s} --ref {s} {s})", .{ planned.workflow, up.merge["refs/heads/".len..], try std.mem.join(c.a, ", or ", commands.items) });
        try say.fail(c.io, "{s} would be cut from {s} at {s}, and {s} of its release tier ran green in no run there: {s}{s}{s}. A release is proved by every job of its release tier green on the head it is cut from, in any run, so run {s} green there{s} and release again; nothing was made", .{
            tag,                                                                   up.onto,                                    at[0..12],
            if (one) "a job" else try c.a.print("{d} jobs", .{found.missing.len}), try std.mem.join(c.a, ", ", found.missing), if (said.items.len == 0) "" else "; ",
            try std.mem.join(c.a, "; ", said.items),                               try std.mem.join(c.a, " or ", names.items), dispatch,
        });
    }
    const pages = try c.a.alloc([]const u8, found.proving.len);
    for (found.proving, pages) |n, *page| {
        const tier = found.tiers[n];
        page.* = tier.seen.green;
        try say.note(c.io, "{s}: its {s} run at {s} is green, {s}", .{ tag, tier.name, at[0..12], page.* });
    }
    return pages;
}

/// The ci runs that warm the caches of each member a train moved on its default branch: its
/// version commit released there, or its closing re-pin pushed. preflight's ci tier saves its
/// caches only on the default branch, where no push runs it, so without these the next landing
/// of each compiles cold. Dispatched as the account's runners `held` allow (`proof.warm`), and
/// never waited on: a member it cannot warm is said, never a failure.
fn warmMoved(c: Context, cars: []const each.Car, done: []const Done, held: ?runners.Runners) !void {
    var heads: std.ArrayList(proof.Head) = .empty;
    for (cars, done) |car, outcome| {
        if (outcome != .released and outcome != .pushed) continue;
        const head = warmHead(c, car) catch |err| switch (err) {
            error.Reported => {
                try say.note(c.io, "{s}: its caches are left cold", .{car.name});
                continue;
            },
            else => return err,
        };
        try heads.append(c.a, head orelse continue);
    }
    if (heads.items.len == 0) return;
    const token = try githubToken(c);
    if (token.len == 0) return say.note(c.io, "the caches of the members moved are left cold: no GitHub access to dispatch their ci runs (gh auth login, or GITHUB_TOKEN)", .{});
    const poll = pollInterval(c);
    const data = try dirs.data(c.io, c.a, c.environ);
    var queue = try lock.wait(c.io, c.a, c.environ, .release_queue, data, poll);
    defer queue.release(c.io);
    var client: download.Client = try .init(c.a, c.io, c.environ);
    defer client.deinit();
    const base = c.environ.get("GITHUB_API_URL") orelse "";
    const api: github.Api = .{ .client = &client, .a = c.a, .base = if (base.len == 0) github.default_api else base, .token = token };
    proof.warm(c.io, c.a, api, heads.items, held, poll) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try say.note(c.io, "the members' ci runs stopped being dispatched: {t}", .{err}),
    };
}

/// The ci run that warms a member's caches on its remote's default branch, where the train
/// moved it: null where the remote is not on github.com, the branch it moved is an older line's,
/// or its plan has no ci tier a dispatch runs.
fn warmHead(c: Context, car: each.Car) !?proof.Head {
    const member: Context = .{ .io = c.io, .a = c.a, .environ = c.environ, .package = car.directory };
    const up = try upstream(member);
    if (!std.mem.eql(u8, up.merge, try defaultBranch(member, up.remote))) return null;
    const repository = github.slug(up.url) orelse return null;
    const planned = switch (try planHere(member) orelse return null) {
        .plan => |plan| plan,
        .invalid => |why| {
            try say.note(c.io, "{s}: its caches are left cold: {s} is not as bay reads it: {s}", .{ car.name, plan_file.path, why });
            return null;
        },
    };
    const tier = planned.named(proof.landing_tier) orelse return null;
    if (!tier.dispatch) return null;
    const branch = up.merge["refs/heads/".len..];
    return .{ .name = try c.a.print("{s} on {s}", .{ car.name, branch }), .repository = repository, .workflow = planned.workflow, .ref = branch, .sha = try must(member, &.{ "rev-parse", "HEAD" }), .tier = tier.name, .demand = proof.demandOf(tier) };
}

/// A landed head tagged: its pins first checked as a release's must be, now that the batch's
/// members it pins at their version commits are tagged there; then its annotated tag (whose
/// `Proved-by:` lines name the runs that proved it, where runs did) pushed and read back, and
/// its GitHub Release published; the `site.json` that was left off, or null.
fn tagLanded(landed: Landed) !?LeftSite {
    const c = landed.member;
    const parsed = try manifest.parse(c.a, try read(c, "build.zig.zon") orelse try say.fail(c.io, "no build.zig.zon in {s}", .{c.package}));
    try pinsAreReleases(c, parsed, &.{});
    try push(c, landed.up, landed.commit, .{ .name = landed.tag, .runs = switch (landed.proof) {
        .runs => |pages| pages,
        .gated => null,
    } });
    try say.note(c.io, "released {s} {s} at {s}: the tag {s} on {s}", .{ parsed.name, landed.tag, landed.commit[0..12], landed.tag, landed.up.remote });
    for (try holdsOf(c)) |hold| try forget(c.io, hold.path);
    // The tag is out, and never moves: a GitHub Release that cannot be finished now (its dist
    // build, GitHub's answer) is said and left for `bay release` at the tag, and the release
    // stands, so a train goes on to the members that pin it.
    return publishRelease(c, landed.up.url, landed.tag, landed.version, !landed.up.maintenance, .just_pushed) catch |err| switch (err) {
        error.Reported => {
            try say.note(c.io, "{s} is released; its GitHub Release waits for bay release at {s}", .{ landed.tag, landed.tag });
            return null;
        },
        else => return err,
    };
}

/// The branch a remote's HEAD names, `refs/heads/main` where it names none (an empty one). A
/// remote that could not be read is refused with what git said: its default branch is not known.
fn defaultBranch(c: Context, remote: []const u8) ![]const u8 {
    const listing = try must(c, &.{ "ls-remote", "--symref", remote, "HEAD" });
    var lines = std.mem.tokenizeScalar(u8, listing, '\n');
    while (lines.next()) |raw| {
        const line_text = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line_text, "ref: ")) continue;
        const tab = std.mem.findScalar(u8, line_text, '\t') orelse continue;
        const ref = line_text["ref: ".len..tab];
        if (std.mem.startsWith(u8, ref, "refs/heads/")) return ref;
    }
    return "refs/heads/main";
}

/// GitHub access for a release: GITHUB_TOKEN where it is set, else the login `gh` keeps
/// (`gh auth token`). bay stores no token of its own. Empty where there is neither.
fn githubToken(c: Context) ![]const u8 {
    if (c.environ.get("GITHUB_TOKEN")) |token| if (token.len != 0) return token;
    const asked = intake.run(c.a, c.io, .{ .argv = &.{ "gh", "auth", "token" }, .environ_map = c.environ }) catch return "";
    if (asked.term != .exited or asked.term.exited != 0) return "";
    return std.mem.trim(u8, asked.stdout.readForParse(), " \r\n");
}

/// Where GitHub's runs prove a release: its repository there.
const Hosted = struct { repository: []const u8 };

/// The package's repository on GitHub where its plan has a release tier, whose jobs, green in any
/// run, prove its releases: null where the remote is not on github.com, or the package has no
/// plan or one with no such tier.
fn hostedOf(c: Context, up: Upstream) !?Hosted {
    const repository = github.slug(up.url) orelse return null;
    const planned = switch (try planHere(c) orelse return null) {
        .plan => |plan| plan,
        .invalid => |why| try say.fail(c.io, "{s} is not as bay reads it: {s}; generate it again (bay generate), or release with a newer bay where its preflight is newer", .{ plan_file.path, why }),
    };
    return if (planned.named(proof.release_tier) == null) null else .{ .repository = repository };
}

/// The package's plan as its tree holds it; null where it has none.
fn planHere(c: Context) !?plan_file.Parsed {
    return try plan_file.parse(c.a, try read(c, plan_file.path) orelse return null);
}

/// The package's plan as it is at the commit `sha`; null where that holds none.
fn planAt(c: Context, sha: []const u8) !?plan_file.Parsed {
    const shown = try git(c, &.{ "show", try c.a.print("{s}:./{s}", .{ sha, plan_file.path }) });
    return if (shown.ok) try plan_file.parse(c.a, shown.out) else null;
}

/// How long the runs bay dispatches wait between two looks at GitHub: BAY_POLL_SECONDS, else 30.
fn pollInterval(c: Context) Io.Duration {
    const given = c.environ.get("BAY_POLL_SECONDS") orelse "";
    const seconds = std.fmt.parseInt(u32, given, 10) catch 30;
    return aegis.units.Duration(.second, u32).fromRaw(seconds).toIoDuration();
}

/// The annotated tag object of a release, written into the repository and not yet named by any
/// ref: the version as its message and, where GitHub's runs proved it, a `Proved-by:` line for
/// each run, in the plan's order of their tiers. The tagger is the committer git names.
fn annotate(c: Context, tag: Tag, commit: []const u8) ![]const u8 {
    const tagger = try must(c, &.{ "var", "GIT_COMMITTER_IDENT" });
    var message: std.ArrayList(u8) = .empty;
    try message.print(c.a, "{s}\n", .{tag.name});
    if (tag.runs) |pages| {
        try message.append(c.a, '\n');
        for (pages) |page| try message.print(c.a, "Proved-by: {s}\n", .{page});
    }
    const cache = try std.Io.Dir.path.join(c.a, &.{ c.package, ".zig-cache", "bay", "release" });
    try Io.Dir.cwd().createDirPath(c.io, cache);
    const file = try std.Io.Dir.path.join(c.a, &.{ cache, try c.a.print("tag-{s}", .{tag.name}) });
    try Io.Dir.cwd().writeFile(c.io, .{ .sub_path = file, .data = try c.a.print("object {s}\ntype commit\ntag {s}\ntagger {s}\n\n{s}", .{ commit, tag.name, tagger, message.items }) });
    return must(c, &.{ "hash-object", "-t", "tag", "-w", file });
}

/// The runs a release tag's message names, its `Proved-by:` lines in order: the runs of the head
/// it was cut from that ran every job of its release tier, as `bay release` writes them.
pub fn runsOf(a: std.mem.Allocator, message: []const u8) ![]const []const u8 {
    var pages: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, message, "\r\n");
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Proved-by: ")) continue;
        const page = std.mem.trim(u8, line["Proved-by: ".len..], " \t");
        if (page.len != 0) try pages.append(a, page);
    }
    return pages.items;
}

test "a tag's Proved-by lines name its runs in order, and a tag without one names none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const runs = try runsOf(a, "v1.0.0\n\nProved-by: https://github.com/o/r/actions/runs/5\nProved-by: https://github.com/o/r/actions/runs/6\nProved-by: https://github.com/o/r/actions/runs/7\n");
    try std.testing.expectEqual(3, runs.len);
    try std.testing.expectEqualStrings("https://github.com/o/r/actions/runs/6", runs[1]);
    try std.testing.expectEqual(0, (try runsOf(a, "v1.0.0\n")).len);
    try std.testing.expectEqual(0, (try runsOf(a, "v1.0.0\n\nProved-by: \n")).len);
    try std.testing.expectEqual(0, (try runsOf(a, "")).len);
}

/// `bay audit releases`: whether each release tag of the package's repository on GitHub is one
/// `bay release` made. A release made so is an annotated tag whose `Proved-by:` lines name runs
/// on GitHub of one commit, each of the repository's own code, green, and with the artifact the
/// plan at that commit says a tier's green run leaves, that between them ran every job of its
/// release tier, the commit the tagged one or in its history; and a GitHub Release whose notes
/// name the same runs. The tags before the first release proved so came before the rule: they are
/// named once, as history. A later one whose runs' commit holds no plan, or a run of which GitHub
/// no longer holds, is named once too, as one whose jobs are not read, and falls short by the rest
/// alone. Each that does is named with what it lacks. True when none does.
pub fn audit(c: Context) !bool {
    const remote = try auditedRemote(c);
    const url = try must(c, &.{ "remote", "get-url", remote });
    const repository = github.slug(url) orelse try say.fail(c.io, "{s} is {s}, no repository on github.com: the audit reads the runs and releases GitHub holds for its tags", .{ remote, url });
    const releases = try releaseTags(c, remote);
    var first: ?usize = null;
    for (releases, 0..) |*one, n| {
        if (one.annotated) one.runs = try runsOf(c.a, try tagMessage(c, remote, one.*));
        if (first == null and one.runs.len != 0) first = n;
    }
    const start = first orelse {
        try say.out(c.io, "{s}: no release proved on GitHub yet, so its {d} release tag{s} history\n", .{ repository, releases.len, if (releases.len == 1) " is" else "s are" });
        return true;
    };
    if (start != 0) {
        const names = try c.a.alloc([]const u8, start);
        for (names, releases[0..start]) |*name, one| name.* = one.name;
        try say.out(c.io, "history: {s} came before the first release proved on GitHub, {s}\n", .{ try listed(c.a, names), releases[start].name });
    }
    var client: download.Client = try .init(c.a, c.io, c.environ);
    defer client.deinit();
    const base = c.environ.get("GITHUB_API_URL") orelse "";
    const api: github.Api = .{ .client = &client, .a = c.a, .base = if (base.len == 0) github.default_api else base, .token = try githubToken(c) };
    var short: usize = 0;
    var unread: std.ArrayList([]const u8) = .empty;
    var let_go: std.ArrayList([]const u8) = .empty;
    for (releases[start..]) |one| {
        const found = try lacking(c, api, repository, one);
        if (!found.held) try let_go.append(c.a, one.name) else if (!found.planned) try unread.append(c.a, one.name);
        if (found.lacks.len == 0) continue;
        short += 1;
        try say.out(c.io, "{s}: {s}\n", .{ one.name, try std.mem.join(c.a, "; ", found.lacks) });
    }
    const under = releases.len - start;
    if (unread.items.len != 0)
        try say.out(c.io, "{s}: cut from a head that holds no {s}, so the jobs its runs ran are not read\n", .{ try listed(c.a, unread.items), plan_file.path });
    if (let_go.items.len != 0)
        try say.out(c.io, "{s}: GitHub no longer holds every run named, so the jobs they ran are not read\n", .{try listed(c.a, let_go.items)});
    const by_name = unread.items.len + let_go.items.len;
    if (short == 0 and by_name != 0)
        try say.out(c.io, "{s}: {d} release{s} since, each an annotated tag that names runs on GitHub of the head it was cut from, none read there otherwise than green, with the GitHub Release bay made; every job of the release tier is read green for {d}\n", .{ repository, under, if (under == 1) "" else "s", under - by_name })
    else if (short == 0)
        try say.out(c.io, "{s}: {d} release{s} since, each an annotated tag cut from a head on which every job of its release tier ran green on GitHub, with the GitHub Release bay made\n", .{ repository, under, if (under == 1) "" else "s" })
    else
        try say.out(c.io, "{s}: {d} of {d} releases since are not as bay release makes them\n", .{ repository, short, under });
    return short == 0;
}

/// The remote an audit reads: the branch's upstream, else the one remote, else origin.
fn auditedRemote(c: Context) ![]const u8 {
    const branch = (try git(c, &.{ "symbolic-ref", "--short", "-q", "HEAD" })).out;
    if (branch.len != 0) {
        const remote = (try git(c, &.{ "config", "--get", try c.a.print("branch.{s}.remote", .{branch}) })).out;
        if (remote.len != 0 and !std.mem.eql(u8, remote, ".")) return remote;
    }
    const remotes = try must(c, &.{"remote"});
    if (remotes.len == 0) try say.fail(c.io, "there is no remote: the audit reads the release tags of the package's repository", .{});
    if (std.mem.findScalar(u8, remotes, '\n') == null) return remotes;
    var names = std.mem.tokenizeAny(u8, remotes, "\r\n");
    while (names.next()) |name| if (std.mem.eql(u8, name, "origin")) return name;
    try say.fail(c.io, "more than one remote, and none is the branch's upstream or origin: check out a branch with an upstream", .{});
}

/// A release tag on the remote: `vX.Y.Z`, the object it names, and the commit under it.
const ReleaseTag = struct {
    name: []const u8,
    version: std.SemanticVersion,
    object: []const u8,
    commit: []const u8,
    annotated: bool = false,
    /// The pages its `Proved-by:` lines name.
    runs: []const []const u8 = &.{},

    /// By version, then by name: `v1.0.0` and `v1.0.0+build` are one
    /// version.
    fn before(_: void, x: ReleaseTag, y: ReleaseTag) bool {
        return switch (x.version.order(y.version)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.order(u8, x.name, y.name) == .lt,
        };
    }
};

/// The remote's release tags, oldest version first.
fn releaseTags(c: Context, remote: []const u8) ![]ReleaseTag {
    const listing = try must(c, &.{ "ls-remote", "--tags", remote });
    var tags: std.ArrayList(ReleaseTag) = .empty;
    var at: std.StringHashMapUnmanaged(usize) = .empty;
    var lines = std.mem.tokenizeScalar(u8, listing, '\n');
    while (lines.next()) |raw| {
        const line_text = std.mem.trimEnd(u8, raw, "\r");
        const tab = std.mem.findScalar(u8, line_text, '\t') orelse continue;
        const sha = line_text[0..tab];
        var name = line_text[tab + 1 ..];
        if (!std.mem.startsWith(u8, name, "refs/tags/v")) continue;
        name = name["refs/tags/".len..];
        const peeled = std.mem.endsWith(u8, name, "^{}");
        if (peeled) name = name[0 .. name.len - "^{}".len];
        const version = changelog.parseVersion(name[1..]) orelse continue;
        if (at.get(name)) |n| {
            // The peeled line names the commit under an annotated tag.
            if (peeled) {
                tags.items[n].commit = sha;
                tags.items[n].annotated = true;
            }
            continue;
        }
        try at.put(c.a, name, tags.items.len);
        try tags.append(c.a, .{ .name = name, .version = version, .object = sha, .commit = sha, .annotated = peeled });
    }
    std.mem.sortUnstable(ReleaseTag, tags.items, {}, ReleaseTag.before);
    return tags.items;
}

/// An annotated tag's object as git prints it, fetched from the remote where this clone does
/// not hold it; no ref here moves.
fn tagMessage(c: Context, remote: []const u8, tag: ReleaseTag) ![]const u8 {
    const held = try git(c, &.{ "cat-file", "tag", tag.object });
    if (held.ok) return held.out;
    _ = try must(c, &.{ "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", remote, try c.a.print("refs/tags/{s}", .{tag.name}) });
    return must(c, &.{ "cat-file", "tag", tag.object });
}

/// What an audit finds of a release tag under the rule: each thing it lacks, said, and whether the
/// commit its runs ran on holds a plan, by which their jobs are read (true of a tag with no run of
/// the repository's own to read, which lacks that), and whether GitHub still holds each run.
const Audited = struct { lacks: []const []const u8, planned: bool, held: bool };

/// What a release tag under the rule lacks (`Audited`); nothing where it has all.
fn lacking(c: Context, api: github.Api, repository: []const u8, tag: ReleaseTag) !Audited {
    var lacks: std.ArrayList([]const u8) = .empty;
    var problem: github.Problem = .{};
    if (!tag.annotated) {
        try lacks.append(c.a, "a lightweight tag, which names no run");
    } else if (tag.runs.len == 0) try lacks.append(c.a, "no Proved-by line, where a release names the runs of the head it is cut from that ran every job of its release tier");
    const runs_at = try c.a.print("https://github.com/{s}/actions/runs/", .{repository});
    var ran_on: ?[]const u8 = null;
    // The plan at the commit the first run ran on, which every other is held to.
    var at_runs: ?plan_file.Parsed = null;
    var tiers: std.ArrayList(proof.Tier) = .empty;
    var held = true;
    for (tag.runs) |page| {
        const id = if (std.mem.startsWith(u8, page, runs_at)) std.fmt.parseInt(u64, page[runs_at.len..], 10) catch null else null;
        const run_id = id orelse {
            try lacks.append(c.a, try c.a.print("its Proved-by names {s}, no run of {s}", .{ page, repository }));
            continue;
        };
        const ran = (github.run(api, repository, run_id, &problem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.GitHub => {
                try lacks.append(c.a, try c.a.print("its run {s} could not be read: {s}", .{ page, problem.what }));
                continue;
            },
        }) orelse {
            // GitHub lets go of a run in time, which takes nothing from the release it proved.
            held = false;
            continue;
        };
        // One of another repository's code proves nothing, whatever it is named with or ran on.
        if (!ran.own()) {
            try lacks.append(c.a, try c.a.print("its run {s} is not of {s}'s own code, so it proves nothing", .{ page, repository }));
            continue;
        }
        // Only a green run on the runs' one commit counts toward the release tier's jobs.
        var counts = true;
        if (!std.mem.eql(u8, ran.conclusion orelse "", "success")) {
            counts = false;
            try lacks.append(c.a, try c.a.print("its run {s} ended {s}, not green", .{ page, ran.conclusion orelse ran.status orelse "with no status" }));
        }
        if (ran_on) |sha| {
            if (!std.mem.eql(u8, sha, ran.head_sha)) {
                counts = false;
                try lacks.append(c.a, try c.a.print("its run {s} ran on {s}, not on {s} as the runs before it", .{ page, abbreviated(ran.head_sha), abbreviated(sha) }));
            }
        } else {
            ran_on = ran.head_sha;
            // Neither the plan there nor the history from there to the tag can be read in a clone
            // without it, which would say of a sound release that it lacks both.
            if (!(try git(c, &.{ "cat-file", "-e", try c.a.print("{s}^{{commit}}", .{ran.head_sha}) })).ok and std.mem.eql(u8, (try git(c, &.{ "rev-parse", "--is-shallow-repository" })).out, "true"))
                try say.fail(c.io, "{s}: its runs ran on {s}, which this clone, a shallow one, does not hold: bring its history (git fetch --unshallow; in GitHub Actions, actions/checkout with fetch-depth: 0) and audit again", .{ tag.name, abbreviated(ran.head_sha) });
            at_runs = try planAt(c, ran.head_sha);
        }
        // With no plan bay can read, no artifact's name says what the run passed.
        const planned = switch (at_runs orelse continue) {
            .plan => |plan| plan,
            .invalid => continue,
        };
        // Read by name, so one GitHub let expire (90 days on) says it as well.
        const uploaded = github.uploaded(api, repository, run_id, &problem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.GitHub => {
                try lacks.append(c.a, try c.a.print("its run {s}'s artifacts could not be read: {s}", .{ page, problem.what }));
                continue;
            },
        };
        // The tier whose gate the run passed: the one whose artifact it holds.
        const tier = for (uploaded) |artifact| {
            if (try planned.provenBy(c.a, artifact.name, ran.head_sha)) |passed| break passed;
        } else {
            const wanted = try planned.artifact(c.a, "<tier>", abbreviated(ran.head_sha));
            try lacks.append(c.a, try c.a.print("its run {s} holds no {s}: no tier's gate passed in it", .{ page, wanted }));
            continue;
        };
        if (counts) try tiers.append(c.a, .{ .name = tier.name, .jobs = tier.jobs, .seen = .{ .green = page } });
    }
    if (ran_on) |sha| {
        if (!std.mem.eql(u8, sha, tag.commit) and !(try git(c, &.{ "merge-base", "--is-ancestor", sha, tag.commit })).ok)
            try lacks.append(c.a, try c.a.print("its runs ran on {s}, which is not in the history of the tagged {s}", .{ abbreviated(sha), abbreviated(tag.commit) }));
        if (at_runs) |parsed| switch (parsed) {
            .plan => |plan| if (proof.requiredOf(plan)) |required| {
                const unheld = (try proof.cover(c.a, required, tiers.items)).missing;
                // What a run GitHub let go ran is not known, so no job is said to be in none.
                if (held and unheld.len != 0) try lacks.append(c.a, try c.a.print("its runs ran not every job of the release tier at {s}: {s} in none of them", .{ abbreviated(sha), try std.mem.join(c.a, ", ", unheld) }));
            } else try lacks.append(c.a, try c.a.print("{s} at {s} names no job of its {s} tier for its runs to be read against", .{ plan_file.path, abbreviated(sha), proof.release_tier })),
            .invalid => |why| try lacks.append(c.a, try c.a.print("{s} at {s} is not as bay reads it: {s}", .{ plan_file.path, abbreviated(sha), why })),
        };
    }
    if (github.releaseNotes(api, repository, tag.name, &problem)) |found| {
        if (found == null) {
            try lacks.append(c.a, "no GitHub Release");
        } else for (tag.runs) |page| if (std.mem.find(u8, found.?, page) == null) {
            try lacks.append(c.a, "a GitHub Release whose notes name not the runs its tag names, which bay release did not make");
            break;
        };
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitHub => try lacks.append(c.a, try c.a.print("its GitHub Release could not be read: {s}", .{problem.what})),
    }
    return .{ .lacks = lacks.items, .planned = ran_on == null or at_runs != null, .held = held };
}

/// A commit's first twelve characters, as bay names one.
fn abbreviated(sha: []const u8) []const u8 {
    return sha[0..@min(12, sha.len)];
}

/// The GitHub Release of a version's tag: the section the CHANGELOG released it with as its
/// notes, and, where the build has a `dist` step, the programs it makes from the release
/// commit and their SHA256SUMS, and the files its proving runs offer (`provedFiles`). A remote
/// (`url`) off github.com has none. GitHub makes the release once and keeps it, so a run that
/// stopped part way is finished by the next `bay release` at the tag (`atTag`); one not
/// `latest` leaves the repository's latest release as it is. The `site.json` its runs offer that
/// was left off, which its last line says, or null.
fn publishRelease(c: Context, url: []const u8, tag: []const u8, version: std.SemanticVersion, latest: bool, when: enum { just_pushed, resumed }) !?LeftSite {
    const repository = github.slug(url) orelse return null;
    const token = try githubToken(c);
    if (token.len == 0) {
        if (when == .just_pushed) try say.note(c.io, "{s} has no GitHub Release: GITHUB_TOKEN is not set and gh has no login, and bay release at {s} with either publishes one", .{ tag, tag });
        return null;
    }
    const log = try read(c, "CHANGELOG.md") orelse "";
    const section_notes = changelog.released(log, version) orelse try say.fail(c.io, "CHANGELOG.md has no section for {s}: the GitHub Release takes its notes from it", .{tag});
    const message = (try git(c, &.{ "for-each-ref", "--format=%(contents)", try c.a.print("refs/tags/{s}", .{tag}) })).out;
    const runs = try runsOf(c.a, message);
    const notes = try releaseNotes(c.a, section_notes, runs, repository, tag, try changelog.releasedAnchor(c.a, log, version) orelse "");
    var client: download.Client = try .init(c.a, c.io, c.environ);
    defer client.deinit();
    const base = c.environ.get("GITHUB_API_URL") orelse "";
    const api: github.Api = .{ .client = &client, .a = c.a, .base = if (base.len == 0) github.default_api else base, .token = token };
    var problem: github.Problem = .{};
    const offers = try provedFiles(c, api, repository, runs, version, &problem);
    const assets = try std.mem.concat(c.a, github.Asset, &.{ try programs(c, tag), offers.files });
    const page = github.publish(api, repository, tag, notes, latest, assets, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitHub => try say.fail(c.io, "{s} is tagged and pushed, and its GitHub Release is not finished: {s}; bay release at {s} finishes it", .{ tag, problem.what, tag }),
    };
    try say.note(c.io, "{s} on GitHub: {s}{s}", .{ tag, page, if (assets.len == 0) "" else try c.a.print(", with {d} file{s}", .{ assets.len, if (assets.len == 1) "" else "s" }) });
    if (offers.left) |site| try say.note(c.io, "{s} went out without {s}: the one run {s} offers is of {s}, the version the head it ran on names. {s}", .{ tag, site_name, site.page, site.version, site_advice });
    return offers.left;
}

/// The most characters GitHub takes in a Release's body: a longer one is refused (422, "body is
/// too long (maximum is 125000 characters)").
const release_body_limit = 125_000;

/// A release's notes as its GitHub Release takes them: its CHANGELOG section (`notes`), and
/// the runs that prove it (`runs`). Where that is longer than a Release holds
/// (`release_body_limit`), one line says so in its place and links the section in CHANGELOG.md
/// at the tag (`anchor`, `changelog.releasedAnchor`), the runs after it: never a part of the
/// section, which would end mid-entry unsaid, and never a Release refused after the tag is
/// pushed.
fn releaseNotes(a: std.mem.Allocator, notes: []const u8, runs: []const []const u8, repository: []const u8, tag: []const u8, anchor: []const u8) error{OutOfMemory}![]const u8 {
    const proved = if (runs.len == 0) "" else try a.print("\n\nProved by the runs on GitHub of the head it is cut from: {s}", .{try std.mem.join(a, ", ", runs)});
    const whole = try std.mem.concat(a, u8, &.{ notes, proved });
    const length = characters(whole);
    if (length <= release_body_limit) return whole;
    return a.print("The notes of {s} are {d} characters, more than a GitHub Release holds ({d}): they are [its section of CHANGELOG.md](https://github.com/{s}/blob/{s}/CHANGELOG.md#{s}).{s}", .{ tag, length, release_body_limit, repository, tag, anchor, proved });
}

/// `text`'s length as GitHub counts a body's characters, never fewer: UTF-16 code units (a
/// character past the Basic Multilingual Plane is two), or its bytes where it is no UTF-8.
fn characters(text: []const u8) usize {
    if (!std.unicode.utf8ValidateSlice(text)) return text.len;
    return std.unicode.calcUtf16LeLen(text) catch text.len;
}

test "a text's length is its UTF-16 units, and its bytes where a character of it is cut or is no character" {
    try std.testing.expectEqual(0, characters(""));
    try std.testing.expectEqual(3, characters("a\u{e9}\u{20ac}"));
    try std.testing.expectEqual(3, characters("a\u{1f600}"));
    // Each cut at the end, inside a character of two, three and four bytes.
    for ([_][]const u8{ "a\xc3", "a\xe2\x82", "a\xf0\x9f\x98", "\xf0", "\xff", "\xed\xa0\x80" }) |cut| try std.testing.expectEqual(cut.len, characters(cut));
}

test "a release's notes past what a GitHub Release holds are one line linking its section at the tag, the runs after it; notes that fit are whole" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const runs: []const []const u8 = &.{"https://github.com/o/relic/actions/runs/1"};
    const fits = try releaseNotes(a, "### Fixed\n\n- A fix.", runs, "o/relic", "v0.30.0", "0300---2026-12-20");
    try std.testing.expectEqualStrings("### Fixed\n\n- A fix.\n\nProved by the runs on GitHub of the head it is cut from: https://github.com/o/relic/actions/runs/1", fits);
    // A section of entries past the limit.
    var long_section: std.ArrayList(u8) = .empty;
    try long_section.appendSlice(a, "### Changed\n");
    while (long_section.items.len <= release_body_limit) try long_section.appendSlice(a, "\n- An entry of the release, one of hundreds, each a few lines long and every one of them kept.");
    const long = try releaseNotes(a, long_section.items, runs, "o/relic", "v0.30.0", "0300---2026-12-20");
    try std.testing.expect(long.len <= release_body_limit);
    try std.testing.expectEqualStrings(try a.print("The notes of v0.30.0 are {d} characters, more than a GitHub Release holds (125000): they are [its section of CHANGELOG.md](https://github.com/o/relic/blob/v0.30.0/CHANGELOG.md#0300---2026-12-20).\n\nProved by the runs on GitHub of the head it is cut from: https://github.com/o/relic/actions/runs/1", .{characters(long_section.items) + fits.len - "### Fixed\n\n- A fix.".len}), long);
    // Exactly the limit fits; the runs count toward it.
    const at_limit = try a.alloc(u8, release_body_limit);
    @memset(at_limit, 'x');
    try std.testing.expectEqual(release_body_limit, (try releaseNotes(a, at_limit, &.{}, "o/relic", "v0.30.0", "a")).len);
    try std.testing.expect(std.mem.startsWith(u8, try releaseNotes(a, at_limit, runs, "o/relic", "v0.30.0", "a"), "The notes of v0.30.0 are "));
    // A character past the Basic Multilingual Plane counts twice, as GitHub counts it.
    try std.testing.expectEqual(2, characters("\u{1F600}"));
}

/// The prefix of an artifact a proving run offers its release: `release-<file>` is attached
/// to the GitHub Release as `<file>`, the bytes the run made and its jobs ran green with,
/// never built again. preflight's release run offers its toolchain so.
const offered = "release-";

/// The files the runs that prove a release (`runs`, its tag's `Proved-by:` pages) offer it,
/// each `release-<file>` artifact GitHub still keeps of one (`github.runArtifacts`), as `<file>`: the one GitHub serves as a
/// zip of that file alone. A name two runs offer is taken from the first; one a run not of the
/// repository's own code offers is refused. A `site.json` of another version than the release's,
/// `version`, is left off (`siteOfAnother`): the runs ran on the head the release is cut from,
/// which names the version before where bay cut this one, and the tag is out by now.
fn provedFiles(c: Context, api: github.Api, repository: []const u8, runs: []const []const u8, version: std.SemanticVersion, problem: *github.Problem) !struct { files: []const github.Asset, left: ?LeftSite } {
    const runs_at = try c.a.print("https://github.com/{s}/actions/runs/", .{repository});
    var files: std.ArrayList(github.Asset) = .empty;
    var left: ?LeftSite = null;
    for (runs) |page| {
        const id = (if (std.mem.startsWith(u8, page, runs_at)) std.fmt.parseInt(u64, page[runs_at.len..], 10) catch null else null) orelse
            try say.fail(c.io, "its Proved-by names {s}, no run of {s}", .{ page, repository });
        const artifacts = github.runArtifacts(api, repository, id, problem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.GitHub => try say.fail(c.io, "the files run {s} offers its release could not be read: {s}", .{ page, problem.what }),
        };
        for (artifacts) |artifact| {
            if (!std.mem.startsWith(u8, artifact.name, offered)) continue;
            const name = artifact.name[offered.len..];
            if (name.len == 0) continue;
            const taken = for (files.items) |file| {
                if (std.mem.eql(u8, file.name, name)) break true;
            } else false;
            if (taken) continue;
            if (!artifact.ownRun(null)) try say.fail(c.io, "{s} of run {s} was not made by {s}'s own code, so it is no file of its release", .{ artifact.name, page, repository });
            const zip = github.artifactZip(api, repository, artifact.id, 1 << 30, problem) catch |err| switch (err) {
                error.GitHub => try say.fail(c.io, "{s} of run {s} could not be downloaded: {s}", .{ artifact.name, page, problem.what }),
                else => |e| return e,
            };
            const bytes = archives.soleFile(c.a, zip, name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Malformed, error.NotSoleFile => try say.fail(c.io, "{s} of run {s} is not a zip of {s} alone, as a run uploads one file ({t})", .{ artifact.name, page, name, err }),
            };
            if (std.mem.eql(u8, name, site_name)) if (try siteOfAnother(c.a, bytes, version)) |other| {
                left = .{ .version = other, .page = page };
                continue;
            };
            try files.append(c.a, .{ .name = name, .bytes = bytes });
        }
    }
    // Another of its runs may have offered the release's own.
    for (files.items) |file| if (std.mem.eql(u8, file.name, site_name)) {
        left = null;
    };
    return .{ .files = files.items, .left = left };
}

/// A `site.json` left off a GitHub Release: the version it is of, and the run that offers it.
const LeftSite = struct { version: []const u8, page: []const u8 };

/// How a release comes to carry its own `site.json`.
const site_advice = "For a release with one, raise the version in build.zig.zon and CHANGELOG.md yourself, land that, and release once its runs are green";

/// The file that says what a release is, as preflight's runs offer it (its docs/release-data.md).
const site_name = "site.json";

/// The version the `site.json` `text` is of, where that is not `version`; null where it is, and
/// for a file of that name that gives none, which is not preflight's and is attached as it is.
fn siteOfAnother(a: std.mem.Allocator, text: []const u8, version: std.SemanticVersion) error{OutOfMemory}!?[]const u8 {
    const Site = struct { version: ?[]const u8 = null };
    const site = strand.json.parseLeaky(Site, a, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const named = site.version orelse return null;
    return if (std.mem.eql(u8, named, try a.print("{f}", .{version}))) null else named;
}

test "a site.json is of another version where it names one that is not the release's, and a file that names none is of no other" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const version: std.SemanticVersion = .{ .major = 1, .minor = 1, .patch = 0 };
    try std.testing.expectEqualStrings("1.0.0", (try siteOfAnother(a, "{\"schema_version\":1,\"name\":\"h\",\"version\":\"1.0.0\",\"modules\":[]}", version)).?);
    try std.testing.expectEqualStrings("1.1.0-rc.1", (try siteOfAnother(a, "{\"version\":\"1.1.0-rc.1\"}", version)).?);
    for ([_][]const u8{ "{\"schema_version\":1,\"version\":\"1.1.0\"}", "{\"title\":\"a site of its own\"}", "{\"version\":3}", "no JSON" }) |text| try std.testing.expectEqual(null, try siteOfAnother(a, text, version));
}

/// What a release ships beside its notes: each program the build's `dist` step installs into
/// `dist` under its prefix, built from the release commit into a directory of its own, and
/// their SHA256SUMS. Nothing where the build has no `dist` step.
fn programs(c: Context, tag: []const u8) ![]const github.Asset {
    if (!hasStep(try bayOut(c, &.{ "build", "-l" }), "dist")) return &.{};
    const prefix = try std.Io.Dir.path.join(c.a, &.{ c.package, ".zig-cache", "bay", "release", tag });
    try bayIn(c, &.{ "build", "dist", "--prefix", prefix });
    const built = try std.Io.Dir.path.join(c.a, &.{ prefix, "dist" });
    var dir = Io.Dir.cwd().openDir(c.io, built, .{ .iterate = true }) catch |err|
        try say.fail(c.io, "the dist step made no {s}: {t}", .{ built, err });
    defer dir.close(c.io);
    var assets: std.ArrayList(github.Asset) = .empty;
    var it = dir.iterate();
    while (try it.next(c.io)) |entry| {
        if (entry.kind != .file) continue;
        const name = try c.a.dupe(u8, entry.name);
        try assets.append(c.a, .{ .name = name, .bytes = (try intake.readFile(c.io, dir, name, c.a, .fromRaw(512 << 20))).readForParse() });
    }
    if (assets.items.len == 0) try say.fail(c.io, "the dist step put nothing in {s}", .{built});
    try assets.append(c.a, .{ .name = github.sums_name, .bytes = try github.sums(c.a, assets.items) });
    return assets.items;
}

/// Whether `zig build -l`'s listing names `step`: each step a line of its own, its name first.
fn hasStep(listing: []const u8, step: []const u8) bool {
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        if (std.mem.eql(u8, words.next() orelse continue, step)) return true;
    }
    return false;
}

test "a build's listing names a step by the first word of its line, never inside another's" {
    const listing = "  install (default)            Copy build artifacts to prefix path\n  dist                         Build the release programs\n  check                        Compile the dist programs\n";
    try std.testing.expect(hasStep(listing, "dist"));
    try std.testing.expect(hasStep(listing, "install"));
    try std.testing.expect(!hasStep(listing, "programs"));
    try std.testing.expect(!hasStep("  check   Compile the dist programs\n", "dist"));
}

/// One list of a manifest's pins, as a release checks them.
const Held = struct {
    list: []const manifest.Dependency,
    /// Whether a train moves its pins of the members before this one onto their releases: every
    /// list's but the tools', which it builds from and leaves at what they name.
    moves: bool = true,

    fn of(parsed: manifest.Manifest) [4]Held {
        return .{
            .{ .list = parsed.normal },
            .{ .list = parsed.dev },
            .{ .list = parsed.tools, .moves = false },
            .{ .list = parsed.overrides },
        };
    }

    /// Whether the pin of `name` is the one the release keeps, no member of `before` being it.
    fn keeps(held: Held, before: []const Released, name: []const u8) bool {
        return !held.moves or releasedAs(before, name) == null;
    }
};

test "a train leaves a tool's pin where it is and moves every other list's" {
    const one: []const manifest.Dependency = &.{.{ .name = "gate", .source = .{ .path = "../gate" } }};
    const before: []const Released = &.{.{ .name = "gate", .directory = "gate", .version = .{ .major = 0, .minor = 1, .patch = 0 } }};
    const lists = Held.of(.{ .name = "b", .minimum_zig_version = null, .normal = one, .dev = one, .tools = one, .overrides = one });
    for (lists, [_]bool{ false, false, true, false }) |held, keeps| {
        try std.testing.expectEqual(1, held.list.len);
        try std.testing.expectEqual(keeps, held.keeps(before, "gate"));
        try std.testing.expect(held.keeps(before, "other"));
    }
}

/// Every pin of the manifest that names a version tag beside its commit is at that tag
/// (`advertised.untrueTag`), a development pin and a tool's as well: the commit alone claims no
/// release, and is what a pin of an unreleased head names between releases, which a release takes
/// of no package (`pinsAreReleases`). `before` names the members a train pins at their releases
/// before this one, whose pins it moves (`Held.keeps`).
fn tagsAreTrue(c: Context, parsed: manifest.Manifest, before: []const Released) !void {
    var wrong: std.ArrayList([]const u8) = .empty;
    for (Held.of(parsed)) |held| for (held.list) |dependency| if (held.keeps(before, dependency.name)) switch (dependency.source) {
        .path => {},
        .remote => |at| if (try advertised.untrueTag(c.io, c.a, c.environ, dependency.name, at.url, at.hash)) |untrue| try wrong.append(c.a, untrue),
    };
    if (wrong.items.len != 0) try say.fail(c.io, "{s}: a tag beside a commit says the commit is that release; pin the release (bay update)", .{try listed(c.a, wrong.items)});
}

/// Every remote pin of the manifest is fixed as a release must be (`pinRule`): a Zig package at
/// a version tag on its repository, an archive that is no package at its exact commit, alone or
/// beside a tag of its repository at it. A
/// release pinned on a branch or any ref that moves builds from code nothing fixes, and its
/// consumers would take it. A development pin and a tool's are held to it as a runtime pin is.
/// `before` names the members a train pins at their releases before this one: a train's plan reads
/// the manifest before they move, and the run checks them once moved.
fn pinsAreReleases(c: Context, parsed: manifest.Manifest, before: []const Released) !void {
    try tagsAreTrue(c, parsed, before);
    var wrong: std.ArrayList([]const u8) = .empty;
    for (Held.of(parsed)) |held| for (held.list) |dependency| if (held.keeps(before, dependency.name)) switch (dependency.source) {
        .path => {},
        .remote => |at| switch (try pinRule(c.a, dependency.name, at.url, at.hash)) {
            // `tagsAreTrue` read the tag from its repository.
            .fixed, .git_tag => {},
            .refused => |reason| try wrong.append(c.a, reason),
            .git_ref => if (try advertised.untrueRef(c.io, c.a, c.environ, dependency.name, at.url)) |untrue| try wrong.append(c.a, untrue),
            .archive_tag => |archive| if (!isRelease(try advertised.tags(c.io, c.a, c.environ, try c.a.print("git+{s}", .{archive.repository})), archive.revision))
                try wrong.append(c.a, try c.a.print("{s} ({s}, an archive of {s}, no version tag of its repository)", .{ dependency.name, if (archive.package) "a Zig package" else "no Zig package", archive.revision })),
        },
    };
    if (wrong.items.len != 0) try say.fail(c.io, "{s} pinned at no release: a release builds from what is fixed, a Zig package at a version tag and an archive that is no package at its exact commit, alone or with a tag of its repository at it, never a branch or a ref that moves; pin each so (bay update) and release again", .{try listed(c.a, wrong.items)});
    try pinsHoldTheirHashes(c, parsed, before);
    try oneHashEach(c, parsed, before);
}

/// The graph Zig fetches from the manifest holds each package (its name and fingerprint) at a
/// version under one hash. Zig refuses a graph with two ("contradictory hash for package with
/// fingerprint ... and version ...", Zig master since 0.18.0-dev), and so would every build of
/// the release with Zig alone: bay's forks join them only in bay's own builds. Walked as Zig
/// fetches it, with no fork: the manifest's pins and development pins, then each pinned
/// package's own pins as its manifest at that hash has them, never its development ones; no tool
/// is in it, whose packages no build but bay's takes, each a project of its own there. In a
/// train's plan, a pin that this member or a member in `before` makes of a member in `before`
/// is that member's release, read in its tree, as the train re-pins it before the run reads
/// it; a pin any other package makes stays what it is, as no train moves it.
fn oneHashEach(c: Context, parsed: manifest.Manifest, before: []const Released) !void {
    const package = try std.Io.Dir.path.resolveAlloc(c.a, &.{c.package});
    const zig = try toolchain.forPackage(c.io, c.a, c.environ, package);
    const packages = try store.Store.init(c.io, c.a, c.environ, zig, package, try nuget_signature.chosen(c.a, parsed, package));
    const Hashes = struct { hashes: std.ArrayList([]const u8) = .empty, by: std.ArrayList([]const u8) = .empty };
    var versions: std.array_hash_map.String(Hashes) = .empty;
    var followed: std.array_hash_map.String(void) = .empty;
    const Next = struct { pin: select.Pin, by: []const u8, by_member: bool };
    var queue: std.ArrayList(Next) = .empty;
    const root = try store.revisionOf(c.io, c.a, package, .{ .directory = package }, parsed, true);
    for (root.pins) |pin| try queue.append(c.a, .{ .pin = pin, .by = parsed.name, .by_member = true });
    var next: usize = 0;
    while (next < queue.items.len) : (next += 1) {
        const at = queue.items[next];
        // The release the train pins it at: a member's pin of it, or a pin of that very tag.
        const release: ?Released = if (releasedAs(before, at.pin.key)) |r| switch (at.pin.place) {
            .directory => null,
            .remote => |remote| if (at.by_member) r else if (git_source.releasePin(remote.url)) |tagged| (if (tagged.version.order(r.version) == .eq) r else null) else null,
        } else null;
        const revision = if (release) |r| try store.developedAt(c.io, c.a, r.directory) else switch (at.pin.place) {
            .remote => |remote| if (store.unnamed(remote.hash)) continue else try packages.load(at.pin.place),
            .directory => try packages.load(at.pin.place),
        };
        if (at.pin.place == .remote) {
            const version = if (release) |r| r.version else revision.version;
            const hash = if (release) |r| try c.a.print("its release {f} in the train", .{r.version}) else at.pin.place.remote.hash;
            const entry = try versions.getOrPut(c.a, try c.a.print("{s} {f} (fingerprint 0x{x})", .{ revision.identity.name, version, revision.identity.fingerprint }));
            if (!entry.found_existing) entry.value_ptr.* = .{};
            if (!among(entry.value_ptr.hashes.items, hash)) {
                try entry.value_ptr.hashes.append(c.a, hash);
                try entry.value_ptr.by.append(c.a, at.by);
            }
        }
        if ((try followed.getOrPut(c.a, if (release) |r| r.directory else at.pin.place.key())).found_existing) continue;
        for (revision.pins) |pin| if (!pin.dev) try queue.append(c.a, .{ .pin = pin, .by = revision.identity.name, .by_member = release != null });
    }
    var wrong: std.ArrayList([]const u8) = .empty;
    for (versions.keys(), versions.values()) |name, found| if (found.hashes.items.len > 1) {
        var each_hash: std.ArrayList([]const u8) = .empty;
        for (found.hashes.items, found.by.items) |hash, by| try each_hash.append(c.a, try c.a.print("{s} (pinned by {s})", .{ hash, by }));
        try wrong.append(c.a, try c.a.print("{s} under {s}", .{ name, try listed(c.a, each_hash.items) }));
    };
    if (wrong.items.len != 0) try say.fail(c.io, "{s}: the graph Zig fetches holds one package at one version under two hashes, which Zig refuses (\"contradictory hash\"), as would any build of the release with Zig alone; bay's forks join them only in bay's builds. Pin each at one release everywhere it is pinned (bay update), and release again", .{try listed(c.a, wrong.items)});
}

/// The context a member's turn runs in: every other member the train has not released (`done`
/// false) named for bay's children (`workspace.pinned_variable`), so they build at its pins and
/// not from their trees, as its release and its runs on GitHub build them; a member the train
/// moved is at its version commit, its tree, and is built from the tree. The variable is there
/// where it names none too: a tool of the member is built from its pin (`workspace.inTrain`).
/// Built from the workspace's tree instead, the tool would make the member's files as its next
/// release does, and the member's run on GitHub, which reads them with the pinned one, refuse them.
fn pinnedFor(c: Context, cars: []const each.Car, car: each.Car, done: []const bool) !Context {
    var list: std.ArrayList(u8) = .empty;
    for (cars, done) |other, released| {
        if (released or std.mem.eql(u8, other.directory, car.directory)) continue;
        if (list.items.len != 0) try list.append(c.a, std.Io.Dir.path.delimiter);
        try list.appendSlice(c.a, other.directory);
    }
    const environ = try c.a.create(std.process.Environ.Map);
    environ.* = try c.environ.clone(c.a);
    try environ.put(workspace.pinned_variable, list.items);
    return .{ .io = c.io, .a = c.a, .environ = environ, .package = car.directory };
}

/// A development pin on a member the train builds at its pin names a commit the member's
/// origin holds, on a branch or a tag, or its run on GitHub could not fetch what the build here
/// built. Read from the member's own clone: its tags and the branches it has from its origin.
fn pinsFetchable(c: Context, parsed: manifest.Manifest, cars: []const each.Car, done: []const bool) !void {
    var wrong: std.ArrayList([]const u8) = .empty;
    for (parsed.dev) |dependency| {
        const at = for (cars, done) |other, released| {
            if (!released and std.mem.eql(u8, other.name, dependency.name) and !std.mem.eql(u8, other.directory, c.package)) break other;
        } else continue;
        const url = switch (dependency.source) {
            .remote => |remote| remote.url,
            .path => continue,
        };
        const fragment = git_source.parts(url).fragment orelse continue;
        if (!git_source.isCommit(fragment)) continue;
        var there = c;
        there.package = at.directory;
        const known = (try git(there, &.{ "cat-file", "-e", try c.a.print("{s}^{{commit}}", .{fragment}) })).ok;
        const held = known and ((try must(there, &.{ "branch", "--remotes", "--contains", fragment })).len != 0 or (try must(there, &.{ "tag", "--contains", fragment })).len != 0);
        if (!held) try wrong.append(c.a, try c.a.print("{s} develops with {s} at {s}, which no branch or tag of {s}'s origin holds", .{ parsed.name, dependency.name, fragment[0..12], at.directory }));
    }
    if (wrong.items.len != 0) try say.fail(c.io, "{s}: its run on GitHub fetches what the pin names, and could not; push it, or pin a commit its origin holds", .{try listed(c.a, wrong.items)});
}

/// A member's release resolved as its run on GitHub resolves it (`resolve.selectAsReleased`):
/// its tidied manifest `parsed`, no workspace, and the batch members released before it at
/// their version commits (`commits`): each to be made on its checkout's head with its own tidied
/// pins, those on members before it moved onto theirs too, or made already at the head, a
/// release under way. The workspace builds those members from their trees, which hides a pin
/// elsewhere on a commit of one that its release will not contain: a member developed with a tool
/// whose release pins a batch member at a commit of an older line builds in the workspace, with
/// that member's tree, and is refused on GitHub, where the line's commit and the member's version
/// commit diverge.
fn resolvesAsReleased(c: Context, zig: []const u8, car: each.Car, parsed: manifest.Manifest, cars: []const each.Car, versions: []const ?std.SemanticVersion, commits: []const Commits, number: usize) !void {
    var unmade: std.ArrayList(select.Unmade) = .empty;
    for (cars[0 .. number - 1], versions[0 .. number - 1], commits[0 .. number - 1]) |earlier, released, version_commit| {
        const v = released orelse continue;
        var there = c;
        there.package = earlier.directory;
        const head = try must(there, &.{ "rev-parse", "HEAD" });
        // A release under way made its version commit already: it is the head.
        const label = if (version_commit.made) head else try c.a.print("v{f}", .{v});
        const url = if (version_commit.made) earlier.directory else try c.a.print("{s}'s version commit, to be made on {s}", .{ earlier.directory, head[0..@min(12, head.len)] });
        var revision = try store.revisionOf(c.io, c.a, earlier.directory, .{ .remote = .{ .url = url, .hash = try c.a.print("bay-unmade-{s}-{f}", .{ earlier.name, v }) } }, version_commit.after, false);
        revision.version = v;
        revision.commit = .{ .repository = earlier.directory, .id = label };
        revision.release = true;
        revision.pins = try resolve.onto(c.a, revision.pins, unmade.items);
        try unmade.append(c.a, .{ .revision = revision, .head = .{ .repository = earlier.directory, .id = head } });
    }
    resolve.selectAsReleased(.{ .io = c.io, .a = c.a, .environ = c.environ, .zig = zig, .package = car.directory, .root = car.directory, .parsed = parsed }, unmade.items) catch |err| switch (err) {
        error.Reported => try say.fail(c.io, "{s}: its run on GitHub resolves it with its own pins, no workspace, and the batch members before it at their version commits, and would refuse it as said above, so the train would stop at it", .{car.name}),
        else => return err,
    };
}

/// A member's version commit as a train's plan reads it: the manifest the train tidies, which
/// the commit holds, and whether it is made already, at HEAD (a release under way).
const Commits = struct { after: manifest.Manifest, made: bool };

/// A member a train pins at a release before this one: its name, its directory, and the
/// version of the release, made by the train or there already.
const Released = struct { name: []const u8, directory: []const u8, version: std.SemanticVersion };

fn releasedAs(before: []const Released, name: []const u8) ?Released {
    for (before) |member| if (std.mem.eql(u8, member.name, name)) return member;
    return null;
}

fn among(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// What a release asks of one remote pin. A Zig package (its archive holds a `build.zig.zon`,
/// which Zig's hash records: an archive with none hashes as `N-V-…`) has versions, and is pinned
/// at a version tag, read from its repository (`tagsAreTrue` for a `git_tag`, the caller for an
/// `archive_tag`). An archive
/// that is no package (a grammar, a body of queries) has no version to tag, and its exact
/// commit with its hash fixes it as a tag would (`fixed`). A ref beside that commit says it is
/// that tag's, whatever the upstream calls its tags: a version's or a tag's whole ref is read
/// from its repository as a package's is (`git_tag`), any other name by the caller (`git_ref`),
/// as nothing in it says whether it is a tag's or a branch's. A branch, or any ref that moves, is
/// refused for both, the reason saying which case it is. `pinsHoldTheirHashes` then proves the
/// hash, and so the case, is what the URL holds.
const PinRule = union(enum) {
    fixed,
    git_tag,
    git_ref,
    archive_tag: struct { repository: []const u8, revision: []const u8, package: bool },
    refused: []const u8,
};

fn pinRule(a: std.mem.Allocator, name: []const u8, url: []const u8, hash: []const u8) !PinRule {
    // A prebuilt's pin holds its archive's SHA-256 and size: no other bytes are taken for it.
    if (prebuilt.handles(url)) return .fixed;
    const package = !std.mem.startsWith(u8, hash, "N-V-");
    if (std.mem.startsWith(u8, url, "git+")) {
        const p = git_source.parts(url);
        const at = p.ref orelse p.fragment orelse "its default branch";
        if (package) {
            if (git_source.releasePin(url) != null and git_source.taggedPin(url) != null) return .git_tag;
            return .{ .refused = try a.print("{s} (a Zig package at {s}: a package is released at a version tag)", .{ name, at }) };
        }
        if (git_source.taggedPin(url) != null) return .git_tag;
        if (git_source.commitOf(url) != null) return if (p.ref == null) .fixed else .git_ref;
        return .{ .refused = try a.print("{s} (no Zig package, at {s}, which moves: pin its exact commit, which its hash fixes as a tag would)", .{ name, at }) };
    }
    // A forge's archive of one revision is that revision of its repository. A known forge's URL
    // bay cannot read as one is refused; any other URL names no repository bay can read, and its
    // hash fixes the bytes its host published.
    switch (try forgeOf(a, url)) {
        .elsewhere, .published => return .fixed,
        .unread => |host| return .{ .refused = try a.print("{s} (a URL on {s} that bay cannot read as an archive of one revision; pin a version tag: bay update)", .{ name, host }) },
        .archive => |archive| {
            if (!package and git_source.isCommit(archive.revision)) return .fixed;
            if (isVersionName(archive.revision) or git_source.isCommit(archive.revision))
                return .{ .archive_tag = .{ .repository = archive.repository, .revision = archive.revision, .package = package } };
            return .{ .refused = if (package)
                try a.print("{s} (a Zig package, an archive of {s}, a ref that moves: a package is released at a version tag)", .{ name, archive.revision })
            else
                try a.print("{s} (no Zig package, an archive of {s}, a ref that moves: pin its exact commit, which its hash fixes as a tag would)", .{ name, archive.revision }) };
        },
    }
}

/// Whether `revision` names a version tag by its form (`v1.2.3`, `1.2.3`, `refs/tags/v1.2.3`):
/// the tag itself is read from the repository.
fn isVersionName(revision: []const u8) bool {
    const name = if (std.mem.startsWith(u8, revision, "refs/tags/")) revision["refs/tags/".len..] else revision;
    _ = std.SemanticVersion.parse(if (std.mem.startsWith(u8, name, "v")) name[1..] else name) catch return false;
    return true;
}

test "a Zig package is released at a version tag, an archive that is no package at its exact commit, and neither at a ref that moves" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const commit = "910fdf6f49e9dee7e7257c7d11a76b040fdfb9de";
    const package = "aegis-0.2.4-rsxouoquDQApwYDuGdd2YyEeTeNp6CnJoOZKdVCfc3jt";
    const plain = "N-V-__8AAAQzGwBRCPcFD0BBMJFUJrNVB3b7gywG4pZsbsgl";
    // A Zig package: its version tag is read from its repository; a branch or a bare commit is refused, named a package.
    try std.testing.expectEqual(.git_tag, std.meta.activeTag(try pinRule(a, "aegis", "git+https://github.com/o/aegis?ref=v0.3.0#" ++ commit, package)));
    try std.testing.expectEqual(.archive_tag, std.meta.activeTag(try pinRule(a, "aegis", "https://github.com/o/aegis/archive/v0.3.0.tar.gz", package)));
    for ([_][]const u8{
        "git+https://github.com/o/aegis?ref=main#" ++ commit,
        "git+https://github.com/o/aegis#" ++ commit,
        "git+https://github.com/o/aegis?ref=v0.3.0#" ++ commit[0..12],
        "git+https://github.com/o/aegis?ref=v0.3#" ++ commit,
        "git+https://github.com/o/aegis?ref=refs/tags/v0.3#" ++ commit,
        "https://github.com/o/aegis/archive/main.tar.gz",
    }) |url| {
        const rule = try pinRule(a, "aegis", url, package);
        try std.testing.expect(std.mem.find(u8, rule.refused, "(a Zig package") != null);
    }
    // A prebuilt: fixed by its archive's digest, on a forge as anywhere.
    for ([_][]const u8{ "bay+https://github.com/o/r/releases/download/v1/x.zip", "bay+https://example.org/x.pkg.tar.zst" }) |url|
        try std.testing.expectEqual(.fixed, std.meta.activeTag(try pinRule(a, "layers", url, plain)));
    // No package (no build.zig.zon): fixed by its exact commit, as an archive or a git pin.
    try std.testing.expectEqual(.fixed, std.meta.activeTag(try pinRule(a, "grammar_c", "https://github.com/o/tree-sitter-c/archive/" ++ commit ++ ".tar.gz", plain)));
    try std.testing.expectEqual(.fixed, std.meta.activeTag(try pinRule(a, "grammar_c", "git+https://github.com/o/tree-sitter-c#" ++ commit, plain)));
    // A ref beside that commit is read from its repository: only there is a name a tag's or a branch's.
    for ([_][]const u8{ "v1.2.3", "refs/tags/v1.15" }) |ref|
        try std.testing.expectEqual(.git_tag, std.meta.activeTag(try pinRule(a, "grammar_c", try a.print("git+https://github.com/o/tree-sitter-c?ref={s}#{s}", .{ ref, commit }), plain)));
    for ([_][]const u8{ "v1.15", "master" }) |ref|
        try std.testing.expectEqual(.git_ref, std.meta.activeTag(try pinRule(a, "grammar_c", try a.print("git+https://github.com/o/tree-sitter-c?ref={s}#{s}", .{ ref, commit }), plain)));
    // No package at a ref that moves: refused, named no package.
    for ([_][]const u8{
        "https://github.com/o/tree-sitter-c/archive/master.tar.gz",
        "https://github.com/o/tree-sitter-c/archive/refs/heads/master.tar.gz",
        "git+https://github.com/o/tree-sitter-c?ref=v1.15#" ++ commit[0..12],
        "git+https://github.com/o/tree-sitter-c#master",
    }) |url| {
        const rule = try pinRule(a, "grammar_c", url, plain);
        try std.testing.expect(std.mem.find(u8, rule.refused, "(no Zig package") != null);
    }
    // A file a GitHub release publishes, as curl.se publishes its: fixed by its hash, which a
    // replaced file fails.
    try std.testing.expectEqual(.fixed, std.meta.activeTag(try pinRule(a, "held_git_nghttp2", "https://github.com/nghttp2/nghttp2/releases/download/v1.71.0/nghttp2-1.71.0.tar.gz", plain)));
}

/// Every remote pin's `.hash` is what its URL holds, fetched now as Zig records it. Zig takes
/// a package its cache holds by the hash alone, without the URL: a hash of other content
/// builds here, and fails or builds other code for anyone who fetches the release.
fn pinsHoldTheirHashes(c: Context, parsed: manifest.Manifest, before: []const Released) !void {
    const zig = try toolchain.forPackage(c.io, c.a, c.environ, c.package);
    // In the package's cache, which each fetch clears for itself.
    const scratch = try std.Io.Dir.path.join(c.a, &.{ c.package, ".zig-cache", "bay", "release-fetch" });
    var wrong: std.ArrayList([]const u8) = .empty;
    for (Held.of(parsed)) |held| for (held.list) |dependency| if (held.keeps(before, dependency.name)) switch (dependency.source) {
        .path => {},
        .remote => |at| {
            // Zig fetches no prebuilt: bay reads its archive, and holds it to the whole pin.
            if (dependency.prebuilt) |fields| {
                const context: prebuilt.Context = .{ .io = c.io, .a = c.a, .environ = c.environ, .zig = zig, .cloak = try nuget_signature.chosen(c.a, parsed, c.package) };
                prebuilt.prove(context, at.url, at.hash, try store.placedPrebuilt(c.a, c.package, fields)) catch |err| switch (err) {
                    error.Reported => try wrong.append(c.a, try c.a.print("{s} (its URL gives not the archive and tree its pin names, as said above)", .{dependency.name})),
                    else => |e| return e,
                };
                continue;
            }
            const fetched = try fetch.fetch(c.io, c.a, c.environ, zig, scratch, at.url, dependency.name) orelse {
                try wrong.append(c.a, try c.a.print("{s} (its URL could not be fetched, so nothing shows its .hash is what the URL holds)", .{dependency.name}));
                continue;
            };
            const hash = fetched.source.remote.hash;
            if (!std.mem.eql(u8, hash, at.hash)) try wrong.append(c.a, try c.a.print("{s} (its .hash is {s}; what its URL holds is {s})", .{ dependency.name, at.hash, hash }));
        },
    };
    if (wrong.items.len != 0) try say.fail(c.io, "{s} pinned by a hash its URL does not hold: pin each again (bay update) and release again", .{try listed(c.a, wrong.items)});
}

/// Whether `revision` is a release of the repository whose tags are `tags`: a version tag by
/// its name (`v1.2.3`, `refs/tags/v1.2.3`), or a commit a version tag names.
fn isRelease(tags: []const advertised.Tag, revision: []const u8) bool {
    const name = if (std.mem.startsWith(u8, revision, "refs/tags/")) revision["refs/tags/".len..] else revision;
    for (tags) |tag| {
        // A tag that names no version is no release.
        if (advertised.versionOf(tag) == null) continue;
        if (std.mem.eql(u8, tag.name, name)) return true;
        if (git_source.isCommit(revision) and std.mem.eql(u8, tag.commit, revision)) return true;
    }
    return false;
}

/// What a pin's URL is as a forge's: an archive of one revision of a repository (`archive`), a
/// URL on a known forge that bay cannot read as one (`unread`, naming the host: refused, for a
/// release must show its pin is one), or a URL of no known forge (`elsewhere`: its hash fixes
/// the bytes its host published).
const Forge = union(enum) {
    archive: struct { repository: []const u8, revision: []const u8 },
    unread: []const u8,
    elsewhere,
    /// A file a forge's release publishes (GitHub's `/owner/repo/releases/download/<tag>/<file>`):
    /// as `elsewhere`, its hash fixes the bytes; a file replaced since fails the fetch.
    published,
};

/// The forges whose URLs bay reads. On any of them, a URL that is no archive form bay knows
/// is refused, never passed on its hash.
const known_forges = [_][]const u8{ "github.com", "api.github.com", "codeload.github.com", "gitlab.com", "bitbucket.org", "codeberg.org" };

/// The forms read, the repository as `https://host/owner/repo`:
/// - `/owner/repo/archive/<revision>.<ext>` (GitHub, Codeberg and any Forgejo or Gitea; the
///   revision may be `refs/tags/<tag>`);
/// - GitHub's `/owner/repo/{tarball,zipball}/<revision>`, `api.github.com/repos/owner/repo/
///   {tarball,zipball}/<revision>` and `codeload.github.com/owner/repo/<format>/<revision>`;
/// - GitLab's `/group/.../repo/-/archive/<revision>/<file>`, subgroups included;
/// - Bitbucket's `/owner/repo/get/<revision>.<ext>`.
/// A host is compared without its case. On a known forge, a URL with an empty path segment, a
/// query or a fragment, or not https, is unread.
fn forgeOf(a: std.mem.Allocator, url: []const u8) !Forge {
    const separator = std.mem.find(u8, url, "://") orelse return .elsewhere;
    const host_start = separator + "://".len;
    const host_end = std.mem.findAnyPos(u8, url, host_start, "/?#") orelse url.len;
    const host = try std.ascii.allocLowerString(a, url[host_start..host_end]);
    const known = for (known_forges) |forge| {
        if (std.mem.eql(u8, host, forge)) break true;
    } else false;
    if (releaseFile(host, url[0..separator], url[host_end..])) return .published;
    const archive_at = try archiveAt(a, host, url[0..separator], url[host_end..]);
    if (archive_at) |archive| return .{ .archive = .{ .repository = archive.repository, .revision = archive.revision } };
    return if (known) .{ .unread = host } else .elsewhere;
}

/// Whether the URL is a file a GitHub release publishes: `https://github.com/<owner>/<repo>/releases/download/<tag>/<file>`,
/// no segment empty, no query or fragment.
fn releaseFile(host: []const u8, scheme: []const u8, rest: []const u8) bool {
    if (!std.mem.eql(u8, host, "github.com") or !std.mem.eql(u8, scheme, "https") or std.mem.findAny(u8, rest, "?#") != null) return false;
    if (rest.len < 2 or rest[0] != '/') return false;
    var segments: [6][]const u8 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, rest[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or count == segments.len) return false;
        segments[count] = part;
        count += 1;
    }
    return count == 6 and std.mem.eql(u8, segments[2], "releases") and std.mem.eql(u8, segments[3], "download");
}

const Archive = struct { repository: []const u8, revision: []const u8 };

fn archiveAt(a: std.mem.Allocator, host: []const u8, scheme: []const u8, rest: []const u8) !?Archive {
    if (!std.mem.eql(u8, scheme, "https") or rest.len < 2 or rest[0] != '/' or std.mem.findAny(u8, rest, "?#") != null) return null;
    const path = rest[1..];
    var segments: [64][]const u8 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or count == segments.len) return null;
        segments[count] = part;
        count += 1;
    }
    const s = segments[0..count];
    // The path from segment `from` to segment `to`, inclusive, as the URL writes it.
    const span = struct {
        fn of(text: []const u8, all: []const []const u8, from: usize, to: usize) []const u8 {
            const start = @intFromPtr(all[from].ptr) - @intFromPtr(text.ptr);
            return text[start .. @intFromPtr(all[to].ptr) - @intFromPtr(text.ptr) + all[to].len];
        }
    }.of;
    const on_github = std.mem.eql(u8, host, "github.com");
    if (std.mem.eql(u8, host, "codeload.github.com")) {
        if (s.len < 4) return null;
        for ([_][]const u8{ "tar.gz", "zip", "legacy.tar.gz", "legacy.zip" }) |format| {
            if (std.mem.eql(u8, s[2], format)) return .{ .repository = try a.print("https://github.com/{s}", .{span(path, s, 0, 1)}), .revision = span(path, s, 3, s.len - 1) };
        }
        return null;
    }
    if (std.mem.eql(u8, host, "api.github.com")) {
        if (s.len < 5 or !std.mem.eql(u8, s[0], "repos")) return null;
        if (!std.mem.eql(u8, s[3], "tarball") and !std.mem.eql(u8, s[3], "zipball")) return null;
        return .{ .repository = try a.print("https://github.com/{s}", .{span(path, s, 1, 2)}), .revision = span(path, s, 4, s.len - 1) };
    }
    if (on_github and s.len >= 4 and (std.mem.eql(u8, s[2], "tarball") or std.mem.eql(u8, s[2], "zipball"))) {
        return .{ .repository = try a.print("https://{s}/{s}", .{ host, span(path, s, 0, 1) }), .revision = span(path, s, 3, s.len - 1) };
    }
    if (std.mem.eql(u8, host, "bitbucket.org")) {
        if (s.len != 4 or !std.mem.eql(u8, s[2], "get")) return null;
        const revision = withoutArchiveSuffix(s[3]) orelse return null;
        return .{ .repository = try a.print("https://{s}/{s}", .{ host, span(path, s, 0, 1) }), .revision = revision };
    }
    // GitLab's form, its project path any depth of groups: `/-/archive/<revision>/<file>`.
    for (s, 0..) |segment, i| if (std.mem.eql(u8, segment, "-")) {
        if (i < 2 or s.len < i + 4 or !std.mem.eql(u8, s[i + 1], "archive")) return null;
        return .{ .repository = try a.print("https://{s}/{s}", .{ host, span(path, s, 0, i - 1) }), .revision = span(path, s, i + 2, s.len - 2) };
    };
    if (s.len >= 4 and std.mem.eql(u8, s[2], "archive")) {
        const revision = withoutArchiveSuffix(span(path, s, 3, s.len - 1)) orelse return null;
        return .{ .repository = try a.print("https://{s}/{s}", .{ host, span(path, s, 0, 1) }), .revision = revision };
    }
    return null;
}

/// `name` without the archive format it ends in, or null when it ends in none or is nothing more.
fn withoutArchiveSuffix(name: []const u8) ?[]const u8 {
    for ([_][]const u8{ ".tar.gz", ".tgz", ".tar.xz", ".tar.bz2", ".tar.zst", ".tar", ".zip" }) |suffix| {
        if (std.mem.endsWith(u8, name, suffix) and name.len > suffix.len) return name[0 .. name.len - suffix.len];
    }
    return null;
}

test "a forge's archive names its repository and revision; a known forge's URL bay cannot read is unread; any other URL is elsewhere" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const commit = "5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "https://github.com/o/r/archive/" ++ commit ++ ".tar.gz", "https://github.com/o/r", commit },
        .{ "https://github.com/o/r/archive/refs/tags/v1.2.0.tar.gz", "https://github.com/o/r", "refs/tags/v1.2.0" },
        .{ "https://github.com/o/r/archive/v1.2.0.zip", "https://github.com/o/r", "v1.2.0" },
        .{ "https://GITHUB.COM/o/r/archive/v1.2.0.zip", "https://github.com/o/r", "v1.2.0" },
        .{ "https://github.com/o/r/tarball/" ++ commit, "https://github.com/o/r", commit },
        .{ "https://github.com/o/r/zipball/refs/tags/v1.2.0", "https://github.com/o/r", "refs/tags/v1.2.0" },
        .{ "https://api.github.com/repos/o/r/tarball/v1.2.0", "https://github.com/o/r", "v1.2.0" },
        .{ "https://codeload.github.com/o/r/tar.gz/refs/tags/v1.2.0", "https://github.com/o/r", "refs/tags/v1.2.0" },
        .{ "https://codeload.github.com/o/r/legacy.tar.gz/" ++ commit, "https://github.com/o/r", commit },
        .{ "https://codeberg.org/o/r/archive/v1.2.0.tar.gz", "https://codeberg.org/o/r", "v1.2.0" },
        .{ "https://gitlab.com/o/r/-/archive/v1.2.0/r-v1.2.0.tar.gz", "https://gitlab.com/o/r", "v1.2.0" },
        .{ "https://gitlab.com/g/sub/r/-/archive/" ++ commit ++ "/r-" ++ commit ++ ".tar.gz", "https://gitlab.com/g/sub/r", commit },
        .{ "https://bitbucket.org/o/r/get/v1.2.0.tar.gz", "https://bitbucket.org/o/r", "v1.2.0" },
        .{ "https://git.example.org/o/r/archive/v1.2.0.tar.gz", "https://git.example.org/o/r", "v1.2.0" },
    }) |case| {
        const got = (try forgeOf(a, case[0])).archive;
        try std.testing.expectEqualStrings(case[1], got.repository);
        try std.testing.expectEqualStrings(case[2], got.revision);
    }
    // Each is no archive GitHub serves: the pin's hash alone would let it through.
    for ([_][]const u8{
        "https://github.com//o/r/archive/" ++ commit ++ ".tar.gz",
        "https://github.com/o/r.git?ref=main#" ++ commit,
        "https://github.com/o/r/archive/.tar.gz",
        "https://github.com/o/r/releases/download/v1.2.0/",
        "https://github.com/o/r/releases/download/v1.2.0/r.tar.gz?x=1",
        "http://github.com/o/r/archive/v1.2.0.tar.gz",
        "https://api.github.com/repos/o/r/tarball",
        "https://gitlab.com/o/-/archive/v1.2.0/r.tar.gz",
        "https://bitbucket.org/o/r/get/v1.2.0",
        "https://codeberg.org/o/r/archive/v1.2.0.tar.gz?x=1",
    }) |url| try std.testing.expect(try forgeOf(a, url) == .unread);
    for ([_][]const u8{
        "https://dl-cdn.alpinelinux.org/alpine/v3.24/releases/riscv64/alpine-minirootfs-3.24.2-riscv64.tar.gz",
        "https://example.org/lib-1.0.tar.gz",
    }) |url| try std.testing.expect(try forgeOf(a, url) == .elsewhere);
    // A file a GitHub release publishes: its hash fixes the bytes, as another host's.
    for ([_][]const u8{
        "https://github.com/o/r/releases/download/v1.2.0/r-1.2.0.tar.gz",
        "https://GitHub.com/o/r/releases/download/v1.2.0/r-1.2.0.tar.gz",
    }) |url| try std.testing.expect(try forgeOf(a, url) == .published);
}

test "a revision is a release at a version tag, by name or by the commit it names" {
    const at = "5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    const mid = "cfcf9dceb3ab6d5e5a198a0ac0784e2108251b9f";
    const tags = [_]advertised.Tag{ .{ .name = "v1.2.0", .commit = at }, .{ .name = "nightly", .commit = mid } };
    for ([_][]const u8{ "v1.2.0", "refs/tags/v1.2.0", at }) |revision| try std.testing.expect(isRelease(&tags, revision));
    for ([_][]const u8{ mid, "nightly", "main", "refs/heads/main", "v1.3.0" }) |revision| try std.testing.expect(!isRelease(&tags, revision));
}

/// Gates the commit at HEAD here and on every machine at once, each gate's output
/// also kept whole in a log of its own under `.zig-cache/bay/release`. Null when all
/// are green; else each red gate and where its log is, for the refusal to name.
fn gateEverywhere(c: Context, gate_machines: []const machines.Machine) !?[]const u8 {
    var terminal: machines.Terminal = .init(.{});
    const cache = try std.Io.Dir.path.join(c.a, &.{ c.package, ".zig-cache", "bay", "release" });
    try Io.Dir.cwd().createDirPath(c.io, cache);
    var request: machines.Request = .{ .bundle = "", .repository = "", .package = "." };
    if (gate_machines.len != 0) {
        const top = try must(c, &.{ "rev-parse", "--show-toplevel" });
        const prefix = (try git(c, &.{ "rev-parse", "--show-prefix" })).out;
        request = .{
            .bundle = try std.Io.Dir.path.join(c.a, &.{ cache, "release.bundle" }),
            .repository = std.Io.Dir.path.basename(top),
            .package = if (prefix.len == 0) "." else std.mem.trimEnd(u8, prefix, "/"),
        };
        _ = try must(c, &.{ "bundle", "create", "--quiet", request.bundle, "HEAD", "--tags" });
    }
    const gates = try c.a.alloc(Gate, gate_machines.len + 1);
    for (gates, 0..) |*one, index| {
        const name = if (index == 0) "here" else gate_machines[index - 1].name;
        const log = try std.Io.Dir.path.join(c.a, &.{ cache, try c.a.print("gate-{s}.log", .{name}) });
        one.* = .{ .where = if (index == 0) "here" else try c.a.print("on {s}", .{name}), .log = log, .output = .{
            .name = if (index == 0) null else name,
            .log = .init(try Io.Dir.cwd().createFile(c.io, log, .{})),
            .terminal = &terminal,
        } };
    }
    defer for (gates) |*one| one.output.log.deinit(c.io);
    var group: Io.Group = .init;
    group.async(c.io, gateHere, .{ c, &gates[0] });
    for (gate_machines, gates[1..]) |machine, *one| group.async(c.io, gateThere, .{ c, machine, request, one });
    try group.await(c.io);
    if (terminal.teardown().unwritten) |err| return err;
    var red: std.ArrayList([]const u8) = .empty;
    for (gates) |one| {
        if (one.failed) |err| try say.note(c.io, "gate {s}: could not run: {t}", .{ one.where, err });
        try say.note(c.io, "gate {s}: {s}", .{ one.where, if (one.green) "green" else "red" });
        if (!one.green) try red.append(c.a, try c.a.print("{s} (its output: {s})", .{ one.where, one.log }));
    }
    if (red.items.len == 0) return null;
    return try std.mem.join(c.a, "; ", red.items);
}

/// One gate: where it runs, its log and its output, and how it ended.
const Gate = struct { where: []const u8, log: []const u8, output: machines.Output, green: bool = false, failed: ?anyerror = null };

fn gateHere(c: Context, one: *Gate) void {
    one.green = machines.local(c.io, c.a, c.environ, c.package, &one.output) catch |err| {
        one.failed = err;
        return;
    };
}

fn gateThere(c: Context, machine: machines.Machine, request: machines.Request, one: *Gate) void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    one.green = machines.gate(c.io, arena.allocator(), c.environ, machine, request, &one.output) catch |err| {
        one.failed = err;
        return;
    };
}

/// A release's tag as the push makes it: an annotated tag, its message the version and, where
/// GitHub's runs proved it, a `Proved-by:` line for each (`annotate`).
const Tag = struct { name: []const u8, runs: ?[]const []const u8 };

/// The branch and, given one, the tag, onto the remote in one atomic push (the branch already
/// at the commit, where it landed before its proof), then read back; the tag is made here only
/// once the remote holds both.
fn push(c: Context, up: Upstream, commit: []const u8, tag: ?Tag) !void {
    const branch_spec = try c.a.print("{s}:{s}", .{ commit, up.merge });
    var object: []const u8 = commit;
    const pushed = if (tag) |t| pushed: {
        object = try annotate(c, t, commit);
        break :pushed try git(c, &.{ "push", "--quiet", "--atomic", up.remote, branch_spec, try c.a.print("{s}:refs/tags/{s}", .{ object, t.name }) });
    } else try git(c, &.{ "push", "--quiet", up.remote, branch_spec });
    if (!pushed.ok) try say.fail(c.io, "the push to {s} failed, and nothing moved there: {s}; bay release again pushes the checked commit", .{ up.remote, pushed.err });
    // The remote took the commit: this clone holds it as landed there, whatever comes after.
    _ = try must(c, &.{ "update-ref", up.tracking, commit });
    const tag_ref = if (tag) |t| try c.a.print("refs/tags/{s}", .{t.name}) else up.merge;
    const listing = try git(c, &.{ "ls-remote", up.remote, up.merge, tag_ref });
    if (!listing.ok) try say.fail(c.io, "{s} took the push of {s}, and could not be read back: {s}; bay release again takes it up from there", .{ up.remote, commit[0..12], listing.err });
    var branch_ok = false;
    var tag_ok = tag == null;
    var lines = std.mem.tokenizeScalar(u8, listing.out, '\n');
    while (lines.next()) |raw| {
        const line_text = std.mem.trimEnd(u8, raw, "\r");
        const tab = std.mem.findScalar(u8, line_text, '\t') orelse continue;
        const sha = line_text[0..tab];
        if (std.mem.eql(u8, line_text[tab + 1 ..], up.merge) and std.mem.eql(u8, sha, commit)) branch_ok = true;
        if (tag != null and std.mem.eql(u8, line_text[tab + 1 ..], tag_ref) and std.mem.eql(u8, sha, object)) tag_ok = true;
    }
    if (!branch_ok or !tag_ok) try say.fail(c.io, "{s} took the push, but reading it back shows {s}{s} elsewhere than {s}", .{ up.remote, if (branch_ok) "" else up.merge, if (tag_ok) "" else " and the tag", commit[0..12] });
    if (tag) |t| _ = try must(c, &.{ "update-ref", try c.a.print("refs/tags/{s}", .{t.name}), object });
    if (up.set) {
        _ = try must(c, &.{ "config", try c.a.print("branch.{s}.remote", .{up.branch}), up.remote });
        _ = try must(c, &.{ "config", try c.a.print("branch.{s}.merge", .{up.branch}), up.merge });
        try say.note(c.io, "{s} has {s} as its upstream now", .{ up.branch, up.onto });
    }
}

/// A member whose new commits release nothing (a train's development pins): checked as any
/// landing is (and gated, where no runs on GitHub prove the package's releases),
/// then the branch pushed with no tag. False for a dry run, which only says so.
fn pushUnreleased(c: Context, up: Upstream, head: []const u8, options: Options) !bool {
    if (options.dry_run) {
        try say.out(c.io, "nothing to release; the commits {s} has not would be checked here and pushed with no tag\n", .{up.onto});
        return false;
    }
    if (!try checkBuild(c)) try say.fail(c.io, "{s} does not build here (bay fetch, bay check): nothing was pushed", .{head[0..12]});
    if (try hostedOf(c, up) == null) if (try gateEverywhere(c, try machines.load(c.io, c.a, c.environ))) |red| try say.fail(c.io, "the gate is red {s}: nothing was pushed", .{red});
    try push(c, up, head, null);
    try say.note(c.io, "nothing to release; {s} is at {s}, pushed with no tag", .{ up.onto, head[0..12] });
    return true;
}

fn dryRun(c: Context, up: Upstream, plan: Plan, hosted: ?Hosted, gate_machines: []const machines.Machine, options: Options) !void {
    if (plan.cut) |cut| {
        try say.out(c.io, "{f} -> {f} ({t})\n\n## [{f}] - {s}\n\n", .{ cut.from, plan.version, cut.section.change(), plan.version, try today(c.a, c.io) });
        var out: Io.Writer.Allocating = .init(c.a);
        try cut.section.write(&out.writer);
        try say.out(c.io, "{s}\n", .{out.written()});
        try say.out(c.io, "commit Release {s} on {s}\n", .{ plan.tag, up.branch });
        releaseCopy(c, cut.manifest, cut.text, plan.version, null, .cut) catch |err| switch (err) {
            error.Reported => try say.fail(c.io, "the version commit, at {f}, does not build here, so it would not land: fix what it says above", .{plan.version}),
            else => return err,
        };
    } else try say.out(c.io, "{s} under way at HEAD\n", .{plan.tag});
    if (hosted) |h| try say.out(c.io, "prove it by every job of its release tier green on GitHub ({s}), in any run, on {s}'s head, which it must be cut from\n", .{ h.repository, up.onto });
    try say.out(c.io, "configure and build it here (bay fetch, bay check)", .{});
    if (hosted == null) {
        try say.out(c.io, "; gate it here", .{});
        for (gate_machines) |machine| try say.out(c.io, ", on {s}", .{machine.name});
    }
    if (options.no_push) {
        try say.out(c.io, "\nhold it here for a later bay release to land\n", .{});
        return;
    }
    try say.out(c.io, "\nland it on {s} ({s}){s}", .{ up.onto, up.url, if (up.set) ", which becomes the branch's upstream" else "" });
    try say.out(c.io, "\npush the tag {s} on it to {s}\n", .{ plan.tag, up.remote });
    if (github.slug(up.url)) |repository| {
        const unset = (try githubToken(c)).len == 0;
        const left: []const u8 = if (unset) " (GITHUB_TOKEN is not set and gh has no login: it would be left for a later run)" else "";
        try say.out(c.io, "publish its GitHub Release on {s}: the section as its notes, and the dist step's programs and their SHA256SUMS where the build has one, and each release-<file> its proving runs offer{s}\n", .{ repository, left });
        // Cut here, it is of a version no head its runs ran on names.
        if (hosted != null) if (plan.cut) |cut| try say.out(c.io, "a {s} among them is left off: it is of {f}, the version the head they run on names, not {f}. {s}\n", .{ site_name, cut.from, plan.version, site_advice });
    }
}

/// `bay --workspace release`: the workspace's members released together, as one batch, each
/// proved by its own gate and runs, whatever the others' are. A member off its remote's default
/// branch, with changes, or behind its remote is refused before anything moves; and the batch is
/// built once in the workspace at the commits it releases (the dry run's plan: each member's
/// release commit made in a copy, pinned as the train pins it, and built). Then:
/// 1. each member in order, after the members it ships and is developed with, is pinned at
///    the version commits of the batch members it depends on (`?ref=v<X>#<commit>`: the pin
///    their tags make, which Zig fetches by its commit before the tag exists), and its version
///    commit made, proved (its base's runs green, and it that base cut, the pins it moved onto
///    the batch's version commits moved from the heads those were cut from), checked here,
///    landed and tagged; or its development pins alone checked and pushed;
/// 2. the closing pass: a development pin left out of the order moved onto the release made
///    after it, checked and pushed with no tag.
/// A member that fails stops the members that depend on it; every other member goes on, as its
/// release stands alone.
///
/// With `no_push` nothing leaves the machine: each version commit is made and checked as above and
/// held (`Hold`), the next member pinned at it by the hash its own clone gives, and a member whose
/// development pins alone moved keeps that commit for the run that lands it. The next train
/// without it lands and tags them in that order, checking none again (`heldBatch`), and makes the
/// closing pass, whose pins name tags. A member changed meanwhile, on top of its version commit or
/// cut again, is checked again, and the members after it re-pinned onto it, on top of theirs.
pub fn train(c: Context, options: Options) !u8 {
    const directories = try workspace.all(c.io, c.a, c.package) orelse try say.fail(c.io, "no {s} here or in any directory above", .{workspace.file_name});
    const cars = try each.train(c.io, c.a, directories);
    // Read before anything moves: a file bay cannot read is refused in the plan and the run.
    const account = try runners.load(c.io, c.a, c.environ);
    // One train in a workspace at a time: a second would land the same members at once, and a dry
    // run makes its release commits in the copies a running train builds its own in.
    var held = try lock.hold(c.io, c.a, c.environ, .train, (try workspace.fileOf(c.io, c.a, c.package)).?); // safe: `all` found it above
    defer held.release(c.io);
    if (options.dry_run) return trainPlan(c, cars, try heldBatch(c, cars, options), options);
    for (cars) |car| {
        _ = releasable(inMember(c, car)) catch |err| switch (err) {
            error.Reported => try say.fail(c.io, "{s}: the train would stop at it, so nothing moved", .{car.name}),
            else => return err,
        };
    }
    const holds = try heldBatch(c, cars, options);
    // The batch, built once in the workspace at the commits it releases: the plan, each
    // member's release commit made in a copy with the pins the train writes, and built. A member
    // built in its own tree would still pin the members before it where it stands, and a pin
    // below one's tree is two copies of it in one build.
    _ = trainPlan(c, cars, holds, options) catch |err| switch (err) {
        error.Reported => try say.fail(c.io, "the plan stops above: nothing moved", .{}),
        else => return err,
    };
    const done = try c.a.alloc(Done, cars.len);
    const landed = try c.a.alloc(?Landed, cars.len);
    @memset(landed, null);
    // The version commits the members after them pin, landed or held.
    const batch = try c.a.alloc(?Made, cars.len);
    @memset(batch, null);
    const caches: []const []const u8 = if (options.no_push) try cachesOf(c, cars) else &.{};
    const sites = try c.a.alloc(?LeftSite, cars.len);
    @memset(sites, null);
    const made = try c.a.alloc(bool, cars.len);
    @memset(made, false);
    // Each member proved before it lands (`land`), then tagged at once: the batch members it
    // pins at their version commits came before it in the order, and are tagged.
    for (cars, done, landed, batch, made, sites) |car, *outcome, *one, *as, *is_made, *left| {
        outcome.* = for (car.needs) |need| {
            if (done[need] == .failed or done[need] == .skipped) {
                try say.note(c.io, "{s}: skipped, since {s} did not release", .{ car.name, cars[need].name });
                break .skipped;
            }
        } else switch (try landCar(c, cars, batch, made, car, options)) {
            .landed => |l| landed: {
                one.* = l;
                as.* = .{ .version = l.version, .tag = l.tag, .commit = l.commit };
                break :landed .landed;
            },
            .held => |kept| held: {
                as.* = holdPackage(inMember(c, car), caches, kept) catch |err| switch (err) {
                    error.Reported => {
                        try say.note(c.io, "{s}: {s} is made at {s} and not held: hold the batch again", .{ car.name, kept.tag, kept.commit[0..12] });
                        break :held .failed;
                    },
                    else => return err,
                };
                break :held .held;
            },
            .pushed => .pushed,
            .nothing => .nothing,
            .failed => .failed,
        };
        // Built from its tree by the members after it once its version commit is made, as they
        // pin it there; any other member builds at their pins.
        is_made.* = outcome.* == .landed or outcome.* == .held;
        if (outcome.* == .landed) outcome.* = if (tagLanded(one.*.?)) |site| released: { // safe: landed
            left.* = site;
            break :released .released;
        } else |err| switch (err) {
            error.Reported => .failed,
            else => return err,
        };
    }
    // A development pin that would close a ring is left out of the order (a tool developed
    // with a release of a member that ships it): its member went first, and now pins the
    // release made after it, checked and pushed with no tag. Held, there is no release to pin yet.
    const released = try c.a.alloc(bool, cars.len);
    for (released, done) |*is, outcome| is.* = outcome == .released;
    if (!options.no_push) for (cars, done) |car, *outcome| {
        if (outcome.* != .released and outcome.* != .pushed and outcome.* != .nothing) continue;
        if (try closingTurn(c, cars, released, car)) |again| {
            if (again == .failed or outcome.* != .released) outcome.* = again;
        }
    };
    try warmMoved(c, cars, done, account);
    var failed = false;
    var held_any = false;
    for (cars, done, landed, batch, sites) |car, outcome, one, as, left| {
        switch (outcome) {
            .held => try say.note(c.io, "{s}: held {s} at {s}", .{ car.name, as.?.tag, as.?.commit[0..12] }), // safe: held
            .released => try say.note(c.io, "{s}: released {s}{s}", .{ car.name, one.?.tag, if (left) |site| try c.a.print(", without {s}: its runs' is of {s}", .{ site_name, site.version }) else "" }),
            else => try say.note(c.io, "{s}: {t}", .{ car.name, outcome }),
        }
        switch (outcome) {
            .released, .pushed, .nothing => {},
            .held => held_any = true,
            .landed => unreachable, // unreachable: every landed head is tagged, or failed at its tag
            .failed, .skipped => failed = true,
        }
    }
    if (held_any) try say.note(c.io, "nothing was pushed: bay --workspace release lands and tags what is held, in this order, and checks none of it again", .{});
    // Every member released: the plan's builds are not needed again.
    if (!failed and !options.no_push) try Io.Dir.cwd().deleteTree(c.io, try provenDirectory(c));
    return if (failed) 1 else 0;
}

/// How a member's turn in a batch ended.
const Done = enum {
    released,
    /// Its version commit proved and landed, its tag next.
    landed,
    /// Its version commit checked and held here (`Hold`), for a later train to land.
    held,
    /// Its development pins pushed, with no release.
    pushed,
    nothing,
    failed,
    skipped,
};

/// One member's turn in a batch: pinned at the version commits of the batch members it depends
/// on, then landed (`land`). One the release refuses, its tree changed since the train began it
/// may be, is left as it is, nothing written in it. One that fails after that is put back where
/// it was, nothing of it pushed: bay's own commits and writes there undone (`backAt`, `putBack`),
/// and every other change in its tree kept.
fn landCar(c: Context, cars: []const each.Car, batch: []const ?Made, made: []const bool, car: each.Car, options: Options) !union(enum) { nothing, pushed, failed, held: Made, landed: Landed } {
    const member = try pinnedFor(c, cars, car, made);
    try say.note(c.io, "{s}: {s}", .{ car.name, car.directory });
    const up, _ = releasable(member) catch |err| switch (err) {
        error.Reported => {
            try say.note(c.io, "{s}: nothing of it landed, and its tree is left as it is", .{car.name});
            return .failed;
        },
        else => return err,
    };
    const start = try startOf(member, up);
    const outcome = landMember(member, up, cars, batch, made, options) catch |err| switch (err) {
        error.Reported => {
            try backAt(member, up, car.name, start, "nothing of it");
            return .failed;
        },
        else => return err,
    };
    switch (outcome) {
        .nothing => {
            const head = try must(member, &.{ "rev-parse", "HEAD" });
            if (options.no_push and !std.mem.eql(u8, head, start.head)) try say.note(c.io, "{s}: its development pins are moved at {s}, which waits here: the train that lands the batch checks it and pushes it with no tag", .{ car.name, head[0..12] });
            return .nothing;
        },
        .pushed => return .pushed,
        .held => |held| return .{ .held = held },
        .landed => |l| return .{ .landed = l },
    }
}

/// The member pinned at the batch's version commits and at the releases there are (`bay tidy`,
/// its normal dependencies' moved versions named in its CHANGELOG, committed), then landed. `up`
/// is where it goes (`releasable`).
fn landMember(member: Context, up: Upstream, cars: []const each.Car, made_before: []const ?Made, made: []const bool, options: Options) !Landing {
    const before_text = try read(member, "build.zig.zon") orelse try say.fail(member.io, "no build.zig.zon in {s}", .{member.package});
    // A release under way names its re-pins in its own section, which it takes its changes
    // in (`land`); any other in [Unreleased].
    const into = try underWay(member, up, before_text);
    // The remote was read since the tree was found clean.
    try unchanged(member);
    const batch = pinnedInBatch(member, cars, made_before, before_text, into) catch |err| {
        try putBack(member);
        return err;
    };
    const now = try manifest.parse(member.a, try read(member, "build.zig.zon") orelse try say.fail(member.io, "no build.zig.zon in {s}", .{member.package}));
    try pinsFetchable(member, now, cars, made);
    return land(member, .{ .push_unreleased = !options.no_push, .no_push = options.no_push, .as_planned = true }, batch, cars);
}

/// The member's pins moved onto the batch (`repinOntoBatch`) and tidied, and what moved
/// committed (`committed`); its tree is clean before.
fn pinnedInBatch(member: Context, cars: []const each.Car, made: []const ?Made, before_text: [:0]const u8, into: ?std.SemanticVersion) ![]const Released {
    const batch = try repinOntoBatch(member, cars, made);
    try bayIn(member, &.{"tidy"});
    _ = try committed(member, before_text, into);
    return batch;
}

/// Each pin, normal or development, of a batch member whose version commit landed or is held, moved
/// onto that commit as its tag will name it (`<repository>?ref=v<X>#<commit>`): the hash Zig records
/// for the commit, from `bay add`, or for one held, which no remote gives, the hash its clone gave
/// (`holdPackage`); and the ref beside it, which Zig never reads (it fetches the
/// commit) and the tag's pin carries. A tool's pin stays: the member is developed with the
/// release it names, a batch member or not. The batch members pinned, for the release checks to
/// wait on their tags.
fn repinOntoBatch(member: Context, cars: []const each.Car, made: []const ?Made) ![]const Released {
    const a = member.a;
    const parsed = try manifest.parse(a, try read(member, "build.zig.zon") orelse try say.fail(member.io, "no build.zig.zon in {s}", .{member.package}));
    var batch: std.ArrayList(Released) = .empty;
    for (cars, made) |other, maybe| {
        const l = maybe orelse continue;
        if (std.mem.eql(u8, other.directory, member.package)) continue;
        for (manifest.Kind.graph) |kind| for (parsed.list(kind)) |dependency| {
            if (!std.mem.eql(u8, dependency.name, other.name)) continue;
            const url = switch (dependency.source) {
                .remote => |remote| remote.url,
                .path => continue,
            };
            try batch.append(a, .{ .name = other.name, .directory = other.directory, .version = l.version });
            const base = url[0 .. std.mem.findAny(u8, url, "?#") orelse url.len];
            const target = try a.print("{s}?ref={s}#{s}", .{ base, l.tag, l.commit });
            if (std.mem.eql(u8, url, target)) continue;
            if (l.hash) |hash| {
                var held = dependency;
                held.source = .{ .remote = .{ .url = target, .hash = hash } };
                const text = try read(member, "build.zig.zon") orelse try say.fail(member.io, "no build.zig.zon in {s}", .{member.package});
                try write(member, "build.zig.zon", try manifest.put(a, text, kind, held));
                try say.note(member.io, "{s}: pins {s} at {s}, held here at {s}", .{ parsed.name, dependency.name, l.tag, l.commit[0..12] });
                continue;
            }
            const source = try a.print("{s}#{s}", .{ base, l.commit });
            try bayIn(member, &.{ "add", "--no-tidy", "--name", dependency.name, source });
            const text = try read(member, "build.zig.zon") orelse try say.fail(member.io, "no build.zig.zon in {s}", .{member.package});
            const written = try a.print("\"{s}\"", .{source});
            if (std.mem.count(u8, text, written) != 1)
                try say.fail(member.io, "{s}: bay add pinned {s} at {s} where build.zig.zon does not name it once as {s}", .{ parsed.name, dependency.name, l.commit[0..12], written });
            try write(member, "build.zig.zon", try std.mem.replaceOwned(u8, a, text, written, try a.print("\"{s}\"", .{target})));
            try say.note(member.io, "{s}: pins {s} at {s}'s version commit {s}", .{ parsed.name, dependency.name, l.tag, l.commit[0..12] });
        };
    }
    return batch.items;
}

/// The closing pass's turn of a member the batch moved nothing of or released: pinned at the
/// releases there are now (`bay tidy`), a development pin left out of the order moved onto the
/// release made after it, checked and pushed with no tag. Null where no pin moved.
fn closingTurn(c: Context, cars: []const each.Car, released: []const bool, car: each.Car) !?Done {
    const member = try pinnedFor(c, cars, car, released);
    const up, _ = releasable(member) catch |err| switch (err) {
        error.Reported => return .failed,
        else => return err,
    };
    const start = try startOf(member, up);
    const pins_moved = repinned(member) catch |err| switch (err) {
        error.Reported => return .failed,
        else => return err,
    };
    if (!pins_moved) return null;
    try say.note(c.io, "{s}: develops with the releases made after it", .{car.name});
    _ = pushUnreleased(member, up, try must(member, &.{ "rev-parse", "HEAD" }), .{}) catch |err| switch (err) {
        error.Reported => {
            try backAt(member, up, car.name, start, "nothing of its closing re-pin");
            return .failed;
        },
        else => return err,
    };
    return .pushed;
}

/// The member pinned at the releases of the members it depends on, as `bay tidy`
/// pins them in a workspace, which makes again what the build makes from the pins
/// (preflight's caller names the preflight it pins); its normal dependencies'
/// re-pins named in its CHANGELOG, and the change committed; whether anything moved,
/// a pin or a file made from the pins. Its tree is clean before, and put back
/// (`putBack`) where any of it fails.
fn repinned(c: Context) !bool {
    const before_text = try read(c, "build.zig.zon") orelse try say.fail(c.io, "no build.zig.zon in {s}", .{c.package});
    // The remote was read since the tree was found clean.
    try unchanged(c);
    return tidiedAndCommitted(c, before_text) catch |err| {
        try putBack(c);
        return err;
    };
}

fn tidiedAndCommitted(c: Context, before_text: [:0]const u8) !bool {
    try bayIn(c, &.{"tidy"});
    return committed(c, before_text, null);
}

/// The version of the release under way in the package, if one is: CHANGELOG.md releases the
/// version `manifest_text` names and no tag on the remote names it (`land`).
fn underWay(c: Context, up: Upstream, manifest_text: [:0]const u8) !?std.SemanticVersion {
    const parsed = try manifest.parse(c.a, manifest_text);
    const current = changelog.parseVersion(parsed.version) orelse return null;
    const log = try read(c, "CHANGELOG.md") orelse return null;
    const history = try historyOf(c, log, current, try remoteTags(c, up.remote));
    const newest = history.newest orelse return null;
    return if (newest.order(current) == .eq and history.there == null) current else null;
}

/// What moved since the manifest was `before_text`, its normal dependencies' re-pins and its
/// tools' named in the CHANGELOG, committed; whether anything moved. Named in [Unreleased], or
/// with `into`, in the section of that release under way.
fn committed(c: Context, before_text: [:0]const u8, into: ?std.SemanticVersion) !bool {
    const after_text = try read(c, "build.zig.zon") orelse try say.fail(c.io, "no build.zig.zon in {s}", .{c.package});
    // The tree was clean (a release refuses one that is not): what changed is the tidy's.
    if ((try changes(c)).len == 0) return false;
    const before = try manifest.parse(c.a, before_text);
    const after = try manifest.parse(c.a, after_text);
    // A pin moved within its version (onto a release under way's newer head) is named already.
    for (try movedEntries(c.a, before, after)) |entry| {
        const log = try read(c, "CHANGELOG.md") orelse try say.fail(c.io, "no CHANGELOG.md: a re-pin is named in it", .{});
        try write(c, "CHANGELOG.md", changelog.addEntryInto(c.a, log, into, .changed, entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try say.fail(c.io, "CHANGELOG.md has no `## [Unreleased]` section to name the re-pins in", .{}),
        });
    }
    _ = try must(c, &.{ "add", "--all" });
    _ = try must(c, &.{ "commit", "--quiet", "-m", try repinMessage(c.a, before, after) });
    return true;
}

/// The CHANGELOG's entries for the versions `after` pins and `before` did not: what the package
/// ships with, and the tools it is developed with. A development dependency's is named in none.
fn movedEntries(a: std.mem.Allocator, before: manifest.Manifest, after: manifest.Manifest) ![]const []const u8 {
    var entries: std.ArrayList([]const u8) = .empty;
    const shipped = (try moved(a, before.normal, after.normal, .version)).items;
    if (shipped.len != 0) try entries.append(a, try a.print("- Pins {s}.", .{try listed(a, shipped)}));
    const tools = (try moved(a, before.tools, after.tools, .version)).items;
    if (tools.len != 0) try entries.append(a, try a.print("- Developed with {s}.", .{try listed(a, tools)}));
    return entries.items;
}

/// A re-pin's commit message: `Pin` and the pins moved, those of every list, a pin moved to
/// another commit of the same content included, or, where no pin moved, what the build makes
/// from them made again.
fn repinMessage(a: std.mem.Allocator, before: manifest.Manifest, after: manifest.Manifest) ![]const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    for (manifest.Kind.all) |kind| try all.appendSlice(a, (try moved(a, before.list(kind), after.list(kind), .pin)).items);
    return if (all.items.len == 0) "What the build makes from the pins, made again" else try a.print("Pin {s}", .{try listed(a, all.items)});
}

/// `bay pin <dependency> <version>`: one package moved onto a release of one of its dependencies
/// or tools, as the train moves a member: pinned at the version's tag and tidied, the re-pin
/// named under `### Changed` and committed, then checked and pushed. It is released when
/// its [Unreleased] section held entries before the re-pin; a re-pin alone is pushed with no
/// tag, its entry waiting for the next release. So is one of a package whose releases GitHub's
/// runs prove, whatever waits with it: no run has seen the moved pin, so its release follows once
/// that head's runs are green. The refusals of a release come first, before anything is written.
pub fn pinAtRelease(c: Context, name: []const u8, version_text: []const u8, options: Options) !Outcome {
    try alone(c);
    const up, _ = try releasable(c);
    const bare = if (std.mem.startsWith(u8, version_text, "v")) version_text[1..] else version_text;
    const version = changelog.parseVersion(bare) orelse try say.fail(c.io, "{s} is no version: a pin moves to a release, major.minor.patch", .{version_text});
    const before_text = try read(c, "build.zig.zon") orelse try say.fail(c.io, "no build.zig.zon in {s}", .{c.package});
    const parsed = manifest.parse(c.a, before_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidManifest => try say.fail(c.io, "build.zig.zon is not a manifest bay can read", .{}),
        error.AbsolutePath, error.NamedTwice => |refused| try say.fail(c.io, "build.zig.zon: {s}", .{manifest.why(refused)}),
    };
    const dependency = found: for (parsed.lists(&manifest.Kind.all)) |list| {
        for (list) |one| if (std.mem.eql(u8, one.name, name)) break :found one;
    } else try say.fail(c.io, "{s} is not a dependency of {s}", .{ name, parsed.name });
    const url = switch (dependency.source) {
        .remote => |remote| remote.url,
        .path => |path| try say.fail(c.io, "{s} is the directory {s}, which has no releases to pin", .{ name, path }),
    };
    if (dependency.prebuilt != null) try say.fail(c.io, "{s} is a prebuilt: bay update {s} <url> moves it to another archive", .{ name, name });
    // The tag as its repository names it, `1.2.0` where that is its form; `bay add` says so of
    // one that is not there.
    const tag = if (std.mem.startsWith(u8, url, "git+")) found: {
        const at = advertised.tagOf(try advertised.tags(c.io, c.a, c.environ, url), version) orelse break :found try tagName(c, version);
        break :found at.name;
    } else try tagName(c, version);
    const log = try read(c, "CHANGELOG.md") orelse try say.fail(c.io, "no CHANGELOG.md: a re-pin is named in it", .{});
    const held_entries = !(try section(c, log)).empty();
    const hosted = try hostedOf(c, up) != null;
    if (options.dry_run) {
        const then = if (hosted)
            "check it and push it with no tag, its release to follow once its runs on GitHub are green"
        else if (held_entries) "release it, as bay release does" else "gate it and push it with no tag, the entry waiting for the next release";
        try say.out(c.io, "pin {s} at {s} and tidy; name the re-pin under ### Changed and commit it; then {s}\n", .{ name, tag, then });
        return .nothing;
    }
    const source = try c.a.print("{s}#{s}", .{ url[0 .. std.mem.findAny(u8, url, "?#") orelse url.len], tag });
    // The remote was read since the tree was found clean.
    try unchanged(c);
    // A pin bay could not move leaves the tree as it was.
    const changed = pinAt(c, name, source, before_text) catch |err| {
        try putBack(c);
        return err;
    };
    if (!changed) {
        try say.note(c.io, "{s} is pinned at {s} already: nothing moved", .{ name, tag });
        return .nothing;
    }
    const outcome = try releaseOne(c, .{ .push_unreleased = true, .no_tag = hosted or !held_entries });
    if (hosted and held_entries and outcome == .pushed) try say.note(c.io, "the entries of [Unreleased] are released by bay release, once {s}'s runs on GitHub are green", .{up.onto});
    return outcome;
}

fn pinAt(c: Context, name: []const u8, source: []const u8, before_text: [:0]const u8) !bool {
    try bayIn(c, &.{ "add", "--no-tidy", "--name", name, source });
    return tidiedAndCommitted(c, before_text);
}

/// What `bay <args>` writes to its output, run in the package; a failure says so.
fn bayOut(c: Context, args: []const []const u8) ![]const u8 {
    const bay = c.environ.get("BAY").?; // safe: main sets BAY before any command
    const argv = try std.mem.concat(c.a, []const u8, &.{ &.{bay}, args });
    const result = intake.run(c.a, c.io, .{ .argv = argv, .cwd = c.package, .environ_map = c.environ }) catch |err|
        try say.fail(c.io, "could not run bay {s}: {t}", .{ args[0], err });
    if (result.term != .exited or result.term.exited != 0) try say.fail(c.io, "bay {s} failed in {s}: {s}", .{ args[0], c.package, std.mem.trim(u8, result.stderr.readForParse(), " \r\n") });
    return result.stdout.readForParse();
}

/// This bay run in the package with `args`; a failure stops the member.
fn bayIn(c: Context, args: []const []const u8) !void {
    const bay = c.environ.get("BAY").?; // safe: main sets BAY before any command
    const argv = try std.mem.concat(c.a, []const u8, &.{ &.{bay}, args });
    var program: child.Program = undefined;
    program.start(c.a, c.io, .{ .argv = argv, .cwd = c.package, .environ_map = c.environ }) catch |err|
        try say.fail(c.io, "could not run bay {s}: {t}", .{ args[0], err });
    defer program.end(c.io);
    switch (try program.wait(c.io)) {
        .exited => |code| if (code != 0) try say.fail(c.io, "bay {s} failed in {s}", .{ args[0], c.package }),
        else => try say.fail(c.io, "bay {s} failed in {s}", .{ args[0], c.package }),
    }
}

/// A copy of the package under its cache (`.zig-cache/bay/<name>`), for a dry run to build in
/// and write to: a clone of its repository sharing its objects (`git clone --shared`), with the
/// package's files as they stand in place of the commit's, so the copy's git (its top, its files,
/// its tags) is its own. They are the files git holds or would add: one git ignores is in no
/// release, and may be large, or a link Windows lets few accounts make. A package in a folder
/// git ignores has none of its own, so its folder is copied whole. A copy of the files alone
/// sits inside the package's repository, and a step that asks git where it stands (preflight's
/// `generate`, its `git rev-parse --show-toplevel`) reads the package's top in place of the
/// copy's. Outside a repository, the files alone. `top` is what to delete once used; `package`
/// the package's directory in it.
pub fn checkout(c: Context, name: []const u8) !struct { top: []const u8, package: []const u8 } {
    const here = try Io.Dir.cwd().realPathFileAlloc(c.io, c.package, c.a);
    const top_copy = try std.Io.Dir.path.join(c.a, &.{ here, ".zig-cache", "bay", name });
    try Io.Dir.cwd().deleteTree(c.io, top_copy);
    const top = try git(c, &.{ "rev-parse", "--show-toplevel" });
    if (!top.ok) {
        try resolve.copyTree(c.io, c.a, here, top_copy);
        return .{ .top = top_copy, .package = top_copy };
    }
    _ = try must(c, &.{ "clone", "--quiet", "--shared", top.out, top_copy });
    const prefix = std.mem.trimEnd(u8, (try git(c, &.{ "rev-parse", "--show-prefix" })).out, "/");
    const package = if (prefix.len == 0) top_copy else try std.Io.Dir.path.join(c.a, &.{ top_copy, prefix });
    // What the tree holds beside its commit, a dry run's pins among it: `bay tidy --dry-run` plans a tree as it stands.
    // They replace the commit's, which the clone checked out: a link is made where there is none, and a file the tree
    // no longer holds is not in the copy.
    try resolve.clearTree(c.io, c.a, package);
    const files = try filesOf(c);
    const held = for (files) |path| {
        if (std.mem.eql(u8, path, "build.zig.zon")) break true;
    } else false;
    if (held) try resolve.copyPaths(c.io, c.a, here, package, files) else try resolve.copyTree(c.io, c.a, here, package);
    return .{ .top = top_copy, .package = package };
}

/// The package's files as git sees them, each once, by its path in the package: those it
/// tracks, deleted ones among them, and those `git add` would add.
fn filesOf(c: Context) ![]const []const u8 {
    const listing = try git(c, &.{ "ls-files", "-z", "--cached", "--others", "--exclude-standard" });
    if (!listing.ok) try say.fail(c.io, "git ls-files: {s}", .{listing.err});
    var found: std.array_hash_map.String(void) = .empty;
    var paths = std.mem.tokenizeScalar(u8, listing.raw, 0);
    // A path in conflict is listed once a side.
    while (paths.next()) |path| try found.put(c.a, path, {});
    return found.keys();
}

/// The release commit a release would make, made in a copy of the package and built as its
/// landing builds it: the CHANGELOG cut at `version`, the manifest `manifest_text` naming it and
/// its pages' install lines too, what the build makes from the manifest made again (`bay tidy`), and the package's build and
/// its development build configured and built (`checkBuild`: `bay fetch`, then its check). A
/// package that does not build at the version it would release (a build that checks the
/// manifest's version against a file of its own, a member that does not compile against the
/// releases the batch makes) is refused before any commit.
/// The copy (`checkout`) is a clone of the package, so a workspace holds it as it holds the package. It
/// goes once it builds; one a failure leaves is replaced by the next one's. It builds in the
/// package's own cache (`ZIG_LOCAL_CACHE_DIR`, which bay run in it passes on), so it compiles
/// only what the package's builds have not, and the landing after it finds what it built.
/// With `proven`, a train's plan: a copy whose inputs built before is not built again. A
/// release under way (`.under_way`) is built as its run lands it: at HEAD, its section cut
/// already, never cut again.
fn releaseCopy(c: Context, manifest_text: [:0]const u8, log: []const u8, version: std.SemanticVersion, proven: ?Proven, at: Cut) !void {
    var problem: changelog.Problem = undefined;
    const cut_log = if (at == .under_way) log else changelog.cut(c.a, log, version, try today(c.a, c.io), &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try say.fail(c.io, "CHANGELOG.md:{d}: {s}", .{ problem.line, problem.what }),
    };
    const copy = try checkout(c, release_copy);
    var dir = try Io.Dir.cwd().openDir(c.io, copy.package, .{});
    defer dir.close(c.io);
    try dir.writeFile(c.io, .{ .sub_path = "CHANGELOG.md", .data = cut_log });
    try dir.writeFile(c.io, .{ .sub_path = "build.zig.zon", .data = try manifest.setVersion(c.a, manifest_text, version) });
    if (at == .cut) for (try pagesAt(c, version)) |page| try dir.writeFile(c.io, .{ .sub_path = page.path, .data = page.text });
    const there = try inCopy(c, copy.package);
    try bayIn(there, &.{"tidy"});
    if (proven) |p| {
        const commands = buildCommands(there) catch |err| switch (err) {
            error.Reported => return error.Reported,
            else => return err,
        };
        const name = try p.inputs(there, commands);
        if (try p.holds(c, name)) {
            try Io.Dir.cwd().deleteTree(c.io, copy.top);
            try say.note(c.io, "its release commit, at {f}, built before at these inputs (its tree, the trees of the members it builds with, the build's commands and environment, its Zig and this bay's version), so it is not built again", .{version});
            return;
        }
        runBuild(there, commands) catch |err| switch (err) {
            error.Reported => return error.Reported,
            else => return err,
        };
        try p.keep(c, name);
    } else if (!try checkBuild(there)) return error.Reported;
    try Io.Dir.cwd().deleteTree(c.io, copy.top);
    try say.note(c.io, "its release commit, at {f}, builds (made in a copy: bay fetch, bay check)", .{version});
}

/// Where a release commit is built in a copy: by a train's plan (`releaseCopy`), and again as
/// the train lands it (`checkLanding`), at one directory, so the landing finds in the cache
/// what the plan compiled.
const release_copy = "release-candidate";

/// The context of a build in the copy at `package`: in the package's own cache
/// (`ZIG_LOCAL_CACHE_DIR`, which bay run in it passes on), so it compiles only what the
/// package's builds have not.
fn inCopy(c: Context, package: []const u8) !Context {
    const environ = try c.a.create(std.process.Environ.Map);
    environ.* = try c.environ.clone(c.a);
    if (c.environ.get("ZIG_LOCAL_CACHE_DIR") == null) {
        const here = try Io.Dir.cwd().realPathFileAlloc(c.io, c.package, c.a);
        try environ.put("ZIG_LOCAL_CACHE_DIR", try std.Io.Dir.path.join(c.a, &.{ here, ".zig-cache" }));
    }
    return .{ .io = c.io, .a = c.a, .environ = environ, .package = package };
}

/// The version commit at HEAD configured and built (`checkBuild`): with `as_planned`, a train's
/// landing, in the release copy, where its plan built the release commit (`releaseCopy`), so
/// what the plan compiled is found there; else here. False where it does not build.
fn checkLanding(c: Context, as_planned: bool) !bool {
    if (!as_planned) return checkBuild(c);
    const copy = try checkout(c, release_copy);
    const built = try checkBuild(try inCopy(c, copy.package));
    try Io.Dir.cwd().deleteTree(c.io, copy.top);
    return built;
}

/// A car's release commit, made in a copy at the version it would tag, the re-pins of what it
/// ships named in its section as the run names them, and configured (`releaseCopy`): a member
/// that does not build at that version stops the plan, and the train before anything moves.
fn carCopy(c: Context, name: []const u8, manifest_text: [:0]const u8, log: []const u8, shipped: []const []const u8, version: std.SemanticVersion, proven: Proven, at: Cut) !void {
    const into: ?std.SemanticVersion = if (at == .under_way) version else null;
    const named = if (shipped.len == 0) log else changelog.addEntryInto(c.a, log, into, .changed, try c.a.print("- Pins {s}.", .{try listed(c.a, shipped)})) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try say.fail(c.io, "{s}: CHANGELOG.md has no `## [Unreleased]` section to name the re-pins in", .{name}),
    };
    releaseCopy(c, manifest_text, named, version, proven, at) catch |err| switch (err) {
        error.Reported => try say.fail(c.io, "{s}: its release commit, at {f}, does not build here, so the train would stop at it: fix what it says above", .{ name, version }),
        else => return err,
    };
}

/// How a release commit is made: its [Unreleased] section cut to the version, or, a release
/// under way, its version commit made already, taken up at HEAD.
const Cut = enum { cut, under_way };

/// The release commits a train's plan has built, each kept by its inputs: the copy's tree,
/// the trees of the workspace members its build reaches (built from those trees at the
/// member's pins), the commands that build it and the variables of bay, preflight and Zig they
/// are given (`keyed_variables`), the members the train builds at their pins among them, the
/// version its Zig says and this bay's version. A plan run again, as a train restarted once a
/// member is fixed runs it, builds only the copies whose inputs changed. Kept in the
/// workspace's bay cache until a train releases everything.
const Proven = struct {
    /// Where the inputs built are kept, an empty file named by each.
    directory: []const u8,
    /// The directories of the workspace members the copy's build reaches.
    reaches: []const []const u8,

    /// The copy at `c.package`'s inputs, as a name: built by `commands` (`buildCommands`).
    fn inputs(p: Proven, c: Context, commands: []const []const []const u8) ![]const u8 {
        var digest = std.hash.Wyhash.init(0);
        for ([_][]const []const u8{ &.{c.package}, p.reaches }) |directories| for (directories) |directory| {
            digest.update(directory);
            digest.update(std.mem.asBytes(&try resolve.treeDigest(c.io, c.a, directory)));
        };
        for (commands) |argv| {
            for (argv) |arg| field(&digest, arg);
            digest.update("\n");
        }
        // The variables the build reads (`keyed_variables`), in name order.
        const names = try c.a.dupe([]const u8, c.environ.keys());
        std.mem.sortUnstable([]const u8, names, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        for (names) |name| if (keyed(name)) {
            field(&digest, name);
            field(&digest, c.environ.get(name).?); // safe: a name the map holds
        };
        // The Zig by the version it says it is, wherever it is found.
        const zig = try toolchain.forPackage(c.io, c.a, c.environ, c.package);
        const said = intake.run(c.a, c.io, .{ .argv = &.{ zig, "version" }, .environ_map = c.environ }) catch |err|
            try say.fail(c.io, "could not run {s} version: {t}", .{ zig, err });
        if (said.term != .exited or said.term.exited != 0) try say.fail(c.io, "{s} version failed", .{zig});
        field(&digest, std.mem.trim(u8, said.stdout.readForParse(), " \r\n"));
        // bay by its version, not its binary's bytes, which change with every build of the same
        // bay: what it made is the copy's tree, digested above.
        field(&digest, own.version);
        return c.a.print("{x:0>16}", .{digest.final()});
    }

    /// `bytes` into `digest` with its length first, so no two lists of fields digest alike.
    fn field(digest: *std.hash.Wyhash, bytes: []const u8) void {
        digest.update(std.mem.asBytes(&@as(u64, bytes.len)));
        digest.update(bytes);
    }

    fn holds(p: Proven, c: Context, inputs_name: []const u8) !bool {
        Io.Dir.cwd().access(c.io, try std.Io.Dir.path.join(c.a, &.{ p.directory, inputs_name }), .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        return true;
    }

    fn keep(p: Proven, c: Context, inputs_name: []const u8) !void {
        try Io.Dir.cwd().createDirPath(c.io, p.directory);
        try Io.Dir.cwd().writeFile(c.io, .{ .sub_path = try std.Io.Dir.path.join(c.a, &.{ p.directory, inputs_name }), .data = "" });
    }
};

/// Where a train's plan keeps the inputs of the release commits it built (`Proven`): under
/// the workspace's bay cache.
fn provenDirectory(c: Context) ![]const u8 {
    const file = (try workspace.fileOf(c.io, c.a, c.package)).?; // safe: a train found its workspace before it plans
    return std.Io.Dir.path.join(c.a, &.{ std.Io.Dir.path.dirname(file) orelse ".", ".zig-cache", "bay", "train-proven" });
}

/// The directories of the workspace members each car's build reaches: those its manifest
/// names, shipped or developed with, and theirs, a ring's edges among them, in train order. A
/// tool's is none: a train builds it from its pin, which the manifest holds.
fn reached(c: Context, cars: []const each.Car) ![]const []const []const u8 {
    const named = try c.a.alloc([]const usize, cars.len);
    for (cars, named) |car, *direct| {
        var member = c;
        member.package = car.directory;
        const parsed = try manifest.parse(c.a, try read(member, "build.zig.zon") orelse try say.fail(c.io, "no build.zig.zon in {s}", .{car.directory}));
        var list: std.ArrayList(usize) = .empty;
        for (parsed.lists(&manifest.Kind.graph)) |dependencies| for (dependencies) |dependency| {
            for (cars, 0..) |other, index| if (std.mem.eql(u8, other.name, dependency.name)) try list.append(c.a, index);
        };
        direct.* = list.items;
    }
    const result = try c.a.alloc([]const []const u8, cars.len);
    for (result, 0..) |*directories, start| {
        const seen = try c.a.alloc(bool, cars.len);
        @memset(seen, false);
        var waiting: std.ArrayList(usize) = .empty;
        try waiting.appendSlice(c.a, named[start]);
        while (waiting.pop()) |index| {
            if (seen[index]) continue;
            seen[index] = true;
            try waiting.appendSlice(c.a, named[index]);
        }
        var list: std.ArrayList([]const u8) = .empty;
        for (cars, seen, 0..) |car, is_seen, index| if (is_seen and index != start) try list.append(c.a, car.directory);
        directories.* = list.items;
    }
    return result;
}

/// What a train would do, member by member, changing nothing: each member pinned at the
/// releases before it, those there now and those the batch makes; the release its section
/// and its moved pins make, landed, proved and tagged; and the development pins the closing
/// pass moves after it. A dry run says beside that which members the run would refuse in their
/// turn for what GitHub holds of them now (`refusedInTurn`), and is 1 where it would refuse one;
/// the run's own plan leaves that to each member's turn, as the others go on without it.
fn trainPlan(c: Context, cars: []const each.Car, holds: []const []const Hold, options: Options) !u8 {
    try say.out(c.io, "first: this plan, each member's release commit made in a copy with the pins the train writes and built in the workspace (bay fetch, bay check); nothing moves before every one builds\n", .{});
    const versions = try c.a.alloc(?std.SemanticVersion, cars.len);
    @memset(versions, null);
    // The version each member stands at before the train: its release, when it makes none.
    const currents = try c.a.alloc(std.SemanticVersion, cars.len);
    // Where a car with no runs on GitHub to prove it is gated, as `land` gates it.
    var gated: std.Io.Writer.Allocating = .init(c.a);
    try gated.writer.writeAll("here");
    const gate_machines = try machines.load(c.io, c.a, c.environ);
    for (gate_machines) |machine| try gated.writer.print(", on {s}", .{machine.name});
    const developed_with = try c.a.alloc([]const manifest.Dependency, cars.len);
    // Each member's version commit as the plan reads it, set in its turn (`Commits`).
    const commits = try c.a.alloc(Commits, cars.len);
    // The release commits built before at the same inputs, which are not built again.
    const kept = try provenDirectory(c);
    const reaches = try reached(c, cars);
    var builds: std.ArrayList(PlanBuild) = .empty;
    // The members a dry run finds the run would release nothing of.
    const stopped = try c.a.alloc(bool, cars.len);
    @memset(stopped, false);
    // The members held here as they stand, on members so held: checked already, so not built again.
    const as_held = try c.a.alloc(bool, cars.len);
    @memset(as_held, false);
    for (cars, versions, developed_with, 1..) |car, *version, *dev, number| {
        // In its turn, the members the plan releases before it are at their tags, their trees;
        // the rest build at its pins (`pinnedFor`), as the run builds them.
        const done_before = try c.a.alloc(bool, cars.len);
        for (done_before, versions, 0..) |*released, v, index| released.* = index < number - 1 and v != null;
        const planned = try pinnedFor(c, cars, car, done_before);
        const member = planned;
        // Refused where the run refuses it, before anything of it moves: a checkout not on its
        // remote's default branch, a tree with changes, or one behind the remote.
        const up, const landed = releasable(member) catch |err| switch (err) {
            error.Reported => try say.fail(c.io, "{s}: the train would stop at it before anything of it moves", .{car.name}),
            else => return err,
        };
        const before_text = try read(member, "build.zig.zon") orelse try say.fail(c.io, "no build.zig.zon in {s}", .{car.directory});
        // Tidied as the train tidies it, in memory: the dry run writes nothing.
        const zig = try toolchain.forPackage(c.io, c.a, c.environ, car.directory);
        const tidied = tidying.tidied(.{ .io = c.io, .a = c.a, .environ = planned.environ, .zig = zig, .package = car.directory }, before_text) catch |err| switch (err) {
            error.Reported => try say.fail(c.io, "{s}: bay tidy fails there, so the train would stop at it", .{car.name}),
            else => return err,
        };
        const after_text = tidied.text;
        const before = try manifest.parse(c.a, before_text);
        const after = try manifest.parse(c.a, after_text);
        dev.* = after.dev;
        var shipped = try moved(c.a, before.normal, after.normal, .hash);
        var developed = try moved(c.a, before.dev, after.dev, .hash);
        // The members before it that the train releases: pinned at those releases.
        for (car.needs) |need| if (versions[need]) |v| {
            const name = cars[need].name;
            const pin = try c.a.print("{s} {f}", .{ name, v });
            if (pinned(after.normal, name)) try put(c.a, &shipped, name, pin) else if (pinned(after.dev, name)) try put(c.a, &developed, name, pin);
        };
        const log = try read(member, "CHANGELOG.md") orelse try say.fail(c.io, "{s}: no CHANGELOG.md", .{car.name});
        const unreleased = try section(member, log);
        const change = if (shipped.items.len != 0) unreleased.change().max(.fix) else unreleased.change();
        const current = changelog.parseVersion(before.version) orelse try say.fail(c.io, "{s}: .version \"{s}\" is not major.minor.patch", .{ car.name, before.version });
        currents[number - 1] = current;
        // The version the run would tag, by the rule the run follows, from what it reads.
        const history = try historyOf(member, log, current, try remoteTags(member, up.remote));
        try refusedAsRun(c, car.name, history, current, unreleased.empty(), up.remote);
        // A release under way: CHANGELOG.md releases the manifest's version and no tag names
        // it, its version commit made, landed or not. The run takes it up at HEAD, lands,
        // proves and tags it (`land`), so the plan releases it at that version and plans the
        // members after it onto it, as the run pins them (`repinOntoBatch`).
        const under_way = history.newest != null and history.there == null;
        commits[number - 1] = .{ .after = after, .made = under_way };
        var renamed: []const []const u8 = &.{};
        try say.out(c.io, "{d}. {s} {f}", .{ number, car.name, current });
        if (under_way) {
            // Its pins moved to another version are named in its own section, as its run names
            // them (`committed`).
            renamed = try movedVersions(c.a, before.normal, after.normal, cars, car.needs, versions);
            version.* = current;
            as_held[number - 1] = std.mem.eql(u8, before_text, after_text) and for (car.needs) |need| {
                if (versions[need] != null and !as_held[need]) break false;
            } else heldAt(holds[number - 1], try must(member, &.{ "rev-parse", "HEAD" }));
            try say.out(c.io, ": {s}", .{if (as_held[number - 1]) "held here at HEAD, checked already" else "under way at HEAD, its version commit made"});
            if (renamed.len != 0) try say.out(c.io, ", and pins {s} in its section", .{try listed(c.a, renamed)});
        } else if (change != .none) {
            version.* = nextVersion(current, change, history);
            try say.out(c.io, " -> {f} ({t}{s}):", .{ version.*.?, change, if (history.first()) ", its first release" else "" });
            if (!unreleased.empty()) try say.out(c.io, " its [Unreleased] section", .{});
            if (shipped.items.len != 0) try say.out(c.io, "{s} pins {s}", .{ if (unreleased.empty()) "" else ", and", try listed(c.a, shipped.items) });
        } else try say.out(c.io, ": nothing to release", .{});
        if (developed.items.len != 0) try say.out(c.io, "; develops with {s}{s}", .{ try listed(c.a, developed.items), if (change == .none and !under_way) ", checked here and pushed with no tag" else "" });
        try say.out(c.io, "\n", .{});
        // Gated as the run gates it: the members not released before it at its pins, whose
        // development pins must name what their origins hold.
        if (version.* != null or developed.items.len != 0) pinsFetchable(planned, after, cars, done_before) catch |err| switch (err) {
            error.Reported => try say.fail(c.io, "{s}: the train would stop at it, at its pins, before it is gated", .{car.name}),
            else => return err,
        };
        // The pins the run refuses, as it reads them: tidied, and every member before this one
        // at its release, the train's or the one there already, wherever a member's tree pins
        // it: the run reads those trees after their re-pins.
        // A member pushed with no tag is held to the tags its pins name.
        if (version.* != null or developed.items.len != 0) {
            const earlier_ones = try c.a.alloc(Released, number - 1);
            for (earlier_ones, cars[0 .. number - 1], versions[0 .. number - 1], currents[0 .. number - 1]) |*at, earlier, released, standing| at.* = .{ .name = earlier.name, .directory = earlier.directory, .version = released orelse standing };
            (if (version.* != null) pinsAreReleases(member, after, earlier_ones) else tagsAreTrue(member, after, earlier_ones)) catch |err| switch (err) {
                error.Reported => try say.fail(c.io, "{s}: the train would stop at it, at its pins, before it releases", .{car.name}),
                else => return err,
            };
        }
        if (version.* != null or developed.items.len != 0) try resolvesAsReleased(c, zig, car, after, cars, versions, commits, number);
        if (options.no_push and version.* != null and gate_machines.len != 0 and try hostedOf(member, up) == null) try pinsLanded(c, cars, car, versions, gate_machines[0].name);
        const at: Cut = if (under_way) .under_way else .cut;
        try builds.append(c.a, .{ .planned = planned, .after_text = after_text, .log = log, .shipped = if (under_way) renamed else shipped.items, .version = if (as_held[number - 1]) null else version.*, .at = at, .reaches = reaches[number - 1] });
        try planThen(c, member, up, version.*, at, developed.items.len != 0, gated.written(), .{ .no_push = options.no_push, .as_held = as_held[number - 1] });
        if (options.dry_run) stopped[number - 1] = try wouldStop(c, member, up, landed, before, after, cars, car, versions, stopped, version.*, options.no_push);
    }
    try planBuilds(c, cars, builds.items, kept, options.jobs);
    try closingPlan(c, cars, versions, developed_with, options.no_push);
    return if (std.mem.findScalar(bool, stopped, true) != null) 1 else 0;
}

/// Refuses `car` where it pins a version the train holds here: `machine` gates it as well and
/// fetches its pins, and a version held here is on no remote.
fn pinsLanded(c: Context, cars: []const each.Car, car: each.Car, versions: []const ?std.SemanticVersion, machine: []const u8) !void {
    for (car.needs) |need| if (versions[need]) |held|
        try say.fail(c.io, "{s}: it is gated on {s} (machines.zon) as well, which could not fetch its pin of {s} {f}, held here and on no remote: nothing moved. Land {s} {f} first, then hold {s}", .{ car.name, machine, cars[need].name, held, cars[need].name, held, car.name });
}

/// Tells what a member's turn does once its pins are moved: what makes its version commit, what
/// proves it and where it lands; for one that releases nothing and `develops` with pins the
/// train moves, how that is checked and pushed. `gated` names where a gate runs. A train that
/// holds (`no_push`) leaves its landing, its tag and its runs to the one that lands it; one
/// `as_held` is not checked again.
fn planThen(c: Context, member: Context, up: Upstream, version: ?std.SemanticVersion, at: Cut, develops: bool, gated: []const u8, how: struct { no_push: bool, as_held: bool }) !void {
    if (how.as_held) return say.out(c.io, "   then: {s}\n", .{if (how.no_push) "held as it is" else try c.a.print("landed on {s} and tagged, with no check again", .{up.onto})});
    const hosted = if (version != null or develops) try hostedOf(member, up) else null;
    if (version) |v| {
        if (how.no_push) return say.out(c.io, "   then: pinned at the version commits of the batch members it depends on; v{f} {s}; configured and built here (bay fetch, bay check){s} and held here for a later bay --workspace release\n", .{ v, if (at == .under_way) "taken up at HEAD, never cut again" else "written from its section and committed", if (hosted == null) try c.a.print(", gated {s},", .{gated}) else "" });
        // Proved before it is built where runs prove it; gated once built where none do.
        const proved: []const u8, const gated_here: []const u8 = if (hosted) |h|
            .{ try c.a.print("; proved by every job of its release tier green on GitHub ({s}), in any run, on {s}'s head, which it is cut from", .{ h.repository, up.onto }), "," }
        else
            .{ "", try c.a.print(", gated {s} before it lands,", .{gated}) };
        const made_how = switch (at) {
            .under_way => try c.a.print("v{f} taken up at HEAD, never cut again", .{v}),
            .cut => try c.a.print("v{f} written from its section and committed", .{v}),
        };
        try say.out(c.io, "   then: pinned at the version commits of the batch members it depends on; {s}{s}; configured and built here (bay fetch, bay check){s} landed on {s} and tagged\n", .{ made_how, proved, gated_here, up.onto });
        if (hosted != null and at == .cut) try say.out(c.io, "   its GitHub Release goes out without a {s} its runs offer, which is of the version before {f}. {s}\n", .{ site_name, v, site_advice });
    } else if (develops and how.no_push) {
        try say.out(c.io, "   then: pinned at the version commits of the batch members it develops with, and left here for the train that lands them\n", .{});
    } else if (develops) {
        try say.out(c.io, "   then: pinned at the version commits of the batch members it develops with; configured and built here (bay fetch, bay check){s} and pushed to {s}, with no tag\n", .{ if (hosted == null) try c.a.print(", gated {s},", .{gated}) else "", up.onto });
    } else try say.out(c.io, "   then: nothing\n", .{});
}

/// Whether the train would release nothing of `car` though the plan releases it at `version`,
/// which it says: a member it needs is `stopped`, or its turn would refuse it (`refusedInTurn`).
fn wouldStop(c: Context, member: Context, up: Upstream, landed: bool, before: manifest.Manifest, after: manifest.Manifest, cars: []const each.Car, car: each.Car, versions: []const ?std.SemanticVersion, stopped: []const bool, version: ?std.SemanticVersion, no_push: bool) !bool {
    for (car.needs) |need| {
        if (!stopped[need]) continue;
        try say.note(c.io, "{s}: the train would skip it, since {s} would not release", .{ car.name, cars[need].name });
        return true;
    }
    const v = version orelse return false;
    refusedInTurn(member, up, landed, try tagName(c, v), before, after, cars, versions, no_push) catch |err| switch (err) {
        error.Reported => {
            try say.note(c.io, "{s}: the train would refuse it in its turn, as said above, and go on with every member that does not depend on it", .{car.name});
            return true;
        },
        else => return err,
    };
    return false;
}

/// Refuses a member a train releases at `tag` where its turn would, for what GitHub's runs prove:
/// runs not green on its base, the head its remote's branch has (`landed`: whether it has one);
/// its own head more than that base cut; or a pin the train moves, `before` to `after` or onto a
/// member released before it (`versions`), from a commit other than the one it moves onto cut. A
/// member's version commit is not made yet: it is that member's head cut, so the head stands for
/// it. Nothing for a member no runs prove: it is gated in its turn. A train that holds (`no_push`)
/// leaves the runs to the one that lands it.
fn refusedInTurn(member: Context, up: Upstream, landed: bool, tag: []const u8, before: manifest.Manifest, after: manifest.Manifest, cars: []const each.Car, versions: []const ?std.SemanticVersion, no_push: bool) !void {
    const c = member;
    const hosted = try hostedOf(member, up) orelse return;
    const base: ?[]const u8 = if (landed) try must(member, &.{ "rev-parse", up.tracking }) else null;
    if (!no_push) _ = try baseRuns(member, hosted, up, base, tag);
    const from = base orelse try say.fail(c.io, "{s} would be cut from {s}'s head, and nothing of it is there: land it there first", .{ tag, up.onto });
    if (try cutFrom(member, from, try must(member, &.{ "rev-parse", "HEAD" }), cars)) |why|
        try say.fail(c.io, "{s} would be cut from {s}'s head {s}, and HEAD is more than that: {s}. Land it there first, its runs green, then release", .{ tag, up.onto, from[0..12], why });
    const pins: MemberPins = .{ .c = member, .members = cars };
    for (manifest.Kind.graph) |kind| for (before.list(kind)) |dependency| {
        const from_url = switch (dependency.source) {
            .remote => |remote| remote.url,
            .path => continue,
        };
        const was = git_source.parts(from_url).fragment orelse "";
        const onto = for (cars, versions) |other, released| {
            if (released == null or !std.mem.eql(u8, other.name, dependency.name)) continue;
            var there = member;
            there.package = other.directory;
            break try must(there, &.{ "rev-parse", "HEAD" });
        } else for (after.list(kind)) |now| {
            if (!std.mem.eql(u8, now.name, dependency.name)) continue;
            break switch (now.source) {
                .remote => |remote| if (std.mem.eql(u8, remote.url, from_url)) was else git_source.parts(remote.url).fragment orelse "",
                .path => was,
            };
        } else continue;
        if (std.mem.eql(u8, was, onto)) continue;
        if (!git_source.isCommit(was) or !git_source.isCommit(onto))
            try say.fail(c.io, "{s} would move {s}'s pin from {s}, and a pin at no commit is no tree its runs can be held to: pin a commit of it, land that, and release once its runs are green", .{ tag, dependency.name, from_url });
        if (try pins.moved(dependency.name, was, onto)) |why|
            try say.fail(c.io, "{s} would move {s}'s pin from {s} onto {s} cut, and is proved by runs that ran with the first: {s}. Pin {s} there, land it, and release once its runs are green", .{ tag, dependency.name, was[0..12], onto[0..12], why, onto[0..12] });
    };
}

/// What a train's plan builds of one member, once its turn in the plan has read it: its
/// tidy's dry run, then, where it releases, its release commit in a copy (`carCopy`), made
/// from these, with the members not released before it at its pins (`planned`).
const PlanBuild = struct {
    planned: Context,
    after_text: []const u8,
    log: []const u8,
    shipped: []const []const u8,
    version: ?std.SemanticVersion,
    at: Cut,
    reaches: []const []const u8,
};

/// What a member's build in a plan is handed (`planMember`), as a file: the files beside it
/// hold the manifest the train tidies (`build.zig.zon`) and its CHANGELOG.md.
const PlanSpec = struct {
    name: []const u8,
    shipped: []const []const u8,
    version: ?[]const u8,
    under_way: bool,
    kept: []const u8,
    reaches: []const []const u8,
};

/// A plan's spec as the JSON its member build reads (`planMember`).
fn planText(a: std.mem.Allocator, spec: PlanSpec) ![]const u8 {
    var out: Io.Writer.Allocating = .init(a);
    try strand.json.write(&out.writer, spec, .{});
    return out.written();
}

/// The variable a plan's member build is told its share of the train's jobs by, which it
/// builds with (`-j`): named by bay for its own children, never a person's.
const build_jobs_variable = "BAY_TRAIN_BUILD_JOBS";

/// Where a plan's member build is told its share: bay's own variables and that of the tool its
/// steps run (`planBuilds`). How many run at once, nothing of what is built, so the key of what a
/// build is made of (`Proven.inputs`) leaves them out.
const job_share_variables = [_][]const u8{ build_jobs_variable, each.jobs_variable, "PREFLIGHT_JOBS" };

/// The variables a copy's build reads, which a train's plan keys it on (`Proven.inputs`), as Go
/// keys on its GO* variables: bay's (`BAY`, the bay the build runs, and `BAY_*`), preflight's
/// (`PREFLIGHT_*`) and Zig's (`ZIG`, `ZIG_*`), but the share of the train's jobs. The others
/// either bay or preflight reads choose no part of what is built: `PATH` finds the Zig, keyed by
/// the version it says; `HOME`, `USERPROFILE`, `XDG_*`, `APPDATA` and `LOCALAPPDATA` place
/// bay's data and the caches, whose contents go by their hashes; `GITHUB_*` are a hosted
/// job's and GitHub's API's; and a shell's own (`TERM`, `SHLVL`, `PWD`, an agent's socket)
/// change from one shell to the next and are read by none.
const keyed_variables = struct {
    const names = [_][]const u8{ "BAY", "ZIG" };
    const prefixes = [_][]const u8{ "BAY_", "PREFLIGHT_", "ZIG_" };
};

/// Whether a train's plan keys a copy on the variable `name` (`keyed_variables`).
fn keyed(name: []const u8) bool {
    for (job_share_variables) |share| if (std.mem.eql(u8, name, share)) return false;
    for (keyed_variables.names) |one| if (std.mem.eql(u8, name, one)) return true;
    for (keyed_variables.prefixes) |prefix| if (std.mem.startsWith(u8, name, prefix)) return true;
    return false;
}

test "a train's plan keys a copy on bay's, preflight's and Zig's variables, but the share of the train's jobs" {
    for ([_][]const u8{ "BAY", "BAY_TRAIN_PINNED", "PREFLIGHT_TIER", "ZIG", "ZIG_GLOBAL_CACHE_DIR" }) |name| try std.testing.expect(keyed(name));
    for ([_][]const u8{ "BAY_TRAIN_BUILD_JOBS", "BAY_JOBS", "PREFLIGHT_JOBS", "TERM", "SHLVL", "PWD", "SSH_AUTH_SOCK", "PATH", "HOME", "ZIGGY", "BAYS" }) |name| try std.testing.expect(!keyed(name));
}

/// How many member builds a plan runs at once out of `jobs`, and each one's share of them:
/// four jobs a build at least, so a build compiles in parallel, and every job shared out.
fn planWidth(jobs: usize, members: usize) struct { width: usize, share: usize } {
    const width = @max(1, @min(members, jobs / 4));
    return .{ .width = width, .share = @max(1, jobs / width) };
}

/// The plan's member builds (`PlanBuild`), at once as the train's jobs allow, each once the
/// batch members it needs have built, a member whose need failed skipped: each a bay of its
/// own (`planMember`), its output written whole, in train order. Any that fails stops the
/// plan, every one named.
fn planBuilds(c: Context, cars: []const each.Car, builds: []const PlanBuild, kept: []const u8, jobs: usize) !void {
    const sized = planWidth(jobs, builds.len);
    const share = try c.a.print("{d}", .{sized.share});
    const bay = c.environ.get("BAY").?; // safe: main sets BAY before any command
    const tasks = try c.a.alloc(each.Task, builds.len);
    for (tasks, builds, cars) |*task, build, car| {
        const directory = try std.Io.Dir.path.join(c.a, &.{ car.directory, ".zig-cache", "bay", "plan" });
        try Io.Dir.cwd().createDirPath(c.io, directory);
        var dir = try Io.Dir.cwd().openDir(c.io, directory, .{});
        defer dir.close(c.io);
        try dir.writeFile(c.io, .{ .sub_path = "build.zig.zon", .data = build.after_text });
        try dir.writeFile(c.io, .{ .sub_path = "CHANGELOG.md", .data = build.log });
        const spec: PlanSpec = .{
            .name = car.name,
            .shipped = build.shipped,
            .version = if (build.version) |v| try c.a.print("{f}", .{v}) else null,
            .under_way = build.at == .under_way,
            .kept = kept,
            .reaches = build.reaches,
        };
        try dir.writeFile(c.io, .{ .sub_path = "spec.json", .data = try planText(c.a, spec) });
        const environ = try c.a.create(std.process.Environ.Map);
        environ.* = try build.planned.environ.clone(c.a);
        // Its share, which it builds with, and which the tools it runs read as theirs.
        for (job_share_variables) |name| try environ.put(name, share);
        task.* = .{ .directory = car.directory, .name = car.name, .needs = car.needs, .argv = try c.a.dupe([]const u8, &.{ bay, "release", "--plan-member", try std.Io.Dir.path.join(c.a, &.{ directory, "spec.json" }) }), .environ = environ };
    }
    try say.out(c.io, "the members built at once, {d} at most, {d} jobs each:\n", .{ sized.width, sized.share });
    const ended = try each.tasks(c.io, c.a, c.environ, tasks, sized.width);
    var failed: std.ArrayList([]const u8) = .empty;
    for (ended, cars) |end, car| if (end.outcome != .ok) try failed.append(c.a, car.name);
    if (failed.items.len != 0) try say.fail(c.io, "{s}: not built in the plan, as said above, so the train would stop there", .{try listed(c.a, failed.items)});
}

/// A train's plan's build of one member, run by `planBuilds` in the member as a bay of its own:
/// its tidy's dry run (and the `generate` step after), then, where it releases, its release
/// commit made in a copy and built (`carCopy`), from the spec at `path` and the files beside it.
pub fn planMember(c: Context, path: []const u8) !void {
    // The files the plan wrote, beside the spec.
    var plan = c;
    plan.package = std.Io.Dir.path.dirname(path) orelse ".";
    const text = try read(plan, std.Io.Dir.path.basename(path)) orelse try say.fail(c.io, "no plan at {s}", .{path});
    const spec = try strand.json.parseLeaky(PlanSpec, c.a, text, .{});
    const after_text = try read(plan, "build.zig.zon") orelse try say.fail(c.io, "no build.zig.zon beside {s}", .{path});
    const log = try read(plan, "CHANGELOG.md") orelse try say.fail(c.io, "no CHANGELOG.md beside {s}", .{path});
    // What the train runs in it, run as a dry run (its tidy, and the `generate` step after),
    // then the steps it takes, so a clash shows before the first car moves.
    bayIn(c, &.{ "tidy", "--dry-run" }) catch |err| switch (err) {
        error.Reported => try say.fail(c.io, "{s}: bay tidy fails there, so the train would stop at it", .{spec.name}),
        else => return err,
    };
    const v = changelog.parseVersion(spec.version orelse return) orelse try say.fail(c.io, "{s}: the plan's version {s} is not major.minor.patch", .{ spec.name, spec.version.? });
    try carCopy(c, spec.name, after_text, log, spec.shipped, v, .{ .directory = spec.kept, .reaches = spec.reaches }, if (spec.under_way) .under_way else .cut);
}

/// What the run refuses of a member's release history, refused in the plan before anything
/// moves (`land`): a CHANGELOG releasing another version than the manifest's, a tag here that
/// the remote lacks, and a release under way with entries waiting in [Unreleased], which it
/// takes in its own section.
fn refusedAsRun(c: Context, name: []const u8, history: History, current: std.SemanticVersion, unreleased_empty: bool, remote: []const u8) !void {
    if (history.newest) |n| if (n.order(current) != .eq)
        try say.fail(c.io, "{s}: build.zig.zon's .version is {f} and CHANGELOG.md's newest release is {f}, so the train would stop at it", .{ name, current, n });
    if (history.here != null and history.there == null)
        try say.fail(c.io, "{s}: {s} is tagged here and not on {s}, so the train would stop at it: push the tag or delete it", .{ name, history.tag, remote });
    if (history.newest != null and history.there == null and !unreleased_empty)
        try say.fail(c.io, "{s}: CHANGELOG.md releases {f}, which no tag names yet, and its [Unreleased] section lists entries, so the train would stop at it: a release under way takes its fixes in its own section, so move them under [{f}]", .{ name, current, current });
}

/// The plan's closing pass: a development pin left out of the order, on a member after it. Its
/// tidy runs as the closing pass runs it, every member the train releases at its tree, so what
/// its `generate` refuses with the new release (a config key a new preflight no longer knows)
/// stops the plan, not the train after its releases are pushed. `versions` are the releases the
/// plan makes, `developed_with` each member's development pins once tidied.
fn closingPlan(c: Context, cars: []const each.Car, versions: []const ?std.SemanticVersion, developed_with: []const []const manifest.Dependency, no_push: bool) !void {
    const all_released = try c.a.alloc(bool, cars.len);
    for (all_released, versions) |*released, v| released.* = v != null;
    for (cars, developed_with) |car, dev| {
        var closing = false;
        for (cars, versions) |later, version| {
            const v = version orelse continue;
            if (!pinned(dev, later.name) or std.mem.eql(u8, later.name, car.name)) continue;
            for (car.needs) |need| {
                if (std.mem.eql(u8, cars[need].name, later.name)) break;
            } else {
                try say.out(c.io, "then {s} develops with {s} {f}, checked here and pushed with no tag{s}\n", .{ car.name, later.name, v, if (no_push) ", once the batch is landed" else "" });
                closing = true;
            }
        }
        if (!closing) continue;
        bayIn(try pinnedFor(c, cars, car, all_released), &.{ "tidy", "--dry-run" }) catch |err| switch (err) {
            error.Reported => try say.fail(c.io, "{s}: its closing re-pin would stop the train there, once the releases before it are tagged and pushed: bay tidy fails with the trees they are made from", .{car.name}),
            else => return err,
        };
    }
}

/// Whether one of `held` is at `commit`.
fn heldAt(held: []const Hold, commit: []const u8) bool {
    for (held) |hold| if (std.mem.eql(u8, hold.commit, commit)) return true;
    return false;
}

fn pinned(dependencies: []const manifest.Dependency, name: []const u8) bool {
    for (dependencies) |dependency| if (std.mem.eql(u8, dependency.name, name)) return true;
    return false;
}

/// `pin` in `list` in place of what names `name`, or added.
fn put(a: std.mem.Allocator, list: *std.ArrayList([]const u8), name: []const u8, pin: []const u8) !void {
    for (list.items) |*item| if (std.mem.startsWith(u8, item.*, name) and item.*.len > name.len and item.*[name.len] == ' ') {
        item.* = pin;
        return;
    };
    try list.append(a, pin);
}

/// `name version` of each normal dependency whose version a train's re-pins would move, as its
/// run names them (`committed`): moved by the tidy (`after` against `before`), or a member
/// before it the plan releases (`versions`, of `cars`, by `needs`) at another version than
/// `before` pins it.
fn movedVersions(a: std.mem.Allocator, before: []const manifest.Dependency, after: []const manifest.Dependency, cars: []const each.Car, needs: []const usize, versions: []const ?std.SemanticVersion) ![]const []const u8 {
    var out = try moved(a, before, after, .version);
    for (needs) |need| {
        const v = versions[need] orelse continue;
        const name = cars[need].name;
        const was = for (before) |dependency| {
            if (!std.mem.eql(u8, dependency.name, name)) continue;
            break switch (dependency.source) {
                .remote => |remote| if (manifest.named(remote.hash)) |n| n.version else null,
                .path => null,
            };
        } else continue;
        if (was) |w| if (w.order(v) == .eq) continue;
        try put(a, &out, name, try a.print("{s} {f}", .{ name, v }));
    }
    return out.items;
}

/// `name version` of each dependency `after` pins at another hash than `before`; with `.pin`,
/// also at another URL (another commit of the same content, as a merge that changes no file
/// makes: a re-pin, which its commit names); with `.version`, only those it pins at another
/// version (a pin moved to another commit of the same version, a release under way's fix, is no
/// re-pin a CHANGELOG names).
fn moved(a: std.mem.Allocator, before: []const manifest.Dependency, after: []const manifest.Dependency, which: enum { hash, pin, version }) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    for (after) |dependency| {
        const now = switch (dependency.source) {
            .remote => |remote| remote,
            .path => continue,
        };
        const was = for (before) |old| {
            if (std.mem.eql(u8, old.name, dependency.name)) break switch (old.source) {
                .remote => |remote| remote,
                .path => null,
            };
        } else null;
        if (was) |old| {
            const same_place = which != .pin or std.mem.eql(u8, old.url, now.url);
            if (std.mem.eql(u8, old.hash, now.hash) and same_place) continue;
            if (which == .version) if (manifest.named(old.hash)) |o| if (manifest.named(now.hash)) |n| if (o.version.order(n.version) == .eq) continue;
        }
        const named = manifest.named(now.hash) orelse {
            try out.append(a, dependency.name);
            continue;
        };
        try out.append(a, try a.print("{s} {f}", .{ dependency.name, named.version }));
    }
    return out;
}

/// `YYYY-MM-DD` of the current UTC day, which a release is dated with.
fn today(a: std.mem.Allocator, io: Io) ![]const u8 {
    const day = (try almanac.instant.toDateTime(almanac.now(io), .utc)).date;
    var out: Io.Writer.Allocating = .init(a);
    try day.format(&out.writer);
    return out.written();
}

/// "a", "a and b", "a, b and c".
fn listed(a: std.mem.Allocator, items: []const []const u8) ![]const u8 {
    aegis.assert.invariant(items.len != 0, "a re-pin names what moved");
    if (items.len == 1) return items[0];
    return a.print("{s} and {s}", .{ try std.mem.join(a, ", ", items[0 .. items.len - 1]), items[items.len - 1] });
}

test "re-pins are listed as a sentence" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("x 1.0.0", try listed(a, &.{"x 1.0.0"}));
    try std.testing.expectEqualStrings("x 1.0.0, y 0.2.0 and z 0.3.1", try listed(a, &.{ "x 1.0.0", "y 0.2.0", "z 0.3.1" }));
}

test "a re-pin onto another commit of the same content is named by what moved" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const preflight: []const manifest.Dependency = &.{.{ .name = "preflight", .source = .{ .remote = .{
        .url = "git+https://github.com/o/preflight#ee424dd85c1e5cbaa292bb8f7b30ef8733332282",
        .hash = "preflight-0.19.0-LX1ZwjAOIQAq0Q4Wj74l0EOsJIlz40zk71zn378AmvC2",
    } } }};
    const hash = "glint-0.9.0-3jcpofnwFgAVSrHDJhcIADulCVtPcboHqFaVO8fKDkPK";
    const pinned_before: []const manifest.Dependency = &.{.{ .name = "glint", .source = .{ .remote = .{ .url = "git+https://github.com/o/glint?ref=v0.9.0#f77f17f6712d66cb5392bb25d3c099b7fc0df905", .hash = hash } } }};
    // A merge that changes no file: the same content, so the same hash, at another commit.
    const pinned_after: []const manifest.Dependency = &.{.{ .name = "glint", .source = .{ .remote = .{ .url = "git+https://github.com/o/glint?ref=v0.9.0#806ba97f16e78de3442ef35eebe3f61a17cad562", .hash = hash } } }};
    const before: manifest.Manifest = .{ .name = "gantry", .minimum_zig_version = null, .normal = pinned_before, .dev = preflight };
    const after: manifest.Manifest = .{ .name = "gantry", .minimum_zig_version = null, .normal = pinned_after, .dev = preflight };
    try std.testing.expectEqualStrings("Pin glint 0.9.0", try repinMessage(a, before, after));
    // Nothing pinned moved: what the build makes from the pins, made again.
    try std.testing.expectEqualStrings("What the build makes from the pins, made again", try repinMessage(a, before, before));
}

test "a tool that moves is named in the CHANGELOG as what the package is developed with, apart from what it ships, and in the commit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at = struct {
        fn of(al: std.mem.Allocator, name: []const u8, version: []const u8) ![]const manifest.Dependency {
            const ending: [44]u8 = @splat('A');
            return al.dupe(manifest.Dependency, &.{.{ .name = name, .source = .{ .remote = .{
                .url = try al.print("git+https://github.com/o/{s}?ref=v{s}#806ba97f16e78de3442ef35eebe3f61a17cad562", .{ name, version }),
                .hash = try al.print("{s}-{s}-{s}", .{ name, version, &ending }),
            } } }});
        }
    }.of;
    const before: manifest.Manifest = .{ .name = "gantry", .minimum_zig_version = null, .normal = try at(a, "glint", "0.9.0"), .dev = try at(a, "shakedown", "0.8.0"), .tools = try at(a, "preflight", "0.24.0") };
    var after = before;
    after.tools = try at(a, "preflight", "0.24.1");
    const moved_alone = try movedEntries(a, before, after);
    try std.testing.expectEqual(1, moved_alone.len);
    try std.testing.expectEqualStrings("- Developed with preflight 0.24.1.", moved_alone[0]);
    try std.testing.expectEqualStrings("Pin preflight 0.24.1", try repinMessage(a, before, after));
    after.normal = try at(a, "glint", "0.9.1");
    after.dev = try at(a, "shakedown", "0.8.1");
    const every = try movedEntries(a, before, after);
    try std.testing.expectEqual(2, every.len);
    try std.testing.expectEqualStrings("- Pins glint 0.9.1.", every[0]);
    try std.testing.expectEqualStrings("- Developed with preflight 0.24.1.", every[1]);
    try std.testing.expectEqualStrings("Pin glint 0.9.1, shakedown 0.8.1 and preflight 0.24.1", try repinMessage(a, before, after));
}

test "a checked commit is recorded per repository and tag in bay's data directory, and forgotten once landed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const here = try gatedPath(a, data, "/work/one/.git", "v0.2.0");
    const there = try gatedPath(a, data, "/work/two/.git", "v0.2.0");
    try std.testing.expect(!std.mem.eql(u8, here, there));
    try std.testing.expect(std.mem.startsWith(u8, here, data));
    try std.testing.expect(try recorded(std.testing.io, a, here) == null);
    try record(std.testing.io, here, "0123456789abcdef0123456789abcdef01234567");
    const checked = (try recorded(std.testing.io, a, here)).?;
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", checked.commit);
    try std.testing.expectEqual(null, checked.hash);
    // A held one has its package's hash on a second line.
    try record(std.testing.io, here, "0123456789abcdef0123456789abcdef01234567\nb-0.2.0-hash\n");
    const held = (try recorded(std.testing.io, a, here)).?;
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", held.commit);
    try std.testing.expectEqualStrings("b-0.2.0-hash", held.hash.?);
    // Another repository's gate says nothing of this one.
    try std.testing.expect(try recorded(std.testing.io, a, there) == null);
    try forget(std.testing.io, here);
    try forget(std.testing.io, here);
    try std.testing.expect(try recorded(std.testing.io, a, here) == null);
}

test "a train's plan shares its jobs out among the member builds it runs at once, four a build at least" {
    try std.testing.expectEqual(3, planWidth(13, 20).width);
    try std.testing.expectEqual(4, planWidth(13, 20).share);
    try std.testing.expectEqual(1, planWidth(2, 5).width);
    try std.testing.expectEqual(2, planWidth(2, 5).share);
    try std.testing.expectEqual(3, planWidth(64, 3).width);
    try std.testing.expectEqual(21, planWidth(64, 3).share);
    try std.testing.expectEqual(1, planWidth(1, 1).share);
}
