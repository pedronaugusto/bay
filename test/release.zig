//! `bay release` of one package end to end: the release cut, gated and pushed
//! with its tag at once; every refusal, each leaving the branch and the remote as
//! they were; a red gate; two branches adding lines under one group rebased with
//! no conflict; a release interrupted after its commit and after its push,
//! finished or refused, never a tag on a commit no gate passed; a machine gating
//! beside this one; a release only to the remote's default branch or the
//! maintenance line of its version; a dry run's copy at the release; `bay pin`
//! onto a dependency's release; the GitHub Release; and the release tier passed
//! on GitHub before the tag, green and red, against a scripted API. A train's run
//! and plan are train.zig's and train_plan.zig's.
const std = @import("std");
const fixture = @import("fixture.zig");
const refused = fixture.refused;
const succeeded = fixture.succeeded;
const release_world = @import("release_world.zig");
const gate_build = release_world.gate_build;
const World = release_world.World;
const contains = release_world.contains;
const today = release_world.today;
const familyPolicy = release_world.familyPolicy;
const refusePushes = release_world.refusePushes;
const FakeGitHub = release_world.FakeGitHub;
const dist_build = release_world.dist_build;
const onGitHub = release_world.onGitHub;
const quietAccount = release_world.quietAccount;

test "a release whose git fails to reach its remote twice, as a network briefly not there, is released at the third try" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    // The ssh git reaches the remote through fails as ssh does with no network, twice.
    try w.f.write(".", "unreached", "2\n");
    try w.f.env.put("SSH_UNREACHED", try w.path("unreached"));
    const released = try w.releaseIn("lib", &.{});
    if (!succeeded(released)) {
        std.debug.print("the release refused:\n{s}\n", .{released.stderr});
        return error.TestUnexpectedResult;
    }
    const commit = try w.head("lib");
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/heads/main"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/tags/v0.1.1"));
    // Both failures were taken as the network's, each run again: none is left.
    try std.testing.expectEqualStrings("0\n", try w.read(".", "unreached"));
}

test "a release cuts the section, gates that commit, and pushes the branch and its tag at once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    // Released from a branch named other than the one it moves on the remote.
    try w.git("lib", &.{ "branch", "-m", "main", "road" });
    const before = try w.head("lib");
    const released = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(released));
    const commit = try w.head("lib");
    try std.testing.expect(contains(released.stderr, try w.f.a.print("v0.1.1's version commit {s} landed on origin/main", .{commit[0..12]})));
    try std.testing.expect(contains(released.stderr, try w.f.a.print("released lib v0.1.1 at {s}: the tag v0.1.1 on origin", .{commit[0..12]})));
    try std.testing.expect(!std.mem.eql(u8, before, commit));
    try std.testing.expectEqualStrings(before, try w.out("lib", &.{ "rev-parse", "HEAD^" }));
    try std.testing.expectEqualStrings("Release v0.1.1", try w.out("lib", &.{ "log", "-1", "--format=%s" }));
    try std.testing.expect(contains(try w.read("lib", "build.zig.zon"), ".version = \"0.1.1\""));
    try std.testing.expect(contains(try w.read("lib", "CHANGELOG.md"), try w.f.a.print("## [Unreleased]\n\n## [0.1.1] - {s}\n\n### Fixed\n\n- A fix.\n\n## [0.1.0]", .{try today(w.f.a)})));
    // The gate saw that commit, once; the remote holds it as main and as the tag, and so does the clone.
    try std.testing.expectEqual(1, try w.gated(commit));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/heads/road"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings(commit, try w.out("lib", &.{ "rev-parse", "v0.1.1^{commit}" }));
    // The tag is annotated, its message the version; no hosted run passed it, so it names none.
    try std.testing.expectEqualStrings("tag", try w.out("lib", &.{ "cat-file", "-t", "v0.1.1" }));
    try std.testing.expectEqualStrings("v0.1.1", try w.out("lib", &.{ "for-each-ref", "--format=%(contents)", "refs/tags/v0.1.1" }));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "for-each-ref", "refs/bay" }));
    // Released, it has nothing more to release.
    const again = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(again));
    try std.testing.expect(contains(again.stderr, "nothing to release"));
    try std.testing.expectEqualStrings(commit, try w.head("lib"));
}

test "a release goes only to the remote's default branch, which a branch with no upstream takes as its upstream" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    const remote_main = try w.remoteAt("lib", "refs/heads/main");
    // A line of its own is refused, its dry run too: releases are one line.
    try w.git("lib", &.{ "checkout", "--quiet", "-b", "line-0.1" });
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const start = try w.head("lib");
    for ([_][]const []const u8{ &.{"--dry-run"}, &.{} }) |args| {
        const off = try w.releaseIn("lib", args);
        try std.testing.expect(refused(off));
        try std.testing.expect(contains(off.stderr, "line-0.1 would go to origin/line-0.1, and a release goes only to origin's default branch, main, or to the maintenance line of the version it is on, line/0.1"));
        try std.testing.expectEqualStrings(start, try w.head("lib"));
        try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/heads/line-0.1"));
        try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
        try std.testing.expectEqualStrings(remote_main, try w.remoteAt("lib", "refs/heads/main"));
    }
    // The default branch with no upstream goes to its own name there, which becomes its upstream.
    try w.git("lib", &.{ "checkout", "--quiet", "main" });
    try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    try w.git("lib", &.{ "branch", "--unset-upstream" });
    const dry = try w.releaseIn("lib", &.{"--dry-run"});
    try std.testing.expect(succeeded(dry));
    try std.testing.expect(contains(dry.stdout, "land it on origin/main"));
    try std.testing.expect(contains(dry.stdout, "which becomes the branch's upstream"));
    // The dry run set nothing.
    try std.testing.expect(!succeeded(try w.f.run("lib", &.{ "git", "config", "--get", "branch.main.remote" })));
    const released = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(released));
    const commit = try w.head("lib");
    try std.testing.expect(contains(released.stderr, "main has origin/main as its upstream now"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/heads/main"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings("origin/main", try w.out("lib", &.{ "rev-parse", "--abbrev-ref", "main@{upstream}" }));
    // From then on it releases as any branch with an upstream does.
    try w.change("lib", "### Fixed\n\n- Another.\n");
    const again = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(again));
    try std.testing.expect(std.mem.find(u8, again.stderr, "as its upstream now") == null);
    try std.testing.expectEqualStrings(try w.head("lib"), try w.remoteAt("lib", "refs/tags/v0.1.2"));
}

test "a maintenance line releases its patches from its own branch, made from its last tag, and never a new line or onto main" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    // The default branch moves on to a new line, 0.2.
    try w.change("lib", "### Breaking\n\n- A new line.\n");
    try std.testing.expect(succeeded(try w.releaseIn("lib", &.{})));
    const main_at = try w.remoteAt("lib", "refs/heads/main");
    // 0.1's line: its branch, made from its last tag.
    try w.git("lib", &.{ "checkout", "--quiet", "-b", "line/0.1", "v0.1.0" });
    try w.git("lib", &.{ "push", "--quiet", "--set-upstream", "origin", "line/0.1" });
    const line_start = try w.head("lib");
    // A change the line cannot take, a new line's, is refused there, its dry run too.
    try w.change("lib", "### Breaking\n\n- Not a patch.\n");
    for ([_][]const []const u8{ &.{"--dry-run"}, &.{} }) |args| {
        const breaking = try w.releaseIn("lib", args);
        try std.testing.expect(refused(breaking));
        try std.testing.expect(contains(breaking.stderr, "line/0.1 is 0.1's maintenance line, which takes patch releases: [Unreleased] makes 0.2.0, a release of another line, made from origin's default branch, main"));
        try std.testing.expectEqualStrings(line_start, try w.remoteAt("lib", "refs/heads/line/0.1"));
    }
    try w.git("lib", &.{ "reset", "--quiet", "--hard", line_start });
    // A fix is the line's next patch: landed and tagged on the line's branch, main untouched.
    try w.change("lib", "### Fixed\n\n- A fix on the old line.\n");
    const dry = try w.releaseIn("lib", &.{"--dry-run"});
    try std.testing.expect(succeeded(dry));
    try std.testing.expect(contains(dry.stdout, "land it on origin/line/0.1"));
    const released = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(released));
    const commit = try w.head("lib");
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/heads/line/0.1"));
    try std.testing.expectEqualStrings(commit, try w.out("lib", &.{ "rev-parse", "v0.1.1^{commit}" }));
    try std.testing.expect((try w.remoteAt("lib", "refs/tags/v0.1.1")).len != 0);
    try std.testing.expectEqualStrings(main_at, try w.remoteAt("lib", "refs/heads/main"));
    // A branch named for a line its version is not on is no line of its.
    try w.git("lib", &.{ "checkout", "--quiet", "-b", "line/0.3" });
    try w.git("lib", &.{ "push", "--quiet", "--set-upstream", "origin", "line/0.3" });
    try w.change("lib", "### Fixed\n\n- Another.\n");
    const other = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(other));
    try std.testing.expect(contains(other.stderr, "line/0.3 would go to origin/line/0.3, and a release goes only to origin's default branch, main, or to the maintenance line of the version it is on, line/0.1"));
}

test "the version is the section's largest change, and a dry run changes nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.package("stable", "1.2.3", "");
    const Case = struct { dir: []const u8, body: []const u8, version: []const u8 };
    for ([_]Case{
        .{ .dir = "lib", .body = "### Added\n\n- More.\n\n### Fixed\n\n- A fix.\n", .version = "0.1.0 -> 0.1.1 (feature)" },
        .{ .dir = "lib", .body = "### Breaking\n\n- Less.\n", .version = "0.1.0 -> 0.2.0 (breaking)" },
        .{ .dir = "lib", .body = "### Removed\n\n- An option.\n", .version = "0.1.0 -> 0.2.0 (breaking)" },
        .{ .dir = "stable", .body = "### Added\n\n- More.\n", .version = "1.2.3 -> 1.3.0 (feature)" },
        .{ .dir = "stable", .body = "### Security\n\n- A check.\n", .version = "1.2.3 -> 1.2.4 (fix)" },
    }) |case| {
        try w.change(case.dir, case.body);
        const start = try w.head(case.dir);
        const dry = try w.releaseIn(case.dir, &.{"--dry-run"});
        try std.testing.expect(succeeded(dry));
        try std.testing.expect(contains(dry.stdout, case.version));
        try std.testing.expect(contains(dry.stdout, "gate it here"));
        try std.testing.expect(contains(dry.stdout, "push the tag v"));
        // Nothing moved: the commit, the tree, the tags, the remote.
        try std.testing.expectEqualStrings(start, try w.head(case.dir));
        try std.testing.expectEqualStrings("", try w.out(case.dir, &.{ "status", "--porcelain" }));
        try std.testing.expectEqual(0, try w.gated(start));
        try w.git(case.dir, &.{ "reset", "--quiet", "--hard", "HEAD^" });
    }
}

test "each refusal names its cause and leaves the branch, the tags and the remote as they were" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const start = try w.head("lib");
    const remote_main = try w.remoteAt("lib", "refs/heads/main");
    const Expect = struct {
        fn refusal(world: *World, said: []const u8, at: []const u8, main: []const u8) !void {
            const result = try world.releaseIn("lib", &.{});
            try std.testing.expect(refused(result));
            try std.testing.expect(contains(result.stderr, said));
            try std.testing.expectEqualStrings(at, try world.head("lib"));
            try std.testing.expectEqualStrings("v0.1.0", try world.out("lib", &.{ "tag", "--list" }));
            try std.testing.expectEqualStrings(main, try world.remoteAt("lib", "refs/heads/main"));
            try std.testing.expectEqualStrings("", try world.remoteAt("lib", "refs/tags/v0.1.1"));
        }
    };
    // A tree with changes.
    try w.f.write("lib", "stray.txt", "x");
    try Expect.refusal(&w, "the tree has changes", start, remote_main);
    try w.f.tmp.dir.deleteFile(w.f.io, "lib/stray.txt");
    // A remote pushed to by anything but SSH.
    try w.git("lib", &.{ "remote", "set-url", "--push", "origin", try w.path("remotes/lib.git") });
    try Expect.refusal(&w, "which is not SSH", start, remote_main);
    try w.git("lib", &.{ "remote", "set-url", "--push", "origin", try w.sshUrl("lib") });
    // HEAD detached, and a branch with no upstream that more than one remote could take.
    try w.git("lib", &.{ "checkout", "--quiet", "--detach" });
    try Expect.refusal(&w, "HEAD is detached", start, remote_main);
    try w.git("lib", &.{ "checkout", "--quiet", "-b", "loose" });
    try w.git("lib", &.{ "remote", "add", "mirror", try w.sshUrl("lib") });
    try Expect.refusal(&w, "loose has no upstream, and more than one remote could take it", start, remote_main);
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/heads/loose"));
    try w.git("lib", &.{ "remote", "remove", "mirror" });
    try w.git("lib", &.{ "checkout", "--quiet", "main" });
    // The manifest and the CHANGELOG at different releases.
    try w.f.write("lib", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("lib", "build.zig.zon"), "\"0.1.0\"", "\"0.1.5\""));
    try w.git("lib", &.{ "commit", "--quiet", "-am", "Hand bump" });
    try Expect.refusal(&w, "build.zig.zon's .version is 0.1.5 and CHANGELOG.md's newest release is 0.1.0", try w.head("lib"), remote_main);
    try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    // An entry under no group.
    try w.change("lib", "- Loose.\n");
    try Expect.refusal(&w, "CHANGELOG.md:5: an entry under no group", try w.head("lib"), remote_main);
    try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    // A pin at no release: a Zig package on a branch, and on a version tag that does not name
    // the pinned commit; one at a release whose hash its URL does not hold; an archive that is
    // no package (an `N-V-` hash) on a branch; and a package that says it is none, at an exact
    // commit, which the hash its URL holds gives away.
    try w.package("dep", "0.1.0", "");
    const package_hash = "dep-0.1.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const plain_hash = "N-V-__8AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const pins = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "?ref=main", try w.head("dep"), package_hash, "dep (a Zig package at main: a package is released at a version tag) pinned at no release" },
        .{ "?ref=v0.1.0", start, package_hash, "dep (a Zig package: v0.1.0 is no tag at " },
        // At the tag, by a hash of other content: Zig would take what its cache held under it
        // (review-1029b m-d).
        .{ "?ref=v0.1.0", try w.head("dep"), package_hash, "dep (its .hash is dep-0.1.0-AAAA" },
        .{ "?ref=main", try w.head("dep"), plain_hash, "dep (no Zig package, at main, which moves" },
        .{ "", try w.head("dep"), plain_hash, "dep (its .hash is N-V-__8AAAA" },
    };
    for (pins) |pin| {
        const ref, const commit, const hash, const said = pin;
        const dev = try w.f.a.print("    .dependencies = .{{}},\n    .dev_dependencies = .{{ .dep = .{{ .url = \"{s}{s}#{s}\", .hash = \"{s}\" }} }},\n", .{ try w.pinUrl("dep"), ref, commit, hash });
        try w.f.write("lib", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("lib", "build.zig.zon"), "    .dependencies = .{},\n", dev));
        try w.git("lib", &.{ "commit", "--quiet", "-am", "Pin dep" });
        try Expect.refusal(&w, said, try w.head("lib"), remote_main);
        try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    }
    // Until shakedown 0.7.0 is released, a development pin at an exact commit passes the rule,
    // named, and goes on to the hash proof (a hash of other content here, refused there); a
    // runtime pin at the same commit is refused, and so is the development pin once 0.7.0 is out.
    try w.package("shakedown", "0.6.0", "");
    const shakedown_commit = try w.head("shakedown");
    const shakedown_hash = "shakedown-0.6.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "dev_dependencies", "development pins at a commit, allowed until shakedown 0.7.0 is released: shakedown at ", "shakedown (its .hash is shakedown-0.6.0-AAAA" },
        .{ "dependencies", "shakedown (a Zig package at main: a package is released at a version tag) pinned at no release", "" },
    }) |case| {
        const key, const named, const then = case;
        const entry = try w.f.a.print(".{{ .shakedown = .{{ .url = \"{s}?ref=main#{s}\", .hash = \"{s}\" }} }}", .{ try w.pinUrl("shakedown"), shakedown_commit, shakedown_hash });
        const zon = try w.f.a.print("    .dependencies = {s},\n    .dev_dependencies = {s},\n", .{
            if (std.mem.eql(u8, key, "dependencies")) entry else ".{}",
            if (std.mem.eql(u8, key, "dev_dependencies")) entry else ".{}",
        });
        try w.f.write("lib", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("lib", "build.zig.zon"), "    .dependencies = .{},\n", zon));
        try w.git("lib", &.{ "commit", "--quiet", "-am", "Pin shakedown at a commit" });
        try Expect.refusal(&w, named, try w.head("lib"), remote_main);
        if (then.len != 0) try Expect.refusal(&w, then, try w.head("lib"), remote_main);
        try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    }
    try w.git("shakedown", &.{ "tag", "v0.7.0" });
    try w.git("shakedown", &.{ "push", "--quiet", "origin", "v0.7.0" });
    const released = try w.f.a.print("    .dependencies = .{{}},\n    .dev_dependencies = .{{ .shakedown = .{{ .url = \"{s}?ref=main#{s}\", .hash = \"{s}\" }} }},\n", .{ try w.pinUrl("shakedown"), shakedown_commit, shakedown_hash });
    try w.f.write("lib", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("lib", "build.zig.zon"), "    .dependencies = .{},\n", released));
    try w.git("lib", &.{ "commit", "--quiet", "-am", "Pin shakedown at a commit" });
    try Expect.refusal(&w, "shakedown (a Zig package at main: a package is released at a version tag) pinned at no release", try w.head("lib"), remote_main);
    try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    // The version to come tagged already, on the remote.
    try w.git(".", &.{ "clone", "--quiet", try w.path("remotes/lib.git"), "other" });
    try w.git("other", &.{ "tag", "v0.1.1" });
    try w.git("other", &.{ "push", "--quiet", "origin", "v0.1.1" });
    const tagged = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(tagged));
    try std.testing.expect(contains(tagged.stderr, "v0.1.1 is on origin already"));
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    try w.git("other", &.{ "push", "--quiet", "origin", ":refs/tags/v0.1.1" });
    // A branch behind its remote.
    try w.f.write("other", "more.txt", "x");
    try w.git("other", &.{ "add", "." });
    try w.git("other", &.{ "commit", "--quiet", "-m", "Elsewhere" });
    try w.git("other", &.{ "push", "--quiet", "origin", "main" });
    try Expect.refusal(&w, "main is behind origin/main", start, try w.remoteAt("other", "refs/heads/main"));
    // Nothing in [Unreleased] is nothing to release, which is no failure.
    try w.git("lib", &.{ "reset", "--quiet", "--hard", "origin/main" });
    const empty = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(empty));
    try std.testing.expect(contains(empty.stderr, "nothing to release"));
}

test "a red gate tags nothing, pushes nothing, and puts the branch back" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.f.write("lib", "red", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const start = try w.head("lib");
    const remote_main = try w.remoteAt("lib", "refs/heads/main");
    const result = try w.releaseIn("lib", &.{});
    // Refused is exit 1, never 0: a script reads the code, not the sentence.
    try std.testing.expect(result.term == .exited and result.term.exited == 1);
    try std.testing.expect(contains(result.stderr, "the gate is red here (its output: "));
    try std.testing.expect(contains(result.stderr, "gate-here.log): nothing was tagged or pushed"));
    // The log holds the red gate's own output.
    try std.testing.expect(contains(try w.read("lib", ".zig-cache/bay/release/gate-here.log"), "error: Red"));
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
    try std.testing.expect(contains(try w.read("lib", "CHANGELOG.md"), "## [Unreleased]\n\n### Fixed\n\n- A fix.\n"));
    try std.testing.expectEqualStrings("v0.1.0", try w.out("lib", &.{ "tag", "--list" }));
    try std.testing.expectEqualStrings(remote_main, try w.remoteAt("lib", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
}

test "two branches adding lines under one group rebase with no conflict, and release as one group" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- Base.\n");
    try w.git("lib", &.{ "push", "--quiet", "origin", "main" });
    try w.git(".", &.{ "clone", "--quiet", try w.path("remotes/lib.git"), "other" });
    // Each adds its line under Fixed, at the same place.
    for ([_][]const u8{ "lib", "other" }, [_][]const u8{ "- Ours.", "- Theirs." }) |dir, line| {
        try w.f.write(dir, "CHANGELOG.md", try std.mem.replaceOwned(u8, w.f.a, try w.read(dir, "CHANGELOG.md"), "- Base.\n", try w.f.a.print("- Base.\n{s}\n", .{line})));
        try w.git(dir, &.{ "commit", "--quiet", "-am", line });
    }
    try w.git("other", &.{ "push", "--quiet", "origin", "main" });
    try w.git("lib", &.{ "fetch", "--quiet", "origin" });
    try w.git("lib", &.{ "rebase", "--quiet", "origin/main" });
    const merged = try w.read("lib", "CHANGELOG.md");
    try std.testing.expect(contains(merged, "- Ours.") and contains(merged, "- Theirs."));
    try std.testing.expect(std.mem.find(u8, merged, "<<<<<<<") == null);
    try std.testing.expect(succeeded(try w.releaseIn("lib", &.{})));
    try std.testing.expect(contains(try w.read("lib", "CHANGELOG.md"), "## [0.1.1]"));
    const released = try w.read("lib", "CHANGELOG.md");
    try std.testing.expectEqual(1, std.mem.count(u8, released, "### Fixed\n\n- Base.\n"));
    try std.testing.expect(contains(released, "- Theirs.") and contains(released, "- Ours."));
    // Without the union driver, git leaves the same rebase in conflict.
    try w.package("plain", "0.1.0", "");
    try w.f.write("plain", ".gitattributes", "");
    try w.change("plain", "### Fixed\n\n- Base.\n");
    try w.git("plain", &.{ "push", "--quiet", "origin", "main" });
    try w.git(".", &.{ "clone", "--quiet", try w.path("remotes/plain.git"), "plain-other" });
    for ([_][]const u8{ "plain", "plain-other" }, [_][]const u8{ "- Ours.", "- Theirs." }) |dir, line| {
        try w.f.write(dir, "CHANGELOG.md", try std.mem.replaceOwned(u8, w.f.a, try w.read(dir, "CHANGELOG.md"), "- Base.\n", try w.f.a.print("- Base.\n{s}\n", .{line})));
        try w.git(dir, &.{ "commit", "--quiet", "-am", line });
    }
    try w.git("plain-other", &.{ "push", "--quiet", "origin", "main" });
    try w.git("plain", &.{ "fetch", "--quiet", "origin" });
    try std.testing.expect(refused(try w.f.run("plain", &.{ "git", "rebase", "--quiet", "origin/main" })));
}

test "a release stopped after its commit or its push is finished, and never tags a commit no gate passed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    const hook = "remotes/lib.git/hooks/pre-receive";
    // A gate that passed and a push the remote refused: the gated commit stays, recorded.
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    try refusePushes(&w, hook);
    const stopped = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(stopped));
    try std.testing.expect(contains(stopped.stderr, "the push to origin failed, and nothing moved there"));
    const commit = try w.head("lib");
    try std.testing.expectEqualStrings("Release v0.1.1", try w.out("lib", &.{ "log", "-1", "--format=%s" }));
    try std.testing.expectEqualStrings(commit, try w.gateRecord("lib", "v0.1.1"));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "for-each-ref", "refs/bay" }));
    try std.testing.expectEqualStrings("v0.1.0", try w.out("lib", &.{ "tag", "--list" }));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
    // A run stopped before its gate ended has no record: the next run gates the commit again,
    // and a ref made by hand where bay once kept the record is no gate passed.
    try w.f.tmp.dir.deleteTree(w.f.io, try w.f.dataDir(&.{"gated"}));
    try w.git("lib", &.{ "update-ref", "refs/bay/gated/v0.1.1", commit });
    try w.f.tmp.dir.deleteFile(w.f.io, hook);
    const resumed = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(resumed));
    try std.testing.expect(contains(resumed.stderr, "v0.1.1 is under way"));
    try std.testing.expectEqual(2, try w.gated(commit));
    try std.testing.expectEqualStrings("", try w.gateRecord("lib", "v0.1.1"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/tags/v0.1.1"));
    // With the record, the next run pushes the gated commit without gating it again.
    try w.change("lib", "### Fixed\n\n- Another fix.\n");
    try refusePushes(&w, hook);
    try std.testing.expect(refused(try w.releaseIn("lib", &.{})));
    const second = try w.head("lib");
    try w.f.tmp.dir.deleteFile(w.f.io, hook);
    const pushed = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(pushed));
    try std.testing.expect(contains(pushed.stderr, "was gated green here; landing it"));
    try std.testing.expectEqual(1, try w.gated(second));
    try std.testing.expectEqualStrings(second, try w.remoteAt("lib", "refs/tags/v0.1.2"));
    // Held with --no-push: gated, recorded, nothing on the remote; the next run pushes it ungated.
    try w.change("lib", "### Fixed\n\n- A held fix.\n");
    const held = try w.releaseIn("lib", &.{"--no-push"});
    try std.testing.expect(succeeded(held));
    try std.testing.expect(contains(held.stderr, "v0.1.3 at"));
    const third = try w.head("lib");
    try std.testing.expectEqualStrings(third, try w.gateRecord("lib", "v0.1.3"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.3"));
    try std.testing.expect(succeeded(try w.releaseIn("lib", &.{})));
    try std.testing.expectEqual(1, try w.gated(third));
    try std.testing.expectEqualStrings(third, try w.remoteAt("lib", "refs/tags/v0.1.3"));
    // Pushed, with the tag here lost before the read-back: the remote's is taken.
    try w.git("lib", &.{ "tag", "--delete", "v0.1.3" });
    const confirmed = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(confirmed));
    try std.testing.expect(contains(confirmed.stderr, "v0.1.3 is on origin at"));
    try std.testing.expectEqualStrings(third, try w.out("lib", &.{ "rev-parse", "v0.1.3^{commit}" }));
    try std.testing.expectEqualStrings("tag", try w.out("lib", &.{ "cat-file", "-t", "v0.1.3" }));
    // A stopped release under a later commit whose entry is under [Unreleased] is refused,
    // naming it; with the entry in the release's own section, the later head is released.
    try w.change("lib", "### Fixed\n\n- A third fix.\n");
    try refusePushes(&w, hook);
    try std.testing.expect(refused(try w.releaseIn("lib", &.{})));
    try w.f.tmp.dir.deleteFile(w.f.io, hook);
    try w.change("lib", "### Fixed\n\n- Later.\n");
    const buried = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(buried));
    try std.testing.expect(contains(buried.stderr, "CHANGELOG.md releases 0.1.4, which no tag names yet, and its [Unreleased] section lists entries"));
    try w.git("lib", &.{ "reset", "--quiet", "--hard", "HEAD~1" });
    const log = try w.read("lib", "CHANGELOG.md");
    try w.f.write("lib", "CHANGELOG.md", try std.mem.replaceOwned(u8, w.f.a, log, "- A third fix.\n", "- A third fix.\n- Later.\n"));
    try w.git("lib", &.{ "commit", "--quiet", "-am", "Later" });
    const later = try w.head("lib");
    const taken = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(taken));
    try std.testing.expect(contains(taken.stderr, "v0.1.4 is under way"));
    try std.testing.expectEqualStrings(later, try w.remoteAt("lib", "refs/tags/v0.1.4"));
    // A tag made here and never pushed is refused.
    try w.change("lib", "### Fixed\n\n- A fourth fix.\n");
    try w.git("lib", &.{ "tag", "v0.1.5" });
    const local = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(local));
    try std.testing.expect(contains(local.stderr, "is tagged here already"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.5"));
}

test "the machine that releases runs the jobs any machine runs, whatever its environment says" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    // Inherited, it would have left the source checks to a machine that is not there
    // (review-1029 M4).
    try w.f.env.put("PREFLIGHT_PORTABLE", "elsewhere");
    const result = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(result));
    const commit = try w.head("lib");
    try std.testing.expect(try w.gatedWith(commit, "unset"));
    try std.testing.expect(!try w.gatedWith(commit, "elsewhere"));
}

test "a release's gate builds with the Zig the manifest names, never the shell's ZIG" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    // A stand-in that passed every build called the gate green (review-1029b N6); this one
    // is no program at all, so a gate that took it could not run.
    try w.f.env.put("ZIG", try w.path("no-zig-here"));
    const result = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(result));
    try std.testing.expect(try w.gatedWith(try w.head("lib"), "unset"));
}

test "a machine gates the release beside this one, and its red stops it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.f.tmp.dir.createDirPath(w.f.io, fixture.config_dir);
    const machine = try std.mem.replaceOwned(u8, w.f.a, try w.path("machine"), "\\", "/");
    try w.f.write(fixture.config_dir, "machines.zon", try w.f.a.print(".{{ .{{ .name = \"elsewhere\", .bay = .{{\"{s}\"}}, .directory = \"{s}\" }} }}\n", .{ try std.mem.replaceOwned(u8, w.f.a, w.f.bay_path, "\\", "\\\\"), machine }));
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const result = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(result));
    const commit = try w.head("lib");
    // Gated here and there, the machine's lines named.
    try std.testing.expect(contains(result.stderr, "elsewhere: bay: gating"));
    try std.testing.expect(contains(result.stderr, "gate on elsewhere: green"));
    try std.testing.expectEqualStrings(commit, try w.out("machine/lib", &.{ "rev-parse", "HEAD" }));
    if (try w.gated(commit) != 2) {
        std.debug.print("{s} gated {d} times; bay said:\n{s}\n", .{ commit, try w.gated(commit), result.stderr });
        return error.TestUnexpectedResult;
    }
    // The source checks run once: here, where the release is made, and not on the machine beside it.
    try std.testing.expect(try w.gatedWith(commit, "unset"));
    try std.testing.expect(try w.gatedWith(commit, "elsewhere"));
    // A machine whose gate is red: nothing is tagged.
    try w.f.write(fixture.config_dir, "machines.zon", ".{ .{ .name = \"broken\", .bay = .{ \"git\", \"no-such-command\" }, .directory = \"/nowhere\" } }\n");
    try w.change("lib", "### Fixed\n\n- Another fix.\n");
    const start = try w.head("lib");
    const red = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(red));
    try std.testing.expect(red.term == .exited and red.term.exited == 1);
    try std.testing.expect(contains(red.stderr, "the gate is red on broken (its output: "));
    try std.testing.expect(contains(red.stderr, "gate-broken.log)"));
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.2"));
}

test "a release on GitHub is published with its section as notes and the dist step's programs; one left without a token is finished at its tag" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("p", "1.0.0", "");
    try w.f.write("p", "build.zig", dist_build);
    try w.git("p", &.{ "commit", "--quiet", "-am", "A dist step" });
    // Its remote named as GitHub names it; the ssh stand-in reaches it under its home.
    const home = try w.path("ssh-home");
    try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", try std.fs.path.join(a, &.{ home, "o", "p.git" }) });
    try w.f.env.put("SSH_HOME", home);
    try w.git("p", &.{ "remote", "set-url", "origin", "git@github.com:o/p.git" });
    try w.git("p", &.{ "push", "--quiet", "--set-upstream", "origin", "main", "--tags" });
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const api = try fake.url(a);

    // Released with a token: GitHub holds no release for the tag, so one is made with the
    // section as its notes, and the program and its SHA256SUMS are uploaded.
    try w.change("p", "### Added\n\n- A step.\n");
    const program = try w.read("p", "lib.zig");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(program, &digest, .{});
    const sums = try a.print("{s}  p-program\n", .{&std.fmt.bytesToHex(digest, .lower)});
    const made = try a.print("{{\"id\":7,\"upload_url\":\"{s}/upload{{?name,label}}\",\"html_url\":\"https://github.com/o/p/releases/tag/v1.1.0\"}}", .{api});
    const published = try fake.release(&w, "p", "t", &.{
        .{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" },
        .{ .status = .created, .body = made },
        .{ .status = .created, .body = "{}" },
        .{ .status = .created, .body = "{}" },
    });
    try std.testing.expect(succeeded(published));
    try std.testing.expect(contains(published.stderr, "v1.1.0 on GitHub: https://github.com/o/p/releases/tag/v1.1.0, with 2 files"));
    const seen = fake.seen.items;
    try std.testing.expectEqual(4, seen.len);
    try std.testing.expectEqualStrings("/repos/o/p/releases/tags/v1.1.0", seen[0].target);
    try std.testing.expectEqualStrings("Bearer t", seen[0].authorization);
    try std.testing.expectEqual(std.http.Method.POST, seen[1].method);
    try std.testing.expectEqualStrings("/repos/o/p/releases", seen[1].target);
    try std.testing.expectEqualStrings("{\"tag_name\":\"v1.1.0\",\"name\":\"v1.1.0\",\"body\":\"### Added\\n\\n- A step.\",\"make_latest\":\"true\"}", seen[1].body);
    try std.testing.expectEqualStrings("/upload?name=p-program", seen[2].target);
    try std.testing.expectEqualStrings(program, seen[2].body);
    try std.testing.expectEqualStrings("/upload?name=SHA256SUMS", seen[3].target);
    try std.testing.expectEqualStrings(sums, seen[3].body);

    // Released with no token: tagged and pushed, its GitHub Release left for a later run.
    try w.change("p", "### Fixed\n\n- A bug.\n");
    const later = try w.read("p", "lib.zig");
    const tokenless = try fake.release(&w, "p", "", &.{});
    try std.testing.expect(succeeded(tokenless));
    try std.testing.expect(contains(tokenless.stderr, "v1.1.1 has no GitHub Release: GITHUB_TOKEN is not set"));
    try std.testing.expectEqual(0, fake.seen.items.len);
    try std.testing.expectEqualStrings(try w.head("p"), try w.remoteAt("p", "refs/tags/v1.1.1"));
    // Run again at the tag with one, it finishes the release a run that stopped part way left:
    // only the file GitHub does not hold yet is uploaded.
    std.crypto.hash.sha2.Sha256.hash(later, &digest, .{});
    const held = try a.print("{{\"id\":8,\"upload_url\":\"{s}/upload{{?name,label}}\",\"html_url\":\"https://github.com/o/p/releases/tag/v1.1.1\",\"assets\":[{{\"name\":\"p-program\"}}]}}", .{try fake.url(a)});
    const finished = try fake.release(&w, "p", "t", &.{
        .{ .status = .ok, .body = held },
        .{ .status = .created, .body = "{}" },
    });
    try std.testing.expect(succeeded(finished));
    try std.testing.expect(contains(finished.stderr, "nothing to release"));
    try std.testing.expectEqual(2, fake.seen.items.len);
    try std.testing.expectEqualStrings("/repos/o/p/releases/tags/v1.1.1", fake.seen.items[0].target);
    try std.testing.expectEqualStrings("/upload?name=SHA256SUMS", fake.seen.items[1].target);
    try std.testing.expectEqualStrings(try a.print("{s}  p-program\n", .{&std.fmt.bytesToHex(digest, .lower)}), fake.seen.items[1].body);
}

test "a release whose ci.yml runs a full tier lands its version commit, proves that head on GitHub and tags it; a red run leaves it landed, untagged, for its fix" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("h", "1.0.0", "");
    const bare = try onGitHub(&w, "h");
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);

    // With no login to dispatch its run, refused before anything is made.
    try w.change("h", "### Added\n\n- A step.\n");
    const start = try w.head("h");
    const logged_out = try fake.release(&w, "h", "", &.{});
    try std.testing.expect(refused(logged_out));
    try std.testing.expect(contains(logged_out.stderr, "o/h's ci.yml runs a full tier, whose run on GitHub proves a release before its tag: log in with gh auth login, or set GITHUB_TOKEN"));
    try std.testing.expectEqualStrings(start, try w.head("h"));
    try std.testing.expectEqual(0, fake.seen.items.len);

    // Green: the version commit landed on main, its full run dispatched on release/v1.1.0 at that
    // commit and read job by job, then an annotated tag on that very commit naming the run; the
    // candidate deleted, the release made.
    fake.head_from = try std.fs.path.join(a, &.{ bare, "refs", "heads", "release", "v1.1.0" });
    const runs = "{\"workflow_runs\":[{\"id\":4,\"head_sha\":\"0000\",\"status\":\"completed\",\"created_at\":\"2999-01-01T00:00:00Z\"},{\"id\":5,\"head_sha\":\"{head}\",\"status\":\"queued\",\"created_at\":\"2999-01-01T00:00:00Z\",\"html_url\":\"https://github.com/o/h/actions/runs/5\"}]}";
    const page = "https://github.com/o/h/actions/runs/5";
    const green = try fake.release(&w, "h", "t", try quietAccount(a, &.{
        .{ .status = .no_content, .body = "" },
        .{ .status = .ok, .body = "{\"workflow_runs\":[]}" },
        .{ .status = .ok, .body = runs },
        .{ .status = .ok, .body = "{\"id\":5,\"head_sha\":\"{head}\",\"status\":\"in_progress\",\"html_url\":\"https://github.com/o/h/actions/runs/5\"}" },
        .{ .status = .ok, .body = "{\"jobs\":[{\"name\":\"linux\",\"status\":\"completed\",\"conclusion\":\"success\"},{\"name\":\"macos\",\"status\":\"in_progress\",\"conclusion\":null}]}" },
        .{ .status = .ok, .body = "{\"id\":5,\"head_sha\":\"{head}\",\"status\":\"completed\",\"conclusion\":\"success\",\"html_url\":\"https://github.com/o/h/actions/runs/5\"}" },
        .{ .status = .ok, .body = "{\"jobs\":[{\"name\":\"linux\",\"status\":\"completed\",\"conclusion\":\"success\"},{\"name\":\"macos\",\"status\":\"completed\",\"conclusion\":\"success\"}]}" },
        .{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" },
        .{ .status = .created, .body = "{\"id\":7,\"upload_url\":\"x\",\"html_url\":\"https://github.com/o/h/releases/tag/v1.1.0\"}" },
    }));
    try std.testing.expect(succeeded(green));
    const commit = try w.head("h");
    const seen = fake.seen.items;
    try std.testing.expectEqual(13, seen.len);
    // Its run has a macOS job: the account's other runs read first, its macOS runners held by none.
    try std.testing.expectEqualStrings("/user/repos?affiliation=owner&per_page=100&page=1", seen[0].target);
    try std.testing.expectEqualStrings("/repos/o/h/actions/runs?per_page=1", seen[1].target);
    try std.testing.expectEqualStrings("/repos/o/h/actions/runs?status=in_progress&per_page=100", seen[2].target);
    try std.testing.expectEqualStrings("/repos/o/h/actions/runs?status=queued&per_page=100", seen[3].target);
    try std.testing.expectEqual(std.http.Method.POST, seen[4].method);
    try std.testing.expectEqualStrings("/repos/o/h/actions/workflows/ci.yml/dispatches", seen[4].target);
    try std.testing.expectEqualStrings("Bearer t", seen[4].authorization);
    // The tier ci.yml's dispatch offers for the full matrix, named as the preflight it pins names it.
    try std.testing.expectEqualStrings("{\"ref\":\"release/v1.1.0\",\"inputs\":{\"tier\":\"release\"}}", seen[4].body);
    try std.testing.expectEqualStrings("/repos/o/h/actions/runs?branch=release%2Fv1.1.0&event=workflow_dispatch&per_page=20", seen[5].target);
    try std.testing.expectEqualStrings("/repos/o/h/actions/runs/5", seen[7].target);
    try std.testing.expectEqualStrings("/repos/o/h/actions/runs/5/jobs?per_page=100", seen[8].target);
    try std.testing.expect(contains(seen[12].body, try a.print("Proved by its full run on GitHub: {s}", .{page})));
    // Landed before its run, the run's jobs and plan said as they go.
    try std.testing.expect(std.mem.find(u8, green.stderr, try a.print("v1.1.0's version commit {s} landed on origin/main", .{commit[0..12]})).? < std.mem.find(u8, green.stderr, "dispatched at").?);
    try std.testing.expect(contains(green.stderr, try a.print("h v1.1.0: its full run (release tier, 3 jobs, 1 on macOS) dispatched at {s}", .{commit[0..12]})));
    try std.testing.expect(contains(green.stderr, try a.print("h v1.1.0: its full run is {s}", .{page})));
    try std.testing.expectEqual(1, std.mem.count(u8, green.stderr, "h v1.1.0: linux: success"));
    try std.testing.expectEqual(1, std.mem.count(u8, green.stderr, "h v1.1.0: macos: success"));
    try std.testing.expect(contains(green.stderr, try a.print("h v1.1.0: its full run is green, {s}", .{page})));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("h", "refs/heads/main"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("h", "refs/tags/v1.1.0"));
    try std.testing.expectEqualStrings("", try w.remoteAt("h", "refs/heads/release/v1.1.0"));
    try std.testing.expectEqualStrings(try a.print("v1.1.0\n\nProved-by: {s}", .{page}), try w.out("h", &.{ "for-each-ref", "--format=%(contents)", "refs/tags/v1.1.0" }));
    try std.testing.expectEqualStrings("", try w.gateRecord("h", "v1.1.0"));
    // Built here as any landing is; never gated, its run on GitHub its proof.
    try std.testing.expectEqual(0, try w.gated(commit));

    // Red: the version commit landed and stays, untagged; the candidate deleted, the failing
    // jobs named, and what to do next said.
    fake.head_from = try std.fs.path.join(a, &.{ bare, "refs", "heads", "release", "v1.1.1" });
    try w.change("h", "### Fixed\n\n- A bug.\n");
    const red_runs = try std.mem.replaceOwned(u8, a, runs, "runs/5", "runs/6");
    const red_run = "{\"id\":6,\"head_sha\":\"{head}\",\"status\":\"completed\",\"conclusion\":\"failure\",\"html_url\":\"https://github.com/o/h/actions/runs/6\"}";
    const red_jobs = "{\"jobs\":[{\"name\":\"linux\",\"status\":\"completed\",\"conclusion\":\"success\"},{\"name\":\"windows\",\"status\":\"completed\",\"conclusion\":\"failure\"},{\"name\":\"freebsd\",\"status\":\"completed\",\"conclusion\":\"skipped\"}]}";
    const red = try fake.release(&w, "h", "t", try quietAccount(a, &.{
        .{ .status = .no_content, .body = "" },
        .{ .status = .ok, .body = try std.mem.replaceOwned(u8, a, red_runs, "\"id\":5", "\"id\":6") },
        .{ .status = .ok, .body = red_run },
        .{ .status = .ok, .body = red_jobs },
    }));
    try std.testing.expect(refused(red));
    const landed = try w.head("h");
    try std.testing.expect(contains(red.stderr, "h v1.1.1: windows: failure"));
    try std.testing.expect(contains(red.stderr, try a.print("v1.1.1: its full run is failure (windows): https://github.com/o/h/actions/runs/6; v1.1.1 landed on origin/main at {s} and is not tagged", .{landed[0..12]})));
    try std.testing.expectEqualStrings("Release v1.1.1", try w.out("h", &.{ "log", "-1", "--format=%s" }));
    try std.testing.expectEqualStrings("", try w.out("h", &.{ "status", "--porcelain" }));
    try std.testing.expectEqualStrings(landed, try w.remoteAt("h", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("h", "refs/tags/v1.1.1"));
    try std.testing.expectEqualStrings("", try w.remoteAt("h", "refs/heads/release/v1.1.1"));

    // Run again at that head, its run is the one recorded: red again, nothing dispatched.
    const again = try fake.release(&w, "h", "t", &.{
        .{ .status = .ok, .body = red_run },
        .{ .status = .ok, .body = red_jobs },
    });
    try std.testing.expect(refused(again));
    try std.testing.expectEqual(2, fake.seen.items.len);
    try std.testing.expectEqualStrings("/repos/o/h/actions/runs/6", fake.seen.items[0].target);
    try std.testing.expect(contains(again.stderr, try a.print("h v1.1.1: its full run at {s} is run 6, dispatched before: waiting on it", .{landed[0..12]})));

    // A fix with an entry in [Unreleased] is refused: a release under way takes it in its own section.
    try w.change("h", "### Fixed\n\n- The bug's fix.\n");
    const misplaced = try fake.release(&w, "h", "t", &.{});
    try std.testing.expect(refused(misplaced));
    try std.testing.expect(contains(misplaced.stderr, "CHANGELOG.md releases 1.1.1, which no tag names yet, and its [Unreleased] section lists entries"));
    try std.testing.expectEqual(0, fake.seen.items.len);
    try w.git("h", &.{ "reset", "--quiet", "--hard", landed });

    // The fix lands on it, its line in v1.1.1's section: the release is taken up at the new head,
    // never cut again, and that head is proved and tagged.
    const log = try w.read("h", "CHANGELOG.md");
    try w.f.write("h", "CHANGELOG.md", try std.mem.replaceOwned(u8, a, log, "- A bug.\n", "- A bug.\n- The bug's fix.\n"));
    try w.f.write("h", "lib.zig", "// fixed\n");
    try w.git("h", &.{ "add", "." });
    try w.git("h", &.{ "commit", "--quiet", "-m", "The fix" });
    const fixed = try w.head("h");
    const resumed = try fake.release(&w, "h", "t", try quietAccount(a, &.{
        .{ .status = .no_content, .body = "" },
        .{ .status = .ok, .body = try std.mem.replaceOwned(u8, a, runs, "runs/5", "runs/8") },
        .{ .status = .ok, .body = "{\"id\":5,\"head_sha\":\"{head}\",\"status\":\"completed\",\"conclusion\":\"success\",\"html_url\":\"https://github.com/o/h/actions/runs/8\"}" },
        .{ .status = .ok, .body = "{\"jobs\":[{\"name\":\"linux\",\"status\":\"completed\",\"conclusion\":\"success\"}]}" },
        .{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" },
        .{ .status = .created, .body = "{\"id\":9,\"upload_url\":\"x\",\"html_url\":\"https://github.com/o/h/releases/tag/v1.1.1\"}" },
    }));
    try std.testing.expect(succeeded(resumed));
    try std.testing.expect(contains(resumed.stderr, try a.print("v1.1.1 is under way at {s}: landing, proving and tagging it", .{fixed[0..12]})));
    try std.testing.expectEqualStrings(fixed, try w.head("h"));
    try std.testing.expectEqualStrings(fixed, try w.remoteAt("h", "refs/heads/main"));
    try std.testing.expectEqualStrings(fixed, try w.remoteAt("h", "refs/tags/v1.1.1"));
    try std.testing.expectEqual(1, std.mem.count(u8, try w.read("h", "CHANGELOG.md"), "## [1.1.1]"));
}

test "a full run whose jobs GitHub gave no runner runs them again, three times at most, then refuses naming them; a run a person cancelled is refused at once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("h", "1.0.0", "");
    const bare = try onGitHub(&w, "h");
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const runs = "{\"workflow_runs\":[{\"id\":5,\"head_sha\":\"{head}\",\"status\":\"queued\",\"created_at\":\"2999-01-01T00:00:00Z\",\"html_url\":\"https://github.com/o/h/actions/runs/5\"}]}";
    const page = "https://github.com/o/h/actions/runs/5";
    // GitHub's shape for a job no hosted runner took: cancelled, no runner, no steps; the run a failure.
    const unacquired = "{\"jobs\":[{\"name\":\"linux\",\"status\":\"completed\",\"conclusion\":\"success\",\"runner_id\":3,\"steps\":[{\"name\":\"Set up job\"}]},{\"name\":\"macos\",\"status\":\"completed\",\"conclusion\":\"cancelled\",\"runner_id\":0,\"steps\":[]},{\"name\":\"profile\",\"status\":\"completed\",\"conclusion\":\"skipped\",\"runner_id\":0,\"steps\":[]}]}";
    const failed_at = "{\"id\":5,\"head_sha\":\"{head}\",\"status\":\"completed\",\"conclusion\":\"failure\",\"run_attempt\":N,\"html_url\":\"https://github.com/o/h/actions/runs/5\"}";
    const rerun: FakeGitHub.Reply = .{ .status = .created, .body = "{}" };

    // Run again once, the new attempt read only once GitHub shows it, then green: tagged.
    fake.head_from = try std.fs.path.join(a, &.{ bare, "refs", "heads", "release", "v1.1.0" });
    try w.change("h", "### Added\n\n- A step.\n");
    const green = try fake.release(&w, "h", "t", try quietAccount(a, &.{
        .{ .status = .no_content, .body = "" },
        .{ .status = .ok, .body = runs },
        .{ .status = .ok, .body = try std.mem.replaceOwned(u8, a, failed_at, "N", "1") },
        .{ .status = .ok, .body = unacquired },
        rerun,
        .{ .status = .ok, .body = try std.mem.replaceOwned(u8, a, failed_at, "N", "1") },
        .{ .status = .ok, .body = unacquired },
        .{ .status = .ok, .body = "{\"id\":5,\"head_sha\":\"{head}\",\"status\":\"completed\",\"conclusion\":\"success\",\"run_attempt\":2,\"html_url\":\"https://github.com/o/h/actions/runs/5\"}" },
        .{ .status = .ok, .body = "{\"jobs\":[{\"name\":\"linux\",\"status\":\"completed\",\"conclusion\":\"success\",\"runner_id\":3,\"steps\":[{\"name\":\"Set up job\"}]},{\"name\":\"macos\",\"status\":\"completed\",\"conclusion\":\"success\",\"runner_id\":4,\"steps\":[{\"name\":\"Set up job\"}]},{\"name\":\"profile\",\"status\":\"completed\",\"conclusion\":\"success\",\"runner_id\":5,\"steps\":[{\"name\":\"Set up job\"}]}]}" },
        .{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" },
        .{ .status = .created, .body = "{\"id\":7,\"upload_url\":\"x\",\"html_url\":\"https://github.com/o/h/releases/tag/v1.1.0\"}" },
    }));
    try std.testing.expect(succeeded(green));
    try std.testing.expectEqual(std.http.Method.POST, fake.seen.items[8].method);
    try std.testing.expectEqualStrings("/repos/o/h/actions/runs/5/rerun-failed-jobs", fake.seen.items[8].target);
    try std.testing.expect(contains(green.stderr, "h v1.1.0: GitHub gave macos no runner; re-running its jobs, 1 of 3"));
    try std.testing.expectEqual(1, std.mem.count(u8, green.stderr, "h v1.1.0: macos: cancelled"));
    try std.testing.expect(contains(green.stderr, "h v1.1.0: macos: success"));
    try std.testing.expect(contains(green.stderr, try a.print("h v1.1.0: its full run is green, {s}", .{page})));
    const commit = try w.head("h");
    try std.testing.expectEqualStrings(commit, try w.remoteAt("h", "refs/tags/v1.1.0"));

    // No runner three re-runs running: refused, the jobs GitHub never ran named, and no red
    // claimed; the version commit landed, untagged.
    fake.head_from = try std.fs.path.join(a, &.{ bare, "refs", "heads", "release", "v1.1.1" });
    try w.change("h", "### Fixed\n\n- A bug.\n");
    var replies: std.ArrayList(FakeGitHub.Reply) = .empty;
    try replies.appendSlice(a, try quietAccount(a, &.{ .{ .status = .no_content, .body = "" }, .{ .status = .ok, .body = runs } }));
    for ([_][]const u8{ "1", "2", "3", "4" }, 0..) |n, k| {
        try replies.append(a, .{ .status = .ok, .body = try std.mem.replaceOwned(u8, a, failed_at, "N", n) });
        try replies.append(a, .{ .status = .ok, .body = unacquired });
        if (k < 3) try replies.append(a, rerun);
    }
    const starved = try fake.release(&w, "h", "t", replies.items);
    try std.testing.expect(refused(starved));
    try std.testing.expectEqual(replies.items.len, fake.seen.items.len);
    try std.testing.expect(contains(starved.stderr, "re-running its jobs, 3 of 3"));
    try std.testing.expect(std.mem.find(u8, starved.stderr, "4 of 3") == null);
    try std.testing.expect(contains(starved.stderr, try a.print("v1.1.1: GitHub gave macos no runner, re-run 3 times ({s}): they never ran, so the full run neither passed nor failed; v1.1.1 landed on origin/main", .{page})));
    const landed = try w.head("h");
    try std.testing.expectEqualStrings(landed, try w.remoteAt("h", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("h", "refs/tags/v1.1.1"));
    try std.testing.expectEqualStrings("", try w.remoteAt("h", "refs/heads/release/v1.1.1"));

    // A fix on it, a new head: its run dispatched, and a person cancelled it. The run ends
    // "cancelled", and is refused as it stands, never run again.
    const log = try w.read("h", "CHANGELOG.md");
    try w.f.write("h", "CHANGELOG.md", try std.mem.replaceOwned(u8, a, log, "- A bug.\n", "- A bug.\n- Another.\n"));
    try w.git("h", &.{ "commit", "--quiet", "-am", "Another fix" });
    const cancelled = try fake.release(&w, "h", "t", try quietAccount(a, &.{
        .{ .status = .no_content, .body = "" },
        .{ .status = .ok, .body = runs },
        .{ .status = .ok, .body = "{\"id\":5,\"head_sha\":\"{head}\",\"status\":\"completed\",\"conclusion\":\"cancelled\",\"run_attempt\":1,\"html_url\":\"https://github.com/o/h/actions/runs/5\"}" },
        .{ .status = .ok, .body = unacquired },
    }));
    try std.testing.expect(refused(cancelled));
    try std.testing.expectEqual(8, fake.seen.items.len);
    try std.testing.expect(std.mem.find(u8, cancelled.stderr, "re-running") == null);
    try std.testing.expect(contains(cancelled.stderr, try a.print("v1.1.1: its full run is cancelled (macos): {s}; v1.1.1 landed", .{page})));
}

test "a release's run with macOS jobs waits while the account's other runs hold its macOS runners, and goes once they leave" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("h", "1.0.0", "");
    const bare = try onGitHub(&w, "h");
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    fake.head_from = try std.fs.path.join(a, &.{ bare, "refs", "heads", "release", "v1.1.0" });
    try w.change("h", "### Added\n\n- A step.\n");
    const page = "https://github.com/o/h/actions/runs/5";
    const none = "{\"total_count\":0,\"workflow_runs\":[]}";
    // o/x's nightly holds all five macOS runners at the first reading, and has ended by a later one.
    const nightly = "{\"total_count\":1,\"workflow_runs\":[{\"id\":99,\"head_sha\":\"1111111111111111111111111111111111111111\",\"status\":\"in_progress\"}]}";
    const mac_job = "{\"name\":\"macos\",\"status\":\"in_progress\",\"labels\":[\"macos-latest\"]}";
    const five = try a.print("{{\"jobs\":[{s},{s},{s},{s},{s}]}}", .{ mac_job, mac_job, mac_job, mac_job, mac_job });
    const routes = [_]FakeGitHub.Route{
        .{ .target = "/user/repos", .replies = &.{.{ .status = .ok, .body = "[{\"full_name\":\"o/h\"},{\"full_name\":\"o/x\"}]" }} },
        .{ .target = "/repos/o/h/actions/runs?per_page=1", .replies = &.{.{ .status = .ok, .body = "{\"total_count\":3,\"workflow_runs\":[]}" }} },
        .{ .target = "/repos/o/x/actions/runs?per_page=1", .replies = &.{.{ .status = .ok, .body = "{\"total_count\":8,\"workflow_runs\":[]}" }} },
        .{ .target = "/repos/o/h/actions/runs?status=", .replies = &.{.{ .status = .ok, .body = none }} },
        .{ .target = "/repos/o/x/actions/runs?status=in_progress", .replies = &.{ .{ .status = .ok, .body = nightly }, .{ .status = .ok, .body = none } } },
        .{ .target = "/repos/o/x/actions/runs?status=queued", .replies = &.{.{ .status = .ok, .body = none }} },
        .{ .target = "/repos/o/x/actions/runs/99/jobs", .replies = &.{.{ .status = .ok, .body = five }} },
        .{ .target = "/repos/o/h/actions/workflows/ci.yml/dispatches", .replies = &.{.{ .status = .no_content, .body = "" }} },
        .{ .target = "/repos/o/h/actions/runs?branch=", .replies = &.{.{ .status = .ok, .body = "{\"workflow_runs\":[{\"id\":5,\"head_sha\":\"{head}\",\"status\":\"queued\",\"created_at\":\"2999-01-01T00:00:00Z\",\"html_url\":\"https://github.com/o/h/actions/runs/5\"}]}" }} },
        .{ .target = "/repos/o/h/actions/runs/5/jobs", .replies = &.{.{ .status = .ok, .body = "{\"jobs\":[{\"name\":\"linux\",\"status\":\"completed\",\"conclusion\":\"success\"},{\"name\":\"macos\",\"status\":\"completed\",\"conclusion\":\"success\"}]}" }} },
        .{ .target = "/repos/o/h/actions/runs/5", .replies = &.{.{ .status = .ok, .body = "{\"id\":5,\"head_sha\":\"{head}\",\"status\":\"completed\",\"conclusion\":\"success\",\"html_url\":\"https://github.com/o/h/actions/runs/5\"}" }} },
        .{ .target = "/repos/o/h/releases/tags/", .replies = &.{.{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" }} },
        .{ .target = "/repos/o/h/releases", .replies = &.{.{ .status = .created, .body = "{\"id\":7,\"upload_url\":\"x\",\"html_url\":\"https://github.com/o/h/releases/tag/v1.1.0\"}" }} },
    };
    const released = try fake.routed(&w, "h", &.{"release"}, "t", try a.dupe(FakeGitHub.Route, &routes));
    if (!succeeded(released)) std.debug.print("{s}\n", .{released.stderr});
    try std.testing.expect(succeeded(released));
    try std.testing.expect(contains(released.stderr, "o's other runs hold 5 of its 5 macOS runners"));
    try std.testing.expect(contains(released.stderr, "o's other runs hold 0 of its 5 macOS runners"));
    // Dispatched only after the reading that found the runners free, never beside the nightly.
    var readings: usize = 0;
    var dispatched: ?usize = null;
    var freed: ?usize = null;
    for (fake.seen.items, 0..) |seen, index| {
        if (std.mem.startsWith(u8, seen.target, "/repos/o/x/actions/runs?status=in_progress")) {
            readings += 1;
            if (readings == 2) freed = index;
        }
        if (dispatched == null and std.mem.endsWith(u8, seen.target, "/dispatches")) dispatched = index;
    }
    try std.testing.expect(freed.? < dispatched.?);
    // The repositories are listed once, the batch's own repository read beside the others.
    var listings: usize = 0;
    for (fake.seen.items) |seen| if (std.mem.startsWith(u8, seen.target, "/user/repos")) {
        listings += 1;
    };
    try std.testing.expectEqual(1, listings);
    try std.testing.expect(contains(released.stderr, try a.print("h v1.1.0: its full run is green, {s}", .{page})));
    try std.testing.expectEqualStrings(try w.head("h"), try w.remoteAt("h", "refs/tags/v1.1.0"));
}

test "bay audit releases names each tag since the first proved release that bay release did not make, and the ones before it once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // v1.0.0, a plain tag from before the rule; v1.1.0 as bay release makes it; v1.2.0 pushed by
    // hand; v1.3.0 annotated with a run that went red and a GitHub Release made by hand; v1.4.0
    // as bay release makes it now, its Proved-by run green on its very commit.
    try w.package("h", "1.0.0", "");
    const home = try w.path("ssh-home");
    try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", try std.fs.path.join(a, &.{ home, "o", "h.git" }) });
    try w.f.env.put("SSH_HOME", home);
    try w.git("h", &.{ "remote", "set-url", "origin", "git@github.com:o/h.git" });
    const runs = "https://github.com/o/h/actions/runs/";
    var commits: [4][]const u8 = undefined;
    for ([_][]const u8{ "v1.1.0", "v1.2.0", "v1.3.0", "v1.4.0" }, [_]?[]const u8{ "5", null, "6", "7" }, &commits) |tag, run, *commit| {
        try w.change("h", "### Fixed\n\n- A fix.\n");
        commit.* = try w.head("h");
        if (run) |id| {
            try w.git("h", &.{ "tag", "--annotate", tag, "--message", try a.print("{s}\n\n{s}: {s}{s}", .{ tag, if (std.mem.eql(u8, tag, "v1.4.0")) "Proved-by" else "Gated-by", runs, id }) });
        } else try w.git("h", &.{ "tag", tag });
    }
    try w.git("h", &.{ "push", "--quiet", "--set-upstream", "origin", "main", "--tags" });
    // Audited from a clone that holds no tag: their messages are fetched, no ref made.
    try w.git(".", &.{ "clone", "--quiet", "--no-tags", "git@github.com:o/h.git", "fresh" });
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const audited = try fake.bay(&w, "fresh", &.{ "audit", "releases" }, "t", &.{
        .{ .status = .ok, .body = try a.print("{{\"id\":5,\"head_sha\":\"{s}\",\"head_branch\":\"release/v1.1.0\",\"status\":\"completed\",\"conclusion\":\"success\"}}", .{commits[0]}) },
        .{ .status = .ok, .body = "{\"body\":\"### Fixed\\n\\n- A fix.\\n\\nGated by the release tier on GitHub: https://github.com/o/h/actions/runs/5\"}" },
        .{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" },
        .{ .status = .ok, .body = try a.print("{{\"id\":6,\"head_sha\":\"{s}\",\"head_branch\":\"main\",\"status\":\"completed\",\"conclusion\":\"failure\"}}", .{commits[1]}) },
        .{ .status = .ok, .body = "{\"body\":\"By hand.\"}" },
        .{ .status = .ok, .body = try a.print("{{\"id\":7,\"head_sha\":\"{s}\",\"head_branch\":\"release/v1.4.0\",\"status\":\"completed\",\"conclusion\":\"success\"}}", .{commits[3]}) },
        .{ .status = .ok, .body = "{\"body\":\"### Fixed\\n\\n- A fix.\\n\\nProved by its full run on GitHub: https://github.com/o/h/actions/runs/7\"}" },
    });
    try std.testing.expect(refused(audited));
    const seen = fake.seen.items;
    try std.testing.expectEqual(7, seen.len);
    try std.testing.expectEqualStrings("/repos/o/h/actions/runs/5", seen[0].target);
    try std.testing.expectEqualStrings("/repos/o/h/releases/tags/v1.1.0", seen[1].target);
    try std.testing.expectEqualStrings("/repos/o/h/releases/tags/v1.2.0", seen[2].target);
    try std.testing.expectEqualStrings("/repos/o/h/actions/runs/6", seen[3].target);
    try std.testing.expectEqualStrings("/repos/o/h/releases/tags/v1.3.0", seen[4].target);
    const said = audited.stdout;
    try std.testing.expect(contains(said, "history: v1.0.0 came before the first release proved on GitHub, v1.1.0\n"));
    try std.testing.expect(std.mem.find(u8, said, "v1.1.0:") == null);
    try std.testing.expect(contains(said, "v1.2.0: a lightweight tag, which names no run; no GitHub Release\n"));
    try std.testing.expect(contains(said, try a.print("v1.3.0: its run {s}6 ended failure, not green; its run {s}6 ran on {s}, not on the tagged {s}; its run {s}6 ran on main, not on release/v1.3.0; a GitHub Release whose notes name not the run its tag names, which bay release did not make\n", .{ runs, runs, commits[1][0..12], commits[2][0..12], runs })));
    try std.testing.expect(std.mem.find(u8, said, "v1.4.0:") == null);
    try std.testing.expect(contains(said, "o/h: 2 of 4 releases since are not as bay release makes them\n"));
    try std.testing.expectEqualStrings("", try w.out("fresh", &.{ "tag", "--list" }));

    // A repository whose tags all came before the rule passes, with nothing asked of GitHub.
    try w.package("old", "0.1.0", "");
    try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", try std.fs.path.join(a, &.{ home, "o", "old.git" }) });
    try w.git("old", &.{ "remote", "set-url", "origin", "git@github.com:o/old.git" });
    try w.git("old", &.{ "push", "--quiet", "origin", "main", "--tags" });
    const before = try fake.bay(&w, "old", &.{ "audit", "releases" }, "t", &.{});
    try std.testing.expect(succeeded(before));
    try std.testing.expect(contains(before.stdout, "o/old: no release proved on GitHub yet, so its 1 release tag is history\n"));
    try std.testing.expectEqual(0, fake.seen.items.len);
    // A remote off github.com is refused: the audit reads what GitHub holds for its tags.
    try w.package("elsewhere", "0.1.0", "");
    const off = try w.f.bay("elsewhere", &.{ "audit", "releases" });
    try std.testing.expect(refused(off));
    try std.testing.expect(contains(off.stderr, "no repository on github.com"));
}

test "bay pin moves a package onto a dependency's release: pushed with no tag alone, released with the entries before it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("dep", "0.1.0", "");
    try w.package("lib", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("lib", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("dep")}) })));
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "Pin" });
    try w.git("lib", &.{ "push", "--quiet", "origin", "main" });
    for ([_][]const u8{ "0.1.1", "0.1.2" }) |_| {
        try w.change("dep", "### Fixed\n\n- A fix.\n");
        try std.testing.expect(succeeded(try w.releaseIn("dep", &.{})));
    }
    const start = try w.head("lib");
    // Refused before anything is written: a name it does not pin, no version, a version with no tag.
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{ "pin", "nope", "0.1.1" }, "nope is not a dependency of lib" },
        .{ &.{ "pin", "dep", "one" }, "one is no version" },
        .{ &.{ "pin", "dep", "0.9.0" }, "bay add failed in " },
    }) |case| {
        const args, const said = case;
        const off = try w.f.bay("lib", args);
        try std.testing.expect(refused(off));
        try std.testing.expect(contains(off.stderr, said));
        try std.testing.expectEqualStrings(start, try w.head("lib"));
        try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
    }
    // A re-pin alone: named, committed, gated, pushed with no tag.
    const dry = try w.f.bay("lib", &.{ "pin", "--dry-run", "dep", "v0.1.1" });
    try std.testing.expect(succeeded(dry));
    try std.testing.expect(contains(dry.stdout, "pin dep at v0.1.1 and tidy; name the re-pin under ### Changed and commit it; then gate it and push it with no tag"));
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    const alone = try w.f.bay("lib", &.{ "pin", "dep", "0.1.1" });
    try std.testing.expect(succeeded(alone));
    const pinned = try w.head("lib");
    try std.testing.expectEqualStrings("Pin dep 0.1.1", try w.out("lib", &.{ "log", "-1", "--format=%s" }));
    try std.testing.expect(contains(try w.read("lib", "build.zig.zon"), "?ref=v0.1.1#"));
    try std.testing.expect(contains(try w.read("lib", "CHANGELOG.md"), "## [Unreleased]\n\n### Changed\n\n- Pins dep 0.1.1.\n"));
    try std.testing.expectEqual(1, try w.gated(pinned));
    try std.testing.expectEqualStrings(pinned, try w.remoteAt("lib", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
    // Pinned there already: nothing moves.
    const again = try w.f.bay("lib", &.{ "pin", "dep", "0.1.1" });
    try std.testing.expect(succeeded(again));
    try std.testing.expect(contains(again.stderr, "dep is pinned at v0.1.1 already: nothing moved"));
    try std.testing.expectEqualStrings(pinned, try w.head("lib"));
    // With entries of its own waiting, the re-pin is released with them.
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const released = try w.f.bay("lib", &.{ "pin", "dep", "0.1.2" });
    try std.testing.expect(succeeded(released));
    const commit = try w.head("lib");
    try std.testing.expectEqualStrings("Release v0.1.1", try w.out("lib", &.{ "log", "-1", "--format=%s" }));
    try std.testing.expectEqualStrings("Pin dep 0.1.2", try w.out("lib", &.{ "log", "-1", "--format=%s", "HEAD^" }));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/tags/v0.1.1"));
    const log = try w.read("lib", "CHANGELOG.md");
    try std.testing.expect(contains(log, "- Pins dep 0.1.2.\n"));
    try std.testing.expect(contains(log, "### Fixed\n\n- A fix.\n"));
}

test "a dry run makes the release commit in a copy at its version and builds it, refusing one that does not build there" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    // A build that refuses a manifest whose version differs from a file of its own: the
    // release sets the manifest's alone, so its commit does not configure.
    try w.f.write("lib", "version.zig", "pub const version = \"0.1.0\";\n");
    try w.f.write("lib", "build.zig", gate_build ++
        \\comptime {
        \\    const zon = @import("build.zig.zon").version;
        \\    const own = @import("version.zig").version;
        \\    if (!std.mem.eql(u8, zon, own)) @compileError("version.zig names " ++ own ++ "; build.zig.zon names " ++ zon);
        \\}
        \\
    );
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "A version of its own" });
    try w.git("lib", &.{ "push", "--quiet", "origin", "main" });
    try familyPolicy(&w, "lib", "family");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const start = try w.head("lib");
    const candidate = try std.fs.path.join(w.f.a, &.{ "lib", ".zig-cache", "bay", "release-candidate" });

    // Alone, and as a train's car: refused in the plan, before any commit, with Zig's words.
    const alone = try w.releaseIn("lib", &.{"--dry-run"});
    try std.testing.expect(refused(alone));
    try std.testing.expect(contains(alone.stderr, "version.zig names 0.1.0; build.zig.zon names 0.1.1"));
    try std.testing.expect(contains(alone.stderr, "the version commit, at 0.1.1, does not build here, so it would not land"));
    try w.f.write(".", "bay.work", ".{ .members = .{ \"lib\" } }\n");
    const plan = try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" });
    try std.testing.expect(refused(plan));
    try std.testing.expect(contains(plan.stderr, "version.zig names 0.1.0; build.zig.zon names 0.1.1"));
    try std.testing.expect(contains(plan.stderr, "lib: its release commit, at 0.1.1, does not build here, so the train would stop at it"));
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));

    // A build that reads the manifest's version alone configures at any: the plan passes, and
    // the copy goes. Its `generate` asks git where it stands, as preflight's does, and is
    // refused anywhere but at its repository's top: each copy is a repository of its own.
    const generate_line = "    b.step(\"generate\", \"Make what follows from the pins\").dependOn(&generated.step);\n";
    try w.f.write("lib", "build.zig", try std.mem.replaceOwned(u8, w.f.a, gate_build, generate_line,
        \\    const where = b.addSystemCommand(&.{ "git", "rev-parse", "--show-prefix" });
        \\    where.setCwd(b.path("."));
        \\    where.has_side_effects = true;
        \\    where.expectStdOutEqual("\n");
        \\    generated.step.dependOn(&where.step);
        \\
    ++ generate_line));
    try w.git("lib", &.{ "rm", "--quiet", "version.zig" });
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "The manifest's version alone" });
    const clean = try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" });
    if (!succeeded(clean)) std.debug.print("{s}\n{s}\n", .{ clean.stdout, clean.stderr });
    try std.testing.expect(succeeded(clean));
    try std.testing.expect(contains(clean.stderr, "its release commit, at 0.1.1, builds (made in a copy: bay fetch, bay check)"));
    try std.testing.expectError(error.FileNotFound, w.f.tmp.dir.access(w.f.io, candidate, .{}));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
}

test "a dry run's tidy resolves the package itself in its copy, with tidy's pins: a member pinned at an older release builds once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // shuttle's shape: shuttle pinned aegis 0.2.4, aegis is a member at its release 0.5.0, and
    // shuttle develops with shakedown, which depends on shuttle. Here lib pins core 0.1.0, core
    // is a member at its release 0.1.1, and lib develops with tool, which depends on lib: tool's
    // lib is the package itself, and its core the member's tree.
    const loads = struct {
        fn one(comptime name: []const u8) []const u8 {
            return "pub fn build(b: *std.Build) void {\n    _ = b.dependency(\"" ++ name ++ "\", .{});\n";
        }
    };
    // No build has a `generate` step, as shuttle's package build has none: the dry run
    // configures both builds, the development build among them.
    const no_generate = try std.mem.replaceOwned(u8, a, gate_build, "    b.step(\"generate\", \"Make what follows from the pins\").dependOn(&generated.step);\n", "");
    try w.package("core", "0.1.0", "");
    // Its next release, a commit of its own at 0.1.1: another hash than 0.1.0's.
    try w.f.write("core", "build.zig.zon", try std.mem.replaceOwned(u8, a, try w.read("core", "build.zig.zon"), "\"0.1.0\"", "\"0.1.1\""));
    try w.git("core", &.{ "commit", "--quiet", "-am", "0.1.1" });
    try w.git("core", &.{ "push", "--quiet", "origin", "main" });
    try w.git("core", &.{ "tag", "v0.1.1" });
    try w.git("core", &.{ "push", "--quiet", "origin", "v0.1.1" });
    // lib 0.1.0 pins core 0.1.0, and tool 0.1.0 depends on lib 0.1.0.
    for ([_][]const u8{ "lib", "tool" }, [_][]const u8{ "core", "lib" }, [_][]const u8{ loads.one("core"), loads.one("lib") }) |dir, on, header| {
        try w.package(dir, "0.1.0", "");
        try std.testing.expect(succeeded(try w.f.bay(dir, &.{ "add", try a.print("{s}#v0.1.0", .{try w.pinUrl(on)}) })));
        try w.f.write(dir, "build.zig", try std.mem.replaceOwned(u8, a, no_generate, "pub fn build(b: *std.Build) void {\n", header));
        try w.git(dir, &.{ "add", "." });
        try w.git(dir, &.{ "commit", "--quiet", "-m", try a.print("Depend on {s}", .{on}) });
        try w.git(dir, &.{ "push", "--quiet", "origin", "main" });
        try w.git(dir, &.{ "tag", "--force", "v0.1.0" });
        try w.git(dir, &.{ "push", "--quiet", "--force", "origin", "v0.1.0" });
    }
    try std.testing.expect(succeeded(try w.f.bay("lib", &.{ "add", "--dev", try a.print("{s}#v0.1.0", .{try w.pinUrl("tool")}) })));
    try w.f.write("lib", "build.zig", try std.mem.replaceOwned(u8, a, try w.read("lib", "build.zig"), "pub fn dev(b: *std.Build, _: type) void {\n", "pub fn dev(b: *std.Build, _: type) void {\n    _ = b.dependency(\"tool\", .{});\n"));
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "Develop with tool" });
    try w.git("lib", &.{ "push", "--quiet", "origin", "main" });
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"lib\" } }\n");
    const head = try w.head("lib");

    const plan = try w.f.bay("lib", &.{ "tidy", "--dry-run" });
    if (!succeeded(plan)) std.debug.print("{s}\n{s}\n", .{ plan.stdout, plan.stderr });
    try std.testing.expect(succeeded(plan));
    try std.testing.expect(contains(plan.stderr, "core would be pinned at its release"));
    try std.testing.expect(std.mem.find(u8, plan.stderr, "file exists in modules") == null);
    try std.testing.expectEqualStrings(head, try w.head("lib"));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
}
