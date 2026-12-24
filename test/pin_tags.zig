//! A pin that names a version tag beside its commit is held to it, a development pin too: the
//! repository has that tag, at that commit. `bay release`, a train's plan and `bay audit` each
//! refuse one that is not, and take the same commit pinned with no tag named.
//! An upstream with no manifest names its tags as it likes, and is held to the tag it is at.
const std = @import("std");
const fixture = @import("fixture.zig");
const worlds = @import("release_world.zig");
const World = worlds.World;
const refused = fixture.refused;
const succeeded = fixture.succeeded;

/// `said` is in the command's output (a refusal's error, an audit's finding), which is shown
/// where it is not.
fn expectSaid(result: std.process.RunResult, said: []const u8) !void {
    for ([_][]const u8{ result.stdout, result.stderr }) |text| if (std.mem.find(u8, text, said) != null) return;
    std.debug.print("expected \"{s}\" in:\n{s}{s}", .{ said, result.stdout, result.stderr });
    return error.TestExpectedSaid;
}

/// user develops with shakedown at an untagged commit, its hash true: the allowance of
/// development pins at a commit takes it. Returns that commit.
fn pinnedAtCommit(w: *World) ![]const u8 {
    try w.package("shakedown", "0.6.0", "");
    try w.change("shakedown", "### Added\n\n- A thing to come.\n");
    try w.git("shakedown", &.{ "push", "--quiet", "origin", "main" });
    try w.package("user", "0.1.0", "");
    try worlds.setPolicy(w, "user", "shared");
    try w.change("user", "### Fixed\n\n- A fix.\n");
    const commit = try w.head("shakedown");
    try std.testing.expect(succeeded(try w.f.bay("user", &.{ "add", "--dev", try w.f.a.print("{s}#{s}", .{ try w.pinUrl("shakedown"), commit }) })));
    try landed(w, "Develop with shakedown at a commit");
    return commit;
}

fn landed(w: *World, message: []const u8) !void {
    try w.git("user", &.{ "add", "." });
    try w.git("user", &.{ "commit", "--quiet", "-m", message });
    try w.git("user", &.{ "push", "--quiet", "origin", "main" });
}

/// user's pin of `commit` names `tag` beside it, or none, in place of what it named.
fn named(w: *World, commit: []const u8, tag: ?[]const u8) !void {
    const text = try w.read("user", "build.zig.zon");
    const url = try w.pinUrl("shakedown");
    const from = std.mem.find(u8, text, url).? + url.len;
    const to = std.mem.findPos(u8, text, from, commit).?;
    const beside = if (tag) |t| try w.f.a.print("?ref={s}#", .{t}) else "#";
    try w.f.write("user", "build.zig.zon", try std.mem.concat(w.f.a, u8, &.{ text[0..from], beside, text[to..] }));
}

test "a development pin that names a tag its repository has not, or has at another commit, is refused by a release, a train's plan and an audit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    const commit = try pinnedAtCommit(&w);
    try w.f.write(".", "bay.work", ".{ .members = .{\"user\"} }\n");
    const commands = [_]struct { []const u8, []const []const u8 }{
        .{ "user", &.{ "release", "--dry-run" } },
        .{ ".", &.{ "--workspace", "release", "--dry-run" } },
        .{ "user", &.{"audit"} },
    };
    // A tag the repository has not, and one it has at its release, before the pinned commit.
    for ([_][]const u8{ "v0.20.0", "v0.6.0", "refs/tags/v0.20.0" }) |tag| {
        try named(&w, commit, tag);
        try landed(&w, try w.f.a.print("Name {s}", .{tag}));
        for (commands) |command| {
            const dir, const args = command;
            const refusal = try w.f.bay(dir, args);
            try std.testing.expect(refused(refusal));
            const bare = if (std.mem.startsWith(u8, tag, "refs/tags/")) tag["refs/tags/".len..] else tag;
            try expectSaid(refusal, try w.f.a.print("shakedown (a Zig package: {s} is no tag at {s} on its repository)", .{ bare, commit[0..12] }));
        }
    }
    // The commit alone claims no release: each takes it.
    try named(&w, commit, null);
    try landed(&w, "Name no tag");
    for (commands) |command| try std.testing.expect(succeeded(try w.f.bay(command[0], command[1])));
    // The tag, once it is at the commit, is true.
    try w.git("shakedown", &.{ "tag", "v0.6.1", commit });
    try w.git("shakedown", &.{ "push", "--quiet", "origin", "v0.6.1" });
    try named(&w, commit, "v0.6.1");
    try landed(&w, "Name the tag at the commit");
    for (commands) |command| try std.testing.expect(succeeded(try w.f.bay(command[0], command[1])));
}

test "an upstream with no manifest is released at a tag of any name at its commit, and refused at a branch, a tag at another commit, no tag, and a name a branch and a tag share at two commits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // The upstream: a repository of one file and no build.zig.zon, two commits, its tags at the
    // second and named as upstreams name theirs, one of them annotated.
    try w.f.tmp.dir.createDirPath(w.f.io, "upstream");
    try w.git("upstream", &.{ "init", "--quiet", "--initial-branch=main" });
    for ([_][]const u8{ "1", "2" }) |body| {
        try w.f.write("upstream", "upstream.h", body);
        try w.git("upstream", &.{ "add", "." });
        try w.git("upstream", &.{ "commit", "--quiet", "-m", body });
    }
    const commit = try w.head("upstream");
    const earlier = try w.out("upstream", &.{ "rev-parse", "HEAD~1" });
    for ([_][]const u8{ "v1.15", "both", "same", "v2.0.0" }) |tag| try w.git("upstream", &.{ "tag", tag });
    try w.git("upstream", &.{ "tag", "--annotate", "--message", "Annotated", "VER-2-13" });
    for ([_][]const u8{ "both", "v2.0.0" }) |branch| try w.git("upstream", &.{ "branch", branch, earlier });
    try w.git("upstream", &.{ "branch", "same" });
    try w.git(".", &.{ "clone", "--quiet", "--mirror", try w.path("upstream"), try w.path("remotes/upstream.git") });
    try w.package("user", "0.1.0", "");
    try w.change("user", "### Fixed\n\n- A fix.\n");
    const at = try w.pinUrl("upstream");
    const alone = try w.f.a.print("{s}#{s}", .{ at, commit });
    try std.testing.expect(succeeded(try w.f.bay("user", &.{ "add", "--name", "upstream", alone })));
    const manifest = try w.read("user", "build.zig.zon");
    try std.testing.expect(std.mem.find(u8, manifest, "\"N-V-") != null);

    const both = "upstream (no Zig package: {s} is both a branch and a tag of its repository, at two commits, ";
    const cases = [_]struct { ref: []const u8, commit: []const u8, said: ?[]const u8 }{
        .{ .ref = "v1.15", .commit = commit, .said = null },
        .{ .ref = "VER-2-13", .commit = commit, .said = null },
        .{ .ref = "same", .commit = commit, .said = null },
        .{ .ref = "v1.15", .commit = earlier, .said = try a.print("upstream (no Zig package: v1.15 is a tag at {s} on its repository, not at {s}", .{ commit[0..12], earlier[0..12] }) },
        // The annotated tag itself is no commit: it is at the commit it peels to.
        .{ .ref = "VER-2-13", .commit = try w.out("upstream", &.{ "rev-parse", "VER-2-13" }), .said = try a.print("VER-2-13 is a tag at {s} on its repository, not at ", .{commit[0..12]}) },
        .{ .ref = "both", .commit = commit, .said = try a.print(both, .{"both"}) },
        .{ .ref = "both", .commit = earlier, .said = try a.print(both, .{"both"}) },
        .{ .ref = "v2.0.0", .commit = commit, .said = try a.print(both, .{"v2.0.0"}) },
        .{ .ref = "gone", .commit = commit, .said = "upstream (no Zig package: gone is no tag of its repository" },
    };
    // A tag's name and its whole ref are one answer.
    for (cases) |case| for ([_][]const u8{ "", "refs/tags/" }) |whole|
        try releasedAt(&w, manifest, alone, try a.print("{s}?ref={s}{s}#{s}", .{ at, whole, case.ref, case.commit }), case.said);
    try releasedAt(&w, manifest, alone, try a.print("{s}?ref=main#{s}", .{ at, commit }), "upstream (no Zig package, at main, which moves: ");
    try releasedAt(&w, manifest, alone, try a.print("{s}?ref=refs/heads/same#{s}", .{ at, commit }), "upstream (no Zig package, at refs/heads/same, which moves: ");
    try releasedAt(&w, manifest, alone, try a.print("{s}?ref=v1.15#{s}", .{ at, commit[0..12] }), "upstream (no Zig package, at v1.15, which moves: ");
}

/// A dry run of user's release with `url` in place of the pin `alone` of `manifest`: taken, or
/// refused with `said`.
fn releasedAt(w: *World, manifest: []const u8, alone: []const u8, url: []const u8, said: ?[]const u8) !void {
    try w.f.write("user", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, manifest, alone, url));
    try landed(w, url);
    const ran = try w.f.bay("user", &.{ "release", "--dry-run" });
    errdefer std.debug.print("at {s}\n", .{url});
    if (said) |refusal| {
        try std.testing.expect(refused(ran));
        try expectSaid(ran, refusal);
    } else try std.testing.expect(succeeded(ran));
}

test "a train's plan holds a member it pushes with no tag to the tags its pins name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // user has nothing to release: the train moves its development pin of tool, and no pin of
    // shakedown, which is no member.
    const commit = try pinnedAtCommit(&w);
    try w.f.write("user", "CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - 2026-01-01\n\n### Added\n\n- First.\n");
    try w.package("tool", "0.1.0", "");
    try worlds.setPolicy(&w, "tool", "shared");
    try std.testing.expect(succeeded(try w.f.bay("user", &.{ "add", "--dev", try w.f.a.print("{s}?ref=v0.1.0", .{try w.pinUrl("tool")}) })));
    try w.change("tool", "### Fixed\n\n- A fix.\n");
    try w.git("tool", &.{ "push", "--quiet", "origin", "main" });
    try w.f.write(".", "bay.work", ".{ .members = .{ \"tool\", \"user\" } }\n");
    const plan: []const []const u8 = &.{ "--workspace", "release", "--dry-run" };
    try named(&w, commit, "v0.20.0");
    try landed(&w, "Name a tag to come");
    const refusal = try w.f.bay(".", plan);
    try std.testing.expect(refused(refusal));
    try expectSaid(refusal, "shakedown (a Zig package: v0.20.0 is no tag at ");
    try expectSaid(refusal, "user: the train would stop at it, at its pins, before it releases");
    try named(&w, commit, null);
    try landed(&w, "Name no tag");
    const taken = try w.f.bay(".", plan);
    try std.testing.expect(succeeded(taken));
    try expectSaid(taken, "user 0.1.0: nothing to release; develops with tool 0.1.1, checked here and pushed with no tag");
}

test "the allowance of development pins at a commit ends by itself, once both tools are tagged at the releases that end it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    _ = try pinnedAtCommit(&w);
    try w.package("preflight", "0.19.0", "");
    try std.testing.expect(succeeded(try w.f.bay("user", &.{ "add", "--dev", try w.f.a.print("{s}#{s}", .{ try w.pinUrl("preflight"), try w.head("preflight") }) })));
    try landed(&w, "Develop with both tools at a commit");
    // Each release of a tool, and what the allowance then waits for: releases before the ones
    // that end it end nothing.
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "shakedown", "v0.7.0", "allowed until preflight 0.20.0 and shakedown 0.8.0 are released" },
        .{ "shakedown", "v0.8.0", "allowed until preflight 0.20.0 is released" },
    }) |step| {
        const tool, const tag, const waits = step;
        try w.git(tool, &.{ "tag", tag });
        try w.git(tool, &.{ "push", "--quiet", "origin", tag });
        const taken = try w.f.bay("user", &.{ "release", "--dry-run" });
        try std.testing.expect(succeeded(taken));
        try expectSaid(taken, waits);
    }
    try w.git("preflight", &.{ "tag", "v0.20.0" });
    try w.git("preflight", &.{ "push", "--quiet", "origin", "v0.20.0" });
    const ended = try w.f.bay("user", &.{ "release", "--dry-run" });
    try std.testing.expect(refused(ended));
    for ([_][]const u8{ "shakedown (a Zig package at ", "preflight (a Zig package at ", "pinned at no release" }) |said| try expectSaid(ended, said);
}

test "an audit reads the newest release of a package pinned by a GitHub archive from the repository the archive comes from, and names one whose URL names no repository" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    var fake: worlds.FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    // Both packages are in Zig's store under the hash their pin names, so neither URL is fetched.
    const archive = "https://github.com/o/lib/archive/refs/tags/v0.1.0.tar.gz";
    const elsewhere = "https://example.invalid/blob-0.1.0.tar.gz";
    var pins: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "lib", "blob" }, [_][]const u8{ archive, elsewhere }) |name, url| {
        try w.f.package(name, name, "0.1.0", "", &.{}, "");
        const pin = try w.f.pin(name, name);
        const at = try fixture.Fixture.fileUrl(a, try std.fs.path.join(a, &.{ w.f.root, name }));
        try pins.appendSlice(a, try std.mem.replaceOwned(u8, a, pin, at, url));
    }
    try w.f.application("app", pins.items, &.{}, "pub fn main() void {}");
    const audited = try fake.bay(&w, "app", &.{"audit"}, "", &.{.{ .status = .ok, .body = "[]" }});
    // github.com is out of the tests' reach: that it was asked for lib's releases is what shows,
    // and what they retract is not known, which no audit passes.
    try std.testing.expect(refused(audited));
    try expectSaid(audited, "https://github.com/o/lib/info/refs");
    try expectSaid(audited, "whether it retracts the version selected is not known: lib");
    try expectSaid(audited, "which its URL does not name; not read for blob");
    try expectSaid(audited, "no advisory or retraction read holds a selected version");
}
