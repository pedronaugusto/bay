//! A release's proof, and the runs bay dispatches after a train.
//!
//! A release on GitHub is proved by the runs of the head it is cut from, its base: the landed
//! head of its default branch, whose green runs, of whatever tiers, ran every job of its release
//! tier between them (`proving`). Its version commit is that head cut (`notCut`): every file the
//! same but the manifest's `.version`, the CHANGELOG's `[Unreleased]` section become the
//! version's, the version its pages' install lines name, and, in a train, each pin of a workspace member moved from a commit onto that
//! commit cut. So no run is made for a release: what its runs ran is what it tags, as Go and
//! Rust release a commit their CI ran green. The tiers, their jobs and the artifact a tier's green
//! run leaves are the plan's (`ci/plan.json`, `plan.zig`) as it is at the base, and a run counts
//! where it is of the repository's own code and ended green (`seen`).
//!
//! The runs bay dispatches itself warm a train's members' caches (`warm`), paced to the
//! account's runners, as a job left queued past its runner's wait is cancelled unrun.
//! With the account's runners named (`runners.zig`) a run is dispatched only while
//! what its plan holds at once fits beside the jobs the runs already going still hold, within what
//! a batch may take of them. What a run going holds is read from GitHub at each look, its jobs
//! queued or in progress, so the next run starts as the last ones' tails leave room; a run
//! dispatched and not yet shown, or between its phases with no job listed, holds its plan. A run
//! whose plan alone is past the batch's share starts when the batch holds no runner. The rest are
//! kept for the account's landings, whose ci runs never wait behind a batch's.
//!
//! The account's runners are shared with every other run of the account, and its macOS runners
//! are the ones that run out: a landing's ci, a nightly and a hand dispatch each hold some. A run
//! with macOS jobs is dispatched only while they fit beside every macOS job the account's runs
//! hold, the batch's and every other's, read from the runs going in each of the owner's
//! repositories (`Account`). That reading costs two requests a repository with runs, so it is made
//! only for a macOS run about to go, and at most once in `account_looks` looks (five minutes at the
//! 30 seconds between looks). GitHub's own pace the batch still does not see: a run going that has
//! a job queued at two looks in a row waits for a runner the account does not have, whoever holds
//! them, and nothing more is dispatched until its jobs start.
//!
//! With no runners named, only what the batch's own runs are given says how full the account is:
//! a run goes once each one before it shows its jobs and none of them is queued.
const std = @import("std");
const aegis = @import("aegis");
const almanac = @import("almanac");
const Io = std.Io;
const download = @import("download.zig");
const github = @import("github.zig");
const say = @import("say.zig");
const changelog = @import("changelog.zig");
const manifest = @import("manifest.zig");
const git_source = @import("git.zig");
const page_lines = @import("page_lines.zig");
const plan_file = @import("plan.zig");
const runners = @import("runners.zig");

/// The tier whose jobs prove a release, each of them green in any run.
pub const release_tier = "release";

/// The tier a landing runs, which `warm` dispatches: its runs on the default branch save the
/// caches every landing restores.
pub const landing_tier = "ci";

/// The jobs a run holds at its most at once, and how many of them are on macOS.
pub const Demand = struct {
    jobs: u32 = 0,
    macos: u32 = 0,

    /// As much of `budget` as the run takes: all of it, where its plan is larger.
    fn within(demand: Demand, budget: runners.Count) Demand {
        return .{ .jobs = @min(demand.jobs, budget.jobs), .macos = @min(demand.macos, budget.macos) };
    }

    /// Whether a run of this plan may start beside `busy`: its jobs fit beside them, or the
    /// batch holds no runner at all.
    fn fits(demand: Demand, busy: Demand, budget: runners.Count) bool {
        if (busy.jobs == 0) return true;
        const takes = demand.within(budget);
        return busy.jobs +| takes.jobs <= budget.jobs and busy.macos +| takes.macos <= budget.macos;
    }

    /// Whether the run's macOS jobs fit in the account's `macos` runners beside those the batch
    /// holds (`busy`) and those the account's other runs hold (`others`): all of them at once
    /// where its plan has no more than the account runs, else with none held.
    fn macosFits(demand: Demand, busy: Demand, others: u32, macos: u32) bool {
        if (demand.macos == 0) return true;
        return busy.macos +| others +| @min(demand.macos, macos) <= macos;
    }
};

/// What a run of `tier` asks of the runners at its most: what its plan holds at once, and one job
/// more for the short ones the workflow runs before and after those, which the plan leaves out.
pub fn demandOf(tier: plan_file.Tier) Demand {
    return .{ .jobs = tier.at_once.jobs +| 1, .macos = tier.at_once.macos };
}

test "a run's demand is what its plan holds at once and one job more, not the count of its jobs" {
    const jobs: []const Job = &.{ .{ .name = "compile", .work = "c" }, .{ .name = "test", .work = "t" }, .{ .name = "lint", .work = "l" } };
    const demand = demandOf(.{ .name = "ci", .dispatch = true, .at_once = .{ .jobs = 2, .macos = 1 }, .jobs = jobs });
    try std.testing.expectEqual(Demand{ .jobs = 3, .macos = 1 }, demand);
    try std.testing.expectEqual(20, (Demand{ .jobs = 37, .macos = 1 }).within(.{ .jobs = 20, .macos = 5 }).jobs);
}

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

/// Reads what the account's runs outside the batch hold of its `limit` macOS runners: the jobs
/// queued or in progress of every run going in each of the owner's repositories, but the batch's.
/// A reading GitHub refuses is said and stands as the last, to be made again `account_looks`
/// looks on.
fn readAccount(io: Io, a: std.mem.Allocator, api: github.Api, held: *Account, limit: u32, looks: u64, states: []const State, heads: []const Head) !void {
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
    if (macos != held.macos) try say.note(io, "{s}'s other runs hold {d} of its {d} macOS runners", .{ held.owner, macos, limit });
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

/// Where a run stands at a look: some job of it not ended, every job it lists ended, or none
/// listed in as many looks as a dispatched run is looked for.
const Stand = enum { going, ended, unlisted };

/// One look at a run going, as its jobs stand: what it holds, how many looks in a row a job of
/// it has been queued, and how many it has listed none.
fn look(running: *Running, job_list: []const github.Job) Stand {
    running.holds = heldBy(job_list);
    const queued = for (job_list) |job| {
        if (std.mem.eql(u8, job.status, "queued")) break true;
    } else false;
    running.queued_looks = if (queued) running.queued_looks + 1 else 0;
    if (job_list.len != 0) {
        running.unlisted_looks = 0;
        return if (running.holds == null) .ended else .going;
    }
    running.unlisted_looks += 1;
    return if (running.unlisted_looks == looks_for_run) .unlisted else .going;
}

test "a run that lists no job is let go after as many looks as a dispatched run is looked for, and one whose jobs all ended at once" {
    var running: Running = .{ .id = 1 };
    const going: []const github.Job = &.{.{ .name = "a", .status = "in_progress" }};
    for (1..looks_for_run) |_| try std.testing.expectEqual(.going, look(&running, &.{}));
    // One that lists a job again is counted anew.
    try std.testing.expectEqual(.going, look(&running, going));
    for (1..looks_for_run) |_| try std.testing.expectEqual(.going, look(&running, &.{}));
    try std.testing.expectEqual(.unlisted, look(&running, &.{}));
    try std.testing.expectEqual(.ended, look(&running, &.{.{ .name = "a", .status = "completed" }}));
}

/// The head to dispatch now, if any. With the account's runners `held` named: none while a run
/// going has had a job queued past one look (the account is full, whoever fills it); else the
/// first one pending whose plan fits beside what the runs going hold, its macOS jobs beside those
/// of its owner's other runs as last read (`accounts`; an owner not read holds none). With none
/// named: the first one pending, once every run before it lists its jobs and none is queued.
fn next(states: []const State, heads: []const Head, held: ?runners.Runners, accounts: []const Account) ?usize {
    const limits = held orelse return nextUnpaced(states);
    const budget = limits.batch();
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
        busy.jobs +|= holds.jobs;
        busy.macos +|= holds.macos;
    }
    for (states, heads, 0..) |state, head, index| {
        if (state != .pending or !head.demand.fits(busy, budget)) continue;
        const others = for (accounts) |account| {
            if (std.mem.eql(u8, account.owner, ownerOf(head.repository))) break account.macos;
        } else 0;
        if (head.demand.macosFits(busy, others, limits.macos)) return index;
    }
    return null;
}

/// `next` where nothing says how many runners the account has: what the runs going are given does.
fn nextUnpaced(states: []const State) ?usize {
    var first: ?usize = null;
    for (states, 0..) |state, index| switch (state) {
        .looking => return null,
        .running => |running| if (running.holds == null or running.queued_looks != 0) return null,
        .pending => if (first == null) {
            first = index;
        },
        .done => {},
    };
    return first;
}

/// The account of `owner` among `accounts`, added where it is not there yet.
fn accountOf(a: std.mem.Allocator, accounts: *std.ArrayList(Account), owner: []const u8) !*Account {
    for (accounts.items) |*account| if (std.mem.eql(u8, account.owner, owner)) return account;
    try accounts.append(a, .{ .owner = owner });
    return &accounts.items[accounts.items.len - 1];
}

/// Whether the reading of `account` has stood `account_looks` looks by look `looks`, or was never made.
fn stale(account: Account, looks: u64) bool {
    const at = account.read_at orelse return true;
    return looks - at >= account_looks;
}

/// What a batch does next: the head it dispatches, the account it reads first, or nothing
/// until its next look.
const Turn = union(enum) { dispatch: usize, read: *Account, wait };

/// The turn at look `looks`: the head that would go next (`next`), or, where that has macOS jobs
/// to fit in the runners `held` names, and its owner's other runs were never read or have stood
/// their time, those. A reading that has stood its time holds no head back, so it is made again.
fn turn(a: std.mem.Allocator, states: []const State, heads: []const Head, held: ?runners.Runners, accounts: *std.ArrayList(Account), looks: u64) !Turn {
    var read: std.ArrayList(Account) = .empty;
    for (accounts.items) |account| if (!stale(account, looks)) try read.append(a, account);
    const index = next(states, heads, held, read.items) orelse return .wait;
    if (held == null or heads[index].demand.macos == 0) return .{ .dispatch = index };
    const account = try accountOf(a, accounts, ownerOf(heads[index].repository));
    return if (stale(account.*, looks)) .{ .read = account } else .{ .dispatch = index };
}

/// Runners as the tests pace by them: an account's whole, and with some kept for its landings.
const whole: runners.Runners = .{ .jobs = 20, .macos = 5 };
const shared: runners.Runners = .{ .jobs = 20, .macos = 5, .keep = .{ .jobs = 6, .macos = 2 } };

test "a head with macOS jobs goes only once its owner's other runs are read, whatever goes before it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sha = "0000000000000000000000000000000000000000";
    const heads = [_]Head{
        .{ .name = "l", .repository = "o/l", .workflow = "ci.yml", .ref = "main", .sha = sha, .tier = "ci", .demand = .{ .jobs = 4 } },
        .{ .name = "m", .repository = "o/m", .workflow = "ci.yml", .ref = "main", .sha = sha, .tier = "ci", .demand = .{ .jobs = 4, .macos = 1 } },
    };
    var states = [_]State{ .pending, .pending };
    var accounts: std.ArrayList(Account) = .empty;
    // The first asks nothing of the macOS runners, and goes with nothing read.
    try std.testing.expectEqual(0, (try turn(a, &states, &heads, shared, &accounts, 0)).dispatch);
    states[0] = .{ .looking = .{ .since = "" } };
    // The second waits for the reading, which finds the account's five all held.
    const held = (try turn(a, &states, &heads, shared, &accounts, 0)).read;
    try std.testing.expectEqualStrings("o", held.owner);
    held.macos = 5;
    held.read_at = 0;
    try std.testing.expect(try turn(a, &states, &heads, shared, &accounts, 0) == .wait);
    try std.testing.expect(try turn(a, &states, &heads, shared, &accounts, account_looks - 1) == .wait);
    // With no runners named there is no count to fit in, and nothing is read: it waits for the first
    // to show its jobs, and goes.
    var none_read: std.ArrayList(Account) = .empty;
    try std.testing.expect(try turn(a, &states, &heads, null, &none_read, 0) == .wait);
    const started = [_]State{ .{ .running = .{ .id = 1, .holds = .{ .jobs = 4 } } }, .pending };
    try std.testing.expectEqual(1, (try turn(a, &started, &heads, null, &none_read, 0)).dispatch);
    try std.testing.expectEqual(0, none_read.items.len);
    // Read again once the reading has stood its time, and it goes when they are free.
    const again = (try turn(a, &states, &heads, shared, &accounts, account_looks)).read;
    again.macos = 0;
    again.read_at = account_looks;
    try std.testing.expectEqual(1, (try turn(a, &states, &heads, shared, &accounts, account_looks)).dispatch);
}

test "a run going with a job queued past one look holds back the batch's dispatches, whoever fills the account" {
    const head: Head = .{ .name = "a", .repository = "o/a", .workflow = "ci.yml", .ref = "release/v0.1.1", .sha = "0000000000000000000000000000000000000000", .tier = "release", .demand = .{ .jobs = 3, .macos = 1 } };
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
    _ = look(&running, &waiting);
    try std.testing.expectEqual(1, next(&.{ .{ .running = running }, .pending }, &heads, whole, &.{}).?);
    // Queued at the next look too: the account has no runner for it, and nothing is dispatched.
    _ = look(&running, &waiting);
    try std.testing.expect(next(&.{ .{ .running = running }, .pending }, &heads, whole, &.{}) == null);
    // Its jobs started: room again.
    _ = look(&running, &started);
    try std.testing.expectEqual(1, next(&.{ .{ .running = running }, .pending }, &heads, whole, &.{}).?);
    // Room by the plan matters still: a plan past what is left waits.
    try std.testing.expect(next(&.{ .{ .running = running }, .pending }, &.{ head, .{ .name = "b", .repository = "o/b", .workflow = "ci.yml", .ref = "release/v0.2.0", .sha = "1111111111111111111111111111111111111111", .tier = "release", .demand = .{ .jobs = 19 } } }, whole, &.{}) == null);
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
    try std.testing.expect((Demand{ .jobs = 18, .macos = 4 }).fits(held, whole.batch()));
    try std.testing.expect(!(Demand{ .jobs = 19 }).fits(held, whole.batch()));
    try std.testing.expect(!(Demand{ .jobs = 3, .macos = 5 }).fits(held, whole.batch()));
    try std.testing.expect(!(Demand{ .jobs = 41, .macos = 9 }).fits(held, whole.batch()));
    try std.testing.expect((Demand{ .jobs = 41, .macos = 9 }).fits(.{}, whole.batch()));
}

test "a batch holds no more than the account's runners but those kept for its landings" {
    const held: Demand = .{ .jobs = 5, .macos = 1 };
    // Beside 5 held: a plan of 9 fits the batch's 14, 10 does not, though the account has room for 15.
    try std.testing.expect((Demand{ .jobs = 9, .macos = 2 }).fits(held, shared.batch()));
    try std.testing.expect(!(Demand{ .jobs = 10 }).fits(held, shared.batch()));
    try std.testing.expect((Demand{ .jobs = 10 }).fits(held, whole.batch()));
    try std.testing.expect(!(Demand{ .jobs = 2, .macos = 3 }).fits(held, shared.batch()));
}

test "with no runners named, a run goes once every run before it lists its jobs and none of them is queued" {
    const sha = "0000000000000000000000000000000000000000";
    const wide: Head = .{ .name = "w", .repository = "o/w", .workflow = "ci.yml", .ref = "main", .sha = sha, .tier = "ci", .demand = .{ .jobs = 200, .macos = 50 } };
    const heads = [_]Head{ wide, wide };
    // Whatever its plan holds, the first goes; the second waits for it to show, then for its jobs.
    try std.testing.expectEqual(0, next(&.{ .pending, .pending }, &heads, null, &.{}).?);
    try std.testing.expectEqual(null, next(&.{ .{ .looking = .{ .since = "" } }, .pending }, &heads, null, &.{}));
    var running: Running = .{ .id = 1 };
    try std.testing.expectEqual(null, next(&.{ .{ .running = running }, .pending }, &heads, null, &.{}));
    _ = look(&running, &.{ .{ .name = "a", .status = "in_progress" }, .{ .name = "b", .status = "queued" } });
    try std.testing.expectEqual(null, next(&.{ .{ .running = running }, .pending }, &heads, null, &.{}));
    _ = look(&running, &.{ .{ .name = "a", .status = "completed" }, .{ .name = "b", .status = "in_progress" } });
    try std.testing.expectEqual(1, next(&.{ .{ .running = running }, .pending }, &heads, null, &.{}).?);
    // One that ended holds nothing back.
    try std.testing.expectEqual(1, next(&.{ .done, .pending }, &heads, null, &.{}).?);
}

test "a run with macOS jobs waits while its owner's other runs hold the account's macOS runners" {
    const sha = "0000000000000000000000000000000000000000";
    const mac: Head = .{ .name = "m", .repository = "o/m", .workflow = "ci.yml", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 4, .macos = 2 } };
    const linux: Head = .{ .name = "l", .repository = "o/l", .workflow = "ci.yml", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 4 } };
    const elsewhere: Head = .{ .name = "e", .repository = "p/e", .workflow = "ci.yml", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 4, .macos = 2 } };
    const pending = [_]State{.pending};
    // Nothing else going: it goes. Four of five held by landings and a nightly: its two wait.
    try std.testing.expectEqual(0, next(&pending, &.{mac}, shared, &.{.{ .owner = "o", .macos = 3 }}).?);
    try std.testing.expectEqual(null, next(&pending, &.{mac}, shared, &.{.{ .owner = "o", .macos = 4 }}));
    // A run with no macOS job goes beside them, and another owner's run is held to its own account.
    try std.testing.expectEqual(0, next(&pending, &.{linux}, shared, &.{.{ .owner = "o", .macos = 5 }}).?);
    try std.testing.expectEqual(0, next(&pending, &.{elsewhere}, shared, &.{.{ .owner = "o", .macos = 5 }}).?);
    // The batch's own macOS jobs count beside the others': one going with two, two others, a third waits.
    const states = [_]State{ .{ .looking = .{ .since = "" } }, .pending };
    try std.testing.expectEqual(null, next(&states, &.{ mac, mac }, whole, &.{.{ .owner = "o", .macos = 2 }}));
    try std.testing.expectEqual(1, next(&states, &.{ mac, mac }, whole, &.{.{ .owner = "o", .macos = 1 }}).?);
    // A plan of more macOS jobs than the account runs takes all five: it waits for every one.
    const wide: Head = .{ .name = "w", .repository = "o/w", .workflow = "ci.yml", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 9, .macos = 7 } };
    try std.testing.expectEqual(null, next(&pending, &.{wide}, whole, &.{.{ .owner = "o", .macos = 1 }}));
    try std.testing.expectEqual(0, next(&pending, &.{wide}, whole, &.{.{ .owner = "o", .macos = 0 }}).?);
}

test "the account's other runs leave out the batch's, found or dispatched and not yet found" {
    const sha = "0000000000000000000000000000000000000000";
    const heads = [_]Head{
        .{ .name = "a", .repository = "o/a", .workflow = "ci.yml", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 1 } },
        .{ .name = "b", .repository = "o/b", .workflow = "ci.yml", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = .{ .jobs = 1 } },
    };
    const states = [_]State{ .{ .running = .{ .id = 7 } }, .{ .looking = .{ .since = "" } } };
    try std.testing.expect(batchRun(&states, &heads, "o/a", .{ .id = 7, .head_sha = "1111111111111111111111111111111111111111" }));
    try std.testing.expect(batchRun(&states, &heads, "o/b", .{ .id = 8, .head_sha = sha }));
    try std.testing.expect(!batchRun(&states, &heads, "o/a", .{ .id = 9, .head_sha = sha }));
    try std.testing.expect(!batchRun(&states, &heads, "o/c", .{ .id = 8, .head_sha = sha }));
    try std.testing.expectEqualStrings("o", ownerOf("o/a"));
}

/// A job of a tier: its name, and the work it does, the same in every tier that runs it.
pub const Job = plan_file.Job;

/// The jobs of the plan's release tier, each of which must be green for a release; null where the
/// plan names none, by which no run could be asked for.
pub fn requiredOf(plan: plan_file.Plan) ?[]const Job {
    const tier = plan.named(release_tier) orelse return null;
    return if (tier.jobs.len == 0) null else tier.jobs;
}

test "a plan whose release tier has no job, or that has no such tier, names nothing a release is proved by" {
    const at_once: @FieldType(plan_file.Tier, "at_once") = .{ .jobs = 1, .macos = 0 };
    const ci: plan_file.Tier = .{ .name = "ci", .dispatch = true, .at_once = at_once, .jobs = &.{.{ .name = "test", .work = "t" }} };
    var plan: plan_file.Plan = .{ .workflow = "ci.yml", .proof = "p-{tier}-{commit}", .tiers = &.{ci} };
    try std.testing.expect(requiredOf(plan) == null);
    plan.tiers = &.{ ci, .{ .name = "release", .dispatch = true, .at_once = at_once, .jobs = &.{} } };
    try std.testing.expect(requiredOf(plan) == null);
    plan.tiers = &.{ ci, .{ .name = "release", .dispatch = false, .at_once = at_once, .jobs = ci.jobs } };
    try std.testing.expectEqualStrings("test", requiredOf(plan).?[0].name);
}

test "each shard of a suite and each compile apart is a job of the release tier a green run must hold, by name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const required = [_]Job{ .{ .name = "compile (windows-latest, Debug)", .work = "c" }, .{ .name = "test (windows-latest, Debug) shard 1/2", .work = "1" }, .{ .name = "test (windows-latest, Debug) shard 2/2", .work = "2" } };
    const lacking = (try cover(arena.allocator(), &required, &.{.{ .name = "ci", .jobs = required[0..2], .seen = .{ .green = "c" } }})).missing;
    try std.testing.expectEqual(1, lacking.len);
    try std.testing.expectEqualStrings("test (windows-latest, Debug) shard 2/2", lacking[0]);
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

/// The best run of a tier at `sha` in `repository`, whose green run leaves the artifact `name`
/// there (`plan.Plan.artifact`): a run counts once it has uploaded that, which it does only when
/// the tier's gate is green, and only where it is a run of the repository's own code
/// (`github.Artifact.ownRun`), and then by how the run ended. GitHub keeps an artifact 90 days: a
/// release's base is a head landed since.
pub fn seen(api: github.Api, repository: []const u8, sha: []const u8, name: []const u8, problem: *github.Problem) github.Error!Seen {
    var best: Seen = .none;
    for (try github.artifactsNamed(api, repository, name, problem)) |artifact| {
        const made = artifact.workflow_run orelse continue;
        if (!artifact.ownRun(sha) or !std.mem.eql(u8, artifact.name, name)) continue;
        const ran = try github.run(api, repository, made.id, problem) orelse continue;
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
    const beside = seen(api, "o/r", sha, "preflight-ci-" ++ sha, &problem);
    const alone = seen(api, "o/r", sha, "preflight-release-" ++ sha, &problem);
    // The connection that ends `serve`, where it waits for a request bay does not make.
    fake.stopping.store(true, .release);
    const wake = try fake.server.socket.address.connect(io, .{ .mode = .stream });
    wake.close(io);
    thread.join();
    try std.testing.expectEqual(null, fake.failed);
    try std.testing.expectEqualStrings("run 2", (try beside).green);
    try std.testing.expect(try alone == .none);
}

/// A tier as a release's proof reads it at a commit: its jobs, whether a dispatch of the workflow
/// runs it, and what its runs there show.
pub const Tier = struct { name: []const u8, jobs: []const Job, dispatch: bool = false, seen: Seen = .none };

/// What proves a release cut from a commit: every job of its release tier green there, in any
/// run.
pub const Cover = struct {
    tiers: []const Tier,
    /// The tiers whose green runs together hold every job of the release tier, in the plan's
    /// order: each chosen as the one that holds most of what the ones before it left.
    proving: []const usize,
    /// The jobs of the release tier no green run holds, by name; empty where it is proved.
    missing: []const []const u8,
    /// The tiers that hold every missing job, in the plan's order: the runs that would prove it.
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

/// Whether a release cut from `sha` in `repository` is proved, by the package's `plan` as it is at
/// `sha`: every one of `required`, its release tier's jobs (`requiredOf`), and the runs at `sha` of
/// each tier that runs one, whether or not a dispatch does. The artifact `seen` finds is uploaded
/// once every job of the tier is green, so a tier's green run is each of its jobs', and no job is
/// looked for by name in the run.
pub fn proving(api: github.Api, repository: []const u8, sha: []const u8, plan: plan_file.Plan, required: []const Job, problem: *github.Problem) github.Error!Cover {
    const a = api.a;
    var tiers: std.ArrayList(Tier) = .empty;
    for (plan.tiers) |planned| {
        var tier: Tier = .{ .name = planned.name, .jobs = planned.jobs, .dispatch = planned.dispatch };
        const any = for (required) |job| {
            if (runs(tier, job)) break true;
        } else false;
        if (!any) continue;
        tier.seen = try seen(api, repository, sha, try plan.artifact(a, planned.name, sha), problem);
        try tiers.append(a, tier);
    }
    return cover(a, required, tiers.items);
}

/// A file the version commit changes from its base: its path from the top of the repository,
/// its mode and its bytes at each, null where it is not there.
pub const Changed = struct {
    path: []const u8,
    base: ?File,
    head: ?File,

    pub const File = struct { mode: []const u8, bytes: [:0]const u8 };
};

/// What a version commit is held to be its base cut to.
pub const Cut = struct {
    version: std.SemanticVersion,
    /// The package's directory from the top of the repository, `""` or ending in `/`.
    prefix: []const u8 = "",
    /// The package's own repository, which its pages' install lines name; null where its clone
    /// does not say, and then no line of it moves.
    repository: ?[]const u8 = null,
};

/// Null where the version commit, whose changes from its base are `changed`, is that base cut
/// as `cut` says: the package's manifest changes its `.version`, its CHANGELOG.md changes only
/// its `[Unreleased]` section and the version's (`changelog.outsideCut`), each page
/// (`page_lines.isPage`) only the version its install lines name (`page_lines.at`), and any pin that moves,
/// moves from a commit onto that commit cut (`pins.moved(name, from, onto)`, null where it is,
/// else why not), every file that names the pin's URL, hash or commit naming the new ones in
/// their place (a nested manifest, the ci.yml that names the preflight it pins). Such a pin is
/// the one tree as far as the base's runs go. No tool's pin moves, onto a commit cut either: a
/// release is developed with the tool its base was. Else what is not, said.
pub fn notCut(a: std.mem.Allocator, changed: []const Changed, cut: Cut, pins: anytype) !?[]const u8 {
    const version = cut.version;
    const manifest_path = try a.print("{s}build.zig.zon", .{cut.prefix});
    const log_path = try a.print("{s}CHANGELOG.md", .{cut.prefix});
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
        const repository = if (std.mem.startsWith(u8, one.path, cut.prefix) and page_lines.isPage(one.path[cut.prefix.len..])) cut.repository else null;
        var expected: []const u8 = if (std.mem.eql(u8, one.path, manifest_path))
            try manifest.setVersion(a, base.bytes, version)
        else if (repository) |own| try page_lines.at(a, base.bytes, own, version) else base.bytes;
        for (moves.items) |move| expected = try std.mem.replaceOwned(u8, a, expected, move[0], move[1]);
        if (!std.mem.eql(u8, expected, head.bytes)) return try a.print("{s} changes more than {s}", .{ one.path, if (std.mem.eql(u8, one.path, manifest_path)) "its .version and the pins it moves" else if (repository != null) "the version its install lines name" else if (moves.items.len != 0) "the pins it names" else "nothing" });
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
    try std.testing.expect(try notCut(a, cut, .{ .version = version }, no_pins) == null);
    // A source file changed beside the cut, one added, one deleted, a mode changed: not cut.
    const edited: []const Changed = &.{ cut[0], cut[1], .{ .path = "src/root.zig", .base = file("const a = 1;\n"), .head = file("const a = 2;\n") } };
    try std.testing.expectEqualStrings("src/root.zig changes more than nothing", (try notCut(a, edited, .{ .version = version }, no_pins)).?);
    try std.testing.expectEqualStrings("it adds src/new.zig", (try notCut(a, &.{.{ .path = "src/new.zig", .base = null, .head = file("x") }}, .{ .version = version }, no_pins)).?);
    try std.testing.expectEqualStrings("it deletes src/old.zig", (try notCut(a, &.{.{ .path = "src/old.zig", .base = file("x"), .head = null }}, .{ .version = version }, no_pins)).?);
    try std.testing.expectEqualStrings("it changes tool.sh's mode from 100644 to 100755", (try notCut(a, &.{.{ .path = "tool.sh", .base = file("x"), .head = .{ .mode = "100755", .bytes = "x" } }}, .{ .version = version }, no_pins)).?);
    // The manifest changing more than its version, an older release's entry edited.
    const fingerprint = try a.dupeSentinel(u8, try std.mem.replaceOwned(u8, a, cut_zon, "0x1", "0x2"), 0);
    try std.testing.expectEqualStrings("build.zig.zon changes more than its .version and the pins it moves", (try notCut(a, &.{.{ .path = "build.zig.zon", .base = file(zon), .head = file(fingerprint) }}, .{ .version = version }, no_pins)).?);
    const history = try a.dupeSentinel(u8, try std.mem.replaceOwned(u8, a, cut_log, "- First.", "- The first."), 0);
    try std.testing.expectEqualStrings("CHANGELOG.md changes more than its [Unreleased] section and [1.1.0]'s", (try notCut(a, &.{.{ .path = "CHANGELOG.md", .base = file(log), .head = file(history) }}, .{ .version = version }, no_pins)).?);
    // A package below the top of its repository: its own manifest and CHANGELOG are the cut's.
    try std.testing.expect(try notCut(a, &.{ .{ .path = "pkg/CHANGELOG.md", .base = file(log), .head = file(try a.dupeSentinel(u8, cut_log, 0)) }, .{ .path = "pkg/build.zig.zon", .base = file(zon), .head = file(cut_zon) } }, .{ .version = version, .prefix = "pkg/" }, no_pins) == null);
}

test "a version commit is its base cut where its pages change only the version their own install lines name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const to: Cut = .{ .version = .{ .major = 1, .minor = 1, .patch = 0 }, .repository = "git@github.com:o/h.git" };
    const base = "`bay install git+https://github.com/o/h#v1.0.0`, beside git+https://github.com/o/k#v1.0.0\n";
    const moved = "`bay install git+https://github.com/o/h#v1.1.0`, beside git+https://github.com/o/k#v1.0.0\n";
    const page = struct {
        fn of(path: []const u8, head: [:0]const u8) [1]Changed {
            return .{.{ .path = path, .base = .{ .mode = "100644", .bytes = base }, .head = .{ .mode = "100644", .bytes = head } }};
        }
    }.of;
    try std.testing.expect(try notCut(a, &page("README.md", moved), to, no_pins) == null);
    var below = to;
    below.prefix = "pkg/";
    try std.testing.expect(try notCut(a, &page("pkg/README.md", moved), below, no_pins) == null);
    // Any other byte, another version, another repository's line: not the base cut.
    for ([_][:0]const u8{
        moved ++ "\n",
        "`bay install git+https://github.com/o/h#v1.2.0`, beside git+https://github.com/o/k#v1.0.0\n",
        "`bay install git+https://github.com/o/h#v1.1.0`, beside git+https://github.com/o/k#v1.1.0\n",
    }) |head| try std.testing.expectEqualStrings("README.md changes more than the version its install lines name", (try notCut(a, &page("README.md", head), to, no_pins)).?);
    // A page below docs/ is as the README is; what is elsewhere, or no Markdown, is no page.
    try std.testing.expect(try notCut(a, &page("docs/manual/start.md", moved), to, no_pins) == null);
    try std.testing.expect(try notCut(a, &page("pkg/docs/start.md", moved), below, no_pins) == null);
    for ([_][]const u8{ "examples/README.md", "docs/start.txt" }) |path|
        try std.testing.expectEqualStrings(try a.print("{s} changes more than nothing", .{path}), (try notCut(a, &page(path, moved), to, no_pins)).?);
    try std.testing.expectEqualStrings("docs/start.md changes more than nothing", (try notCut(a, &page("docs/start.md", moved), below, no_pins)).?);
    // One whose repository its clone does not name.
    try std.testing.expectEqualStrings("README.md changes more than nothing", (try notCut(a, &page("README.md", moved), .{ .version = to.version }, no_pins)).?);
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
    try std.testing.expect(try notCut(a, changed, .{ .version = version }, cut_of) == null);
    // The manifest as bay writes it, from one that is not laid out as `zig fmt` would: the pin moved, then the version.
    const moved = try manifest.put(a, before, .normal, .{ .name = "a", .source = .{ .remote = .{ .url = "git+https://github.com/o/a?ref=v0.5.0#" ++ cut_a, .hash = "a-0.5.0-BBBB" } } });
    const written = try manifest.setVersion(a, moved, version);
    try std.testing.expect(try notCut(a, &.{ .{ .path = "build.zig.zon", .base = file(before), .head = file(written) }, changed[1] }, .{ .version = version }, cut_of) == null);
    // The commit it moves onto is not the one it moved from cut: the base ran with other code of it.
    const elsewhere: Pins = .{ .base = other, .cut = cut_a };
    try std.testing.expectEqualStrings("it moves a's pin from 111111111111 onto 222222222222, which is not that commit cut: src/root.zig changes more than nothing", (try notCut(a, changed, .{ .version = version }, elsewhere)).?);
    // A file naming the pin that changes more than the pin.
    const ci_more: []const Changed = &.{ changed[0], .{ .path = ".github/workflows/ci.yml", .base = file(ci_before), .head = file(ci_after ++ "more: 1\n") } };
    try std.testing.expectEqualStrings(".github/workflows/ci.yml changes more than the pins it names", (try notCut(a, ci_more, .{ .version = version }, cut_of)).?);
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
    try std.testing.expect(try notCut(a, &.{.{ .path = "build.zig.zon", .base = base, .head = try zon(a, "0.2.0", at_base) }}, .{ .version = version }, cut_of) == null);
    for ([_][2][]const u8{
        .{ at_cut, "it moves a's pin, and a release moves no tool's" },
        .{ " .a = .{ .path = \"../a\" } ", "it moves a's pin, and a release moves no tool's" },
        .{ "", "it changes which tools the manifest names" },
    }) |case| try std.testing.expectEqualStrings(case[1], (try notCut(a, &.{.{ .path = "build.zig.zon", .base = base, .head = try zon(a, "0.2.0", case[0]) }}, .{ .version = version }, cut_of)).?);
}

/// A head whose run a batch dispatches: the member it is of (for what is said), its
/// repository, the workflow, the ref and commit the run goes on, the tier, and what its run asks
/// of the runners.
pub const Head = struct {
    name: []const u8,
    repository: []const u8,
    workflow: []const u8,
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

/// How many looks a run is given to show itself: for a dispatched run to be listed, for one
/// going to list a job, and for GitHub to answer about either.
const looks_for_run = 40;

const Running = struct {
    id: u64,
    /// What it held at the last look (`heldBy`); null before any, or with none listed.
    holds: ?Demand = null,
    /// How many looks in a row a job of it was queued (`look`).
    queued_looks: u32 = 0,
    /// How many looks in a row it listed no job (`look`).
    unlisted_looks: u32 = 0,
    /// How many looks in a row GitHub refused, or did not answer.
    refused_looks: u32 = 0,
};

const State = union(enum) {
    pending,
    looking: struct { since: []const u8, looks: u32 = 0 },
    running: Running,
    done,
};

/// Warms the caches of each of `heads`' default branch: its ci run dispatched there, paced to
/// the account's runners `held` where they are named, and else to what the runs going are given
/// (`next`). The runs are not waited on: once the last is dispatched, the batch is done, and a
/// run GitHub refuses to dispatch is said, never a failure. preflight's ci tier saves its caches only on the default branch, where no
/// push runs it: these runs keep a landing after a train from compiling cold.
pub fn warm(io: Io, a: std.mem.Allocator, api: github.Api, heads: []const Head, held: ?runners.Runners, poll: Io.Duration) !void {
    const states = try a.alloc(State, heads.len);
    @memset(states, .pending);
    var accounts: std.ArrayList(Account) = .empty;
    var looks: u64 = 0;
    while (true) : (looks += 1) {
        // Dispatched while the runs going leave room (`turn`), each taking its plan until it shows.
        while (true) {
            const index = switch (try turn(a, states, heads, held, &accounts, looks)) {
                .dispatch => |index| index,
                .read => |account| {
                    try readAccount(io, a, api, account, held.?.macos, looks, states, heads); // safe: `turn` reads none without them
                    continue;
                },
                .wait => break,
            };
            const head = heads[index];
            const since = try dispatchedSince(io, a);
            var problem: github.Problem = .{};
            const inputs = try a.print("{{\"tier\":\"{s}\"}}", .{head.tier});
            github.dispatch(api, head.repository, head.workflow, head.ref, inputs, &problem) catch |err| {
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
/// read from its jobs, until they have all ended. A run GitHub says nothing of in
/// `looks_for_run` looks, refused among them, is let go, so the batch always ends.
fn step(io: Io, api: github.Api, head: Head, state: *State) !void {
    var problem: github.Problem = .{};
    switch (state.*) {
        .looking => |*looking| {
            const shown = github.newestRun(api, head.repository, head.ref, head.sha, looking.since, &problem) catch |err| refused: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try say.note(io, "{s}: {s}", .{ head.name, problem.what });
                break :refused null;
            };
            const found = shown orelse {
                looking.looks += 1;
                if (looking.looks == looks_for_run) {
                    try say.note(io, "{s}: GitHub shows no run of {s} on {s} at {s} after {d} looks", .{ head.name, head.workflow, head.ref, head.sha[0..12], looks_for_run });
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
                running.refused_looks += 1;
                if (running.refused_looks < looks_for_run) return say.note(io, "{s}: {s}; looking again", .{ head.name, problem.what });
                try say.note(io, "{s}: {s}; its ci run was read in none of {d} looks, and is left to end by itself", .{ head.name, problem.what, looks_for_run });
                state.* = .done;
                return;
            };
            running.refused_looks = 0;
            switch (look(running, job_list)) {
                .going => {},
                .ended => state.* = .done,
                .unlisted => {
                    try say.note(io, "{s}: GitHub lists no job of its ci run after {d} looks", .{ head.name, looks_for_run });
                    state.* = .done;
                },
            }
        },
        .pending, .done => {},
    }
}

test "a run GitHub answers nothing of is let go after as many looks as a dispatched run is looked for" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    var client: download.Client = try .init(a, io, &environ);
    defer client.deinit();
    // An API at no URL: every look is refused, and none leaves the machine.
    const api: github.Api = .{ .client = &client, .a = a, .base = "", .token = "t" };
    const head: Head = .{ .name = "a", .repository = "o/a", .workflow = "ci.yml", .ref = "main", .sha = "0000000000000000000000000000000000000000", .tier = "ci", .demand = .{ .jobs = 1 } };
    for ([_]State{ .{ .looking = .{ .since = "" } }, .{ .running = .{ .id = 1 } } }) |started| {
        var state = started;
        for (1..looks_for_run) |_| {
            try step(io, api, head, &state);
            try std.testing.expectEqual(std.meta.activeTag(started), std.meta.activeTag(state));
        }
        try step(io, api, head, &state);
        try std.testing.expectEqual(.done, std.meta.activeTag(state));
    }
}

test "heads are dispatched within the batch's share of the account, queued until they fit" {
    const linux: Demand = .{ .jobs = 6, .macos = 1 };
    const sha = "0000000000000000000000000000000000000000";
    const one: Head = .{ .name = "a", .repository = "o/a", .workflow = "ci.yml", .ref = "main", .sha = sha, .tier = "ci", .demand = linux };
    const heads = [_]Head{ one, one, .{ .name = "b", .repository = "o/b", .workflow = "ci.yml", .ref = "main", .sha = sha, .tier = "ci", .demand = linux } };
    var states = [_]State{ .pending, .pending, .pending };
    // Two fit beside each other (12 of 14 jobs); a third waits.
    try std.testing.expectEqual(0, next(&states, &heads, shared, &.{}).?);
    states[0] = .{ .looking = .{ .since = "" } };
    try std.testing.expectEqual(1, next(&states, &heads, shared, &.{}).?);
    states[1] = .{ .looking = .{ .since = "" } };
    try std.testing.expectEqual(null, next(&states, &heads, shared, &.{}));
    // One ends: the third goes.
    states[0] = .done;
    try std.testing.expectEqual(2, next(&states, &heads, shared, &.{}).?);
    // macOS is held to its own share: two runs of two macOS jobs each never go at once.
    const mac: Demand = .{ .jobs = 2, .macos = 2 };
    const pair = [_]Head{ .{ .name = "m", .repository = "o/m", .workflow = "ci.yml", .ref = "main", .sha = sha, .tier = "ci", .demand = mac }, .{ .name = "n", .repository = "o/n", .workflow = "ci.yml", .ref = "main", .sha = sha, .tier = "ci", .demand = mac } };
    var pair_states = [_]State{ .{ .looking = .{ .since = "" } }, .pending };
    try std.testing.expectEqual(null, next(&pair_states, &pair, shared, &.{}));
}
