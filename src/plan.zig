//! `ci/plan.json`: what a package's hosted workflow runs, in the format preflight's `generate`
//! writes beside the workflow and its docs/plan.md describes: which jobs each tier has, which of
//! them are one work in two tiers, how many runners a run holds at once, and the artifact a green
//! run leaves. bay reads it at a commit to know which runs prove a release (`proof.zig`), and
//! reads nothing of the workflow itself, so any CI that writes the file can prove one.
const std = @import("std");
const strand = @import("strand");

/// The file, from the package's own directory.
pub const path = "ci/plan.json";

/// The version of the format bay reads. A field added keeps it and is passed over; one taken
/// away, or meaning something else, raises it, and a plan of another version is refused.
pub const schema_version = 1;

/// The two fields of a plan's `proof`: a tier's name, and the full commit its run tested.
const tier_field = "{tier}";
const commit_field = "{commit}";

/// A package's plan, as far as bay reads it. Its strings are the file's bytes.
pub const Plan = struct {
    /// The workflow's file name in the repository's `.github/workflows`: the tiers are runs of it.
    workflow: []const u8,
    /// The name of the artifact a tier's green run leaves, `{tier}` and `{commit}` in it.
    proof: []const u8,
    tiers: []const Tier,

    /// The tier of that name; null where the plan has none.
    pub fn named(plan: Plan, name: []const u8) ?Tier {
        for (plan.tiers) |one| if (std.mem.eql(u8, one.name, name)) return one;
        return null;
    }

    /// The artifact a green run of the tier `name` leaves at `commit`.
    pub fn artifact(plan: Plan, a: std.mem.Allocator, name: []const u8, commit: []const u8) error{OutOfMemory}![]const u8 {
        return std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, plan.proof, tier_field, name), commit_field, commit);
    }

    /// The tier whose green run at `commit` leaves the artifact `name`; null where none does.
    pub fn provenBy(plan: Plan, a: std.mem.Allocator, name: []const u8, commit: []const u8) error{OutOfMemory}!?Tier {
        for (plan.tiers) |one| if (std.mem.eql(u8, name, try plan.artifact(a, one.name, commit))) return one;
        return null;
    }
};

pub const Tier = struct {
    name: []const u8,
    /// Whether the workflow runs the tier when it is dispatched with its name as the input `tier`.
    dispatch: bool,
    /// The most runners a run of the tier holds at once for its jobs, on every system and on macOS.
    at_once: struct { jobs: u32, macos: u32 },
    jobs: []const Job,
};

/// A job of a tier: its name as a run shows it, and what it does, one text for the same work in
/// whichever tier.
pub const Job = struct { name: []const u8, work: []const u8 };

/// The plan a file holds, or why bay cannot read it.
pub const Parsed = union(enum) { plan: Plan, invalid: []const u8 };

/// Reads the plan `text`, which must outlive it.
pub fn parse(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Parsed {
    // The version alone first: a plan of another one has any shape beside it.
    const header = strand.json.parseLeaky(struct { schema_version: u32 }, a, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid = try a.print("it names no schema_version bay can read ({t})", .{err}) },
    };
    if (header.schema_version != schema_version)
        return .{ .invalid = try a.print("its schema_version is {d}, and this bay reads {d}", .{ header.schema_version, schema_version }) };
    var diagnostics: strand.core.Diagnostics = .{};
    const plan = strand.json.parseLeaky(Plan, a, text, .{ .ignore_unknown_fields = true, .diagnostics = &diagnostics }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostics.locate(text);
            return .{ .invalid = try a.print("line {d}: {t}", .{ diagnostics.line orelse 1, err }) };
        },
    };
    return if (try refused(a, plan)) |why| .{ .invalid = why } else .{ .plan = plan };
}

/// What of a plan is not as its format says, where something is.
fn refused(a: std.mem.Allocator, plan: Plan) error{OutOfMemory}!?[]const u8 {
    if (!isName(plan.workflow)) return try a.print("its workflow \"{s}\" is no workflow's file name", .{plan.workflow});
    if (std.mem.count(u8, plan.proof, tier_field) != 1 or std.mem.count(u8, plan.proof, commit_field) != 1 or !isName(try plan.artifact(a, "t", "c")))
        return try a.print("its proof \"{s}\" is no artifact's name with " ++ tier_field ++ " and " ++ commit_field ++ " once each in it", .{plan.proof});
    for (plan.tiers, 0..) |tier, n| {
        if (!isName(tier.name)) return try a.print("\"{s}\" is no tier's name", .{tier.name});
        for (plan.tiers[0..n]) |earlier| if (std.mem.eql(u8, earlier.name, tier.name)) return try a.print("it lists the tier {s} twice", .{tier.name});
        for (tier.jobs) |job| {
            if (job.name.len == 0) return try a.print("a job of its {s} tier has no name", .{tier.name});
            if (!isWork(job.work)) return try a.print("the work of its {s} tier's job \"{s}\" is not 64 lowercase hex digits", .{ tier.name, job.name });
        }
    }
    return null;
}

/// Whether `text` is a name that stands in a URL, a query and a JSON string as it is: a file's,
/// an artifact's or a tier's.
fn isName(text: []const u8) bool {
    if (text.len == 0 or text[0] == '.') return false;
    for (text) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_' => {},
        else => return false,
    };
    return true;
}

fn isWork(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// A plan preflight wrote: its own sample's, byte for byte.
const sample = @embedFile("plan_sample.json");

test "a plan preflight writes is read: its tiers in order, each one's jobs, runners and artifact, and the work two tiers share" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plan = (try parse(a, sample)).plan;
    try std.testing.expectEqualStrings("ci.yml", plan.workflow);
    try std.testing.expectEqual(3, plan.tiers.len);
    for ([_][]const u8{ "ci", "release", "nightly" }, plan.tiers) |name, tier| {
        try std.testing.expectEqualStrings(name, tier.name);
        try std.testing.expect(tier.dispatch);
        try std.testing.expect(tier.jobs.len != 0);
        try std.testing.expect(tier.at_once.jobs != 0 and tier.at_once.jobs <= tier.jobs.len);
        try std.testing.expect(tier.at_once.macos != 0 and tier.at_once.macos < tier.at_once.jobs);
    }
    const commit = "1111111111111111111111111111111111111111";
    try std.testing.expectEqualStrings("preflight-release-" ++ commit, try plan.artifact(a, "release", commit));
    try std.testing.expectEqualStrings("nightly", (try plan.provenBy(a, "preflight-nightly-" ++ commit, commit)).?.name);
    // The site's docs, an artifact of the same run, prove no tier.
    try std.testing.expect(try plan.provenBy(a, "preflight-api-docs-" ++ commit, commit) == null);
    try std.testing.expect(try plan.provenBy(a, "preflight-ci-2222222222222222222222222222222222222222", commit) == null);
    try std.testing.expect(plan.named("fuzz") == null);
    // The ci tier's test job is the release tier's; its source checks, at another bar, are not.
    const workOf = struct {
        fn of(tier: Tier, name: []const u8) ![]const u8 {
            for (tier.jobs) |job| if (std.mem.eql(u8, job.name, name)) return job.work;
            return error.TestJobMissing;
        }
    }.of;
    const ci = plan.named("ci").?;
    const release = plan.named("release").?;
    try std.testing.expectEqualStrings(try workOf(ci, "test (ubuntu-latest, Debug)"), try workOf(release, "test (ubuntu-latest, Debug)"));
    try std.testing.expect(!std.mem.eql(u8, try workOf(ci, "source checks"), try workOf(release, "source checks")));
}

test "a plan of another version is refused, naming it and the one read, whatever else it holds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const later = try std.mem.replaceOwned(u8, a, sample, "\"schema_version\": 1", "\"schema_version\": 2");
    try std.testing.expectEqualStrings("its schema_version is 2, and this bay reads 1", (try parse(a, later)).invalid);
    try std.testing.expectEqualStrings("its schema_version is 7, and this bay reads 1", (try parse(a, "{\"schema_version\":7,\"tiers\":{}}")).invalid);
    for ([_][]const u8{ "", "[]", "{\"tiers\":[]}", "{\"schema_version\":\"1\"}" }) |text|
        try std.testing.expect(std.mem.startsWith(u8, (try parse(a, text)).invalid, "it names no schema_version bay can read ("));
}

test "a field a plan holds beside those bay reads is passed over, and one it lacks is refused by its line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const more = try std.mem.replaceOwned(u8, a, sample, "\"dispatch\": true,", "\"dispatch\": true, \"minutes\": 20,");
    try std.testing.expectEqual(3, (try parse(a, more)).plan.tiers.len);
    const less = try std.mem.replaceOwned(u8, a, sample, "      \"dispatch\": true,\n", "");
    const why = (try parse(a, less)).invalid;
    try std.testing.expect(std.mem.startsWith(u8, why, "line "));
    try std.testing.expect(std.mem.endsWith(u8, why, ": MissingField"));
}

test "a plan whose names, proof or works are not as its format says is refused by what is wrong" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = "{\"schema_version\":1,\"workflow\":\"ci.yml\",\"proof\":\"p-{tier}-{commit}\",\"tiers\":[" ++
        "{\"name\":\"ci\",\"dispatch\":false,\"at_once\":{\"jobs\":1,\"macos\":0},\"jobs\":[{\"name\":\"test\",\"os\":\"ubuntu-latest\",\"work\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"}]}," ++
        "{\"name\":\"release\",\"dispatch\":true,\"at_once\":{\"jobs\":0,\"macos\":0},\"jobs\":[]}]}";
    try std.testing.expectEqual(0, (try parse(a, good)).plan.named("release").?.jobs.len);
    for ([_][3][]const u8{
        .{ "\"ci.yml\"", "\"../ci.yml\"", "its workflow \"../ci.yml\" is no workflow's file name" },
        .{ "\"ci.yml\"", "\"\"", "its workflow \"\" is no workflow's file name" },
        .{ "p-{tier}-{commit}", "p-{tier}", "its proof \"p-{tier}\" is no artifact's name with {tier} and {commit} once each in it" },
        .{ "p-{tier}-{commit}", "p-{commit}", "its proof \"p-{commit}\" is no artifact's name with {tier} and {commit} once each in it" },
        .{ "p-{tier}-{commit}", "p-{tier}-{commit}-{run}", "its proof \"p-{tier}-{commit}-{run}\" is no artifact's name with {tier} and {commit} once each in it" },
        .{ "p-{tier}-{commit}", "p&{tier}-{commit}", "its proof \"p&{tier}-{commit}\" is no artifact's name with {tier} and {commit} once each in it" },
        .{ "\"name\":\"ci\"", "\"name\":\"release\"", "it lists the tier release twice" },
        .{ "\"name\":\"ci\"", "\"name\":\"c i\"", "\"c i\" is no tier's name" },
        .{ "\"name\":\"test\"", "\"name\":\"\"", "a job of its ci tier has no name" },
        .{ "\"0123", "\"A123", "the work of its ci tier's job \"test\" is not 64 lowercase hex digits" },
        .{ "\"0123", "\"123", "the work of its ci tier's job \"test\" is not 64 lowercase hex digits" },
    }) |case| try std.testing.expectEqualStrings(case[2], (try parse(a, try std.mem.replaceOwned(u8, a, good, case[0], case[1]))).invalid);
}
