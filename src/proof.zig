//! A release's proof, and the runs bay dispatches after a train.
//!
//! A release on GitHub is proved by the runs of the head it is cut from, its base: the landed
//! head of its default branch, whose green runs, of whatever tiers, ran every job of its release
//! tier between them (`proving`). Its version commit is that head cut (`notCut`): every file the
//! same but the manifest's `.version`, the CHANGELOG's `[Unreleased]` section become the
//! version's, and, in a train, each pin of a workspace member moved from a commit onto that
//! commit cut. So no run is made for a release: what its runs ran is what it tags, as Go and
//! Rust release a commit their CI ran green. Each tier's runs at a commit are found by the artifact
//! preflight's `proof` job uploads once its gate is green, `preflight-<tier>-<commit>`, and each
//! such run must be of the repository's own code and have ended green (`seen`).
//!
//! The runs bay dispatches itself warm a train's members' caches (`warm`), paced to the
//! account's runners. GitHub Free runs 20 jobs at once, 5 of them on macOS, and a job left
//! queued past its runner's wait is cancelled unrun (almanac 44324896023): a run is dispatched
//! only while the jobs its plan holds fit beside the jobs the runs already going still hold, its
//! plan read from the matrices ci.yml carries. What a run going holds is read from GitHub at each
//! look, its jobs queued or in progress, so the next run starts as the last ones' tails leave
//! room; a run dispatched and not yet shown, or between its phases with no job listed, holds its
//! plan. A run whose plan alone is past the budget starts when the batch holds no runner. Of the
//! account's runners the batch takes 14 jobs, 3 of them on macOS (`releases`): the rest are kept
//! for the account's landings, whose ci runs never wait behind a batch's.
//!
//! The account's runners are shared with every other run of the account. Its 5 macOS runners
//! are the ones that run out: a landing's ci, a nightly and a hand dispatch each hold some, and
//! a macOS job left waiting past its runner's wait is cancelled unrun. A run with macOS jobs is
//! dispatched only while they fit beside every macOS job the account's runs hold, the batch's and
//! every other's, read from the runs going in each of the owner's repositories (`Account`). That
//! reading costs two requests a repository with runs, so it is made only for a macOS run about to
//! go, and at most once in `account_looks` looks (five minutes at the 30 seconds between looks).
//! GitHub's own pace the batch still does not see: a run going that has a job queued at two looks
//! in a row waits for a runner the account does not have, whoever holds them, and nothing more is
//! dispatched until its jobs start.
const std = @import("std");
const strand = @import("strand");
const aegis = @import("aegis");
const almanac = @import("almanac");
const Io = std.Io;
const github = @import("github.zig");
const say = @import("say.zig");
const changelog = @import("changelog.zig");
const manifest = @import("manifest.zig");
const git_source = @import("git.zig");

/// The workflow file a run is dispatched in, as preflight generates it.
pub const workflow = "ci.yml";

/// What a batch's runs may hold at once.
pub const Budget = struct { jobs: u32, macos: u32 };

/// GitHub Free's runners for an account: 20 jobs at once, 5 on macOS.
pub const account: Budget = .{ .jobs = 20, .macos = 5 };

/// The runners a batch leaves free for the account's landings: their ci runs never wait behind
/// a release's in GitHub's queue, where a landing that waited an hour or more behind releases
/// held up every session that needed it.
pub const landings: Budget = .{ .jobs = 6, .macos = 2 };

/// What a batch's runs hold at most: the account's runners but those kept for landings.
pub const releases: Budget = .{ .jobs = account.jobs - landings.jobs, .macos = account.macos - landings.macos };

/// The jobs a run holds at its most at once, and how many of them are on macOS.
pub const Demand = struct {
    jobs: u32 = 0,
    macos: u32 = 0,

    /// As much of `budget` as the run takes: all of it, where its plan is larger.
    fn within(demand: Demand, budget: Budget) Demand {
        return .{ .jobs = @min(demand.jobs, budget.jobs), .macos = @min(demand.macos, budget.macos) };
    }

    /// Whether a run of this plan may start beside `busy`: its jobs fit beside them, or the
    /// batch holds no runner at all.
    fn fits(demand: Demand, busy: Demand, budget: Budget) bool {
        if (busy.jobs == 0) return true;
        const takes = demand.within(budget);
        return busy.jobs + takes.jobs <= budget.jobs and busy.macos + takes.macos <= budget.macos;
    }

    /// Whether the run's macOS jobs fit in the account's macOS runners beside those the batch
    /// holds (`busy`) and those the account's other runs hold (`others`): all of them at once
    /// where its plan has no more than the account runs, else with none held.
    fn macosFits(demand: Demand, busy: Demand, others: u32) bool {
        if (demand.macos == 0) return true;
        return busy.macos + others + @min(demand.macos, account.macos) <= account.macos;
    }
};

/// How many looks a reading of the account's other runs stands before it is made again: five
/// minutes at the 30 seconds between looks, where each reading costs two requests a repository.
const account_looks = 10;

/// What the account's runs outside the batch hold of its macOS runners, as last read.
pub const Account = struct {
    owner: []const u8,
    /// The owner's repositories with runs, listed at the first reading.
    repositories: ?[]const []const u8 = null,
    /// The macOS jobs the account's other runs held, queued or in progress, at the last reading.
    macos: u32 = 0,
    /// The look the last reading was made at; null before any.
    read_at: ?u64 = null,
};

/// The owner of `repository` (`owner/name`).
fn ownerOf(repository: []const u8) []const u8 {
    return repository[0 .. std.mem.findScalar(u8, repository, '/') orelse repository.len];
}

/// Whether the run `ran` of `repository` is one of the batch's: a head's run found, or one at
/// the commit a head dispatched and has not found yet.
fn batchRun(states: []const State, heads: []const Head, repository: []const u8, ran: github.Run) bool {
    for (states, heads) |state, head| switch (state) {
        .running => |running| if (running.id == ran.id) return true,
        .looking => if (std.mem.eql(u8, head.repository, repository) and std.mem.eql(u8, head.sha, ran.head_sha)) return true,
        .pending, .done => {},
    };
    return false;
}

/// Reads what the account's runs outside the batch hold of its macOS runners: the jobs queued or
/// in progress of every run going in each of the owner's repositories, but the batch's. A
/// reading GitHub refuses is said and stands as the last, to be made again `account_looks` looks on.
fn readAccount(io: Io, a: std.mem.Allocator, api: github.Api, held: *Account, looks: u64, states: []const State, heads: []const Head) !void {
    held.read_at = looks;
    var problem: github.Problem = .{};
    const macos = count: {
        const repositories = held.repositories orelse listed: {
            var with_runs: std.ArrayList([]const u8) = .empty;
            const all = github.repositories(api, held.owner, &problem) catch |err| break :count err;
            for (all) |repository| if (github.hasRuns(api, repository, &problem) catch |err| break :count err) try with_runs.append(a, repository);
            held.repositories = with_runs.items;
            break :listed with_runs.items;
        };
        var macos: u32 = 0;
        for (repositories) |repository| for (github.runsGoing(api, repository, &problem) catch |err| break :count err) |ran| {
            if (batchRun(states, heads, repository, ran)) continue;
            for (github.jobs(api, repository, ran.id, &problem) catch |err| break :count err) |job| {
                if (job.active() and job.onMacos()) macos += 1;
            }
        };
        break :count macos;
    } catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitHub => return say.note(io, "{s}'s other runs could not be read, so their macOS jobs stand at the last reading's {d}: {s}", .{ held.owner, held.macos, problem.what }),
    };
    if (macos != held.macos) try say.note(io, "{s}'s other runs hold {d} of its {d} macOS runners", .{ held.owner, macos, account.macos });
    held.macos = macos;
}

/// What a run going holds of the runners, as GitHub lists its jobs: those queued or in
/// progress. Null where none is (a run not started, or between its phases): its plan counts.
fn heldBy(job_list: []const github.Job) ?Demand {
    var held: Demand = .{};
    for (job_list) |job| if (job.active()) {
        held.jobs += 1;
        if (job.onMacos()) held.macos += 1;
    };
    return if (held.jobs == 0) null else held;
}

/// One look at a run going, as its jobs stand: what it holds, and how many looks in a row a
/// job of it has been queued.
fn look(running: *Running, job_list: []const github.Job) void {
    running.holds = heldBy(job_list);
    const queued = for (job_list) |job| {
        if (std.mem.eql(u8, job.status, "queued")) break true;
    } else false;
    running.queued_looks = if (queued) running.queued_looks + 1 else 0;
}

/// The head to dispatch now, if any: none while a run going has had a job queued past one look
/// (the account is full, whoever fills it); else the first one pending whose plan fits beside
/// what the runs going hold, its macOS jobs beside those of its owner's other runs as last read
/// (`accounts`; an owner not read holds none).
fn next(states: []const State, heads: []const Head, budget: Budget, accounts: []const Account) ?usize {
    var busy: Demand = .{};
    for (states, heads) |state, head| {
        const holds = switch (state) {
            .looking => head.demand.within(budget),
            .running => |running| holds: {
                if (running.queued_looks > 1) return null;
                break :holds running.holds orelse head.demand.within(budget);
            },
            .pending, .done => continue,
        };
        busy.jobs += holds.jobs;
        busy.macos += holds.macos;
    }
    for (states, heads, 0..) |state, head, index| {
        if (state != .pending or !head.demand.fits(busy, budget)) continue;
        const others = for (accounts) |held| {
            if (std.mem.eql(u8, held.owner, ownerOf(head.repository))) break held.macos;
        } else 0;
        if (head.demand.macosFits(busy, others)) return index;
    }
    return null;
}

/// The account of `owner` among `accounts`, added where it is not there yet.
fn accountOf(a: std.mem.Allocator, accounts: *std.ArrayList(Account), owner: []const u8) !*Account {
    for (accounts.items) |*held| if (std.mem.eql(u8, held.owner, owner)) return held;
    try accounts.append(a, .{ .owner = owner });
    return &accounts.items[accounts.items.len - 1];
}

/// Whether the reading of `held` has stood `account_looks` looks by look `looks`, or was never made.
fn stale(held: Account, looks: u64) bool {
    const at = held.read_at orelse return true;
    return looks - at >= account_looks;
}

/// What a batch does next: the head it dispatches, the account it reads first, or nothing
/// until its next look.
const Turn = union(enum) { dispatch: usize, read: *Account, wait };

/// The turn at look `looks`: the head that would go next (`next`), or, where that has macOS jobs
/// and its owner's other runs were never read or have stood their time, those. A reading
/// that has stood its time holds no head back, so it is made again.
fn turn(a: std.mem.Allocator, states: []const State, heads: []const Head, budget: Budget, accounts: *std.ArrayList(Account), looks: u64) !Turn {
    var read: std.ArrayList(Account) = .empty;
    for (accounts.items) |held| if (!stale(held, looks)) try read.append(a, held);
    const index = next(states, heads, budget, read.items) orelse return .wait;
    if (heads[index].demand.macos == 0) return .{ .dispatch = index };
    const held = try accountOf(a, accounts, ownerOf(heads[index].repository));
    return if (stale(held.*, looks)) .{ .read = held } else .{ .dispatch = index };
}

test "a head with macOS jobs goes only once its owner's other runs are read, whatever goes before it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sha = "0000000000000000000000000000000000000000";
    const heads = [_]Head{
        .{ .name = "l", .repository = "o/l", .ref = "main", .sha = sha, .tier = "ci", .demand = .{ .jobs = 4 } },
        .{ .name = "m", .repository = "o/m", .ref = "main", .sha = sha, .tier = "ci", .demand = .{ .jobs = 4, .macos = 1 } },
    };
    var states = [_]State{ .pending, .pending };
    var accounts: std.ArrayList(Account) = .empty;
    // The first asks nothing of the macOS runners, and goes with nothing read.
    try std.testing.expectEqual(0, (try turn(a, &states, &heads, releases, &accounts, 0)).dispatch);
    states[0] = .{ .looking = .{ .since = "" } };
    // The second waits for the reading, which finds the account's five all held.
    const held = (try turn(a, &states, &heads, releases, &accounts, 0)).read;
    try std.testing.expectEqualStrings("o", held.owner);
    held.macos = 5;
    held.read_at = 0;
    try std.testing.expect(try turn(a, &states, &heads, releases, &accounts, 0) == .wait);
    try std.testing.expect(try turn(a, &states, &heads, releases, &accounts, account_looks - 1) == .wait);
    // Read again once the reading has stood its time, and it goes when they are free.
    const again = (try turn(a, &states, &heads, releases, &accounts, account_looks)).read;
    again.macos = 0;
    again.read_at = account_looks;
    try std.testing.expectEqual(1, (try turn(a, &states, &heads, releases, &accounts, account_looks)).dispatch);
}

test "a run going with a job queued past one look holds back the batch's dispatches, whoever fills the account" {
    const head: Head = .{ .name = "a", .repository = "o/a", .ref = "release/v0.1.1", .sha = "0000000000000000000000000000000000000000", .tier = "release", .demand = .{ .jobs = 3, .macos = 1 } };
    const heads = [_]Head{ head, head };
    var running: Running = .{ .id = 1 };
    const waiting = [_]github.Job{
        .{ .name = "linux", .status = "in_progress", .labels = &.{"ubuntu-latest"} },
        .{ .name = "macos", .status = "queued", .labels = &.{"macos-latest"} },
    };
    const started = [_]github.Job{
        .{ .name = "linux", .status = "in_progress", .labels = &.{"ubuntu-latest"} },
        .{ .name = "macos", .status = "in_progress", .labels = &.{"macos-latest"} },
    };
    // Queued at one look: a job GitHub has not started yet, which says nothing of the account.
    look(&running, &waiting);
    try std.testing.expectEqual(1, next(&.{ .{ .running = running }, .pending }, &heads, account, &.{}).?);
    // Queued at the next look too: the account has no runner for it, and nothing is dispatched.
    look(&running, &waiting);
    try std.testing.expect(next(&.{ .{ .running = running }, .pending }, &heads, account, &.{}) == null);
    // Its jobs started: room again.
    look(&running, &started);
    try std.testing.expectEqual(1, next(&.{ .{ .running = running }, .pending }, &heads, account, &.{}).?);
    // Room by the plan matters still: a plan past what is left waits.
    try std.testing.expect(next(&.{ .{ .running = running }, .pending }, &.{ head, .{ .name = "b", .repository = "o/b", .ref = "release/v0.2.0", .sha = "1111111111111111111111111111111111111111", .tier = "release", .demand = .{ .jobs = 19 } } }, account, &.{}) == null);
}

test "a run going holds its jobs queued or in progress, and the next starts once they leave room" {
    const tail = [_]github.Job{
        .{ .name = "a", .status = "completed", .labels = &.{"ubuntu-latest"} },
        .{ .name = "b", .status = "completed", .labels = &.{"macos-latest"} },
        .{ .name = "c", .status = "in_progress", .labels = &.{"windows-latest"} },
        .{ .name = "d", .status = "queued", .labels = &.{"macos-15"} },
    };
    const held = heldBy(&tail).?;
    try std.testing.expectEqual(2, held.jobs);
    try std.testing.expectEqual(1, held.macos);
    try std.testing.expect(heldBy(tail[0..2]) == null);
    // Beside a tail of 2: a plan of 18 fits, 19 does not; one past the budget waits for none held.
    try std.testing.expect((Demand{ .jobs = 18, .macos = 4 }).fits(held, account));
    try std.testing.expect(!(Demand{ .jobs = 19 }).fits(held, account));
    try std.testing.expect(!(Demand{ .jobs = 3, .macos = 5 }).fits(held, account));
    try std.testing.expect(!(Demand{ .jobs = 41, .macos = 9 }).fits(held, account));
    try std.testing.expect((Demand{ .jobs = 41, .macos = 9 }).fits(.{}, account));
}

test "a batch leaves 6 jobs and 2 macOS jobs of the account's runners to its landings" {
    try std.testing.expectEqual(14, releases.jobs);
    try std.testing.expectEqual(3, releases.macos);
    const held: Demand = .{ .jobs = 5, .macos = 1 };
    // Beside 5 held: a plan of 9 fits the releases' 14, 10 does not, though the account has room for 15.
    try std.testing.expect((Demand{ .jobs = 9, .macos = 2 }).fits(held, releases));
    try std.testing.expect(!(Demand{ .jobs = 10 }).fits(held, releases));
    try std.testing.expect((Demand{ .jobs = 10 }).fits(held, account));
    try std.testing.expect(!(Demand{ .jobs = 2, .macos = 3 }).fits(held, releases));
}

test "a run with macOS jobs waits while its owner's other runs hold the account's macOS runners" {
    const sha = "0000000000000000000000000000000000000000";
    const mac: Head = .{ .name = "m", .repository = "o/m", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 4, .macos = 2 } };
    const linux: Head = .{ .name = "l", .repository = "o/l", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 4 } };
    const elsewhere: Head = .{ .name = "e", .repository = "p/e", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 4, .macos = 2 } };
    const pending = [_]State{.pending};
    // Nothing else going: it goes. Four of five held by landings and a nightly: its two wait.
    try std.testing.expectEqual(0, next(&pending, &.{mac}, releases, &.{.{ .owner = "o", .macos = 3 }}).?);
    try std.testing.expectEqual(null, next(&pending, &.{mac}, releases, &.{.{ .owner = "o", .macos = 4 }}));
    // A run with no macOS job goes beside them, and another owner's run is held to its own account.
    try std.testing.expectEqual(0, next(&pending, &.{linux}, releases, &.{.{ .owner = "o", .macos = 5 }}).?);
    try std.testing.expectEqual(0, next(&pending, &.{elsewhere}, releases, &.{.{ .owner = "o", .macos = 5 }}).?);
    // The batch's own macOS jobs count beside the others': one going with two, two others, a third waits.
    const states = [_]State{ .{ .looking = .{ .since = "" } }, .pending };
    try std.testing.expectEqual(null, next(&states, &.{ mac, mac }, account, &.{.{ .owner = "o", .macos = 2 }}));
    try std.testing.expectEqual(1, next(&states, &.{ mac, mac }, account, &.{.{ .owner = "o", .macos = 1 }}).?);
    // A plan of more macOS jobs than the account runs takes all five: it waits for every one.
    const wide: Head = .{ .name = "w", .repository = "o/w", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 9, .macos = 7 } };
    try std.testing.expectEqual(null, next(&pending, &.{wide}, account, &.{.{ .owner = "o", .macos = 1 }}));
    try std.testing.expectEqual(0, next(&pending, &.{wide}, account, &.{.{ .owner = "o", .macos = 0 }}).?);
}

test "the account's other runs leave out the batch's, found or dispatched and not yet found" {
    const sha = "0000000000000000000000000000000000000000";
    const heads = [_]Head{
        .{ .name = "a", .repository = "o/a", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 1 } },
        .{ .name = "b", .repository = "o/b", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 1 } },
    };
    const states = [_]State{ .{ .running = .{ .id = 7 } }, .{ .looking = .{ .since = "" } } };
    try std.testing.expect(batchRun(&states, &heads, "o/a", .{ .id = 7, .head_sha = "1111111111111111111111111111111111111111" }));
    try std.testing.expect(batchRun(&states, &heads, "o/b", .{ .id = 8, .head_sha = sha }));
    try std.testing.expect(!batchRun(&states, &heads, "o/a", .{ .id = 9, .head_sha = sha }));
    try std.testing.expect(!batchRun(&states, &heads, "o/c", .{ .id = 8, .head_sha = sha }));
    try std.testing.expectEqualStrings("o", ownerOf("o/a"));
}

/// The tier ci.yml's dispatch offers for the full matrix, `release` as preflight generates it.
/// Null where its dispatch does not offer it: the package runs no full tier on GitHub. Read from
/// the generated workflow, never assumed: one that carries the tier's matrix and lists no tiers
/// where bay looks for them is unreadable, said in `problem`.
pub fn tierOf(ci: []const u8, problem: *github.Problem) error{Unreadable}!?[]const u8 {
    // A workflow with none of preflight's matrices is another's: its `release` is no tier of preflight's.
    if (std.mem.find(u8, ci, "-matrix: >-") == null) return null;
    if (offers(ci, "release")) return "release";
    if (std.mem.find(u8, ci, "release-matrix: >-") != null and std.mem.find(u8, ci, options_key) == null) {
        problem.what = "it carries release-matrix, and its dispatch lists no tiers (`" ++ options_key ++ "...]`)";
        return error.Unreadable;
    }
    return null;
}

/// Whether ci.yml's dispatch offers `tier` among its tiers.
pub fn offers(ci: []const u8, tier: []const u8) bool {
    var names = options(ci);
    while (names.next()) |name| if (std.mem.eql(u8, name, tier)) return true;
    return false;
}

/// What opens the list of the tiers ci.yml's dispatch offers, as preflight writes it.
const options_key = "options: [";

/// The tiers ci.yml's dispatch offers (`options: [...]`), in its order; none where it has no list.
fn options(ci: []const u8) std.mem.TokenIterator(u8, .any) {
    const at = std.mem.find(u8, ci, options_key) orelse return std.mem.tokenizeAny(u8, "", ", ");
    const end = std.mem.findScalarPos(u8, ci, at, ']') orelse return std.mem.tokenizeAny(u8, "", ", ");
    return std.mem.tokenizeAny(u8, ci[at + options_key.len .. end], ", ");
}

test "the full tier is release where ci.yml's dispatch offers it, and none where it does not" {
    var problem: github.Problem = .{};
    try std.testing.expectEqualStrings("release", (try tierOf("        options: [ci, release, nightly, fuzz]\n      release-matrix: >-\n        {\"include\":[]}\n", &problem)).?);
    // Another's workflow with a `release` of its own: no tier of preflight's.
    try std.testing.expect(try tierOf("        options: [ci, release]\n", &problem) == null);
    try std.testing.expect(try tierOf("        options: [ci, full, fuzz]\n", &problem) == null);
    try std.testing.expect(try tierOf("        options: [ci, fuzz]\n", &problem) == null);
    try std.testing.expect(try tierOf("on: push\n", &problem) == null);
    // The tier's matrix with its tiers listed another way: refused, never taken for no tier.
    try std.testing.expectError(error.Unreadable, tierOf("        options:\n          - release\n      release-matrix: >-\n        {\"include\":[]}\n", &problem));
    try std.testing.expectEqualStrings("it carries release-matrix, and its dispatch lists no tiers (`options: [...]`)", problem.what);
    try std.testing.expect(offers("        options: [ci, release]\n", "ci"));
    try std.testing.expect(!offers("        options: [release, fuzz]\n", "ci"));
}

/// What a run of `tier` asks of the runners at its most, from the matrices ci.yml hands
/// preflight's workflow: the gate's jobs run beside the compile jobs, and then beside the jobs
/// that run what those compiled, with one more job beside each (the toolchain's, then Zig
/// master's). A matrix ci.yml does not carry holds no job; one bay cannot read is said in
/// `problem`.
pub fn demandOf(a: std.mem.Allocator, ci: []const u8, tier: []const u8, problem: *github.Problem) error{ OutOfMemory, Unreadable }!Demand {
    const gate = try matrix(a, ci, tier, "matrix", problem);
    const compile = try matrix(a, ci, tier, "compile-matrix", problem);
    // One name or the other, as the preflight that wrote ci.yml has it (`kinds`).
    const compiled = try matrix(a, ci, tier, "compiled-matrix", problem);
    const run = try matrix(a, ci, tier, "run-matrix", problem);
    return .{ .jobs = gate.jobs + @max(compile.jobs, compiled.jobs, run.jobs) + 1, .macos = gate.macos + @max(compile.macos, compiled.macos, run.macos) };
}

/// What `tier`'s matrix of `kind` in ci.yml asks of the runners; nothing where there is none.
fn matrix(a: std.mem.Allocator, ci: []const u8, tier: []const u8, kind: []const u8, problem: *github.Problem) error{ OutOfMemory, Unreadable }!Demand {
    const json = try matrixText(a, ci, tier, kind, problem) orelse return .{};
    const Entry = struct { os: []const u8 };
    const Listing = struct { include: []const Entry };
    const listed = strand.json.parseLeaky(Listing, a, json, .{ .ignore_unknown_fields = true }, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return notJobs(a, tier, kind, problem),
    };
    var demand: Demand = .{ .jobs = @intCast(listed.include.len) };
    for (listed.include) |job| if (std.mem.startsWith(u8, job.os, "macos")) {
        demand.macos += 1;
    };
    return demand;
}

/// Refuses `tier`'s matrix of `kind`, whose JSON is no list of jobs, by name.
fn notJobs(a: std.mem.Allocator, tier: []const u8, kind: []const u8, problem: *github.Problem) error{ OutOfMemory, Unreadable } {
    problem.what = try a.print("{s}-{s} is no list of jobs as preflight writes one", .{ tier, kind });
    return error.Unreadable;
}

/// The matrices of a tier, as preflight hands them to its workflow (`<tier>-<kind>`): the gate's
/// jobs and, of a suite compiled apart, its compile jobs and the jobs that take what those made
/// and run it, each shard one. Those last are `run-matrix` in the ci.yml preflight 0.19.0 and
/// before wrote, which a package still pinned there and the tags released then hold.
const kinds = [_][]const u8{ "matrix", "compile-matrix", "compiled-matrix", "run-matrix" };

/// A matrix of ci.yml: the tier and the kind its key names, and its JSON.
const Matrix = struct { tier: []const u8, kind: []const u8, json: []const u8 };

/// The matrices of ci.yml, in its order, each as preflight writes it: its key's line
/// (`<tier>-<kind>: >-`), then its JSON on the next. A tier's name is one word, so all that
/// follows the key's first hyphen is the kind. A matrix of a kind bay does not know, or written
/// any other way, is unreadable, named in `problem`: passed over, its jobs would be left out of
/// what a run holds and of what proves a release.
const Matrices = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    fn of(ci: []const u8) Matrices {
        return .{ .lines = std.mem.splitScalar(u8, ci, '\n') };
    }

    fn next(each: *Matrices, a: std.mem.Allocator, problem: *github.Problem) error{ OutOfMemory, Unreadable }!?Matrix {
        while (each.lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r");
            const key = trimmed[0 .. std.mem.findScalar(u8, trimmed, ':') orelse continue];
            if (!std.mem.endsWith(u8, key, "-matrix") or std.mem.findAny(u8, key, " #") != null) continue;
            const tier = key[0 .. std.mem.findScalar(u8, key, '-') orelse continue];
            const kind = key[tier.len + 1 ..];
            const known = for (kinds) |one| {
                if (std.mem.eql(u8, one, kind)) break true;
            } else false;
            if (!known or tier.len == 0) {
                problem.what = try a.print("{s} is no matrix bay knows", .{key});
                return error.Unreadable;
            }
            const json = if (std.mem.eql(u8, trimmed[key.len..], ": >-")) each.lines.next() else null;
            return .{ .tier = tier, .kind = kind, .json = std.mem.trim(u8, json orelse return notJobs(a, tier, kind, problem), " \r") };
        }
        return null;
    }
};

/// The JSON of `tier`'s matrix of `kind` in ci.yml; null where ci.yml holds none. Every matrix of
/// ci.yml is read, so one bay does not know is refused whichever is asked for.
fn matrixText(a: std.mem.Allocator, ci: []const u8, tier: []const u8, kind: []const u8, problem: *github.Problem) error{ OutOfMemory, Unreadable }!?[]const u8 {
    var found: ?[]const u8 = null;
    var held: Matrices = .of(ci);
    while (try held.next(a, problem)) |one| {
        if (found == null and std.mem.eql(u8, one.tier, tier) and std.mem.eql(u8, one.kind, kind)) found = one.json;
    }
    return found;
}

test "a run's demand is its gate beside the larger of its compile and run matrices, and one job more" {
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const ci =
        \\      ci-matrix: >-
        \\        {"include":[{"os":"ubuntu-latest"}]}
        \\      release-matrix: >-
        \\        {"include":[{"os":"ubuntu-latest","name":"a"},{"os":"macos-latest"},{"os":"macos-15"},{"os":"windows-latest"}]}
        \\      release-compile-matrix: >-
        \\        {"include":[{"os":"windows-latest"},{"os":"windows-11-arm"}]}
        \\      release-run-matrix: >-
        \\        {"include":[{"os":"windows-latest"},{"os":"windows-11-arm"},{"os":"macos-latest"}]}
        \\
    ;
    var problem: github.Problem = .{};
    const demand = try demandOf(arena.allocator(), ci, "release", &problem);
    try std.testing.expectEqual(4 + 3 + 1, demand.jobs);
    try std.testing.expectEqual(2 + 1, demand.macos);
    // No matrix of the tier: the one job beside them.
    try std.testing.expectEqual(1, (try demandOf(arena.allocator(), ci, "nightly", &problem)).jobs);
    try std.testing.expectError(error.Unreadable, demandOf(arena.allocator(), "      nightly-matrix: >-\n        {\"include\":[\n", "nightly", &problem));
    try std.testing.expectEqualStrings("nightly-matrix is no list of jobs as preflight writes one", problem.what);
    try std.testing.expectError(error.Unreadable, demandOf(arena.allocator(), "      nightly-matrix: >-\n        {}\n", "nightly", &problem));
    try std.testing.expectEqual(20, (Demand{ .jobs = 37, .macos = 1 }).within(account).jobs);
}

/// relic's ci tier as preflight 0.23.1 wrote it in its ci.yml: a suite compiled apart, its
/// Windows jobs two shards.
const relic_ci =
    \\      ci-matrix: >-
    \\        {"include":[{"os":"ubuntu-latest","name":"source checks","step":"lint","args":"-Dci-lint=false","shard":"","setup":false,"job_timeout":10,"cache_key":"832f24456fae6971","compile_key":"2e51d9573b70c82b","operation":"execute","targets":"","directory":"","prepare":"","declared":false,"machine":"none","any_host":false,"toolchain":"linux-zig-0.17.1","zig":"0.17.1"},{"os":"ubuntu-latest","name":"documented snippets","step":"snippets","args":"","shard":"","setup":false,"job_timeout":10,"cache_key":"f2f4079badd1e088","compile_key":"709e80c88487a241","operation":"execute","targets":"","directory":"","prepare":"","declared":false,"machine":"none","any_host":false,"toolchain":"linux-zig-0.17.1","zig":"0.17.1","then":[{"directory":"","step":"lint-types","args":"","setup":false}]},{"os":"ubuntu-latest","name":"options","step":"ci-options","args":"-Dci-lint=false -Dci-bench-smoke=false -Dci-options-tier=ci","shard":"","setup":true,"job_timeout":10,"cache_key":"bf097a7620f85919","compile_key":"aa3d35a6c815c2fd","operation":"execute","targets":"","directory":"","prepare":"","declared":false,"machine":"none","any_host":false,"toolchain":"linux-zig-0.17.1","zig":"0.17.1"}]}
    \\      ci-compile-matrix: >-
    \\        {"include":[{"os":"ubuntu-latest","name":"compile (ubuntu-latest, Debug)","step":"ci-test","args":"-Doptimize=debug -Dci-lint=false -Dref-formats=files -Dsuite=quick -Dcpu=x86_64_v3 -Dci-compile-only=true","shard":"","setup":false,"job_timeout":10,"cache_key":"154afbd99b291cd6","compile_key":"6bcbed7d09a6e1c7","operation":"compile","compiled":"compiled-ubuntu-latest-6bcbed7d09a6e1c7-fb691193-1","records":true,"targets":"","directory":"","prepare":"","declared":false,"machine":"none","any_host":false,"toolchain":"linux-zig-0.17.1","zig":"0.17.1"},{"os":"ubuntu-latest","name":"compile (macos-latest, Debug)","step":"ci-test","args":"-Doptimize=debug -Dci-lint=false -Dref-formats=files -Dsuite=quick -Dtarget=aarch64-macos -Dci-compile-only=true","shard":"","setup":false,"job_timeout":10,"cache_key":"7cae59195a74f8d2","compile_key":"761d494916c4e605","operation":"compile","compiled":"compiled-ubuntu-latest-761d494916c4e605-9684818a-1","records":true,"targets":"","directory":"","prepare":"","declared":false,"machine":"none","any_host":false,"target":"aarch64-macos","toolchain":"linux-zig-0.17.1","zig":"0.17.1"},{"os":"windows-latest","name":"compile (windows-latest, Debug)","step":"ci-test","args":"-Doptimize=debug -Dci-lint=false -Dref-formats=files -Dsuite=quick -Dcpu=x86_64_v3 -Dci-compile-only=true","shard":"","setup":false,"job_timeout":10,"cache_key":"f4242c3debd7ab87","compile_key":"6bcbed7d09a6e1c7","operation":"compile","compiled":"compiled-windows-latest-6bcbed7d09a6e1c7-fb691193-1","records":true,"targets":"","directory":"","prepare":"","declared":false,"machine":"none","any_host":false,"toolchain":"windows-zig-0.17.1","zig":"0.17.1"}]}
    \\      ci-compiled-matrix: >-
    \\        {"include":[{"os":"ubuntu-latest","name":"test (ubuntu-latest, Debug)","step":"ci-test","args":"-Doptimize=debug -Dci-lint=false -Dref-formats=files -Dsuite=quick -Dcpu=x86_64_v3","shard":"","setup":true,"job_timeout":10,"cache_key":"0e613370382b2de9","compile_key":"6bcbed7d09a6e1c7","operation":"execute","compiled":"compiled-ubuntu-latest-6bcbed7d09a6e1c7-fb691193-*","compiles":1,"replay":true,"targets":"","directory":"","prepare":"","declared":false,"machine":"none","any_host":false,"toolchain":"linux-zig-0.17.1","zig":"0.17.1"},{"os":"macos-latest","name":"test (macos-latest, Debug)","step":"ci-test","args":"-Doptimize=debug -Dci-lint=false -Dref-formats=files -Dsuite=quick -Dtarget=aarch64-macos","shard":"","setup":true,"job_timeout":10,"cache_key":"968445feedf523b8","compile_key":"761d494916c4e605","operation":"execute","compiled":"compiled-ubuntu-latest-761d494916c4e605-9684818a-*","compiles":1,"replay":true,"targets":"","directory":"","prepare":"","declared":false,"machine":"none","any_host":false,"target":"aarch64-macos","toolchain":"macos-zig-0.17.1","zig":"0.17.1"},{"os":"windows-latest","name":"test (windows-latest, Debug) shard 1/2","step":"ci-test","args":"-Doptimize=debug -Dci-lint=false -Dref-formats=files -Dsuite=quick -Dcpu=x86_64_v3","shard":"1/2","setup":true,"job_timeout":10,"cache_key":"f558b06fdaa4c0d7","compile_key":"6bcbed7d09a6e1c7","operation":"execute","compiled":"compiled-windows-latest-6bcbed7d09a6e1c7-fb691193-*","compiles":1,"replay":true,"targets":"","directory":"","prepare":"","declared":false,"machine":"none","any_host":false,"toolchain":"windows-zig-0.17.1","zig":"0.17.1"},{"os":"windows-latest","name":"test (windows-latest, Debug) shard 2/2","step":"ci-test","args":"-Doptimize=debug -Dci-lint=false -Dref-formats=files -Dsuite=quick -Dcpu=x86_64_v3","shard":"2/2","setup":true,"job_timeout":10,"cache_key":"f429df8a01f8405e","compile_key":"6bcbed7d09a6e1c7","operation":"execute","compiled":"compiled-windows-latest-6bcbed7d09a6e1c7-fb691193-*","compiles":1,"replay":true,"targets":"","directory":"","prepare":"","declared":false,"machine":"none","any_host":false,"toolchain":"windows-zig-0.17.1","zig":"0.17.1"}]}
    \\
;

test "a suite compiled apart holds its compiled jobs, each shard one, as preflight writes relic's ci tier" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var problem: github.Problem = .{};
    // Three jobs in its gate beside three compiles, then beside the four that run them.
    const demand = try demandOf(arena.allocator(), relic_ci, "ci", &problem);
    try std.testing.expectEqual(3 + 4 + 1, demand.jobs);
    try std.testing.expectEqual(1, demand.macos);
}

test "a ci.yml with a matrix bay does not know, or one written another way, is refused by its name, whichever tier is read" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "      release-later-matrix: >-\n        {\"include\":[]}\n", "release-later-matrix is no matrix bay knows" },
        .{ "      release-compiled-matrix: '{\"include\":[]}'\n", "release-compiled-matrix is no list of jobs as preflight writes one" },
        .{ "      release-compiled-matrix: >-", "release-compiled-matrix is no list of jobs as preflight writes one" },
    }) |case| {
        const ci = try a.print("{s}{s}", .{ relic_ci, case[0] });
        var problem: github.Problem = .{};
        try std.testing.expectError(error.Unreadable, demandOf(a, ci, "ci", &problem));
        try std.testing.expectEqualStrings(case[1], problem.what);
        problem = .{};
        try std.testing.expectError(error.Unreadable, jobsOf(a, ci, "ci", &problem));
        try std.testing.expectEqualStrings(case[1], problem.what);
        problem = .{};
        try std.testing.expectError(error.Unreadable, tierNames(a, ci, &problem));
        try std.testing.expectEqualStrings(case[1], problem.what);
    }
    // What is no matrix's key is none: a comment, a runners' list, a matrix's name in a sentence.
    var problem: github.Problem = .{};
    const beside = relic_ci ++ "      # release-later-matrix: >-\n      ci-runners: '[\"linux\"]'\n        description: the release-later-matrix: none\n";
    try std.testing.expectEqual(1, (try tierNames(a, beside, &problem)).len);
}

/// A job of a tier: its name, and the work it does, the same in every tier that runs it (`jobsOf`).
pub const Job = struct { name: []const u8, work: []const u8 };

/// An object's member, as strand reads a JSON value.
const Member = std.meta.Elem(@FieldType(strand.json.Value, "object"));

/// The jobs of `tier` in ci.yml, each entry of its matrices in order. A job's work is its matrix
/// and its entry less what names or bounds it (`name`, `job_timeout`, `cache_key`), as canonical
/// JSON (RFC 8785), a number as its spelling: the ci tier's test job and the release tier's with the same step, arguments
/// and machine are one job, and the release tier's source checks, which take `-Dci-release`, are
/// not the ci tier's of the same name. A job named for a shard is that shard's alone, `shard` a
/// part of its work. A tier ci.yml holds no matrix of has no job; a matrix bay cannot read is said
/// in `problem`.
pub fn jobsOf(a: std.mem.Allocator, ci: []const u8, tier: []const u8, problem: *github.Problem) error{ OutOfMemory, Unreadable }![]const Job {
    var jobs: std.ArrayList(Job) = .empty;
    for (kinds) |kind| {
        const json = try matrixText(a, ci, tier, kind, problem) orelse continue;
        const Listing = struct { include: []const strand.json.Value };
        const listed = strand.json.parseLeaky(Listing, a, json, .{ .ignore_unknown_fields = true }, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return notJobs(a, tier, kind, problem),
        };
        for (listed.include) |entry| {
            const members = switch (entry) {
                .object => |object| object,
                else => return notJobs(a, tier, kind, problem),
            };
            var kept: std.ArrayList(Member) = .empty;
            var name: []const u8 = "";
            for (members) |member| {
                if (std.mem.eql(u8, member.key, "name")) name = switch (member.value) {
                    .string => |text| text,
                    else => return notJobs(a, tier, kind, problem),
                } else if (!std.mem.eql(u8, member.key, "job_timeout") and !std.mem.eql(u8, member.key, "cache_key")) try kept.append(a, .{
                    .key = member.key,
                    .value = switch (member.value) {
                        // Canonical JSON writes no number as it is spelled, and to tell two jobs apart the spelling is all it takes.
                        .number => |spelling| .{ .string = spelling },
                        else => |value| value,
                    },
                });
            }
            var work: Io.Writer.Allocating = .init(a);
            work.writer.print("{s} ", .{kind}) catch return error.OutOfMemory;
            strand.json.jcs.write(a, &work.writer, strand.json.Value{ .object = kept.items }, .{}) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                else => return notJobs(a, tier, kind, problem),
            };
            try jobs.append(a, .{ .name = if (name.len == 0) work.written() else name, .work = work.written() });
        }
    }
    return jobs.items;
}

/// The jobs of ci.yml's release tier, each of which must be green for a release: a ci.yml that
/// names none is unreadable, as no run would be asked for.
pub fn requiredOf(a: std.mem.Allocator, ci: []const u8, problem: *github.Problem) error{ OutOfMemory, Unreadable }![]const Job {
    const required = try jobsOf(a, ci, "release", problem);
    if (required.len != 0) return required;
    problem.what = "it names no job of its release tier";
    return error.Unreadable;
}

test "a job is its work: the same step, arguments and machine in two tiers is one job, whatever its name and bounds; other arguments or another matrix are another" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ci =
        \\      ci-matrix: >-
        \\        {"include":[{"os":"ubuntu-latest","name":"source checks","step":"lint","args":"","job_timeout":10,"cache_key":"a"},{"os":"ubuntu-latest","name":"test (ubuntu-latest, Debug)","step":"ci-test","args":"-Doptimize=debug","job_timeout":10,"cache_key":"b"}]}
        \\      release-matrix: >-
        \\        {"include":[{"cache_key":"c","job_timeout":20,"name":"test (ubuntu-latest, Debug)","args":"-Doptimize=debug","step":"ci-test","os":"ubuntu-latest"},{"os":"ubuntu-latest","name":"source checks","step":"lint","args":"-Dci-release","job_timeout":20,"cache_key":"d"}]}
        \\      release-run-matrix: >-
        \\        {"include":[{"os":"ubuntu-latest","name":"run (ubuntu-latest, Debug)","step":"ci-test","args":"-Doptimize=debug"}]}
        \\
    ;
    var problem: github.Problem = .{};
    const in_ci = try jobsOf(a, ci, "ci", &problem);
    const in_release = try jobsOf(a, ci, "release", &problem);
    try std.testing.expectEqual(2, in_ci.len);
    try std.testing.expectEqual(3, in_release.len);
    try std.testing.expectEqualStrings("test (ubuntu-latest, Debug)", in_release[0].name);
    try std.testing.expectEqualStrings(in_ci[1].work, in_release[0].work);
    try std.testing.expectEqualStrings("source checks", in_release[1].name);
    try std.testing.expect(!std.mem.eql(u8, in_ci[0].work, in_release[1].work));
    // The same entry in the run matrix is a job of its own.
    try std.testing.expect(!std.mem.eql(u8, in_release[0].work, in_release[2].work));
    // A number is part of the work, as any other of its members.
    const counted = try jobsOf(a, "      ci-matrix: >-\n        {\"include\":[{\"name\":\"one\",\"compiles\":1},{\"name\":\"another\",\"compiles\":1},{\"name\":\"two\",\"compiles\":2}]}\n", "ci", &problem);
    try std.testing.expectEqualStrings(counted[0].work, counted[1].work);
    try std.testing.expect(!std.mem.eql(u8, counted[0].work, counted[2].work));
    try std.testing.expectEqual(0, (try jobsOf(a, ci, "nightly", &problem)).len);
    try std.testing.expectError(error.Unreadable, jobsOf(a, "      ci-matrix: >-\n        {\"include\":[1]}\n", "ci", &problem));
}

test "a release tier compiled apart is proved by its compiled jobs too, each shard by name, and one that names no job proves nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: github.Problem = .{};
    // relic's ci tier again as its release tier.
    const release = try std.mem.replaceOwned(u8, a, relic_ci, "      ci-", "      release-");
    const required = try requiredOf(a, try a.print("{s}{s}", .{ relic_ci, release }), &problem);
    try std.testing.expectEqual(3 + 3 + 4, required.len);
    try std.testing.expectEqualStrings("test (windows-latest, Debug) shard 1/2", required[8].name);
    try std.testing.expectEqualStrings("test (windows-latest, Debug) shard 2/2", required[9].name);
    try std.testing.expect(!std.mem.eql(u8, required[8].work, required[9].work));
    const whole = [_]Tier{.{ .name = "ci", .jobs = try jobsOf(a, relic_ci, "ci", &problem), .seen = .{ .green = "c" } }};
    try std.testing.expectEqual(0, (try cover(a, required, &whole)).missing.len);
    // A ci tier with no compiled jobs green: the four are missing.
    const uncompiled = relic_ci[0..std.mem.find(u8, relic_ci, "      ci-compiled-matrix").?];
    const part = [_]Tier{.{ .name = "ci", .jobs = try jobsOf(a, uncompiled, "ci", &problem), .seen = .{ .green = "c" } }};
    const lacking = (try cover(a, required, &part)).missing;
    try std.testing.expectEqual(4, lacking.len);
    try std.testing.expectEqualStrings("test (ubuntu-latest, Debug)", lacking[0]);
    try std.testing.expectEqualStrings("test (windows-latest, Debug) shard 2/2", lacking[3]);
    try std.testing.expectError(error.Unreadable, requiredOf(a, relic_ci, &problem));
    try std.testing.expectEqualStrings("it names no job of its release tier", problem.what);
    // The tier's matrix with no job in it names none either.
    try std.testing.expectError(error.Unreadable, requiredOf(a, "      release-matrix: >-\n        {\"include\":[]}\n", &problem));
}

/// What the runs of one tier at a commit show: one ended green (its page); one whose gate is
/// green and that is still going (its page); one whose gate is green that ended otherwise (its
/// page and how it ended); or no run whose gate was green.
pub const Seen = union(enum) {
    green: []const u8,
    going: []const u8,
    red: struct { page: []const u8, conclusion: []const u8 },
    none,

    /// The better of two: green, then going, then red, then none.
    fn rank(one: Seen) u8 {
        return switch (one) {
            .green => 3,
            .going => 2,
            .red => 1,
            .none => 0,
        };
    }
};

/// The best run of `tier` at `sha` in `repository`: a run counts once preflight's `proof` job has
/// uploaded `preflight-<tier>-<sha>`, which it does only when the tier's gate is green, and only
/// where it is a run of the repository's own code (`github.Artifact.ownRun`), and then by how the
/// run ended. GitHub keeps an artifact 90 days: a release's base is a head landed since.
pub fn seen(api: github.Api, repository: []const u8, sha: []const u8, tier: []const u8, problem: *github.Problem) github.Error!Seen {
    var best: Seen = .none;
    const name = try api.a.print("preflight-{s}-{s}", .{ tier, sha });
    for (try github.artifactsNamed(api, repository, name, problem)) |artifact| {
        const made = artifact.workflow_run orelse continue;
        if (!artifact.ownRun(sha) or !std.mem.eql(u8, artifact.name, name)) continue;
        const ran = try github.run(api, repository, made.id, problem);
        if (!std.mem.eql(u8, ran.head_sha, sha)) continue;
        const now: Seen = if (!ran.completed())
            .{ .going = ran.html_url }
        else if (std.mem.eql(u8, ran.conclusion orelse "", "success"))
            .{ .green = ran.html_url }
        else
            .{ .red = .{ .page = ran.html_url, .conclusion = ran.conclusion orelse "unfinished" } };
        if (now.rank() > best.rank()) best = now;
        if (best == .green) break;
    }
    return best;
}

test "a tier's proof is a run of the repository's own code: another repository's, green and listed first, counts for nothing" {
    const download = @import("download.zig");
    // GitHub on the loopback, a connection a request: the ci tier's artifact is of run 1, of
    // another repository's code, and run 2, the release tier's of run 1 alone. Both runs are green.
    const Fake = struct {
        server: Io.net.Server,
        sha: []const u8,
        stopping: std.atomic.Value(bool) = .init(false),
        /// What stopped `serve`, for the test to fail on.
        failed: ?anyerror = null,

        fn serve(s: *@This()) void {
            s.answer() catch |err| {
                s.failed = err;
            };
        }

        fn answer(s: *@This()) !void {
            const io = std.testing.io;
            while (true) {
                const stream = try s.server.accept(io);
                defer stream.close(io);
                if (s.stopping.load(.acquire)) return;
                var in_buffer: [16 * 1024]u8 = undefined;
                var out_buffer: [4096]u8 = undefined;
                var in = stream.reader(io, &in_buffer);
                var out = stream.writer(io, &out_buffer);
                var http: std.http.Server = .init(&in.interface, &out.interface);
                var asked = try http.receiveHead();
                const target = asked.head.target;
                var body_buffer: [2048]u8 = undefined;
                const of_run = "/actions/runs/";
                const body = if (std.mem.find(u8, target, of_run)) |at|
                    try std.mem.print(&body_buffer, "{{\"id\":{0s},\"head_sha\":\"{1s}\",\"status\":\"completed\",\"conclusion\":\"success\",\"html_url\":\"run {0s}\"}}", .{ target[at + of_run.len ..], s.sha })
                else if (std.mem.find(u8, target, "preflight-ci-") != null)
                    try std.mem.print(&body_buffer, "{{\"artifacts\":[{{\"name\":\"preflight-ci-{0s}\",\"workflow_run\":{{\"id\":1,\"repository_id\":7,\"head_repository_id\":8,\"head_sha\":\"{0s}\"}}}},{{\"name\":\"preflight-ci-{0s}\",\"workflow_run\":{{\"id\":2,\"repository_id\":7,\"head_repository_id\":7,\"head_sha\":\"{0s}\"}}}}]}}", .{s.sha})
                else
                    try std.mem.print(&body_buffer, "{{\"artifacts\":[{{\"name\":\"preflight-release-{0s}\",\"workflow_run\":{{\"id\":1,\"repository_id\":7,\"head_repository_id\":8,\"head_sha\":\"{0s}\"}}}}]}}", .{s.sha});
                try asked.respond(body, .{ .keep_alive = false });
            }
        }
    };
    const io = std.testing.io;
    const sha = "1111111111111111111111111111111111111111";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    var client: download.Client = try .init(a, io, &environ);
    defer client.deinit();
    const loopback: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var fake: Fake = .{ .server = try loopback.listen(io, .{}), .sha = sha };
    defer fake.server.deinit(io);
    const api: github.Api = .{ .client = &client, .a = a, .base = try a.print("http://127.0.0.1:{d}", .{fake.server.socket.address.getPort()}), .token = "t" };
    const thread = try std.Thread.spawn(.{}, Fake.serve, .{&fake});
    var problem: github.Problem = .{};
    const beside = seen(api, "o/r", sha, "ci", &problem);
    const alone = seen(api, "o/r", sha, "release", &problem);
    // The connection that ends `serve`, where it waits for a request bay does not make.
    fake.stopping.store(true, .release);
    const wake = try fake.server.socket.address.connect(io, .{ .mode = .stream });
    wake.close(io);
    thread.join();
    try std.testing.expectEqual(null, fake.failed);
    try std.testing.expectEqualStrings("run 2", (try beside).green);
    try std.testing.expect(try alone == .none);
}

/// A tier as a release's proof reads it at a commit: its jobs, and what its runs there show.
pub const Tier = struct { name: []const u8, jobs: []const Job, seen: Seen = .none };

/// What proves a release cut from a commit: every job of its release tier green there, in any
/// run.
pub const Cover = struct {
    tiers: []const Tier,
    /// The tiers whose green runs together hold every job of the release tier, in ci.yml's
    /// order: each chosen as the one that holds most of what the ones before it left.
    proving: []const usize,
    /// The jobs of the release tier no green run holds, by name; empty where it is proved.
    missing: []const []const u8,
    /// The tiers that hold every missing job, in ci.yml's order: the runs that would prove it.
    holding: []const usize,
};

fn runs(tier: Tier, job: Job) bool {
    for (tier.jobs) |one| if (std.mem.eql(u8, one.work, job.work)) return true;
    return false;
}

/// Which of `tiers` prove `required`, the release tier's jobs, and what is missing where they do not.
pub fn cover(a: std.mem.Allocator, required: []const Job, tiers: []const Tier) error{OutOfMemory}!Cover {
    const left = try a.alloc(bool, required.len);
    @memset(left, true);
    var chosen_tiers: std.ArrayList(usize) = .empty;
    while (true) {
        var best: ?usize = null;
        var best_count: usize = 0;
        for (tiers, 0..) |tier, n| {
            if (tier.seen != .green) continue;
            var count: usize = 0;
            for (required, left) |job, open| {
                if (open and runs(tier, job)) count += 1;
            }
            if (count > best_count) {
                best = n;
                best_count = count;
            }
        }
        const chosen = best orelse break;
        try chosen_tiers.append(a, chosen);
        for (required, left) |job, *open| {
            if (runs(tiers[chosen], job)) open.* = false;
        }
    }
    std.mem.sortUnstable(usize, chosen_tiers.items, {}, std.sort.asc(usize));
    var missing: std.ArrayList([]const u8) = .empty;
    for (required, left) |job, open| {
        if (open) try missing.append(a, job.name);
    }
    var holding: std.ArrayList(usize) = .empty;
    if (missing.items.len != 0) for (tiers, 0..) |tier, n| {
        const all = for (required, left) |job, open| {
            if (open and !runs(tier, job)) break false;
        } else true;
        if (all) try holding.append(a, n);
    };
    return .{ .tiers = tiers, .proving = chosen_tiers.items, .missing = missing.items, .holding = holding.items };
}

test "a release is proved by every job of its release tier green in any run: the release run alone, or the ci and nightly runs that hold its jobs between them; a job no green run holds is named" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const debug: Job = .{ .name = "test (Debug)", .work = "d" };
    const safe: Job = .{ .name = "test (ReleaseSafe)", .work = "s" };
    const fast: Job = .{ .name = "test (ReleaseFast)", .work = "f" };
    const tsan: Job = .{ .name = "hardened-tsan", .work = "t" };
    const required = [_]Job{ debug, safe, fast };
    var tiers = [_]Tier{
        .{ .name = "ci", .jobs = &.{debug}, .seen = .{ .green = "c" } },
        .{ .name = "release", .jobs = &required },
        .{ .name = "nightly", .jobs = &.{ safe, fast, tsan }, .seen = .{ .green = "n" } },
    };
    const both = try cover(a, &required, &tiers);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, both.proving);
    try std.testing.expectEqual(0, both.missing.len);
    // The release run green proves it alone.
    tiers[1].seen = .{ .green = "r" };
    try std.testing.expectEqualSlices(usize, &.{1}, (try cover(a, &required, &tiers)).proving);
    // A nightly that does not run a release job: that job is missing, and only the release
    // tier holds it.
    tiers[1].seen = .none;
    tiers[2].jobs = &.{ safe, tsan };
    const lacking = try cover(a, &required, &tiers);
    try std.testing.expectEqual(1, lacking.missing.len);
    try std.testing.expectEqualStrings("test (ReleaseFast)", lacking.missing[0]);
    try std.testing.expectEqualSlices(usize, &.{1}, lacking.holding);
    // Nothing green: every job missing, the release tier holding them.
    tiers[0].seen = .none;
    tiers[2].seen = .{ .going = "n" };
    const none = try cover(a, &required, &tiers);
    try std.testing.expectEqual(0, none.proving.len);
    try std.testing.expectEqual(3, none.missing.len);
}

/// Whether a release cut from `sha` in `repository` is proved, from ci.yml as it is at `sha`: the
/// release tier's jobs, and the runs at `sha` of each tier ci.yml holds a matrix of that runs one
/// (a push runs the ci tier, whether or not the dispatch offers it). The `proof` job whose
/// artifact `seen` finds waits on the jobs of all of its tier's matrices, so a tier's green run is
/// each of its jobs' (`jobsOf`), and no job is looked for by name in the run.
pub fn proving(api: github.Api, repository: []const u8, sha: []const u8, ci: []const u8, problem: *github.Problem) (github.Error || error{Unreadable})!Cover {
    const a = api.a;
    const required = try requiredOf(a, ci, problem);
    var tiers: std.ArrayList(Tier) = .empty;
    for (try tierNames(a, ci, problem)) |name| {
        const tier: Tier = .{ .name = name, .jobs = try jobsOf(a, ci, name, problem) };
        const any = for (required) |job| {
            if (runs(tier, job)) break true;
        } else false;
        if (!any) continue;
        try tiers.append(a, .{ .name = name, .jobs = tier.jobs, .seen = try seen(api, repository, sha, name, problem) });
    }
    return cover(a, required, tiers.items);
}

test "a ci.yml with no job in its release tier proves no release, whatever its dispatch offers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Refused before any request is made.
    const api: github.Api = .{ .client = undefined, .a = arena.allocator(), .base = "", .token = "" };
    for ([_][]const u8{
        "on:\n  workflow_dispatch:\n    inputs:\n      build:\n        options: [debug, release]\n",
        "        options: [ci, release]\n      ci-matrix: >-\n        {\"include\":[{\"os\":\"ubuntu-latest\",\"name\":\"test\"}]}\n",
        "        options: [ci, release]\n      release-matrix: >-\n        {\"include\":[]}\n",
    }) |ci| {
        var problem: github.Problem = .{};
        try std.testing.expectError(error.Unreadable, proving(api, "o/p", "0000000000000000000000000000000000000000", ci, &problem));
        try std.testing.expectEqualStrings("it names no job of its release tier", problem.what);
    }
}

/// The tiers ci.yml holds a matrix of, whatever its kind (`kinds`), each once, in its order.
fn tierNames(a: std.mem.Allocator, ci: []const u8, problem: *github.Problem) error{ OutOfMemory, Unreadable }![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var held: Matrices = .of(ci);
    while (try held.next(a, problem)) |one| {
        const known = for (names.items) |name| {
            if (std.mem.eql(u8, name, one.tier)) break true;
        } else false;
        if (!known) try names.append(a, one.tier);
    }
    return names.items;
}

test "the tiers a release reads are the ones ci.yml holds a matrix of, each once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var problem: github.Problem = .{};
    const names = try tierNames(arena.allocator(), "      ci-matrix: >-\n        {}\n      release-matrix: >-\n        {}\n      release-run-matrix: >-\n        {}\n      release-compiled-matrix: >-\n        {}\n      nightly-compiled-matrix: >-\n        {}\n      fuzz-minutes: x\n", &problem);
    try std.testing.expectEqual(3, names.len);
    try std.testing.expectEqualStrings("ci", names[0]);
    try std.testing.expectEqualStrings("release", names[1]);
    try std.testing.expectEqualStrings("nightly", names[2]);
}

/// A file the version commit changes from its base: its path from the top of the repository,
/// its mode and its bytes at each, null where it is not there.
pub const Changed = struct {
    path: []const u8,
    base: ?File,
    head: ?File,

    pub const File = struct { mode: []const u8, bytes: [:0]const u8 };
};

/// Null where the version commit, whose changes from its base are `changed`, is that base cut
/// to `version`: the package's manifest (at `prefix`, the package's directory from the top of
/// the repository, `""` or ending in `/`) changes its `.version`, its CHANGELOG.md changes only
/// its `[Unreleased]` section and `version`'s (`changelog.outsideCut`), and any pin that moves,
/// moves from a commit onto that commit cut (`pins.moved(name, from, onto)`, null where it is,
/// else why not), every file that names the pin's URL, hash or commit naming the new ones in
/// their place (a nested manifest, the ci.yml that names the preflight it pins). Such a pin is
/// the one tree as far as the base's runs go. No tool's pin moves, onto a commit cut either: a
/// release is developed with the tool its base was. Else what is not, said.
pub fn notCut(a: std.mem.Allocator, changed: []const Changed, prefix: []const u8, version: std.SemanticVersion, pins: anytype) !?[]const u8 {
    const manifest_path = try a.print("{s}build.zig.zon", .{prefix});
    const log_path = try a.print("{s}CHANGELOG.md", .{prefix});
    var moves: std.ArrayList([2][]const u8) = .empty;
    for (changed) |one| if (std.mem.eql(u8, one.path, manifest_path)) {
        const base = one.base orelse return try a.print("{s} is not in the base", .{manifest_path});
        const head = one.head orelse return try a.print("it deletes {s}", .{manifest_path});
        const before = manifest.parse(a, base.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try a.print("the base's {s} is not a manifest bay reads", .{manifest_path}),
        };
        const after = manifest.parse(a, head.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try a.print("its {s} is not a manifest bay reads", .{manifest_path}),
        };
        for (manifest.Kind.graph) |kind| {
            if (try pinMoves(a, before.list(kind), after.list(kind), pins, &moves)) |why| return why;
        }
        if (try toolsChange(a, before.tools, after.tools)) |why| return why;
    };
    for (changed) |one| {
        const base = one.base orelse return try a.print("it adds {s}", .{one.path});
        const head = one.head orelse return try a.print("it deletes {s}", .{one.path});
        if (!std.mem.eql(u8, base.mode, head.mode)) return try a.print("it changes {s}'s mode from {s} to {s}", .{ one.path, base.mode, head.mode });
        if (std.mem.eql(u8, one.path, log_path)) {
            if (!std.mem.eql(u8, try changelog.outsideCut(a, base.bytes, version), try changelog.outsideCut(a, head.bytes, version)))
                return try a.print("{s} changes more than its [Unreleased] section and [{f}]'s", .{ log_path, version });
            continue;
        }
        var expected: []const u8 = if (std.mem.eql(u8, one.path, manifest_path)) try manifest.setVersion(a, base.bytes, version) else base.bytes;
        for (moves.items) |move| expected = try std.mem.replaceOwned(u8, a, expected, move[0], move[1]);
        if (!std.mem.eql(u8, expected, head.bytes)) return try a.print("{s} changes more than {s}", .{ one.path, if (std.mem.eql(u8, one.path, manifest_path)) "its .version and the pins it moves" else if (moves.items.len != 0) "the pins it names" else "nothing" });
    }
    return null;
}

/// The pins of `before` that `after` moves, each moved from a commit onto that commit cut, added to `moves` as what replaces what (its URL, then its hash, then its
/// commit); else why not.
fn pinMoves(a: std.mem.Allocator, before: []const manifest.Dependency, after: []const manifest.Dependency, pins: anytype, moves: *std.ArrayList([2][]const u8)) !?[]const u8 {
    if (before.len != after.len) return try a.print("it changes which dependencies the manifest names", .{});
    for (before, after) |was, now| {
        if (!std.mem.eql(u8, was.name, now.name)) return try a.print("it changes which dependencies the manifest names", .{});
        const from = switch (was.source) {
            .remote => |remote| remote,
            .path => |path| if (now.source == .path and std.mem.eql(u8, now.source.path, path)) continue else return try a.print("it moves {s}'s pin", .{was.name}),
        };
        const to = switch (now.source) {
            .remote => |remote| remote,
            .path => return try a.print("it moves {s}'s pin", .{was.name}),
        };
        if (std.mem.eql(u8, from.url, to.url) and std.mem.eql(u8, from.hash, to.hash)) continue;
        const old = git_source.parts(from.url).fragment orelse "";
        const new = git_source.parts(to.url).fragment orelse "";
        if (!git_source.isCommit(old) or !git_source.isCommit(new))
            return try a.print("it moves {s}'s pin from {s} onto {s}, and a pin at no commit is no tree its runs can be held to", .{ was.name, from.url, to.url });
        if (try pins.moved(was.name, old, new)) |why|
            return try a.print("it moves {s}'s pin from {s} onto {s}, which is not that commit cut: {s}", .{ was.name, short(old), short(new), why });
        try moves.append(a, .{ from.url, to.url });
        try moves.append(a, .{ from.hash, to.hash });
        try moves.append(a, .{ old, new });
    }
    return null;
}

/// Null where `after` names the tools of `before`, each where it was; else what is not, said.
fn toolsChange(a: std.mem.Allocator, before: []const manifest.Dependency, after: []const manifest.Dependency) !?[]const u8 {
    if (before.len != after.len) return "it changes which tools the manifest names";
    for (before, after) |was, now| {
        if (!std.mem.eql(u8, was.name, now.name)) return "it changes which tools the manifest names";
        const stays = switch (was.source) {
            .remote => |from| now.source == .remote and std.mem.eql(u8, from.url, now.source.remote.url) and std.mem.eql(u8, from.hash, now.source.remote.hash),
            .path => |from| now.source == .path and std.mem.eql(u8, from, now.source.path),
        };
        if (!stays) return try a.print("it moves {s}'s pin, and a release moves no tool's", .{was.name});
    }
    return null;
}

fn short(sha: []const u8) []const u8 {
    return sha[0..@min(12, sha.len)];
}

/// No pin moves where a test's version commit moves none.
const no_pins = struct {
    fn moved(_: @This(), _: []const u8, _: []const u8, _: []const u8) error{}!?[]const u8 {
        return "no pin moves here";
    }
}{};

/// A test's pins: one commit, `cut`, is the commit `base` cut.
const Pins = struct {
    base: []const u8,
    cut: []const u8,

    fn moved(pins: Pins, _: []const u8, from: []const u8, onto: []const u8) error{}!?[]const u8 {
        return if (std.mem.eql(u8, from, pins.base) and std.mem.eql(u8, onto, pins.cut)) null else "src/root.zig changes more than nothing";
    }
};

test "a version commit is its base cut where it changes only the .version and the CHANGELOG's cut" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const version: std.SemanticVersion = .{ .major = 1, .minor = 1, .patch = 0 };
    const zon = ".{\n    .name = .h,\n    .version = \"1.0.0\",\n    .fingerprint = 0x1,\n    .paths = .{\"\"},\n}\n";
    const log = "# Changelog\n\n## [Unreleased]\n\n### Added\n\n- A step.\n\n## [1.0.0] - 2026-01-01\n\n- First.\n";
    var problem: changelog.Problem = undefined;
    const cut_log = try changelog.cut(a, log, version, "2026-12-03", &problem);
    const cut_zon = try manifest.setVersion(a, zon, version);
    const file = struct {
        fn of(bytes: [:0]const u8) Changed.File {
            return .{ .mode = "100644", .bytes = bytes };
        }
    }.of;
    const cut: []const Changed = &.{
        .{ .path = "CHANGELOG.md", .base = file(log), .head = file(try a.dupeSentinel(u8, cut_log, 0)) },
        .{ .path = "build.zig.zon", .base = file(zon), .head = file(cut_zon) },
    };
    try std.testing.expect(try notCut(a, cut, "", version, no_pins) == null);
    // A source file changed beside the cut, one added, one deleted, a mode changed: not cut.
    const edited: []const Changed = &.{ cut[0], cut[1], .{ .path = "src/root.zig", .base = file("const a = 1;\n"), .head = file("const a = 2;\n") } };
    try std.testing.expectEqualStrings("src/root.zig changes more than nothing", (try notCut(a, edited, "", version, no_pins)).?);
    try std.testing.expectEqualStrings("it adds src/new.zig", (try notCut(a, &.{.{ .path = "src/new.zig", .base = null, .head = file("x") }}, "", version, no_pins)).?);
    try std.testing.expectEqualStrings("it deletes src/old.zig", (try notCut(a, &.{.{ .path = "src/old.zig", .base = file("x"), .head = null }}, "", version, no_pins)).?);
    try std.testing.expectEqualStrings("it changes tool.sh's mode from 100644 to 100755", (try notCut(a, &.{.{ .path = "tool.sh", .base = file("x"), .head = .{ .mode = "100755", .bytes = "x" } }}, "", version, no_pins)).?);
    // The manifest changing more than its version, an older release's entry edited.
    const fingerprint = try a.dupeSentinel(u8, try std.mem.replaceOwned(u8, a, cut_zon, "0x1", "0x2"), 0);
    try std.testing.expectEqualStrings("build.zig.zon changes more than its .version and the pins it moves", (try notCut(a, &.{.{ .path = "build.zig.zon", .base = file(zon), .head = file(fingerprint) }}, "", version, no_pins)).?);
    const history = try a.dupeSentinel(u8, try std.mem.replaceOwned(u8, a, cut_log, "- First.", "- The first."), 0);
    try std.testing.expectEqualStrings("CHANGELOG.md changes more than its [Unreleased] section and [1.1.0]'s", (try notCut(a, &.{.{ .path = "CHANGELOG.md", .base = file(log), .head = file(history) }}, "", version, no_pins)).?);
    // A package below the top of its repository: its own manifest and CHANGELOG are the cut's.
    try std.testing.expect(try notCut(a, &.{ .{ .path = "pkg/CHANGELOG.md", .base = file(log), .head = file(try a.dupeSentinel(u8, cut_log, 0)) }, .{ .path = "pkg/build.zig.zon", .base = file(zon), .head = file(cut_zon) } }, "pkg/", version, no_pins) == null);
}

test "a train's version commit is its base cut where each pin it moves moves from a commit onto that commit cut, in every file that names it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const version: std.SemanticVersion = .{ .major = 0, .minor = 2, .patch = 0 };
    const base_a = "1111111111111111111111111111111111111111";
    const cut_a = "2222222222222222222222222222222222222222";
    const other = "3333333333333333333333333333333333333333";
    const pin = struct {
        fn zon(al: std.mem.Allocator, v: []const u8, url: []const u8, hash: []const u8) ![:0]const u8 {
            return al.dupeSentinel(u8, try al.print(".{{\n    .name = .b,\n    .version = \"{s}\",\n    .fingerprint = 0x1,\n    .dependencies = .{{\n        .a = .{{ .url = \"{s}\", .hash = \"{s}\" }},\n    }},\n    .paths = .{{\"\"}},\n}}\n", .{ v, url, hash }), 0);
        }
    }.zon;
    const before = try pin(a, "0.1.0", "git+https://github.com/o/a#" ++ base_a, "a-0.4.0-AAAA");
    const after = try pin(a, "0.2.0", "git+https://github.com/o/a?ref=v0.5.0#" ++ cut_a, "a-0.5.0-BBBB");
    const ci_before = "uses: o/a/.github/workflows/zig.yml@" ++ base_a ++ "\n";
    const ci_after = "uses: o/a/.github/workflows/zig.yml@" ++ cut_a ++ "\n";
    const file = struct {
        fn of(bytes: [:0]const u8) Changed.File {
            return .{ .mode = "100644", .bytes = bytes };
        }
    }.of;
    const changed: []const Changed = &.{
        .{ .path = "build.zig.zon", .base = file(before), .head = file(after) },
        .{ .path = ".github/workflows/ci.yml", .base = file(ci_before), .head = file(ci_after) },
    };
    const cut_of: Pins = .{ .base = base_a, .cut = cut_a };
    try std.testing.expect(try notCut(a, changed, "", version, cut_of) == null);
    // The manifest as bay writes it, from one that is not laid out as `zig fmt` would: the pin moved, then the version.
    const moved = try manifest.put(a, before, .normal, .{ .name = "a", .source = .{ .remote = .{ .url = "git+https://github.com/o/a?ref=v0.5.0#" ++ cut_a, .hash = "a-0.5.0-BBBB" } } });
    const written = try manifest.setVersion(a, moved, version);
    try std.testing.expect(try notCut(a, &.{ .{ .path = "build.zig.zon", .base = file(before), .head = file(written) }, changed[1] }, "", version, cut_of) == null);
    // The commit it moves onto is not the one it moved from cut: the base ran with other code of it.
    const elsewhere: Pins = .{ .base = other, .cut = cut_a };
    try std.testing.expectEqualStrings("it moves a's pin from 111111111111 onto 222222222222, which is not that commit cut: src/root.zig changes more than nothing", (try notCut(a, changed, "", version, elsewhere)).?);
    // A file naming the pin that changes more than the pin.
    const ci_more: []const Changed = &.{ changed[0], .{ .path = ".github/workflows/ci.yml", .base = file(ci_before), .head = file(ci_after ++ "more: 1\n") } };
    try std.testing.expectEqualStrings(".github/workflows/ci.yml changes more than the pins it names", (try notCut(a, ci_more, "", version, cut_of)).?);
}

test "a version commit that moves, adds or drops a tool is not its base cut, though the tool's pin moves onto its commit cut" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const version: std.SemanticVersion = .{ .major = 0, .minor = 2, .patch = 0 };
    const base_a = "1111111111111111111111111111111111111111";
    const cut_a = "2222222222222222222222222222222222222222";
    const zon = struct {
        fn of(al: std.mem.Allocator, v: []const u8, tools: []const u8) !Changed.File {
            return .{ .mode = "100644", .bytes = try al.dupeSentinel(u8, try al.print(".{{\n    .name = .b,\n    .version = \"{s}\",\n    .fingerprint = 0x1,\n    .tools = .{{{s}}},\n    .paths = .{{\"\"}},\n}}\n", .{ v, tools }), 0) };
        }
    }.of;
    const at_base = " .a = .{ .url = \"git+https://github.com/o/a#" ++ base_a ++ "\", .hash = \"a-0.4.0-AAAA\" } ";
    const at_cut = " .a = .{ .url = \"git+https://github.com/o/a?ref=v0.5.0#" ++ cut_a ++ "\", .hash = \"a-0.5.0-BBBB\" } ";
    const base = try zon(a, "0.1.0", at_base);
    const cut_of: Pins = .{ .base = base_a, .cut = cut_a };
    try std.testing.expect(try notCut(a, &.{.{ .path = "build.zig.zon", .base = base, .head = try zon(a, "0.2.0", at_base) }}, "", version, cut_of) == null);
    for ([_][2][]const u8{
        .{ at_cut, "it moves a's pin, and a release moves no tool's" },
        .{ " .a = .{ .path = \"../a\" } ", "it moves a's pin, and a release moves no tool's" },
        .{ "", "it changes which tools the manifest names" },
    }) |case| try std.testing.expectEqualStrings(case[1], (try notCut(a, &.{.{ .path = "build.zig.zon", .base = base, .head = try zon(a, "0.2.0", case[0]) }}, "", version, cut_of)).?);
}

/// A head whose run a batch dispatches: the member it is of (for what is said), its
/// repository, the ref and commit the run goes on, the tier, and what its run asks of the runners.
pub const Head = struct {
    name: []const u8,
    repository: []const u8,
    ref: []const u8,
    sha: []const u8,
    tier: []const u8,
    demand: Demand,
};

/// A minute before now in GitHub's form, `YYYY-MM-DDTHH:MM:SSZ`: the earliest a run of a
/// dispatch made now was made, a clock's skew allowed.
fn dispatchedSince(io: Io, a: std.mem.Allocator) ![]const u8 {
    const Seconds = aegis.units.Instant(.real, .second, i64);
    const now = try Seconds.fromTimestamp(Io.Clock.real.now(io), .down);
    var out: Io.Writer.Allocating = .init(a);
    // Whole seconds, so RFC 3339's form has no fraction.
    try almanac.text.writeTimestamp(&out.writer, now.saturatingSub(.fromRaw(60)), null);
    return out.written();
}

/// How many looks for a dispatched run before GitHub is taken to show none.
const looks_for_run = 40;

const Running = struct {
    id: u64,
    /// What it held at the last look (`heldBy`); null before any, or with none listed.
    holds: ?Demand = null,
    /// How many looks in a row a job of it was queued (`look`).
    queued_looks: u32 = 0,
};

const State = union(enum) {
    pending,
    looking: struct { since: []const u8, looks: u32 = 0 },
    running: Running,
    done,
};

/// Warms the caches of each of `heads`' default branch: its ci run dispatched there, paced to
/// `budget`, so the runs going leave room for each before it goes. The runs are not waited on:
/// once the last is dispatched, the batch is done, and a run GitHub refuses to dispatch is said,
/// never a failure. preflight's ci tier saves its caches only on the default branch, where no
/// push runs it: these runs keep a landing after a train from compiling cold.
pub fn warm(io: Io, a: std.mem.Allocator, api: github.Api, heads: []const Head, budget: Budget, poll: Io.Duration) !void {
    const states = try a.alloc(State, heads.len);
    @memset(states, .pending);
    var accounts: std.ArrayList(Account) = .empty;
    var looks: u64 = 0;
    while (true) : (looks += 1) {
        // Dispatched while the runs going leave room (`turn`), each taking its plan until it shows.
        while (true) {
            const index = switch (try turn(a, states, heads, budget, &accounts, looks)) {
                .dispatch => |index| index,
                .read => |held| {
                    try readAccount(io, a, api, held, looks, states, heads);
                    continue;
                },
                .wait => break,
            };
            const head = heads[index];
            const since = try dispatchedSince(io, a);
            var problem: github.Problem = .{};
            const inputs = try a.print("{{\"tier\":\"{s}\"}}", .{head.tier});
            github.dispatch(api, head.repository, workflow, head.ref, inputs, &problem) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try say.note(io, "{s}: its ci run could not be dispatched: {s}", .{ head.name, problem.what });
                states[index] = .done;
                continue;
            };
            try say.note(io, "{s}: its ci run ({s} tier, {d} jobs, {d} on macOS) dispatched at {s}", .{ head.name, head.tier, head.demand.jobs, head.demand.macos, head.sha[0..12] });
            states[index] = .{ .looking = .{ .since = since } };
        }
        var pending = false;
        for (states, heads) |*state, head| {
            try step(io, api, head, state);
            if (state.* == .pending) pending = true;
        }
        if (!pending) break;
        try io.sleep(poll, .awake);
    }
}

/// One look at a head whose run was dispatched: its run found, or what it holds of the runners
/// read from its jobs, until they have all ended.
fn step(io: Io, api: github.Api, head: Head, state: *State) !void {
    var problem: github.Problem = .{};
    switch (state.*) {
        .looking => |*looking| {
            const shown = github.newestRun(api, head.repository, head.ref, head.sha, looking.since, &problem) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return say.note(io, "{s}: {s}; looking again", .{ head.name, problem.what });
            };
            const found = shown orelse {
                looking.looks += 1;
                if (looking.looks == looks_for_run) {
                    try say.note(io, "{s}: GitHub shows no run of {s} on {s} at {s} after {d} looks", .{ head.name, workflow, head.ref, head.sha[0..12], looks_for_run });
                    state.* = .done;
                }
                return;
            };
            try say.note(io, "{s}: its ci run is {s}", .{ head.name, found.html_url });
            state.* = .{ .running = .{ .id = found.id } };
        },
        .running => |*running| {
            const job_list = github.jobs(api, head.repository, running.id, &problem) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return say.note(io, "{s}: {s}; looking again", .{ head.name, problem.what });
            };
            look(running, job_list);
            const ended = job_list.len != 0 and for (job_list) |job| {
                if (job.active()) break false;
            } else true;
            if (ended) state.* = .done;
        },
        .pending, .done => {},
    }
}

test "heads are dispatched within the release budget, queued until they fit" {
    const linux: Demand = .{ .jobs = 6, .macos = 1 };
    const sha = "0000000000000000000000000000000000000000";
    const one: Head = .{ .name = "a", .repository = "o/a", .ref = "main", .sha = sha, .tier = "ci", .demand = linux };
    const heads = [_]Head{ one, one, .{ .name = "b", .repository = "o/b", .ref = "main", .sha = sha, .tier = "ci", .demand = linux } };
    var states = [_]State{ .pending, .pending, .pending };
    // Two fit beside each other (12 of 14 jobs); a third waits.
    try std.testing.expectEqual(0, next(&states, &heads, releases, &.{}).?);
    states[0] = .{ .looking = .{ .since = "" } };
    try std.testing.expectEqual(1, next(&states, &heads, releases, &.{}).?);
    states[1] = .{ .looking = .{ .since = "" } };
    try std.testing.expectEqual(null, next(&states, &heads, releases, &.{}));
    // One ends: the third goes.
    states[0] = .done;
    try std.testing.expectEqual(2, next(&states, &heads, releases, &.{}).?);
    // macOS is held to its own share: two runs of two macOS jobs each never go at once.
    const mac: Demand = .{ .jobs = 2, .macos = 2 };
    const pair = [_]Head{ .{ .name = "m", .repository = "o/m", .ref = "main", .sha = sha, .tier = "ci", .demand = mac }, .{ .name = "n", .repository = "o/n", .ref = "main", .sha = sha, .tier = "ci", .demand = mac } };
    var pair_states = [_]State{ .{ .looking = .{ .since = "" } }, .pending };
    try std.testing.expectEqual(null, next(&pair_states, &pair, releases, &.{}));
    try std.testing.expect(releases.jobs <= 14 and releases.macos <= 3);
}
