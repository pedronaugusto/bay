//! What `bay release` and its train are tested on: scratch repositories whose remotes
//! are reached over git's SSH transport (the tests' stand-in for ssh runs the command
//! here), each package with a gate that records the commits it gated, and GitHub's API
//! as a test scripts it. The tests are three binaries, which a job runs side by side:
//! a package's release (release.zig), a train's run (train.zig) and a train's plan and
//! dry run (train_plan.zig).
const std = @import("std");
const Io = std.Io;
const fixture = @import("fixture.zig");
const Fixture = fixture.Fixture;
const succeeded = fixture.succeeded;

/// The package's gate: it records the commit it gated (a file named for it under
/// GATE_LOG, holding where it was told the portable jobs run, and on a second line the
/// members a train told it to build at its pins) and fails when the package holds a file `red`.
pub const gate_program =
    \\const std = @import("std");
    \\pub fn main(init: std.process.Init) !void {
    \\    const io = init.io;
    \\    const a = init.arena.allocator();
    \\    const head = try std.process.run(a, io, .{ .argv = &.{ "git", "rev-parse", "HEAD" }, .environ_map = init.environ_map });
    \\    const sha = std.mem.trim(u8, head.stdout, " \r\n");
    \\    const log = init.environ_map.get("GATE_LOG") orelse return error.NoGateLog;
    \\    // Gates run side by side, and a clock may tick in microseconds (a Mac's): a name taken
    \\    // by another gate's record is passed over for the next free one, made exclusively.
    \\    const now = std.Io.Clock.real.now(io).toNanoseconds();
    \\    var n: usize = 0;
    \\    const file = while (true) : (n += 1) {
    \\        break std.Io.Dir.cwd().createFile(io, try a.print("{s}/{s}-{d}-{d}", .{ log, sha, now, n }), .{ .exclusive = true }) catch |err| switch (err) {
    \\            error.PathAlreadyExists => continue,
    \\            else => |e| return e,
    \\        };
    \\    };
    \\    defer file.close(io);
    \\    try file.writeStreamingAll(io, init.environ_map.get("PREFLIGHT_PORTABLE") orelse "unset");
    \\    try file.writeStreamingAll(io, "\n");
    \\    try file.writeStreamingAll(io, init.environ_map.get("BAY_TRAIN_PINNED") orelse "");
    \\    if (std.Io.Dir.cwd().access(io, "red", .{})) |_| return error.Red else |_| {}
    \\}
    \\
;

/// The package's build: its gate, and a file made from its pins (`generate`), as
/// preflight makes a caller naming the preflight a package pins; its development's `check`
/// compiles `check.zig`. Its development finds the package by this script, not by the name
/// its manifest gives: a build script that imports its manifest is compiled again, with its
/// build runner, at every version and pin the manifest takes, and a train's members take
/// several each (2.6 s a time on a Mac, several times that on a hosted ARM runner).
pub const gate_build =
    \\const std = @import("std");
    \\pub fn dev(b: *std.Build, _: type) void {
    \\    const p = b.dependencyFromBuildZig(@This(), .{}).builder;
    \\    const object = b.addObject(.{ .name = "check", .root_module = b.createModule(.{ .root_source_file = p.path("check.zig"), .target = b.graph.host }) });
    \\    b.step("check", "Compile the package").dependOn(&object.step);
    \\}
    \\pub fn build(b: *std.Build) void {
    \\    const exe = b.addExecutable(.{ .name = "gate", .root_module = b.createModule(.{ .root_source_file = b.path("gate.zig"), .target = b.graph.host }) });
    \\    const run = b.addRunArtifact(exe);
    \\    run.setCwd(b.path("."));
    \\    run.has_side_effects = true;
    \\    b.step("gate", "Gate the package").dependOn(&run.step);
    \\    const generated = b.addUpdateSourceFiles();
    \\    generated.addCopyFileToSource(b.path("build.zig.zon"), "pins.txt");
    \\    b.step("generate", "Make what follows from the pins").dependOn(&generated.step);
    \\}
    \\
;

pub const World = struct {
    f: Fixture,

    pub fn init(a: std.mem.Allocator) !World {
        var w: World = .{ .f = try .init(a) };
        // A release's gate builds with the Zig the manifest names, never `ZIG`.
        try w.f.installZig();
        try w.f.tmp.dir.createDirPath(w.f.io, "gates");
        try w.f.env.put("GATE_LOG", try std.Io.Dir.path.join(a, &.{ w.f.root, "gates" }));
        return w;
    }

    pub fn deinit(w: *World) void {
        w.f.deinit();
    }

    pub fn path(w: *World, dir: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(w.f.a, &.{ w.f.root, dir });
    }

    /// The remote of the package in `dir` as git reaches it over SSH.
    pub fn sshUrl(w: *World, dir: []const u8) ![]const u8 {
        const absolute = try std.mem.replaceOwned(u8, w.f.a, try w.path(try w.f.a.print("remotes/{s}.git", .{dir})), "\\", "/");
        return w.f.a.print("scratch:{s}", .{absolute});
    }

    /// The same remote as a README's install line names it.
    pub fn installUrl(w: *World, dir: []const u8) ![]const u8 {
        const absolute = try std.mem.replaceOwned(u8, w.f.a, try w.path(try w.f.a.print("remotes/{s}", .{dir})), "\\", "/");
        return w.f.a.print("git+ssh://git@scratch{s}{s}", .{ if (absolute[0] == '/') "" else "/", absolute });
    }

    /// The same remote as a pin names it.
    pub fn pinUrl(w: *World, dir: []const u8) ![]const u8 {
        const absolute = try std.mem.replaceOwned(u8, w.f.a, try w.path(try w.f.a.print("remotes/{s}.git", .{dir})), "\\", "/");
        return w.f.a.print("git+file://{s}{s}", .{ if (absolute[0] == '/') "" else "/", absolute });
    }

    pub fn git(w: *World, dir: []const u8, args: []const []const u8) !void {
        try std.testing.expect(succeeded(try w.f.run(dir, try std.mem.concat(w.f.a, []const u8, &.{ &.{"git"}, args }))));
    }

    pub fn out(w: *World, dir: []const u8, args: []const []const u8) ![]const u8 {
        const result = try w.f.run(dir, try std.mem.concat(w.f.a, []const u8, &.{ &.{"git"}, args }));
        try std.testing.expect(succeeded(result));
        return std.mem.trim(u8, result.stdout, " \r\n");
    }

    pub fn read(w: *World, dir: []const u8, name: []const u8) ![]const u8 {
        return w.f.tmp.dir.readFileAlloc(w.f.io, try std.Io.Dir.path.join(w.f.a, &.{ dir, name }), w.f.a, .limited(1 << 20));
    }

    /// A package `name` at `version`, released and tagged, its remote a bare
    /// repository pushed to over SSH; `dependencies` its manifest's entries.
    pub fn package(w: *World, dir: []const u8, version: []const u8, dependencies: []const u8) !void {
        return w.made(dir, version, dependencies, .released);
    }

    /// As `package`, never released: no tag, and its first entry waiting in [Unreleased].
    pub fn unreleased(w: *World, dir: []const u8, version: []const u8) !void {
        return w.made(dir, version, "", .unreleased);
    }

    pub fn made(w: *World, dir: []const u8, version: []const u8, dependencies: []const u8, history: enum { released, unreleased }) !void {
        const f = &w.f;
        try f.tmp.dir.createDirPath(f.io, dir);
        try f.write(dir, "build.zig.zon", try f.a.print(".{{\n    .name = .{s},\n    .version = \"{s}\",\n    .fingerprint = 0x{x},\n    .minimum_zig_version = \"" ++ fixture.zig_version ++ "\",\n    .paths = .{{\"\"}},\n    .dependencies = .{{{s}}},\n}}\n", .{ dir, version, fixture.fingerprint(dir), dependencies }));
        try f.write(dir, "build.zig", gate_build);
        try f.write(dir, "gate.zig", gate_program);
        try f.write(dir, "check.zig", "comptime {}\n");
        try f.write(dir, ".gitignore", ".zig-cache/\nzig-out/\nzig-pkg/\n");
        try f.write(dir, ".gitattributes", "CHANGELOG.md merge=union\n");
        try f.write(dir, "CHANGELOG.md", switch (history) {
            .released => try f.a.print("# Changelog\n\n## [Unreleased]\n\n## [{s}] - 2026-01-01\n\n### Added\n\n- First.\n", .{version}),
            .unreleased => "# Changelog\n\n## [Unreleased]\n\n### Added\n\n- First.\n",
        });
        try w.git(dir, &.{ "init", "--quiet", "--initial-branch=main" });
        try w.git(dir, &.{ "add", "." });
        try w.git(dir, &.{ "commit", "--quiet", "-m", "First" });
        if (history == .released) try w.git(dir, &.{ "tag", try f.a.print("v{s}", .{version}) });
        try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", try w.path(try f.a.print("remotes/{s}.git", .{dir})) });
        try w.git(dir, &.{ "remote", "add", "origin", try w.sshUrl(dir) });
        try w.git(dir, &.{ "push", "--quiet", "--set-upstream", "origin", "main", "--tags" });
    }

    /// `body` as the package's [Unreleased] section, and a change to a file it ships, committed.
    pub fn change(w: *World, dir: []const u8, body: []const u8) !void {
        const log = try w.read(dir, "CHANGELOG.md");
        const at = std.mem.find(u8, log, "## [Unreleased]\n\n").? + "## [Unreleased]\n\n".len;
        try w.f.write(dir, "CHANGELOG.md", try std.mem.concat(w.f.a, u8, &.{ log[0..at], body, "\n", log[at..] }));
        try w.f.write(dir, "lib.zig", try w.f.a.print("// {d}\n", .{std.Io.Clock.real.now(w.f.io).toNanoseconds()}));
        try w.git(dir, &.{ "add", "." });
        try w.git(dir, &.{ "commit", "--quiet", "-m", "A change" });
    }

    /// The commit bay recorded as gated green for `tag` in `dir`'s repository and has not
    /// pushed, as bay keeps it in its data directory; empty when there is none.
    pub fn gateRecord(w: *World, dir: []const u8, tag: []const u8) ![]const u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(try w.out(dir, &.{ "rev-parse", "--absolute-git-dir" }), &digest, .{});
        const record = try w.f.dataDir(&.{ "gated", &std.fmt.bytesToHex(digest, .lower), tag });
        return w.f.tmp.dir.readFileAlloc(w.f.io, record, w.f.a, .limited(256)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
    }

    /// How many times a gate ran on `commit`.
    pub fn gated(w: *World, commit: []const u8) !usize {
        var dir = try w.f.tmp.dir.openDir(w.f.io, "gates", .{ .iterate = true });
        defer dir.close(w.f.io);
        var count: usize = 0;
        var entries = dir.iterate();
        while (try entries.next(w.f.io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, commit)) count += 1;
        }
        return count;
    }

    /// Whether a gate of `commit` was told `portable`: where the jobs that say the same
    /// on any machine run.
    pub fn gatedWith(w: *World, commit: []const u8, portable: []const u8) !bool {
        var dir = try w.f.tmp.dir.openDir(w.f.io, "gates", .{ .iterate = true });
        defer dir.close(w.f.io);
        var entries = dir.iterate();
        while (try entries.next(w.f.io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, commit)) continue;
            const record = try dir.readFileAlloc(w.f.io, entry.name, w.f.a, .limited(1 << 16));
            if (std.mem.eql(u8, record[0 .. std.mem.findScalar(u8, record, '\n') orelse record.len], portable)) return true;
        }
        return false;
    }

    /// The members a gate of `commit` was told to build at its pins (a train's), as one list.
    pub fn gatedPinned(w: *World, commit: []const u8) ![]const u8 {
        var dir = try w.f.tmp.dir.openDir(w.f.io, "gates", .{ .iterate = true });
        defer dir.close(w.f.io);
        var entries = dir.iterate();
        while (try entries.next(w.f.io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, commit)) continue;
            const record = try dir.readFileAlloc(w.f.io, entry.name, w.f.a, .limited(1 << 16));
            const line = std.mem.findScalar(u8, record, '\n') orelse return "";
            return record[line + 1 ..];
        }
        return error.NotGated;
    }

    /// The directory of `dir` as the file system names it, as a workspace names its members.
    pub fn real(w: *World, dir: []const u8) ![]const u8 {
        return Io.Dir.cwd().realPathFileAlloc(w.f.io, try w.path(dir), w.f.a);
    }

    /// The commit the remote of `dir` holds at `ref`, an annotated tag peeled, or "" for nothing.
    pub fn remoteAt(w: *World, dir: []const u8, ref: []const u8) ![]const u8 {
        const peeled = try w.f.a.print("{s}^{{}}", .{ref});
        const listing = try w.out(dir, &.{ "ls-remote", "origin", ref, peeled });
        var named: []const u8 = "";
        var lines = std.mem.tokenizeScalar(u8, listing, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            const tab = std.mem.findScalar(u8, line, '\t') orelse continue;
            if (std.mem.eql(u8, line[tab + 1 ..], peeled)) return line[0..tab];
            if (std.mem.eql(u8, line[tab + 1 ..], ref)) named = line[0..tab];
        }
        return named;
    }

    pub fn head(w: *World, dir: []const u8) ![]const u8 {
        return w.out(dir, &.{ "rev-parse", "HEAD" });
    }

    pub fn releaseIn(w: *World, dir: []const u8, args: []const []const u8) !std.process.RunResult {
        return w.f.bay(dir, try std.mem.concat(w.f.a, []const u8, &.{ &.{"release"}, args }));
    }
};

/// Whether `text` holds `part`: a question, which prints nothing. A check asserts with
/// `expectContains` or `expectLacks`, which say what they looked for only when it fails: a
/// passing test's output names no failure.
pub fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

/// Fails unless `text` holds `part`, saying both.
pub fn expectContains(text: []const u8, part: []const u8) !void {
    if (contains(text, part)) return;
    std.debug.print("expected to find:\n{s}\nin:\n{s}\n", .{ part, text });
    return error.TestExpectedContains;
}

/// Fails where `text` holds `part`, saying both.
pub fn expectLacks(text: []const u8, part: []const u8) !void {
    if (!contains(text, part)) return;
    std.debug.print("expected not to find:\n{s}\nin:\n{s}\n", .{ part, text });
    return error.TestExpectedLacks;
}

pub fn today(a: std.mem.Allocator) ![]const u8 {
    const seconds: u64 = @intCast(@max(0, std.Io.Clock.real.now(std.testing.io).toSeconds()));
    const day = (std.time.epoch.EpochSeconds{ .secs = seconds }).getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    return a.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ day.year, month_day.month.numeric(), month_day.day_index + 1 });
}

/// The remote of `lib` refuses every push while its pre-receive hook is there.
pub fn refusePushes(w: *World, hook: []const u8) !void {
    return refusing(w, hook);
}

/// The git hook at `hook`, refusing what it is asked while it is there.
pub fn refusing(w: *World, hook: []const u8) !void {
    try w.f.write(".", hook, "#!/bin/sh\nexit 1\n");
    // Opened for writing: Windows changes a file's attributes only through a handle that may write them.
    const file = try w.f.tmp.dir.openFile(w.f.io, hook, .{ .mode = .read_write });
    defer file.close(w.f.io);
    try file.setPermissions(w.f.io, .executable_file);
}

/// GitHub's API as a test scripts it: a server on the loopback that answers each request in
/// turn (`replies`), or by what it asks (`routes`), one connection per request, and keeps what
/// each asked. `stop` ends `serve`.
pub const FakeGitHub = struct {
    server: Io.net.Server,
    replies: []const Reply = &.{},
    /// Where set, each request is answered by the first route its target starts with, in place
    /// of `replies`: the route's replies in turn, its last again once they are spent; one no
    /// route takes is answered 500 (and kept, for the test to see).
    routes: []const Route = &.{},
    /// How many of each route's replies are given.
    given: []usize = &.{},
    seen: std.ArrayList(Seen) = .empty,
    /// Set by `stop`: the connection `serve` takes next ends it, unanswered.
    stopping: std.atomic.Value(bool) = .init(false),
    /// A ref file of the remote, read as each reply is sent: its commit stands for `{head}` in
    /// the reply, as GitHub names the commit a run is on.
    head_from: []const u8 = "",

    /// `head`, where set, is the ref file read for `{head}` in this reply in place of `head_from`;
    /// `location`, where set, is the reply's Location, as a redirect names where to go; `link`,
    /// where set, is its Link header, as a listing names its next page, `{api}` in it this
    /// server's URL.
    pub const Reply = struct { status: std.http.Status, body: []const u8, head: []const u8 = "", location: []const u8 = "", link: []const u8 = "" };
    pub const Route = struct { target: []const u8, replies: []const Reply };
    const Seen = struct { method: std.http.Method, target: []const u8, authorization: []const u8, body: []const u8 };

    pub fn init(io: Io) !FakeGitHub {
        var address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        return .{ .server = try address.listen(io, .{ .reuse_address = true }) };
    }

    /// The path the API is under, as an enterprise's GitHub has it. The targets of `routes` and
    /// of `seen` are without it.
    const api_path = "/api/v3";

    /// The API's base.
    pub fn url(f: *FakeGitHub, a: std.mem.Allocator) ![]const u8 {
        return a.print("{s}{s}", .{ try f.storage(a), api_path });
    }

    /// Where GitHub keeps what a download is sent to: off the API, so it takes no token.
    pub fn storage(f: *FakeGitHub, a: std.mem.Allocator) ![]const u8 {
        return a.print("http://127.0.0.1:{d}", .{f.server.socket.address.getPort()});
    }

    pub fn serve(f: *FakeGitHub, io: Io, a: std.mem.Allocator) void {
        if (f.routes.len != 0) while (true) {
            const stream = f.server.accept(io) catch return;
            defer stream.close(io);
            if (f.stopping.load(.acquire)) return;
            f.answer(io, a, stream, null) catch return;
        };
        for (f.replies) |reply| {
            const stream = f.server.accept(io) catch return;
            defer stream.close(io);
            if (f.stopping.load(.acquire)) return;
            f.answer(io, a, stream, reply) catch return;
        }
    }

    /// Ends `serve`: a connection it takes once `stopping` is set, which wakes it where it
    /// waits in `accept` for a reply bay did not ask for. Where it has answered every reply,
    /// the connection waits in the listen queue until the server is closed.
    pub fn stop(f: *FakeGitHub, io: Io) !void {
        f.stopping.store(true, .release);
        const wake = try f.server.socket.address.connect(io, .{ .mode = .stream });
        wake.close(io);
    }

    /// `scripted`, or where null the reply of the first route that `reaches` the request's target.
    pub fn answer(f: *FakeGitHub, io: Io, a: std.mem.Allocator, stream: Io.net.Stream, scripted: ?Reply) !void {
        var in_buffer: [16 * 1024]u8 = @splat(0);
        var out_buffer: [16 * 1024]u8 = @splat(0);
        var in = stream.reader(io, &in_buffer);
        var out = stream.writer(io, &out_buffer);
        var http: std.http.Server = .init(&in.interface, &out.interface);
        var asked = try http.receiveHead();
        const target = try a.dupe(u8, std.mem.cutPrefix(u8, asked.head.target, api_path) orelse asked.head.target);
        const method = asked.head.method;
        var authorization: []const u8 = "";
        var headers = asked.iterateHeaders();
        while (headers.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            authorization = try a.dupe(u8, header.value);
        };
        var body_buffer: [4096]u8 = @splat(0);
        const body = try (asked.readerExpectNone(&body_buffer)).allocRemaining(a, .limited(1 << 20));
        try f.seen.append(a, .{ .method = method, .target = target, .authorization = authorization, .body = body });
        const reply = scripted orelse for (f.routes, f.given) |route, *given| {
            if (!reaches(route.target, target)) continue;
            const next = route.replies[given.*];
            given.* = @min(given.* + 1, route.replies.len - 1);
            break next;
        } else Reply{ .status = .internal_server_error, .body = "{\"message\":\"no route\"}" };
        const head_from = if (reply.head.len != 0) reply.head else f.head_from;
        const sent = if (head_from.len != 0 and std.mem.find(u8, reply.body, "{head}") != null) sent: {
            const commit = std.mem.trim(u8, try Io.Dir.cwd().readFileAlloc(io, head_from, a, .limited(256)), " \r\n");
            break :sent try std.mem.replaceOwned(u8, a, reply.body, "{head}", commit);
        } else reply.body;
        var extra: std.ArrayList(std.http.Header) = .empty;
        if (reply.location.len != 0) try extra.append(a, .{ .name = "location", .value = reply.location });
        if (reply.link.len != 0) try extra.append(a, .{ .name = "link", .value = try std.mem.replaceOwned(u8, a, reply.link, "{api}", try f.url(a)) });
        try asked.respond(sent, .{ .status = reply.status, .keep_alive = false, .extra_headers = extra.items });
    }

    /// Whether a route at `route` answers a request for `target`: its own path, with or without a
    /// query; or, for a route ending at an open name (`/`, `?`, `=` or `-`: a tag or a commit to
    /// come), any name there on the path's last segment. Never a path below the route's, which
    /// GitHub answers with something else: `/runs/11` is a run, `/runs/11/artifacts` its
    /// artifacts, and `/runs/1` neither.
    pub fn reaches(route: []const u8, target: []const u8) bool {
        if (!std.mem.startsWith(u8, target, route)) return false;
        const rest = target[route.len..];
        if (rest.len == 0 or rest[0] == '?') return true;
        if (route.len == 0 or std.mem.findScalar(u8, "/?=-", route[route.len - 1]) == null) return false;
        const path = rest[0 .. std.mem.findScalar(u8, rest, '?') orelse rest.len];
        return std.mem.findScalar(u8, path, '/') == null;
    }

    /// `bay release` in `dir` with this API and `token`, the replies answered in turn.
    pub fn release(f: *FakeGitHub, w: *World, dir: []const u8, token: []const u8, replies: []const Reply) !std.process.RunResult {
        return f.bay(w, dir, &.{"release"}, token, replies);
    }

    /// bay's `command` in `dir` with this API and `token`, the replies answered in turn.
    pub fn bay(f: *FakeGitHub, w: *World, dir: []const u8, command: []const []const u8, token: []const u8, replies: []const Reply) !std.process.RunResult {
        f.replies = replies;
        return f.run(w, dir, command, token);
    }

    /// bay's `command` in `dir` with this API and `token`, each request answered by its route.
    pub fn routed(f: *FakeGitHub, w: *World, dir: []const u8, command: []const []const u8, token: []const u8, routes: []const Route) !std.process.RunResult {
        f.routes = routes;
        f.given = try w.f.a.alloc(usize, routes.len);
        @memset(f.given, 0);
        return f.run(w, dir, command, token);
    }

    fn run(f: *FakeGitHub, w: *World, dir: []const u8, command: []const []const u8, token: []const u8) !std.process.RunResult {
        f.seen = .empty;
        try w.f.env.put("GITHUB_API_URL", try f.url(w.f.a));
        try w.f.env.put("GITHUB_TOKEN", token);
        defer _ = w.f.env.swapRemove("GITHUB_TOKEN");
        const thread = try std.Thread.spawn(.{}, serve, .{ f, w.f.io, w.f.a });
        const result = w.f.bay(dir, command);
        // `serve` ends before the server it accepts on is closed.
        try f.stop(w.f.io);
        thread.join();
        f.server.deinit(w.f.io);
        f.* = .{ .server = (try init(w.f.io)).server, .seen = f.seen, .head_from = f.head_from };
        return result;
    }
};

/// How a tier's runs stand at the base in `baseRuns`: a run ended so (`success`, `failure`, …),
/// one still going, or none whose gate was green.
pub const Ran = union(enum) { ended: []const u8, going, none };

/// An artifact a run keeps, as its listing names it: `release-<file>` is one it offers its release.
/// One made `elsewhere` is of a run of another repository's code.
pub const Kept = struct { id: u64, name: []const u8, expired: bool = false, elsewhere: bool = false };

/// The most a page of a listing holds, as bay asks GitHub for its listings.
pub const page_size = 100;

/// The routes of run `id`'s artifacts in `repository`, each of `kept` listed a page at a time as
/// GitHub lists them, each page's Link header naming the next: each page past the first by its
/// own query, then the first by the path alone, which answers the listing asked with any other
/// query, or none, as its first page.
pub fn runArtifacts(a: std.mem.Allocator, repository: []const u8, id: u64, kept: []const Kept) ![]const FakeGitHub.Route {
    const path = try a.print("/repos/{s}/actions/runs/{d}/artifacts", .{ repository, id });
    var routes: std.ArrayList(FakeGitHub.Route) = .empty;
    var page: usize = 1;
    while (true) : (page += 1) {
        const from = @min((page - 1) * page_size, kept.len);
        const on = kept[from..@min(from + page_size, kept.len)];
        var body: std.ArrayList(u8) = .empty;
        try body.print(a, "{{\"total_count\":{d},\"artifacts\":[", .{kept.len});
        for (on, 0..) |one, n| try body.print(a, "{s}{{\"id\":{d},\"name\":\"{s}\",\"expired\":{s},\"workflow_run\":{{\"id\":{d},\"repository_id\":1,\"head_repository_id\":{s}}}}}", .{ if (n == 0) "" else ",", one.id, one.name, if (one.expired) "true" else "false", id, if (one.elsewhere) "2" else "1" });
        try body.appendSlice(a, "]}");
        const last = from + on.len == kept.len;
        const link = if (last) "" else try a.print("<{{api}}{s}?per_page={d}&page={d}>; rel=\"next\"", .{ path, page_size, page + 1 });
        const reply = try a.dupe(FakeGitHub.Reply, &.{.{ .status = .ok, .body = body.items, .link = link }});
        if (page == 1) {
            try routes.append(a, .{ .target = path, .replies = reply });
        } else {
            try routes.insert(a, routes.items.len - 1, .{ .target = try a.print("{s}?per_page={d}&page={d}", .{ path, page_size, page }), .replies = reply });
        }
        if (last) return routes.items;
    }
}

/// The routes a release's read of its base's runs takes, in `repository`: each tier's proof
/// artifact (`preflight-<tier>-<commit>`), made by run `first`, `first + 1` and `first + 2` in
/// turn, at the commit `head` (a ref file of the remote) names, each run as `ran` says, and
/// keeping no other artifact; then `rest`.
pub fn baseRuns(a: std.mem.Allocator, repository: []const u8, first: u64, ran: [3]Ran, head: []const u8, rest: []const FakeGitHub.Route) ![]const FakeGitHub.Route {
    return baseRunsKeeping(a, repository, first, ran, .{ &.{}, &.{}, &.{} }, head, rest);
}

/// `baseRuns`, each run keeping its `kept` beside its proof: the files it offers its release.
pub fn baseRunsKeeping(a: std.mem.Allocator, repository: []const u8, first: u64, ran: [3]Ran, kept: [3][]const Kept, head: []const u8, rest: []const FakeGitHub.Route) ![]const FakeGitHub.Route {
    var routes: std.ArrayList(FakeGitHub.Route) = .empty;
    for ([_][]const u8{ "ci", "release", "nightly" }, ran, kept, 0..) |tier, how, keeps, n| {
        const id = first + n;
        try routes.appendSlice(a, try runArtifacts(a, repository, id, keeps));
        const artifact: FakeGitHub.Reply = switch (how) {
            .none => .{ .status = .ok, .body = "{\"total_count\":0,\"artifacts\":[]}" },
            else => .{ .status = .ok, .head = head, .body = try a.print("{{\"total_count\":1,\"artifacts\":[{{\"name\":\"preflight-{s}-{{head}}\",\"expired\":false,\"workflow_run\":{{\"id\":{d},\"repository_id\":1,\"head_repository_id\":1,\"head_sha\":\"{{head}}\"}}}}]}}", .{ tier, id }) },
        };
        try routes.append(a, .{ .target = try a.print("/repos/{s}/actions/artifacts?name=preflight-{s}-", .{ repository, tier }), .replies = try a.dupe(FakeGitHub.Reply, &.{artifact}) });
        const status, const conclusion = switch (how) {
            .ended => |c| .{ "completed", try a.print("\"{s}\"", .{c}) },
            .going, .none => .{ "in_progress", "null" },
        };
        const run: FakeGitHub.Reply = .{ .status = .ok, .head = head, .body = try a.print("{{\"id\":{d},\"head_sha\":\"{{head}}\",\"status\":\"{s}\",\"conclusion\":{s},\"html_url\":\"https://github.com/{s}/actions/runs/{d}\"}}", .{ id, status, conclusion, repository, id }) };
        try routes.append(a, .{ .target = try a.print("/repos/{s}/actions/runs/{d}", .{ repository, id }), .replies = try a.dupe(FakeGitHub.Reply, &.{run}) });
    }
    try routes.appendSlice(a, rest);
    return routes.items;
}

/// The routes of a release of `repository` already published at `tag`, its GitHub Release at
/// `page`, as a train finishing it reads them: the release, and the artifacts of each run its
/// tag names (`proved`), which offer it none.
pub fn finished(a: std.mem.Allocator, repository: []const u8, tag: []const u8, page: []const u8, proved: []const u64) ![]const FakeGitHub.Route {
    var routes: std.ArrayList(FakeGitHub.Route) = .empty;
    try routes.append(a, .{ .target = try a.print("/repos/{s}/releases/tags/{s}", .{ repository, tag }), .replies = try a.dupe(FakeGitHub.Reply, &.{.{ .status = .ok, .body = try a.print("{{\"id\":7,\"upload_url\":\"x\",\"html_url\":\"{s}\"}}", .{page}) }}) });
    for (proved) |id| try routes.appendSlice(a, try runArtifacts(a, repository, id, &.{}));
    return routes.items;
}

/// The routes publishing a release's GitHub Release in `repository` takes: no release at its tag
/// yet, then the one made, at `page`.
pub fn published(a: std.mem.Allocator, repository: []const u8, page: []const u8) ![]const FakeGitHub.Route {
    return a.dupe(FakeGitHub.Route, &.{
        .{ .target = try a.print("/repos/{s}/releases/tags/", .{repository}), .replies = &.{.{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" }} },
        .{ .target = try a.print("/repos/{s}/releases", .{repository}), .replies = try a.dupe(FakeGitHub.Reply, &.{.{ .status = .created, .body = try a.print("{{\"id\":7,\"upload_url\":\"x\",\"html_url\":\"{s}\"}}", .{page}) }}) },
    });
}

/// A zip of one file, `name`, stored: what GitHub serves an Actions artifact of one file as.
pub fn zipOfOne(a: std.mem.Allocator, name: []const u8, data: []const u8) ![]const u8 {
    var out: Io.Writer.Allocating = .init(a);
    const crc = std.hash.Crc32.hash(data);
    const size: u32 = @intCast(data.len);
    const name_len: u16 = @intCast(name.len);
    try out.writer.writeStruct(std.zip.LocalFileHeader{
        .signature = std.zip.local_file_header_sig,
        .version_needed_to_extract = 20,
        .flags = @bitCast(@as(u16, 0)),
        .compression_method = .store,
        .last_modification_time = 0,
        .last_modification_date = 0,
        .crc32 = crc,
        .compressed_size = size,
        .uncompressed_size = size,
        .filename_len = name_len,
        .extra_len = 0,
    }, .little);
    try out.writer.writeAll(name);
    try out.writer.writeAll(data);
    const at: u32 = @intCast(out.written().len);
    try out.writer.writeStruct(std.zip.CentralDirectoryFileHeader{
        .signature = std.zip.central_file_header_sig,
        .version_made_by = 20,
        .version_needed_to_extract = 20,
        .flags = @bitCast(@as(u16, 0)),
        .compression_method = .store,
        .last_modification_time = 0,
        .last_modification_date = 0,
        .crc32 = crc,
        .compressed_size = size,
        .uncompressed_size = size,
        .filename_len = name_len,
        .extra_len = 0,
        .comment_len = 0,
        .disk_number = 0,
        .internal_file_attributes = 0,
        .external_file_attributes = 0,
        .local_file_header_offset = 0,
    }, .little);
    try out.writer.writeAll(name);
    const directory: u32 = @intCast(out.written().len - at);
    try out.writer.writeStruct(std.zip.EndRecord{
        .signature = std.zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = 1,
        .record_count_total = 1,
        .central_directory_size = directory,
        .central_directory_offset = at,
        .comment_len = 0,
    }, .little);
    return out.written();
}

/// The package's build with a `dist` step: its program, `p-program`, the release's file.
pub const dist_build = gate_build[0 .. gate_build.len - "}\n".len] ++
    "    b.step(\"dist\", \"Build the release programs\").dependOn(&b.addInstallFile(b.path(\"lib.zig\"), \"dist/p-program\").step);\n}\n";

/// A plan as preflight writes one (`ci/plan.json`): each tier a dispatch runs, its jobs and what
/// each does. Its nightly runs every job the release tier runs beyond the ci tier's (the source
/// checks at the release bar, which are not the ci tier's of that name, and the ReleaseSafe test),
/// so the ci and nightly runs hold the release tier's jobs between them.
pub const hosted_plan =
    \\{
    \\  "schema_version": 1,
    \\  "workflow": "ci.yml",
    \\  "proof": "preflight-{tier}-{commit}",
    \\  "tiers": [
    \\    {"name": "ci", "dispatch": true, "at_once": {"jobs": 3, "macos": 1}, "jobs": [
    \\      {"name": "source checks", "os": "ubuntu-latest", "work": "961f787b0cd3443fbc7c456886ecd25749c0485c4ae9a02f10599b17dad9f944"},
    \\      {"name": "test (ubuntu-latest, Debug)", "os": "ubuntu-latest", "work": "0b8e9e995d8d77f1e4770f0f79665aee6f3f70247b3735422daba73df4c3096f"},
    \\      {"name": "test (macos-latest, Debug)", "os": "macos-latest", "work": "56af9e7ca9ebb14492e73910e3abf5d376eb2d130426a3c4393c4a921ef9f5fc"}
    \\    ]},
    \\    {"name": "release", "dispatch": true, "at_once": {"jobs": 3, "macos": 1}, "jobs": [
    \\      {"name": "source checks", "os": "ubuntu-latest", "work": "0b5b1d65423b947efd88cac1eac28cba5099bb18dd0e8912411135ed7b5b6fb0"},
    \\      {"name": "test (ubuntu-latest, Debug)", "os": "ubuntu-latest", "work": "0b8e9e995d8d77f1e4770f0f79665aee6f3f70247b3735422daba73df4c3096f"},
    \\      {"name": "test (macos-latest, ReleaseSafe)", "os": "macos-latest", "work": "8b3369944dd2a3fab39e32d1aeb1f763946a458ae3e6368a46432adc8f3a0860"}
    \\    ]},
    \\    {"name": "nightly", "dispatch": true, "at_once": {"jobs": 4, "macos": 1}, "jobs": [
    \\      {"name": "source checks", "os": "ubuntu-latest", "work": "0b5b1d65423b947efd88cac1eac28cba5099bb18dd0e8912411135ed7b5b6fb0"},
    \\      {"name": "test (macos-latest, ReleaseSafe)", "os": "macos-latest", "work": "8b3369944dd2a3fab39e32d1aeb1f763946a458ae3e6368a46432adc8f3a0860"},
    \\      {"name": "hardened-tsan", "os": "ubuntu-latest", "work": "750004ee23240dc5dbeba65d2ca20178757666094ea52457c26f8eddf846cab9"},
    \\      {"name": "fuzz", "os": "ubuntu-latest", "work": "93850b707585e404e4951a3ddc1f05a34b3d4f5fc081d616f46d8a2e8f1c8e68"}
    \\    ]}
    \\  ]
    \\}
    \\
;

/// The nightly's ReleaseSafe test in `hosted_plan`, with the comma after it: the release tier's, its
/// last job, has none.
pub const nightly_safe_job =
    \\      {"name": "test (macos-latest, ReleaseSafe)", "os": "macos-latest", "work": "8b3369944dd2a3fab39e32d1aeb1f763946a458ae3e6368a46432adc8f3a0860"},
;

/// A package on GitHub's build: `gate_build`, its `generate` step writing only the lines of the
/// manifest that pin (`pins_program`), as preflight's makes a caller that names only the commit
/// of the preflight a package pins: nothing of it follows from the package's version.
pub const hosted_build = gate_build[0..std.mem.find(u8, gate_build, "    const generated = ").?] ++
    \\    const pins = b.addExecutable(.{ .name = "pins", .root_module = b.createModule(.{ .root_source_file = b.path("pins.zig"), .target = b.graph.host }) });
    \\    const write_pins = b.addRunArtifact(pins);
    \\    write_pins.setCwd(b.path("."));
    \\    write_pins.has_side_effects = true;
    \\    b.step("generate", "Make what follows from the pins").dependOn(&write_pins.step);
    \\}
    \\
;

/// `hosted_build`'s generator: the manifest's `.url` and `.hash` lines into `pins.txt`.
pub const pins_program =
    \\const std = @import("std");
    \\pub fn main(init: std.process.Init) !void {
    \\    const io = init.io;
    \\    const a = init.arena.allocator();
    \\    const zon = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", a, .limited(1 << 20));
    \\    var out: std.ArrayList(u8) = .empty;
    \\    var lines = std.mem.splitScalar(u8, zon, '\n');
    \\    while (lines.next()) |line| if (std.mem.find(u8, line, ".url") != null or std.mem.find(u8, line, ".hash") != null) {
    \\        try out.appendSlice(a, line);
    \\        try out.append(a, '\n');
    \\    };
    \\    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "pins.txt", .data = out.items });
    \\}
    \\
;

/// `dir` on a remote named as GitHub names it (`git@github.com:o/<dir>.git`), which the ssh
/// stand-in reaches under its home, with `hosted_plan` committed and `hosted_build` its build:
/// the bare repository.
pub fn onGitHub(w: *World, dir: []const u8) ![]const u8 {
    const a = w.f.a;
    try w.f.tmp.dir.createDirPath(w.f.io, try a.print("{s}/ci", .{dir}));
    try w.f.write(dir, "ci/plan.json", hosted_plan);
    try w.f.write(dir, "build.zig", hosted_build);
    try w.f.write(dir, "pins.zig", pins_program);
    // What its generate step makes of its pins, which name none yet.
    try w.f.write(dir, "pins.txt", "");
    try w.git(dir, &.{ "add", "." });
    try w.git(dir, &.{ "commit", "--quiet", "-m", "Plan the runs on GitHub" });
    const home = try w.path("ssh-home");
    const bare = try std.Io.Dir.path.join(a, &.{ home, "o", try a.print("{s}.git", .{dir}) });
    try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", bare });
    try w.f.env.put("SSH_HOME", home);
    try w.f.env.put("BAY_POLL_SECONDS", "0");
    try w.git(dir, &.{ "remote", "set-url", "origin", try a.print("git@github.com:o/{s}.git", .{dir}) });
    try w.git(dir, &.{ "push", "--quiet", "--set-upstream", "origin", "main", "--tags" });
    return bare;
}

/// A tool's build as preflight's is: the package's gate, and `addGenerate`, which a member
/// developed with it calls from its development build, running the tool's own generator over
/// the member's config, as preflight's `generate` reads ci/preflight.json.
pub const tool_build = gate_build ++
    \\pub fn addGenerate(b: *std.Build, package: *std.Build) void {
    \\    const own = b.dependencyFromBuildZig(@This(), .{}).builder;
    \\    const exe = b.addExecutable(.{ .name = "generate", .root_module = b.createModule(.{ .root_source_file = own.path("generate.zig"), .target = b.graph.host }) });
    \\    const run = b.addRunArtifact(exe);
    \\    run.setCwd(package.path("."));
    \\    run.has_side_effects = true;
    \\    b.step("generate", "Make what follows from the pins").dependOn(&run.step);
    \\}
    \\
;

/// The tool's generator, refusing every key of ci/preflight.json it does not know. It reads
/// with std.json, not strand: it is the fixture package's own program, built with std alone,
/// as a package's generator may be, and bay never runs it but through `zig build generate`.
pub fn toolGenerator(a: std.mem.Allocator, known: []const u8) ![]const u8 {
    return a.print(
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {{
        \\    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, "ci/preflight.json", init.arena.allocator(), .limited(1 << 16));
        \\    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, init.arena.allocator(), text, .{{}});
        \\    for (parsed.object.keys()) |key| {{
        \\        for ([_][]const u8{{ {s} }}) |name| {{
        \\            if (std.mem.eql(u8, key, name)) break;
        \\        }} else {{
        \\            std.debug.print("generate: unknown key \"{{s}}\" in ci/preflight.json\n", .{{key}});
        \\            std.process.exit(1);
        \\        }}
        \\    }}
        \\}}
        \\
    , .{known});
}
