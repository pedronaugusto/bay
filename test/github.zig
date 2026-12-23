//! bay's readers of GitHub's REST answers, run on answers GitHub gave, kept under `github/` as
//! `gh api` printed them: each is read as bay reads it. A field GitHub's schema allows to be
//! null is null in some of them (a skipped job's `runner_id`, a queued job's `conclusion`), which
//! a hand-written answer left out.
const std = @import("std");
const github = @import("github");

test "a release tier's run and jobs are read: preflight's, 50 jobs, a skipped one with no runner among them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(50, (try github.readJobs(a, @embedFile("github/preflight-release-green.jobs.json"))).len);
    const run = try github.readRun(a, @embedFile("github/preflight-release-green.run.json"));
    try std.testing.expect(run.completed());
    try std.testing.expect(run.own());
    try std.testing.expectEqualStrings("success", run.conclusion.?);
}

test "a cancelled run's jobs are read, skipped and cancelled ones with no runner among them: glint's release tier" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The answer bay could not read once: "gate / tier", skipped, has `"runner_id": null`.
    const jobs = try github.readJobs(a, @embedFile("github/glint-release-cancelled.jobs.json"));
    const tier = for (jobs) |job| {
        if (std.mem.eql(u8, job.name, "gate / tier")) break job;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(!tier.active());
    const run = try github.readRun(a, @embedFile("github/glint-release-cancelled.run.json"));
    try std.testing.expectEqualStrings("cancelled", run.conclusion.?);
}

test "a run still going is read so, its queued jobs holding runners" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A release tier's jobs as GitHub listed them mid-run: queued, in progress and ended.
    const jobs = try github.readJobs(a, @embedFile("github/glint-release-in-progress.jobs.json"));
    var queued: usize = 0;
    for (jobs) |job| if (std.mem.eql(u8, job.status, "queued")) {
        queued += 1;
        try std.testing.expect(job.active());
    };
    try std.testing.expect(queued != 0);
    const run = try github.readRun(a, @embedFile("github/bay-push-in-progress.run.json"));
    try std.testing.expect(!run.completed());
    const pushed = try github.readJobs(a, @embedFile("github/bay-push-in-progress.jobs.json"));
    try std.testing.expect(pushed.len != 0);
}

test "the runs a dispatch is looked for among are read, each with its commit and when it was made" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const runs = try github.readRuns(arena.allocator(), @embedFile("github/preflight-dispatched.runs.json"));
    try std.testing.expect(runs.len != 0);
    for (runs) |run| {
        try std.testing.expectEqual(40, run.head_sha.len);
        try std.testing.expect(run.created_at.len != 0);
        try std.testing.expect(run.completed());
    }
}

test "a published release is read as the GitHub Release step reads it: its id, its upload template, its page and its files" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const release = try github.readRelease(arena.allocator(), @embedFile("github/bay-v0.3.0.release.json"));
    try std.testing.expect(std.mem.startsWith(u8, release.upload_url, "https://uploads.github.com/repos/pedronaugusto/bay/releases/"));
    try std.testing.expect(std.mem.endsWith(u8, release.upload_url, "/assets{?name,label}"));
    try std.testing.expectEqualStrings("https://github.com/pedronaugusto/bay/releases/tag/v0.3.0", release.html_url);
    try std.testing.expect(release.assets.len != 0);
    for (release.assets) |asset| try std.testing.expect(asset.name.len != 0);
    try std.testing.expect(release.body != null);
}

test "an owner's repositories are read as owner/name, and a repository's runs counted in all where its page shows one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try github.readRepositories(a, @embedFile("github/owner-public.repos.json"));
    try std.testing.expectEqual(2, names.len);
    try std.testing.expectEqualStrings("pedronaugusto/aegis", names[0]);
    try std.testing.expectEqualStrings("pedronaugusto/airlock", names[1]);
    const one = @embedFile("github/bay-one.runs.json");
    try std.testing.expectEqual(163, try github.readRunCount(a, one));
    try std.testing.expectEqual(1, (try github.readRuns(a, one)).len);
}

test "the artifacts of preflight's proof job are read with the run that made each and the commit it ran on: bay's ci tier at 3728a81, its land/ run and its main run" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const artifacts = try github.readArtifacts(arena.allocator(), @embedFile("github/bay-ci.artifacts.json"));
    try std.testing.expectEqual(2, artifacts.len);
    for (artifacts) |artifact| {
        try std.testing.expectEqualStrings("preflight-ci-3728a81b489d204c2990e1b759304d2d1c8363fa", artifact.name);
        try std.testing.expect(!artifact.expired);
        try std.testing.expectEqualStrings("3728a81b489d204c2990e1b759304d2d1c8363fa", artifact.workflow_run.?.head_sha);
        try std.testing.expect(artifact.ownRun("3728a81b489d204c2990e1b759304d2d1c8363fa"));
    }
    try std.testing.expectEqual(47023583983, artifacts[0].workflow_run.?.id);
    try std.testing.expectEqual(47003602279, artifacts[1].workflow_run.?.id);
}
