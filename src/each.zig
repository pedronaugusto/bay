//! `bay --workspace [--jobs <n>] <command> [arguments]`: the command in every
//! member of the workspace, or in those chosen (`--package`, `--exclude`), each after the members it ships with (its normal
//! dependencies) and the members it is developed with (its `.dev_dependencies`,
//! a linter released in the same train), and members with nothing
//! between them at once, as `go test ./...` runs packages. A member that fails skips the members that depend on
//! it, and the rest go on. Each member's output is printed whole when it ends.
const std = @import("std");
const Io = std.Io;
const manifest = @import("manifest.zig");
const workspace = @import("workspace.zig");
const say = @import("say.zig");
const aegis = @import("aegis");
const intake = @import("intake.zig");

/// A count of jobs, as `--jobs` and `BAY_JOBS` take it.
pub const Jobs = aegis.int.Ranged(u16, 1, 4096);

/// What `--jobs` is where it is not given.
pub const jobs_variable = "BAY_JOBS";

/// The jobs a workspace's command, or its train, has at once: `given` by `--jobs`, else by
/// `BAY_JOBS`, else one per CPU. A `BAY_JOBS` that is no such count is refused by name: taken for
/// none, a machine told to run two at once would run one per CPU.
pub fn jobsAtOnce(io: Io, environ: *const std.process.Environ.Map, given: ?Jobs) say.Failure!usize {
    if (given) |jobs| return jobs.raw();
    const text = environ.get(jobs_variable) orelse return std.Thread.getCpuCount() catch 1;
    const jobs = counted(text) orelse try say.fail(io, jobs_variable ++ " is \"{s}\", which is no count from {d} to {d}: it is how many jobs bay --workspace has at once where --jobs is not given", .{ text, Jobs.minimum, Jobs.maximum });
    return jobs.raw();
}

fn counted(text: []const u8) ?Jobs {
    return Jobs.init(std.fmt.parseInt(u16, text, 10) catch return null) catch null;
}

test "the jobs of a workspace's command are --jobs's, else BAY_JOBS's, else one per CPU, and a BAY_JOBS that is no count is refused" {
    const io = std.testing.io;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    // The cores another program was given are not bay's to read.
    try environ.put("HEAVY_CORES", "4096");
    try std.testing.expectEqual(std.Thread.getCpuCount() catch 1, try jobsAtOnce(io, &environ, null));
    try environ.put(jobs_variable, "3");
    try std.testing.expectEqual(3, try jobsAtOnce(io, &environ, null));
    try std.testing.expectEqual(5, try jobsAtOnce(io, &environ, .literal(5)));
    for ([_][]const u8{ "", "0", "4097", "-1", "all" }) |none| {
        try environ.put(jobs_variable, none);
        try std.testing.expectError(error.Reported, jobsAtOnce(io, &environ, null));
        try std.testing.expectEqual(5, try jobsAtOnce(io, &environ, .literal(5)));
    }
}

const Member = struct {
    directory: []const u8,
    name: []const u8,
    /// Indices of the members it depends on.
    needs: []const usize,
    /// What runs in it, whole, and with what environment: its own task's (`tasks`); null for
    /// the run's command in the run's environment.
    argv: ?[]const []const u8 = null,
    environ: ?*const std.process.Environ.Map = null,
};

/// How a member's run ended: published once, by its own task.
pub const Ended = struct {
    outcome: enum { ok, failed, skipped },
    /// The member that failed, for one skipped.
    because: ?usize = null,
};

/// What the members' tasks share: each member's end once it has one, and how many more
/// runs may start now (`--jobs`).
const Board = struct {
    ended: []?Ended,
    free: usize,
};

const Run = struct {
    io: Io,
    environ: *const std.process.Environ.Map,
    /// The bay to run in each member: this one.
    bay: []const u8,
    command: []const []const u8,
    members: []Member,
    board: aegis.BlockingGuarded(Board),
    /// Told when a member's end is published or a run gives its place back.
    changed: aegis.Condition = .init(),
    /// The terminal, which members write to whole, one at a time.
    terminal: aegis.BlockingGuarded(Terminal) = .init(.{}),
    /// Told when a member has written, under the terminal's guard.
    wrote: aegis.Condition = .init(),
    /// Whether members write in their order, each once every member before it has: a
    /// member needs only members before it, so none waits on one after it.
    in_order: bool = false,
};

/// What the members share through the terminal's guard.
const Terminal = struct {
    /// The first write to it that failed: the run has then failed, whatever its members did.
    unwritten: ?Io.Writer.Error = null,
    /// How many members have written, in order (`Run.in_order`).
    written: usize = 0,
};

/// The members a command runs in, by the names of their manifests: every one, those `only` names,
/// or all but those `without` names.
pub const Choice = struct {
    only: []const []const u8 = &.{},
    without: []const []const u8 = &.{},

    pub fn takes(choice: Choice, name: []const u8) bool {
        if (named(choice.without, name)) return false;
        return choice.only.len == 0 or named(choice.only, name);
    }

    fn named(names: []const []const u8, name: []const u8) bool {
        for (names) |one_name| if (std.mem.eql(u8, one_name, name)) return true;
        return false;
    }

    /// The first name chosen by or left out that no member has; null where each is a member's.
    fn unknown(choice: Choice, members: []const Member) ?[]const u8 {
        for ([_][]const []const u8{ choice.only, choice.without }) |names| for (names) |name| {
            for (members) |member| {
                if (std.mem.eql(u8, member.name, name)) break;
            } else return name;
        };
        return null;
    }
};

/// The members of `all` that `choice` takes, each waiting for those of them it needs, whether it
/// names them itself or a member left out does: the order stays the workspace's.
fn chosen(a: std.mem.Allocator, all: []const Member, choice: Choice) ![]Member {
    const place = try a.alloc(?usize, all.len);
    var count: usize = 0;
    for (all, place) |member, *at| {
        at.* = if (choice.takes(member.name)) count else null;
        if (at.* != null) count += 1;
    }
    const members = try a.alloc(Member, count);
    for (all, place) |member, at| {
        const own = at orelse continue;
        const seen = try a.alloc(bool, all.len);
        @memset(seen, false);
        var waits: std.ArrayList(usize) = .empty;
        var pending: std.ArrayList(usize) = .empty;
        try pending.appendSlice(a, member.needs);
        while (pending.pop()) |need| {
            if (seen[need]) continue;
            seen[need] = true;
            // One that runs waits for its own; one left out is passed through to what it needs.
            if (place[need]) |other| try waits.append(a, other) else try pending.appendSlice(a, all[need].needs);
        }
        members[own] = member;
        members[own].needs = waits.items;
    }
    return members;
}

/// `command` in the members of the workspace `choice` takes, at most `jobs` (`jobsAtOnce`) at once.
pub fn run(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, jobs: usize, choice: Choice, command: []const []const u8) !u8 {
    if (command.len == 0) try say.fail(io, "--workspace needs a command to run in each member", .{});
    const here = try Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    const directories = try workspace.all(io, a, here) orelse try say.fail(io, "no {s} here or in any directory above", .{workspace.file_name});
    const all = try order(io, a, directories);
    if (choice.unknown(all)) |name| {
        const names = try a.alloc([]const u8, all.len);
        for (names, all) |*slot, member| slot.* = member.name;
        try say.fail(io, "no member of the workspace is named {s}; it has {s}", .{ name, try std.mem.join(a, ", ", names) });
    }
    const members = try chosen(a, all, choice);
    if (members.len == 0) try say.fail(io, "every member of the workspace is left out", .{});
    const ended = try a.alloc(?Ended, members.len);
    @memset(ended, null);
    var state: Run = .{
        .io = io,
        .environ = environ,
        .bay = environ.get("BAY").?, // safe: main sets BAY before any command
        .command = command,
        .members = members,
        .board = .init(.{ .ended = ended, .free = @max(jobs, 1) }),
    };
    var group: Io.Group = .init;
    for (0..members.len) |index| group.concurrent(io, one, .{ &state, index }) catch |err| {
        // Members not started count as failed, so those that wait on them go on.
        for (index..members.len) |unstarted| publish(&state, unstarted, .{ .outcome = .failed });
        try group.await(io);
        try say.fail(io, "could not start a task per member: {t}", .{err});
    };
    try group.await(io);
    // Every task has ended: what they shared is read without its guard.
    if (state.terminal.teardown().unwritten) |err| return err;
    var failed: usize = 0;
    for (state.board.teardown().ended) |end| if (end.?.outcome != .ok) { // safe: every task published its end
        failed += 1;
    };
    try say.note(io, "{d} of {d} members ok", .{ members.len - failed, members.len });
    return if (failed == 0) 0 else 1;
}

/// One member's task in `tasks`: its directory and name, the indices of the tasks before it
/// it needs, and what runs in it, whole (its program first), with what environment.
pub const Task = struct {
    directory: []const u8,
    name: []const u8,
    needs: []const usize,
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,
};

/// Runs `given`, at most `width` at once, each once the tasks it needs ended ok (skipped where
/// one did not), each one's output written whole, in their order: a task's lines together, the
/// tasks' as listed. How each ended, by index.
pub fn tasks(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, given: []const Task, width: usize) ![]const Ended {
    const members = try a.alloc(Member, given.len);
    for (members, given) |*member, task| member.* = .{ .directory = task.directory, .name = task.name, .needs = task.needs, .argv = task.argv, .environ = task.environ };
    const ended = try a.alloc(?Ended, members.len);
    @memset(ended, null);
    var state: Run = .{
        .io = io,
        .environ = environ,
        .bay = environ.get("BAY").?, // safe: main sets BAY before any command
        .command = &.{},
        .members = members,
        .board = .init(.{ .ended = ended, .free = @max(width, 1) }),
        .in_order = true,
    };
    var group: Io.Group = .init;
    for (0..members.len) |index| group.concurrent(io, one, .{ &state, index }) catch |err| {
        for (index..members.len) |unstarted| publish(&state, unstarted, .{ .outcome = .failed });
        try group.await(io);
        try say.fail(io, "could not start a task per member: {t}", .{err});
    };
    try group.await(io);
    if (state.terminal.teardown().unwritten) |err| return err;
    const out = try a.alloc(Ended, members.len);
    for (out, state.board.teardown().ended) |*end, got| end.* = got.?; // safe: every task published its end
    return out;
}

/// A member as a train takes it: after each member it needs, which are
/// indices of the train before it.
pub const Car = struct { directory: []const u8, name: []const u8, needs: []const usize };

/// The workspace's members one after another, each after the members it ships
/// and is developed with, as `run` orders them.
pub fn train(io: Io, a: std.mem.Allocator, directories: []const []const u8) ![]const Car {
    const members = try order(io, a, directories);
    // Where each member stands in the train, once placed.
    const place = try a.alloc(?usize, members.len);
    @memset(place, null);
    const cars = try a.alloc(Car, members.len);
    var placed: usize = 0;
    while (placed < members.len) {
        // The rings are refused by `order`, so each round places a member.
        for (members, 0..) |member, index| {
            if (place[index] != null) continue;
            const waits = try a.alloc(usize, member.needs.len);
            for (member.needs, waits) |need, *at| at.* = place[need] orelse break else {
                cars[placed] = .{ .directory = member.directory, .name = member.name, .needs = waits };
                place[index] = placed;
                placed += 1;
            }
        }
    }
    return cars;
}

/// The members with what each depends on among them; a ring is refused, since
/// no member of it could go first.
fn order(io: Io, a: std.mem.Allocator, directories: []const []const u8) ![]Member {
    const manifests = try a.alloc(manifest.Manifest, directories.len);
    for (manifests, directories) |*parsed, directory| {
        const text = (try intake.readFile(io, Io.Dir.cwd(), try std.Io.Dir.path.join(a, &.{ directory, "build.zig.zon" }), a, .fromRaw(1 << 20))).readForParse();
        parsed.* = manifest.parse(a, try a.dupeSentinel(u8, text, 0)) catch |err| switch (err) {
            error.InvalidManifest => try say.fail(io, "{s}/build.zig.zon is not a manifest bay can read", .{directory}),
            error.AbsolutePath, error.NamedTwice => |refused| try say.fail(io, "{s}/build.zig.zon: {s}", .{ directory, manifest.why(refused) }),
            else => |e| return e,
        };
    }
    const all = try needs(a, manifests, directories);
    const members = try a.alloc(Member, directories.len);
    for (members, manifests, directories, all) |*member, parsed, directory, member_needs| {
        member.* = .{ .directory = directory, .name = parsed.name, .needs = member_needs };
    }
    if (try ring(a, members)) |name| try say.fail(io, "{s} and the members it ships with depend on each other: no member of a ring can go first", .{name});
    return members;
}

/// What each member waits for: the members it ships with, then the members it
/// is developed with, each only where it closes no ring. A development edge
/// that would close one is a tool developing with its own released self or
/// with a package that ships it (glint pins a released preflight, which ships
/// glint): that member checks itself with the release it pins, so nothing in
/// the train needs it to go first. The development edges are taken in member
/// and manifest order, so the same workspace is always ordered the same way.
/// A member named in `.tools` is waited for by none: a build copies its tree
/// as it stands, and a train builds it from its pin, which no train moves.
fn needs(a: std.mem.Allocator, manifests: []const manifest.Manifest, directories: []const []const u8) ![]const []const usize {
    const lists = try a.alloc(std.ArrayList(usize), manifests.len);
    for (lists) |*list| list.* = .empty;
    for (manifests, directories, lists) |parsed, directory, *list| {
        try among(a, manifests, directories, parsed, directory, parsed.normal, list);
    }
    for (manifests, directories, 0..) |parsed, directory, index| {
        var developed: std.ArrayList(usize) = .empty;
        try among(a, manifests, directories, parsed, directory, parsed.dev, &developed);
        for (developed.items) |target| {
            if (std.mem.findScalar(usize, lists[index].items, target) != null) continue;
            if (try reaches(a, lists, target, index)) continue;
            try lists[index].append(a, target);
        }
    }
    const result = try a.alloc([]const usize, manifests.len);
    for (result, lists) |*slot, *list| slot.* = try list.toOwnedSlice(a);
    return result;
}

/// The members `dependencies` of the member `parsed` at `directory` name,
/// appended to `out`: a path names a member's directory, a pin a package by
/// the name in its hash.
fn among(a: std.mem.Allocator, manifests: []const manifest.Manifest, directories: []const []const u8, parsed: manifest.Manifest, directory: []const u8, dependencies: []const manifest.Dependency, out: *std.ArrayList(usize)) !void {
    for (dependencies) |dependency| switch (dependency.source) {
        .path => |path| {
            const target = try std.Io.Dir.path.resolveAlloc(a, &.{ directory, path });
            for (directories, 0..) |other, index| if (std.mem.eql(u8, other, target) and !std.mem.eql(u8, other, directory)) try out.append(a, index);
        },
        .remote => |remote| {
            const name = (manifest.named(remote.hash) orelse continue).name;
            for (manifests, 0..) |other, index| if (std.mem.eql(u8, other.name, name) and !std.mem.eql(u8, other.name, parsed.name)) try out.append(a, index);
        },
    };
}

/// Whether `from` waits, through the edges so far, on `to`.
fn reaches(a: std.mem.Allocator, lists: []const std.ArrayList(usize), from: usize, to: usize) !bool {
    const seen = try a.alloc(bool, lists.len);
    defer a.free(seen);
    @memset(seen, false);
    var stack: std.ArrayList(usize) = .empty;
    defer stack.deinit(a);
    try stack.append(a, from);
    while (stack.pop()) |at| {
        if (at == to) return true;
        if (seen[at]) continue;
        seen[at] = true;
        try stack.appendSlice(a, lists[at].items);
    }
    return false;
}

/// A member on a ring of normal dependencies, or null.
fn ring(a: std.mem.Allocator, members: []const Member) !?[]const u8 {
    const State = enum { new, open, closed };
    const states = try a.alloc(State, members.len);
    @memset(states, .new);
    const Visit = struct {
        fn visit(all: []const Member, marks: []State, index: usize) ?usize {
            switch (marks[index]) {
                .closed => return null,
                .open => return index,
                .new => {},
            }
            marks[index] = .open;
            for (all[index].needs) |need| if (visit(all, marks, need)) |found| return found;
            marks[index] = .closed;
            return null;
        }
    };
    for (0..members.len) |index| if (Visit.visit(members, states, index)) |found| return members[found].name;
    return null;
}

/// One member: after what it needs, and within the runs `--jobs` allows; its end reported, then
/// published to the members waiting on it, so none of them writes before it. In order
/// (`Run.in_order`) a report waits for every member before it, whether or not it is needed, so
/// the end is published first there, and holds none of them back.
fn one(state: *Run, index: usize) void {
    const member = &state.members[index];
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const attempted = attempt(state, member, arena.allocator());
    if (state.in_order) publish(state, index, attempted.ended);
    report(state, index, member, attempted);
    if (!state.in_order) publish(state, index, attempted.ended);
}

/// What a member's run wrote, and how it ended.
const Attempt = struct { ended: Ended, stdout: []const u8 = "", stderr: []const u8 = "" };

fn attempt(state: *Run, member: *const Member, a: std.mem.Allocator) Attempt {
    const io = state.io;
    for (member.needs) |need| {
        const needed = endOf(state, need) catch return .{ .ended = .{ .outcome = .failed }, .stderr = "bay: more members wait than a condition holds\n" };
        if (needed.outcome != .ok) return .{ .ended = .{ .outcome = .skipped, .because = if (needed.outcome == .failed) need else needed.because } };
    }
    take(state) catch return .{ .ended = .{ .outcome = .failed }, .stderr = "bay: more members wait than a condition holds\n" };
    defer give(state);
    const failed: Ended = .{ .outcome = .failed };
    const argv = member.argv orelse (std.mem.concat(a, []const u8, &.{ &.{state.bay}, state.command }) catch return .{ .ended = failed, .stderr = "bay: out of memory\n" });
    const result = intake.run(a, io, .{
        .argv = argv,
        .cwd = .{ .path = member.directory },
        .environ_map = member.environ orelse state.environ,
        .stdout_limit = .limited(64 << 20),
        .stderr_limit = .limited(64 << 20),
    }) catch |err| return .{ .ended = failed, .stderr = a.print("bay: could not run bay: {t}\n", .{err}) catch "bay: could not run bay\n" };
    const ok = result.term == .exited and result.term.exited == 0;
    return .{ .ended = if (ok) .{ .outcome = .ok } else failed, .stdout = result.stdout.readForParse(), .stderr = result.stderr.readForParse() };
}

/// The member at `index`'s end, once its task publishes it.
fn endOf(state: *Run, index: usize) error{WaiterLimit}!Ended {
    var guard = state.board.acquireUncancelable(state.io);
    defer guard.deinit(state.io);
    while (true) {
        if (guard.value().ended[index]) |end| return end;
        guard.waitUncancelable(&state.changed, state.io, .none) catch |err| switch (err) {
            error.Timeout => unreachable, // unreachable: the wait has no deadline
            error.WaiterLimit => |e| return e,
        };
    }
}

/// A place among the runs `--jobs` allows, once one is free.
fn take(state: *Run) error{WaiterLimit}!void {
    var guard = state.board.acquireUncancelable(state.io);
    defer guard.deinit(state.io);
    while (guard.value().free == 0) guard.waitUncancelable(&state.changed, state.io, .none) catch |err| switch (err) {
        error.Timeout => unreachable, // unreachable: the wait has no deadline
        error.WaiterLimit => |e| return e,
    };
    guard.value().free -= 1;
}

fn give(state: *Run) void {
    var guard = state.board.acquireUncancelable(state.io);
    defer guard.deinit(state.io);
    guard.value().free += 1;
    state.changed.broadcast(state.io);
}

/// The member at `index`'s end, to the members waiting on it.
fn publish(state: *Run, index: usize, ended: Ended) void {
    var guard = state.board.acquireUncancelable(state.io);
    defer guard.deinit(state.io);
    guard.value().ended[index] = ended;
    state.changed.broadcast(state.io);
}

/// A member's output, whole, under how it ended.
fn report(state: *Run, index: usize, member: *const Member, attempted: Attempt) void {
    var guard = state.terminal.acquireUncancelable(state.io);
    defer guard.deinit(state.io);
    // In order, it waits for the members before it to write first.
    if (state.in_order) while (guard.value().written != index) guard.waitUncancelable(&state.wrote, state.io, .none) catch |err| switch (err) {
        error.Timeout => unreachable, // unreachable: the wait has no deadline
        error.WaiterLimit => {
            guard.value().unwritten = error.WriteFailed;
            break;
        },
    };
    const terminal = guard.value();
    defer {
        terminal.written += 1;
        state.wrote.broadcast(state.io);
    }
    if (terminal.unwritten != null) return;
    write(state, member, attempted) catch |err| {
        terminal.unwritten = err;
    };
}

fn write(state: *Run, member: *const Member, attempted: Attempt) Io.Writer.Error!void {
    const io = state.io;
    switch (attempted.ended.outcome) {
        .skipped => return say.note(io, "{s}: skipped, since {s} failed", .{ member.name, state.members[attempted.ended.because.?].name }), // safe: a skipped member names the failure
        .ok, .failed => |outcome| try say.note(io, "{s}: {t}", .{ member.name, outcome }),
    }
    try say.out(io, "{s}", .{attempted.stdout});
    try say.relay(io, attempted.stderr);
}

test "members are ordered by what they ship with, and a ring is found" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var members = [_]Member{
        .{ .directory = "a", .name = "a", .needs = &.{} },
        .{ .directory = "b", .name = "b", .needs = &.{0} },
        .{ .directory = "c", .name = "c", .needs = &.{ 0, 1 } },
    };
    try std.testing.expectEqual(null, try ring(a, &members));
    members[0].needs = &.{2};
    try std.testing.expect(try ring(a, &members) != null);
}

test "members chosen keep the workspace's order, through one that is left out" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // d after c after b after a, and e by itself.
    const all = [_]Member{
        .{ .directory = "d", .name = "d", .needs = &.{1} },
        .{ .directory = "c", .name = "c", .needs = &.{ 2, 3 } },
        .{ .directory = "b", .name = "b", .needs = &.{3} },
        .{ .directory = "a", .name = "a", .needs = &.{} },
        .{ .directory = "e", .name = "e", .needs = &.{} },
    };
    const some = try chosen(a, &all, .{ .without = &.{ "c", "b" } });
    try std.testing.expectEqual(3, some.len);
    try std.testing.expectEqualStrings("d", some[0].name);
    try std.testing.expectEqualStrings("a", some[1].name);
    try std.testing.expectEqualSlices(usize, &.{1}, some[0].needs);
    try std.testing.expectEqualSlices(usize, &.{}, some[1].needs);
    const two = try chosen(a, &all, .{ .only = &.{ "e", "b" } });
    try std.testing.expectEqual(2, two.len);
    try std.testing.expectEqualStrings("b", two[0].name);
    try std.testing.expectEqualSlices(usize, &.{}, two[0].needs);
    const every = try chosen(a, &all, .{});
    try std.testing.expectEqual(all.len, every.len);
    try std.testing.expectEqualSlices(usize, &.{1}, every[0].needs);
    try std.testing.expectEqualStrings("x", (Choice{ .only = &.{ "a", "x" } }).unknown(&all).?);
    try std.testing.expectEqualStrings("y", (Choice{ .without = &.{"y"} }).unknown(&all).?);
    try std.testing.expectEqual(null, (Choice{ .only = &.{"a"} }).unknown(&all));
}

test "a member waits for the tools it is developed with, unless that closes a ring" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // aegis ← glint (ships it) ← preflight (ships glint); glint and ensign develop with preflight.
    const texts = [_][:0]const u8{
        \\.{ .name = .aegis, .version = "0.1.0", .fingerprint = 0x1, .paths = .{""} }
        ,
        \\.{ .name = .glint, .version = "0.1.0", .fingerprint = 0x2, .paths = .{""},
        \\  .dependencies = .{ .aegis = .{ .path = "../aegis" } },
        \\  .dev_dependencies = .{ .preflight = .{ .path = "../preflight" } } }
        ,
        \\.{ .name = .preflight, .version = "0.1.0", .fingerprint = 0x3, .paths = .{""},
        \\  .dependencies = .{ .glint = .{ .path = "../glint" } } }
        ,
        \\.{ .name = .ensign, .version = "0.1.0", .fingerprint = 0x4, .paths = .{""},
        \\  .dependencies = .{ .aegis = .{ .path = "../aegis" } },
        \\  .dev_dependencies = .{ .preflight = .{ .path = "../preflight" } } }
        ,
    };
    var manifests: [texts.len]manifest.Manifest = undefined;
    for (&manifests, texts) |*m, text| m.* = try manifest.parse(a, text);
    // Resolved as the members' directories are, so they compare on every platform.
    var directories: [texts.len][]const u8 = undefined;
    for (&directories, [_][]const u8{ "aegis", "glint", "preflight", "ensign" }) |*d, name| d.* = try std.Io.Dir.path.resolveAlloc(a, &.{ "w", name });
    const all = try needs(a, &manifests, &directories);
    try std.testing.expectEqualSlices(usize, &.{}, all[0]);
    // glint's development edge to preflight would close a ring: glint uses the released preflight.
    try std.testing.expectEqualSlices(usize, &.{0}, all[1]);
    try std.testing.expectEqualSlices(usize, &.{1}, all[2]);
    // ensign lands after preflight, the tool its gate runs.
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, all[3]);
}

test "a member waits for no member that is its tool" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each is the other's tool, one by a pin and one by its directory.
    const texts = [_][:0]const u8{
        \\.{ .name = .strand, .version = "0.1.0", .fingerprint = 0x1, .paths = .{""},
        \\  .tools = .{ .preflight = .{ .url = "https://example.invalid/p.tar.gz", .hash = "preflight-0.1.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" } } }
        ,
        \\.{ .name = .preflight, .version = "0.1.0", .fingerprint = 0x2, .paths = .{""},
        \\  .tools = .{ .strand = .{ .path = "../strand" } } }
        ,
    };
    var manifests: [texts.len]manifest.Manifest = undefined;
    for (&manifests, texts) |*m, text| m.* = try manifest.parse(a, text);
    var directories: [texts.len][]const u8 = undefined;
    for (&directories, [_][]const u8{ "strand", "preflight" }) |*d, name| d.* = try std.Io.Dir.path.resolveAlloc(a, &.{ "w", name });
    for (try needs(a, &manifests, &directories)) |waits| try std.testing.expectEqualSlices(usize, &.{}, waits);
}

test "tasks run each once the tasks it needs ended ok, skip one whose need failed, and run the independent ones" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    // The test's own environment, so a child is found on its PATH, as a train's are.
    var environ = try std.testing.environ.createMap(a);
    try environ.put("BAY", "bay");
    // Each system's own shell, exiting as asked: Windows has no `sh`.
    const windows = @import("builtin").target.os.tag == .windows;
    const ok: []const []const u8 = if (windows) &.{ "cmd.exe", "/c", "exit 0" } else &.{ "/bin/sh", "-c", "exit 0" };
    const fails: []const []const u8 = if (windows) &.{ "cmd.exe", "/c", "exit 1" } else &.{ "/bin/sh", "-c", "exit 1" };
    // a ok; b needs a and fails; c needs b, skipped; d needs nothing; e needs a and d.
    const given = [_]Task{
        .{ .directory = ".", .name = "a", .needs = &.{}, .argv = ok, .environ = &environ },
        .{ .directory = ".", .name = "b", .needs = &.{0}, .argv = fails, .environ = &environ },
        .{ .directory = ".", .name = "c", .needs = &.{1}, .argv = ok, .environ = &environ },
        .{ .directory = ".", .name = "d", .needs = &.{}, .argv = ok, .environ = &environ },
        .{ .directory = ".", .name = "e", .needs = &.{ 0, 3 }, .argv = ok, .environ = &environ },
    };
    for ([_]usize{ 1, 3 }) |width| {
        const ended = try tasks(io, a, &environ, &given, width);
        try std.testing.expectEqual(.ok, ended[0].outcome);
        try std.testing.expectEqual(.failed, ended[1].outcome);
        try std.testing.expectEqual(.skipped, ended[2].outcome);
        try std.testing.expectEqual(1, ended[2].because.?);
        try std.testing.expectEqual(.ok, ended[3].outcome);
        try std.testing.expectEqual(.ok, ended[4].outcome);
    }
}

test "a task starts once those it needs end, whatever tasks before it still run" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
    var environ = try std.testing.environ.createMap(a);
    try environ.put("BAY", "bay");
    // The first runs until the third has written a file, or gives up after some seconds; the
    // third needs the second alone.
    const windows = @import("builtin").target.os.tag == .windows;
    const waits: []const []const u8 = if (windows)
        &.{ "cmd.exe", "/c", "(for /l %i in (1,1,20) do @(if exist third exit 0) & (ping -n 2 127.0.0.1 >nul)) & exit 1" }
    else
        &.{ "/bin/sh", "-c", "i=0; while [ $i -lt 200 ]; do [ -e third ] && exit 0; i=$((i+1)); sleep 0.1; done; exit 1" };
    const ok: []const []const u8 = if (windows) &.{ "cmd.exe", "/c", "exit 0" } else &.{ "/bin/sh", "-c", "exit 0" };
    const writes: []const []const u8 = if (windows) &.{ "cmd.exe", "/c", "type nul > third" } else &.{ "/bin/sh", "-c", ": > third" };
    const ended = try tasks(io, a, &environ, &.{
        .{ .directory = directory, .name = "first", .needs = &.{}, .argv = waits, .environ = &environ },
        .{ .directory = directory, .name = "second", .needs = &.{}, .argv = ok, .environ = &environ },
        .{ .directory = directory, .name = "third", .needs = &.{1}, .argv = writes, .environ = &environ },
    }, 2);
    for (ended) |end| try std.testing.expectEqual(.ok, end.outcome);
    try tmp.dir.access(io, "third", .{});
}
