//! A release's proof: the full run of the head its tag names, on GitHub. The tier is the one
//! the package's ci.yml offers its dispatch for the full matrix, `release` as preflight
//! generates it; it runs on a candidate ref (`release/vX.Y.Z`) at that exact commit, so a push
//! to the default branch meanwhile cannot move what it proves. Each run found is recorded on
//! this machine under its commit, so a batch stopped while it waits takes the same run up again
//! rather than dispatching another.
//!
//! A batch's runs are paced to the account's runners. GitHub Free runs 20 jobs at once, 5 of
//! them on macOS, and a job left queued past its runner's wait is cancelled unrun (almanac
//! 44324896023): a run is dispatched only while the jobs its plan holds fit beside the jobs
//! the runs already going still hold, its plan read from the matrices ci.yml carries. What a
//! run going holds is read from GitHub at each look, its jobs queued or in progress, so the
//! next run starts as the last ones' tails leave room; a run dispatched and not yet shown, or
//! between its phases with no job listed, holds its plan. A run whose plan alone is past the
//! budget starts when the batch holds no runner. Of the account's runners the batch takes 14
//! jobs, 3 of them on macOS (`releases`): the rest are kept for the account's landings, whose ci
//! runs never wait behind a release's.
//!
//! The account's runners are shared with every other run of the account. Its 5 macOS runners
//! are the ones that run out: a landing's ci, a nightly and a hand dispatch each hold some, and
//! a macOS job left waiting past its runner's wait is cancelled unrun, so its run is red (22
//! runs of the family in three days). A run with macOS jobs is dispatched only while they fit
//! beside every macOS job the account's runs hold, the batch's and every other's, read from the
//! runs going in each of the owner's repositories (`Account`). That reading costs two requests
//! a repository with runs, so it is made only for a macOS run about to go, and at most once in
//! `account_looks` looks (five minutes at the 30 seconds between looks). GitHub's own pace the
//! batch still does not see: a run going that has a job queued at two looks in a row waits for
//! a runner the account does not have, whoever holds them, and nothing more is dispatched until
//! its jobs start.
const std = @import("std");
const aegis = @import("aegis");
const airlock = @import("airlock");
const Io = std.Io;
const github = @import("github.zig");
const intake = @import("intake.zig");
const say = @import("say.zig");

/// The workflow file a full run is dispatched in, as preflight generates it.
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

/// How long a reading of the account's other runs stands before it is made again.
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

test "a run going with a job queued past one look holds back the batch's dispatches, whoever fills the account" {
    const head: Head = .{ .name = "a", .repository = "o/a", .ref = "release/v0.1.1", .sha = "0000000000000000000000000000000000000000", .tier = "release", .demand = .{ .jobs = 3, .macos = 1 } };
    const heads = [_]Head{ head, head };
    var running: Running = .{ .id = 1, .attempt = 1 };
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
    const states = [_]State{ .{ .running = .{ .id = 7, .attempt = 1 } }, .{ .looking = .{ .since = "" } } };
    try std.testing.expect(batchRun(&states, &heads, "o/a", .{ .id = 7, .head_sha = "1111111111111111111111111111111111111111" }));
    try std.testing.expect(batchRun(&states, &heads, "o/b", .{ .id = 8, .head_sha = sha }));
    try std.testing.expect(!batchRun(&states, &heads, "o/a", .{ .id = 9, .head_sha = sha }));
    try std.testing.expect(!batchRun(&states, &heads, "o/c", .{ .id = 8, .head_sha = sha }));
    try std.testing.expectEqualStrings("o", ownerOf("o/a"));
}

/// The tier ci.yml's dispatch offers for the full matrix, `release` as preflight generates it.
/// Null where its dispatch does not offer it: the package runs no full tier on GitHub. Read from
/// the generated workflow, never assumed.
pub fn tierOf(ci: []const u8) ?[]const u8 {
    return if (offers(ci, "release")) "release" else null;
}

/// Whether ci.yml's dispatch offers `tier` among its tiers (`options: [...]`).
pub fn offers(ci: []const u8, tier: []const u8) bool {
    const key = "options: [";
    const at = std.mem.find(u8, ci, key) orelse return false;
    const end = std.mem.findScalarPos(u8, ci, at, ']') orelse return false;
    var names = std.mem.tokenizeAny(u8, ci[at + key.len .. end], ", ");
    while (names.next()) |name| if (std.mem.eql(u8, name, tier)) return true;
    return false;
}

test "the full tier is release where ci.yml's dispatch offers it, and none where it does not" {
    try std.testing.expectEqualStrings("release", tierOf("        options: [ci, release, nightly, fuzz]\n").?);
    try std.testing.expect(tierOf("        options: [ci, full, fuzz]\n") == null);
    try std.testing.expect(tierOf("        options: [ci, fuzz]\n") == null);
    try std.testing.expect(tierOf("on: push\n") == null);
    try std.testing.expect(offers("        options: [ci, release]\n", "ci"));
    try std.testing.expect(!offers("        options: [release, fuzz]\n", "ci"));
}

/// What a run of `tier` asks of the runners at its most, from the matrices ci.yml hands
/// preflight's workflow: the gate's jobs run beside the compile jobs, and then beside the jobs
/// that run what those compiled, with one more job beside each (the toolchain's, then Zig
/// master's). A matrix ci.yml does not carry holds no job.
pub fn demandOf(a: std.mem.Allocator, ci: []const u8, tier: []const u8) error{ OutOfMemory, Unreadable }!Demand {
    const gate = try matrix(a, ci, try a.print("{s}-matrix", .{tier}));
    const compile = try matrix(a, ci, try a.print("{s}-compile-matrix", .{tier}));
    const run = try matrix(a, ci, try a.print("{s}-run-matrix", .{tier}));
    return .{ .jobs = gate.jobs + @max(compile.jobs, run.jobs) + 1, .macos = gate.macos + @max(compile.macos, run.macos) };
}

/// One matrix of ci.yml, its key's line followed by its JSON (`key: >-`, then the object), as
/// preflight writes them; nothing where there is none.
fn matrix(a: std.mem.Allocator, ci: []const u8, key: []const u8) error{ OutOfMemory, Unreadable }!Demand {
    var lines = std.mem.splitScalar(u8, ci, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r");
        if (!std.mem.startsWith(u8, trimmed, key) or !std.mem.eql(u8, trimmed[key.len..], ": >-")) continue;
        const json = std.mem.trim(u8, lines.next() orelse return error.Unreadable, " \r");
        const Job = struct { os: []const u8 = "" };
        const Listing = struct { include: []const Job = &.{} };
        const listed = std.json.parseFromSliceLeaky(Listing, a, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unreadable,
        };
        var demand: Demand = .{ .jobs = @intCast(listed.include.len) };
        for (listed.include) |job| if (std.mem.startsWith(u8, job.os, "macos")) {
            demand.macos += 1;
        };
        return demand;
    }
    return .{};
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
    const demand = try demandOf(arena.allocator(), ci, "release");
    try std.testing.expectEqual(4 + 3 + 1, demand.jobs);
    try std.testing.expectEqual(2 + 1, demand.macos);
    // No matrix of the tier: the one job beside them.
    try std.testing.expectEqual(1, (try demandOf(arena.allocator(), ci, "nightly")).jobs);
    try std.testing.expectError(error.Unreadable, demandOf(arena.allocator(), "      nightly-matrix: >-\n        {\"include\":[\n", "nightly"));
    try std.testing.expectEqual(20, (Demand{ .jobs = 37, .macos = 1 }).within(account).jobs);
}

/// A head to prove: the member it is of (for what is said), its repository, the candidate ref
/// at its commit, the tier, what its run asks of the runners, and the heads before it in the
/// batch it depends on, directly or through other members (their indices among the heads).
pub const Head = struct {
    name: []const u8,
    repository: []const u8,
    ref: []const u8,
    sha: []const u8,
    tier: []const u8,
    demand: Demand,
    needs: []const usize = &.{},
};

/// How a head's proof ended: green, with its run's page; red, with what failed; or never run,
/// as it depends on a head whose run is red (that head's index): it could not be tagged.
pub const Outcome = union(enum) { green: []const u8, red: []const u8, waits: usize };

/// Told of a head's outcome as it ends: the head's index in the heads proved, and its outcome.
pub const Ended = struct {
    context: *anyopaque,
    call: *const fn (context: *anyopaque, index: usize, outcome: Outcome) anyerror!void,
};

/// Where this machine records the run found for a head: `<data>/proofs/<owner>/<repo>/<sha>`.
fn recordPath(a: std.mem.Allocator, data: []const u8, repository: []const u8, sha: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ data, "proofs", repository, sha });
}

fn recorded(io: Io, a: std.mem.Allocator, path: []const u8) !?u64 {
    const text = if (intake.readFile(io, Io.Dir.cwd(), path, a, .fromRaw(64))) |taken| taken.readForParse() else |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return std.fmt.parseInt(u64, std.mem.trim(u8, text, " \r\n"), 10) catch null;
}

fn record(io: Io, a: std.mem.Allocator, path: []const u8, id: u64) !void {
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    _ = try airlock.writeFile(io, Io.Dir.cwd(), path, try a.print("{d}\n", .{id}), .{});
}

/// A minute before now in GitHub's form, `YYYY-MM-DDTHH:MM:SSZ`: the earliest a run of a
/// dispatch made now was made, a clock's skew allowed.
fn dispatchedSince(io: Io, a: std.mem.Allocator) ![]const u8 {
    const now = try aegis.units.Instant(.real, .second, i64).fromTimestamp(Io.Clock.real.now(io), .down);
    const seconds: u64 = @intCast(@max(60, now.raw()) - 60); // safe: at least sixty before the subtraction
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    return a.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{ day.year, month_day.month.numeric(), month_day.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute() });
}

/// How many times a run's jobs GitHub gave no runner are run again before the proof is refused.
const unacquired_reruns = 3;

/// How many looks in a row GitHub may leave unanswered (a 5xx, a dropped connection) before a
/// proof gives up: a run waited on for an hour meets one, and it says nothing of the run.
const unanswered_looks = 5;

/// How many looks for a dispatched run before GitHub is taken to show none.
const looks_for_run = 40;

/// The jobs that neither passed nor were skipped, named and joined.
fn notPassed(a: std.mem.Allocator, job_list: []const github.Job) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (job_list) |job| if (job.conclusion != null and !job.passed()) try names.append(a, job.name);
    return std.mem.join(a, ", ", names.items);
}

const Running = struct {
    id: u64,
    /// The attempt looked for: a re-run's shows a moment after it is asked for.
    attempt: u32,
    reruns: u32 = 0,
    misses: u32 = 0,
    said: std.StringHashMapUnmanaged(void) = .empty,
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

/// What a batch's runs are for.
const Purpose = enum {
    /// A release's proof: the full run of the head its tag names, recorded under its commit and
    /// waited on to its end (`prove`).
    proof,
    /// The default branch's caches warmed after a train (`warm`): a ci run, never recorded, and
    /// the batch done once its last run is dispatched.
    warm,

    /// What its runs are called where bay names one.
    fn noun(purpose: Purpose) []const u8 {
        return switch (purpose) {
            .proof => "full run",
            .warm => "ci run",
        };
    }
};

/// Warms the caches of each of `heads`' default branch: its ci run dispatched there, paced to
/// `budget` as a batch's proofs are, so the runs going leave room for each before it goes. The
/// runs are neither recorded nor waited on: once the last is dispatched, the batch is done, and
/// a run that ends red, or one GitHub refuses to dispatch, is said, never a failure. preflight's
/// ci tier saves its caches only on the default branch, where no push runs it: these runs keep
/// a landing after a train from compiling cold.
pub fn warm(io: Io, a: std.mem.Allocator, api: github.Api, heads: []const Head, budget: Budget, poll: Io.Duration) !void {
    var source: Listed = .{ .heads = heads, .ended = null };
    _ = try drive(io, a, api, "", &source, budget, poll, .warm);
}

/// Proves each of `heads`: its recorded run waited on, or its full run dispatched on its
/// candidate ref as the budget allows and waited on, each job said as it ends. A head not yet
/// dispatched that depends on a head whose run is red is never dispatched (it `waits` on that
/// one): it could not be tagged. Every other head is dispatched still, as its release stands
/// alone, and the runs going are waited on to their end.
/// `data` is bay's data directory, where runs are recorded. `ended`, where given, is told each
/// head's outcome as it ends, while the other runs go on.
pub fn prove(io: Io, a: std.mem.Allocator, api: github.Api, data: []const u8, heads: []const Head, budget: Budget, poll: Io.Duration, ended: ?Ended) ![]Outcome {
    var source: Listed = .{ .heads = heads, .ended = ended };
    return drive(io, a, api, data, &source, budget, poll, .proof);
}

/// Heads given at once, each one's end told to `ended`.
const Listed = struct {
    heads: []const Head,
    ended: ?Ended,
    given: bool = false,

    fn more(listed: *Listed) !Arrived {
        defer listed.given = true;
        return .{ .heads = if (listed.given) &.{} else listed.heads, .closed = true };
    }

    fn tell(listed: *Listed, index: usize, outcome: Outcome) !void {
        if (listed.ended) |tell_it| try tell_it.call(tell_it.context, index, outcome);
    }
};

/// The heads that arrived since the last look, and whether more may come.
const Arrived = struct { heads: []const Head, closed: bool };

/// Heads that arrive while their proofs go on, as a train lands them one by one: each
/// dispatched as soon as the budget allows, beside the runs going. Its owner adds each head
/// (`add`) and closes it after the last (`close`); the prover (`proveFed`) gives back each
/// head's outcome as an event, by the head's index in the order added, which its owner takes
/// (`take`). What they share is under one guard.
pub const Feed = struct {
    shared: aegis.BlockingGuarded(Shared) = .init(.{}),
    changed: aegis.Condition = .init(),

    pub const Shared = struct {
        heads: std.ArrayList(Head) = .empty,
        closed: bool = false,
        events: std.ArrayList(Event) = .empty,
        /// The prover has ended: every head added has its event, or it failed (`failure`).
        finished: bool = false,
        failure: ?anyerror = null,
        /// How many heads the prover has taken.
        taken: usize = 0,
    };
    pub const Event = struct { index: usize, outcome: Outcome };

    /// Adds `head`, to be dispatched as soon as the budget allows.
    pub fn add(feed: *Feed, io: Io, head: Head) !void {
        var guard = feed.shared.acquireUncancelable(io);
        defer guard.deinit(io);
        try guard.value().heads.append(std.heap.smp_allocator, head);
        feed.changed.broadcast(io);
    }

    /// No head comes after those added: the prover ends once their runs have.
    pub fn close(feed: *Feed, io: Io) void {
        var guard = feed.shared.acquireUncancelable(io);
        defer guard.deinit(io);
        guard.value().closed = true;
        feed.changed.broadcast(io);
    }

    /// The events since the last take, copied into `a`; with `wait`, once there is one or the
    /// prover has ended. `finished` once it has ended and every event is taken.
    pub fn take(feed: *Feed, io: Io, a: std.mem.Allocator, wait: bool) !struct { events: []const Event, finished: bool, failure: ?anyerror } {
        var guard = feed.shared.acquireUncancelable(io);
        defer guard.deinit(io);
        const shared = guard.value();
        if (wait) while (shared.events.items.len == 0 and !shared.finished) guard.waitUncancelable(&feed.changed, io, .none) catch |err| switch (err) {
            error.Timeout => unreachable, // unreachable: the wait has no deadline
            error.WaiterLimit => |e| return e,
        };
        const events = try a.dupe(Event, shared.events.items);
        shared.events.clearRetainingCapacity();
        return .{ .events = events, .finished = shared.finished, .failure = shared.failure };
    }

    /// The heads added since the last look, copied into `a` under the guard: an `add` after it
    /// may move the list.
    fn more(feed: *Feed, io: Io, a: std.mem.Allocator) !Arrived {
        var guard = feed.shared.acquireUncancelable(io);
        defer guard.deinit(io);
        const shared = guard.value();
        const heads = try a.dupe(Head, shared.heads.items[shared.taken..]);
        shared.taken = shared.heads.items.len;
        return .{ .heads = heads, .closed = shared.closed };
    }

    fn tell(feed: *Feed, io: Io, index: usize, outcome: Outcome) !void {
        var guard = feed.shared.acquireUncancelable(io);
        defer guard.deinit(io);
        try guard.value().events.append(std.heap.smp_allocator, .{ .index = index, .outcome = outcome });
        feed.changed.broadcast(io);
    }

    fn finish(feed: *Feed, io: Io, failure: ?anyerror) void {
        var guard = feed.shared.acquireUncancelable(io);
        defer guard.deinit(io);
        guard.value().finished = true;
        guard.value().failure = failure;
        feed.changed.broadcast(io);
    }
};

/// Proves the heads `feed` is given as they arrive (`drive`), in an arena of its own (it runs
/// beside its owner, which allocates in its own), until the feed is closed and every run ended.
pub fn proveFed(io: Io, api: github.Api, data: []const u8, feed: *Feed, budget: Budget, poll: Io.Duration) void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    // The outcomes' text lives in it: its owner reads the events once the prover has finished.
    var source: Fed = .{ .feed = feed, .io = io, .a = arena.allocator() };
    _ = drive(io, arena.allocator(), api, data, &source, budget, poll, .proof) catch |err| return feed.finish(io, err);
    feed.finish(io, null);
}

const Fed = struct {
    feed: *Feed,
    io: Io,
    a: std.mem.Allocator,

    fn more(fed: *Fed) !Arrived {
        return fed.feed.more(fed.io, fed.a);
    }

    fn tell(fed: *Fed, index: usize, outcome: Outcome) !void {
        try fed.feed.tell(fed.io, index, outcome);
    }
};

/// Proves the heads `source` gives (`source.more()`, the heads arrived and whether more may
/// come), as `prove` says, each one's end told to `source.tell` as it ends.
fn drive(io: Io, a: std.mem.Allocator, api: github.Api, data: []const u8, source: anytype, budget: Budget, poll: Io.Duration, purpose: Purpose) ![]Outcome {
    var heads: std.ArrayList(Head) = .empty;
    var states: std.ArrayList(State) = .empty;
    var outcomes: std.ArrayList(Outcome) = .empty;
    var accounts: std.ArrayList(Account) = .empty;
    var looks: u64 = 0;
    while (true) : (looks += 1) {
        const arrived = try source.more();
        for (arrived.heads) |head| {
            try heads.append(a, head);
            // Read only once its state is done, which sets it.
            try outcomes.append(a, .{ .green = "" });
            // A proof's run is recorded under its commit; a warm-up's never is.
            const kept = if (purpose == .proof) try recorded(io, a, try recordPath(a, data, head.repository, head.sha)) else null;
            try states.append(a, if (kept) |id| running: {
                try say.note(io, "{s}: its full run at {s} is run {d}, dispatched before: waiting on it", .{ head.name, head.sha[0..12], id });
                break :running .{ .running = .{ .id = id, .attempt = 0 } };
            } else .pending);
        }
        // A head waiting for its dispatch that depends on a red run never goes: it could not be tagged.
        for (states.items, outcomes.items, heads.items, 0..) |*state, *outcome, head, index| {
            if (state.* != .pending) continue;
            const red = redNeed(head, states.items, outcomes.items) orelse continue;
            outcome.* = .{ .waits = red };
            try say.note(io, "{s}: not dispatched, as it waits on {s}'s red run", .{ head.name, heads.items[red].name });
            state.* = .done;
            try source.tell(index, outcome.*);
        }
        // The owner's other runs read where the head that would go next by the batch's own room
        // has macOS jobs and the last reading has stood its time.
        if (next(states.items, heads.items, budget, &.{})) |ready| if (heads.items[ready].demand.macos != 0) {
            const held = try accountOf(a, &accounts, ownerOf(heads.items[ready].repository));
            if (stale(held.*, looks)) try readAccount(io, a, api, held, looks, states.items, heads.items);
        };
        // Dispatched while the runs going leave room (`next`), each taking its plan until it shows.
        while (next(states.items, heads.items, budget, accounts.items)) |index| {
            const head = heads.items[index];
            const state = &states.items[index];
            const outcome = &outcomes.items[index];
            const since = try dispatchedSince(io, a);
            var problem: github.Problem = .{};
            const inputs = try a.print("{{\"tier\":\"{s}\"}}", .{head.tier});
            github.dispatch(api, head.repository, workflow, head.ref, inputs, &problem) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                outcome.* = .{ .red = try a.print("its {s} could not be dispatched: {s}", .{ purpose.noun(), problem.what }) };
                try say.note(io, "{s}: {s}", .{ head.name, outcome.red });
                state.* = .done;
                try source.tell(index, outcome.*);
                continue;
            };
            try say.note(io, "{s}: its {s} ({s} tier, {d} jobs, {d} on macOS) dispatched at {s}", .{ head.name, purpose.noun(), head.tier, head.demand.jobs, head.demand.macos, head.sha[0..12] });
            state.* = .{ .looking = .{ .since = since } };
        }
        var open = !arrived.closed;
        for (states.items, outcomes.items, heads.items, 0..) |*state, *outcome, head, index| {
            const was_done = state.* == .done;
            try step(io, a, api, data, head, state, outcome, purpose);
            // A proof's batch goes on until every run has ended; a warm-up's until the last is dispatched.
            if (switch (purpose) {
                .proof => state.* != .done,
                .warm => state.* == .pending,
            }) open = true;
            if (!was_done and state.* == .done) try source.tell(index, outcome.*);
        }
        if (!open) break;
        try io.sleep(poll, .awake);
    }
    return outcomes.items;
}

/// The head whose red run `head` waits on, if any: one it needs that ended red, or the one a
/// head it needs waits on.
fn redNeed(head: Head, states: []const State, outcomes: []const Outcome) ?usize {
    for (head.needs) |need| {
        if (states[need] != .done) continue;
        switch (outcomes[need]) {
            .red => return need,
            .waits => |red| return red,
            .green => {},
        }
    }
    return null;
}

/// One look at a head that is looking for its run or running it: the run found and recorded,
/// its jobs said as they end, and its end taken (green, red, or its jobs with no runner run
/// again, a bounded number of times).
fn step(io: Io, a: std.mem.Allocator, api: github.Api, data: []const u8, head: Head, state: *State, outcome: *Outcome, purpose: Purpose) !void {
    var problem: github.Problem = .{};
    if (state.* == .looking) {
        const looking = &state.looking;
        const shown = github.newestRun(api, head.repository, head.ref, head.sha, looking.since, &problem) catch |err| unanswered: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try say.note(io, "{s}: {s}; looking again", .{ head.name, problem.what });
            break :unanswered null;
        };
        const found = shown orelse {
            looking.looks += 1;
            if (looking.looks == looks_for_run) {
                outcome.* = .{ .red = try a.print("GitHub shows no run of {s} on {s} at {s} after {d} looks", .{ workflow, head.ref, head.sha[0..12], looks_for_run }) };
                try say.note(io, "{s}: {s}", .{ head.name, outcome.red });
                state.* = .done;
            }
            return;
        };
        if (purpose == .proof) try record(io, a, try recordPath(a, data, head.repository, head.sha), found.id);
        try say.note(io, "{s}: its {s} is {s}", .{ head.name, purpose.noun(), found.html_url });
        state.* = .{ .running = .{ .id = found.id, .attempt = found.run_attempt } };
    }
    if (state.* != .running) return;
    const running = &state.running;
    const now = github.run(api, head.repository, running.id, &problem) catch |err| return missed(io, a, head, state, outcome, err, problem);
    const job_list = github.jobs(api, head.repository, running.id, &problem) catch |err| return missed(io, a, head, state, outcome, err, problem);
    running.misses = 0;
    look(running, job_list);
    if (now.run_attempt < running.attempt) return;
    for (job_list) |job| if (job.conclusion) |conclusion| if (!running.said.contains(job.name)) {
        try running.said.put(a, job.name, {});
        try say.note(io, "{s}: {s}: {s}", .{ head.name, job.name, conclusion });
    };
    const stands = github.verdict(now, job_list);
    switch (stands) {
        .waiting => return,
        .green => {
            outcome.* = .{ .green = now.html_url };
            try say.note(io, "{s}: its {s} is green, {s}", .{ head.name, purpose.noun(), now.html_url });
            state.* = .done;
            return;
        },
        .unacquired => if (running.reruns < unacquired_reruns) {
            running.reruns += 1;
            const names = try notPassed(a, job_list);
            for (job_list) |job| if (!job.passed()) {
                _ = running.said.remove(job.name);
            };
            try say.note(io, "{s}: GitHub gave {s} no runner; re-running its jobs, {d} of {d}", .{ head.name, names, running.reruns, unacquired_reruns });
            github.rerunFailed(api, head.repository, running.id, &problem) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                outcome.* = .{ .red = try a.print("its jobs with no runner could not be run again: {s} ({s})", .{ problem.what, now.html_url }) };
                try say.note(io, "{s}: {s}", .{ head.name, outcome.red });
                state.* = .done;
                return;
            };
            running.attempt = now.run_attempt + 1;
            return;
        },
        .red => {},
    }
    const red = try notPassed(a, job_list);
    outcome.* = .{ .red = if (stands == .unacquired)
        try a.print("GitHub gave {s} no runner, re-run {d} times ({s}): they never ran, so the {s} neither passed nor failed", .{ red, unacquired_reruns, now.html_url, purpose.noun() })
    else
        try a.print("its {s} is {s} ({s}): {s}", .{ purpose.noun(), now.conclusion orelse "unfinished", if (red.len == 0) "no job named" else red, now.html_url }) };
    try say.note(io, "{s}: {s}", .{ head.name, outcome.red });
    state.* = .done;
}

/// A look GitHub left unanswered: taken again, a few in a row at most, then the proof refused.
fn missed(io: Io, a: std.mem.Allocator, head: Head, state: *State, outcome: *Outcome, err: github.Error, problem: github.Problem) !void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const running = &state.running;
    if (running.misses == unanswered_looks) {
        outcome.* = .{ .red = try a.print("GitHub did not answer {d} looks in a row at run {d}: {s}", .{ unanswered_looks, running.id, problem.what }) };
        try say.note(io, "{s}: {s}", .{ head.name, outcome.red });
        state.* = .done;
        return;
    }
    running.misses += 1;
    try say.note(io, "{s}: {s}; looking again, {d} of {d}", .{ head.name, problem.what, running.misses, unanswered_looks });
}

test "heads that arrive while runs go are dispatched within the release budget, queued until they fit" {
    const linux: Demand = .{ .jobs = 6, .macos = 1 };
    const sha = "0000000000000000000000000000000000000000";
    var heads: std.ArrayList(Head) = .empty;
    defer heads.deinit(std.testing.allocator);
    var states: std.ArrayList(State) = .empty;
    defer states.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;
    for (0..2) |_| {
        try heads.append(gpa, .{ .name = "a", .repository = "o/a", .ref = "release/v0.1.1", .sha = sha, .tier = "release", .demand = linux });
        try states.append(gpa, .pending);
    }
    // Two fit beside each other (12 of 14 jobs); a third arriving waits.
    try std.testing.expectEqual(0, next(states.items, heads.items, releases, &.{}).?);
    states.items[0] = .{ .looking = .{ .since = "" } };
    try std.testing.expectEqual(1, next(states.items, heads.items, releases, &.{}).?);
    states.items[1] = .{ .looking = .{ .since = "" } };
    try heads.append(gpa, .{ .name = "b", .repository = "o/b", .ref = "release/v0.2.0", .sha = sha, .tier = "release", .demand = linux });
    try states.append(gpa, .pending);
    try std.testing.expectEqual(null, next(states.items, heads.items, releases, &.{}));
    // One ends: the head that arrived goes.
    states.items[0] = .done;
    try std.testing.expectEqual(2, next(states.items, heads.items, releases, &.{}).?);
    // macOS is held to its own share: two runs of two macOS jobs each never go at once.
    const mac: Demand = .{ .jobs = 2, .macos = 2 };
    const pair = [_]Head{ .{ .name = "m", .repository = "o/m", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = mac }, .{ .name = "n", .repository = "o/n", .ref = "release/v1.0.0", .sha = sha, .tier = "release", .demand = mac } };
    var pair_states = [_]State{ .{ .looking = .{ .since = "" } }, .pending };
    try std.testing.expectEqual(null, next(&pair_states, &pair, releases, &.{}));
    try std.testing.expect(releases.jobs <= 14 and releases.macos <= 3);
}

test "a head waits on a red run it depends on, directly or through a head that waits on it, and on no other" {
    const sha = "0000000000000000000000000000000000000000";
    const plain: Head = .{ .name = "core", .repository = "o/core", .ref = "release/v0.1.1", .sha = sha, .tier = "release", .demand = .{ .jobs = 1 } };
    var on_core = plain;
    on_core.needs = &.{0};
    var on_waiting = plain;
    on_waiting.needs = &.{1};
    var on_green = plain;
    on_green.needs = &.{2};
    // core red, a head pinning it waiting on it, a green head: one pinning core waits on it,
    // one pinning the head that waits waits on core too, one pinning only the green head goes.
    const states = [_]State{ .done, .done, .done, .pending };
    const outcomes = [_]Outcome{ .{ .red = "linux" }, .{ .waits = 0 }, .{ .green = "page" }, .{ .green = "" } };
    try std.testing.expectEqual(0, redNeed(on_core, &states, &outcomes).?);
    try std.testing.expectEqual(0, redNeed(on_waiting, &states, &outcomes).?);
    try std.testing.expectEqual(null, redNeed(on_green, &states, &outcomes));
    try std.testing.expectEqual(null, redNeed(plain, &states, &outcomes));
    // A head it needs still going: dispatched beside it, as it may yet be green.
    const going = [_]State{ .{ .looking = .{ .since = "" } }, .done, .done, .pending };
    try std.testing.expectEqual(null, redNeed(on_core, &going, &outcomes));
}

test "a feed hands each head added to its prover once, in order, and each outcome back to its owner" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var feed: Feed = .{};
    const sha = "0000000000000000000000000000000000000000";
    const head: Head = .{ .name = "a", .repository = "o/a", .ref = "release/v0.1.1", .sha = sha, .tier = "release", .demand = .{ .jobs = 1, .macos = 0 } };
    try feed.add(io, head);
    try feed.add(io, head);
    var fed: Fed = .{ .feed = &feed, .io = io, .a = a };
    const first = try fed.more();
    try std.testing.expectEqual(2, first.heads.len);
    try std.testing.expect(!first.closed);
    try feed.add(io, head);
    feed.close(io);
    const second = try fed.more();
    try std.testing.expectEqual(1, second.heads.len);
    try std.testing.expect(second.closed);
    try fed.tell(2, .{ .waits = 0 });
    try fed.tell(0, .{ .green = "page" });
    const got = try feed.take(io, a, false);
    try std.testing.expectEqual(2, got.events.len);
    try std.testing.expectEqual(2, got.events[0].index);
    try std.testing.expect(!got.finished);
    feed.finish(io, null);
    const last = try feed.take(io, a, true);
    try std.testing.expectEqual(0, last.events.len);
    try std.testing.expect(last.finished);
    // What the feed's lists hold lives in the allocator they share with the prover's thread.
    var guard = feed.shared.acquireUncancelable(io);
    defer guard.deinit(io);
    guard.value().heads.deinit(std.heap.smp_allocator);
    guard.value().events.deinit(std.heap.smp_allocator);
}
