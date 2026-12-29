//! Packages fetched with the system's git: every pin at a commit, over https
//! (`bring`) as over `git+ssh://`, which Zig's own fetch cannot reach and git
//! does with the keys and agent the person has set up, as Go fetches private
//! modules, and `git+file://`, a repository on disk. git gives up a connection
//! gone silent (`fetching`), which Zig's fetch waits on for good.
//!
//! The commit's tree is written blob for blob as git stores it, with no
//! line-ending or filter conversion, hashed as Zig hashes it, the hash Zig
//! gives the same commit fetched over https, and kept in Zig's cache
//! (zig_store.zig), where every build then finds it and never fetches it.
const std = @import("std");
const aegis = @import("aegis");
const intake = @import("intake.zig");
const network = @import("network.zig");
const download = @import("download.zig");
const proxy = @import("proxy.zig");
const Io = std.Io;
const say = @import("say.zig");
const toolchain = @import("toolchain.zig");
const dirs = @import("dirs.zig");
const zig_store = @import("zig_store.zig");
const tree = @import("tree.zig");

/// What git, and the ssh or curl it reaches a remote through, say where the remote was never
/// reached: a name not looked up, a connection refused, reset or timed out, or closed before
/// ssh's greeting. Read under `LC_ALL=C` (`run`), so the words are these. A refusal the remote
/// gives (permission denied, no such repository, a push rejected) is none of them: git says
/// "Could not read from remote repository" after both kinds, so only what came before it tells
/// them apart. The one list for every git bay runs.
const unreached_messages = [_][]const u8{
    "ssh: connect to host",
    "Could not resolve hostname",
    "Could not resolve host:",
    "Failed to connect to",
    "Connection reset",
    "Connection timed out",
    "Connection closed by remote host",
    "kex_exchange_identification",
};

/// What git, and the curl or ssh it reads a remote through, say of a connection that went silent
/// and was given up as `fetching` has them: read under `LC_ALL=C` too.
const silent_messages = [_][]const u8{
    // curl's, under git's low-speed limit.
    "Operation too slow",
    // ssh's, its keep-alives unanswered: "Timeout, server github.com not responding."
    "Timeout, server ",
    // bay's own (`Ask.once`), where git had been sent nothing.
    unheard_message,
};

const unheard_message = "nothing came from the remote";

/// Whether git's `stderr` says the remote it had reached went silent (`silent_messages`).
fn silenced(stderr: []const u8) bool {
    for (silent_messages) |message| if (std.mem.find(u8, stderr, message) != null) return true;
    return false;
}

/// Whether git's `stderr` says it never reached the remote (`unreached_messages`).
pub fn unreached(stderr: []const u8) bool {
    for (unreached_messages) |message| if (std.mem.find(u8, stderr, message) != null) return true;
    return false;
}

/// The line of git's `stderr` that says why the remote was not reached or went silent, for one
/// that says so (`unreached`, `silenced`), without git's own `fatal: `.
fn whyUnreached(stderr: []const u8) []const u8 {
    var lines = std.mem.tokenizeAny(u8, stderr, "\r\n");
    while (lines.next()) |line| if (unreached(line) or silenced(line)) return if (std.mem.startsWith(u8, line, "fatal: ")) line["fatal: ".len..] else line;
    return "the remote was not reached";
}

/// Whether git's `stderr` says the remote's name was not found: curl's words and ssh's.
fn unnamed(stderr: []const u8) bool {
    return std.mem.find(u8, stderr, "Could not resolve host") != null;
}

/// What a git tells the programs it runs (a hook, an alias, `rebase --exec`) of the repository
/// it is in, each of which a git run by them takes over the directory it is run in.
const repository_variables = [_][]const u8{
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_IMPLICIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_QUARANTINE_PATH",
    "GIT_SHALLOW_FILE",
    "GIT_GRAFT_FILE",
    "GIT_REPLACE_REF_BASE",
    "GIT_NAMESPACE",
    "GIT_PREFIX",
};

/// The environment of every git bay runs: `environ` without `repository_variables`, so each git
/// is in the repository bay runs it in, whatever git bay was itself run by; with `LC_ALL=C`, so
/// what git says is in the words `unreached` reads; and with no way to ask for a credential, as
/// Go's `cmd/go` runs git: `GIT_TERMINAL_PROMPT=0` stops git's own prompt and
/// `GCM_INTERACTIVE=never` Git Credential Manager's. A remote that wants a credential no helper
/// gives fails at once with git's own error, rather than waiting on a prompt in a terminal bay
/// may not have, or on a person mid-run.
pub fn environment(a: std.mem.Allocator, environ: *const std.process.Environ.Map) !*std.process.Environ.Map {
    const plain = try a.create(std.process.Environ.Map);
    plain.* = try environ.clone(a);
    for (repository_variables) |name| _ = plain.swapRemove(name);
    try plain.put("LC_ALL", "C");
    try plain.put("GIT_TERMINAL_PROMPT", "0");
    try plain.put("GCM_INTERACTIVE", "never");
    // git reads no_proxy as curl does and proxies the loopback it does not name; bay never
    // proxies the loopback (`proxy.bypassed`), so neither does the git it runs.
    const no_proxy = try proxy.withLoopback(a, proxy.list(environ));
    try plain.put("no_proxy", no_proxy);
    try plain.put("NO_PROXY", no_proxy);
    return plain;
}

/// What every git that fetches only what bay reads (a pin, its tags, a pin's history, a gate
/// machine's bundle) is given beside `environment`'s: an ssh that asks nothing either, as Go's
/// `cmd/go` fetches a module. Where the person names no ssh of their own (`GIT_SSH`,
/// `GIT_SSH_COMMAND`, or git's `core.sshCommand` outside a repository's own configuration), git's
/// is `ssh -o ControlMaster=no -o BatchMode=yes` and the deadlines below: a key that wants its
/// passphrase, or a host not yet known, fails at once with ssh's error rather than asking, and no
/// shared connection is left behind. A release's fetch and push of the person's own remote keep ssh as the person has it,
/// which may ask for their passphrase.
///
/// A connection that brings nothing for the network's silence (`network.Settings.silence`) is given up, and the fetch run
/// again (`run`): over https by git's low-speed limit, where the person's environment sets none,
/// over the ssh bay names by its keep-alives, and over either by bay where nothing came at all
/// (`listens`). A server that answers ssh's keep-alives and sends nothing else once it has begun is
/// stopped at the network's whole bound (`network.Settings.timeout`).
pub fn fetching(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) !*const std.process.Environ.Map {
    const silence = (try network.Settings.read(io, environ)).silence();
    const reads = try unsilent(a, environ, silence);
    if (environ.get("GIT_SSH") != null or environ.get("GIT_SSH_COMMAND") != null) return reads;
    // Each value of `core.sshCommand` with where it is set: one in the system's, the person's or
    // a `-c` given to git applies to every git bay runs; a repository's own is that repository's.
    const ran = try run(a, io, environ, null, &.{ "git", "config", "--show-scope", "--get-all", "core.sshCommand" });
    if (ran.term == .exited and ran.term.exited == 0) {
        var lines = std.mem.tokenizeAny(u8, ran.stdout.readForParse(), "\r\n");
        while (lines.next()) |line| for ([_][]const u8{ "system\t", "global\t", "command\t" }) |scope| {
            if (std.mem.startsWith(u8, line, scope)) return reads;
        };
    }
    try reads.put("GIT_SSH_COMMAND", try sshCommand(a, silence));
    return reads;
}

/// `environ` with git's low-speed limit at `silence`, over https and http, where the person sets none.
fn unsilent(a: std.mem.Allocator, environ: *const std.process.Environ.Map, silence: intake.Wait) !*std.process.Environ.Map {
    const reads = try a.create(std.process.Environ.Map);
    reads.* = try environ.clone(a);
    if (environ.get("GIT_HTTP_LOW_SPEED_LIMIT") == null and environ.get("GIT_HTTP_LOW_SPEED_TIME") == null) {
        try reads.put("GIT_HTTP_LOW_SPEED_LIMIT", "1");
        try reads.put("GIT_HTTP_LOW_SPEED_TIME", try a.print("{d}", .{secondsOf(silence)}));
    }
    return reads;
}

/// The ssh bay names for a git: it asks nothing and gives a connection up after `silence`.
fn sshCommand(a: std.mem.Allocator, silence: intake.Wait) error{OutOfMemory}![]const u8 {
    const seconds = secondsOf(silence);
    return a.print("ssh -o ControlMaster=no -o BatchMode=yes -o ConnectTimeout={d} -o ServerAliveInterval={d} -o ServerAliveCountMax=4", .{ seconds, @max(seconds / 4, 1) });
}

/// `wait` as git and ssh take one, in whole seconds and never none, which is no limit to them.
fn secondsOf(wait: intake.Wait) u32 {
    return @max(wait.convertClamped(.second, u32, .down).raw(), 1);
}

/// The commands of git that reach a remote.
const Reach = enum { fetch, @"ls-remote", push };

/// The command of the git `argv` where it is one that reaches a remote.
fn reach(argv: []const []const u8) ?Reach {
    var at: usize = 1;
    while (at < argv.len) : (at += 1) {
        const arg = argv[at];
        // Its own options before the command, two of which take what follows.
        if (std.mem.eql(u8, arg, "-C") or std.mem.eql(u8, arg, "-c")) at += 1 else if (!std.mem.startsWith(u8, arg, "-")) return std.meta.stringToEnum(Reach, arg);
    }
    return null;
}

/// The URL a git that reaches a remote is given; null for a remote it names otherwise.
fn urlIn(argv: []const []const u8) ?[]const u8 {
    for (argv) |arg| if (std.mem.find(u8, arg, "://") != null) return arg;
    return null;
}

test "the command of a git that reaches a remote is read past git's own options, and is no argument's or folder's name" {
    try std.testing.expectEqual(.fetch, reach(&.{ "git", "-C", "push", "--git-dir=.", "fetch", "--quiet", "https://example.org/r" }).?);
    try std.testing.expectEqual(.@"ls-remote", reach(&.{ "git", "-c", "a.b=c", "ls-remote", "origin" }).?);
    try std.testing.expectEqual(.push, reach(&.{ "git", "push", "origin" }).?);
    for ([_][]const []const u8{ &.{ "git", "show-ref", "fetch" }, &.{ "git", "-C", "fetch", "init" }, &.{ "git", "-C" }, &.{"git"}, &.{} }) |argv| try std.testing.expectEqual(null, reach(argv));
    try std.testing.expectEqualStrings("ssh://git@example.org/r", urlIn(&.{ "git", "fetch", "--depth", "1", "ssh://git@example.org/r", "main" }).?);
    try std.testing.expectEqual(null, urlIn(&.{ "git", "fetch", "origin" }));
}

/// How long the git `argv`, run with `environ` (`fetching`), may be sent nothing at all: git's own
/// limit counts from a connection opened, and the system waits minutes for one that never opens.
/// Null for a git that reads no remote, for an ssh that is not `ours` (`sshCommand`) but the person's own, which
/// may ask them for a passphrase meanwhile, and where git's limit is set to none or its packets are traced already.
fn listens(environ: *const std.process.Environ.Map, argv: []const []const u8, ours: []const u8) ?intake.Wait {
    const command = reach(argv) orelse return null;
    if (command == .push or environ.get("GIT_TRACE_PACKET") != null) return null;
    const over = for (argv) |arg| {
        if (std.mem.startsWith(u8, arg, "https://") or std.mem.startsWith(u8, arg, "http://")) break true;
        if (std.mem.startsWith(u8, arg, "ssh://")) break std.mem.eql(u8, environ.get("GIT_SSH_COMMAND") orelse "", ours);
    } else false;
    if (!over) return null;
    const seconds = std.fmt.parseUnsigned(u32, environ.get("GIT_HTTP_LOW_SPEED_TIME") orelse return null, 10) catch return null;
    if (seconds == 0) return null;
    return aegis.units.Duration(.second, u32).fromRaw(seconds).convertClamped(.millisecond, u32, .exact);
}

test "a git is held to being sent something where it reads a remote bay reaches for it, and to git's own limit" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    const url = "https://example.org/r";
    const ours = "ssh -o BatchMode=yes";
    try std.testing.expectEqual(null, listens(&environ, &.{ "git", "fetch", url }, ours));
    try environ.put("GIT_HTTP_LOW_SPEED_TIME", "60");
    try std.testing.expectEqual(intake.Wait.literal("60s"), listens(&environ, &.{ "git", "-C", "d", "fetch", url, "main" }, ours).?);
    try std.testing.expectEqual(intake.Wait.literal("60s"), listens(&environ, &.{ "git", "ls-remote", url }, ours).?);
    for ([_][]const []const u8{ &.{ "git", "push", url }, &.{ "git", "init", "d" }, &.{ "git", "fetch", "file:///r" }, &.{ "git", "ls-remote", "ssh://git@example.org/r" } }) |argv| try std.testing.expectEqual(null, listens(&environ, argv, ours));
    try environ.put("GIT_SSH_COMMAND", ours);
    try std.testing.expectEqual(intake.Wait.literal("60s"), listens(&environ, &.{ "git", "ls-remote", "ssh://git@example.org/r" }, ours).?);
    try environ.put("GIT_HTTP_LOW_SPEED_TIME", "0");
    try std.testing.expectEqual(null, listens(&environ, &.{ "git", "fetch", url }, ours));
}

/// `argv`, a git, run with `environ` as every git bay runs (`environment`); in `cwd` when given;
/// stopped at the network's bound as a request is, and saying meanwhile what it waits for
/// (`network.Waiting`). Run again, as a request is asked again
/// (`download.retriedOn`), while it says it never reached the remote: a push that never reached
/// it changed nothing there, and run again pushes the same commit. One that reached it and was cut
/// off by its silence is run again too, but for a push, which may have arrived. Any other failure, a
/// refusal among them, is the outcome at once. The last run's outcome; one that did not end within
/// the bound is said and never run again.
pub fn run(a: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map, cwd: ?[]const u8, argv: []const []const u8) !intake.Ran {
    return runTried(a, io, environ, cwd, argv, .{});
}

/// `run`, asked again as `retry` says.
fn runTried(a: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map, cwd: ?[]const u8, argv: []const []const u8, retry: download.Retry) !intake.Ran {
    const plain = try environment(a, environ);
    const settings: network.Settings = try .read(io, environ);
    const command = reach(argv);
    if (command != null) try settings.reach(io, if (urlIn(argv)) |url| try network.shown(a, url) else "a git's remote");
    const Ask = struct {
        a: std.mem.Allocator,
        io: Io,
        options: std.process.RunOptions,
        /// Whether it changes the remote.
        pushes: bool,
        /// Where git writes what comes of the remote, and how long it may be nothing (`listens`).
        heard: ?intake.Heard,
        /// How long it may take in all.
        timeout: intake.Wait,
        /// What is said of it while it runs, where it reaches a remote.
        waiting: ?network.Waiting,
        ran: intake.Ran = undefined,

        pub fn once(ask: *@This()) !void {
            var telling: Io.Group = .init;
            defer telling.cancel(ask.io);
            if (ask.waiting) |waiting| telling.concurrent(ask.io, network.Waiting.tell, .{ waiting, ask.io }) catch |err| switch (err) {
                error.ConcurrencyUnavailable => try say.note(ask.io, "{f}", .{waiting}),
            };
            ask.ran = (if (ask.heard) |heard| heard: {
                Io.Dir.cwd().deleteFile(ask.io, heard.file) catch |err| if (err != error.FileNotFound) return err;
                break :heard intake.runHeard(ask.a, ask.io, ask.options, ask.timeout, heard);
            } else intake.runWithin(ask.a, ask.io, ask.options, ask.timeout)) catch |err| switch (err) {
                error.Unheard => {
                    ask.ran = .{ .term = .{ .exited = 128 }, .stdout = .init(""), .stderr = .init(try ask.a.print("fatal: {s} within {f}", .{ unheard_message, ask.heard.?.within })) }; // safe: only a git listened to is unheard
                    return error.Unreached;
                },
                // The deadline is the request's whole wait: it is not waited again.
                error.Timeout => return error.RemoteTimeout,
                else => |e| return e,
            };
            const ended = ask.ran.term == .exited and ask.ran.term.exited == 0;
            const said = ask.ran.stderr.readForParse();
            if (!ended and unnamed(said)) return error.Unnamed;
            if (!ended and (unreached(said) or (!ask.pushes and silenced(said)))) return error.Unreached;
        }

        /// Says why the remote is asked again, in git's words, before the wait.
        pub fn waits(ask: *@This(), _: anyerror) !void {
            try say.note(ask.io, "git: {s}: asking again", .{whyUnreached(ask.ran.stderr.readForParse())});
        }

        pub fn again(err: anyerror) bool {
            return err == error.Unreached or err == error.Unnamed;
        }
    };
    const remote = if (urlIn(argv)) |url| try network.shown(a, url) else "its remote";
    const what = if (command) |known| try a.print("git {t}", .{known}) else "git";
    const heard: ?intake.Heard = if (listens(plain, argv, try sshCommand(a, settings.silence()))) |within| heard: {
        const data = try dirs.data(io, a, environ);
        try Io.Dir.cwd().createDirPath(io, data);
        var name: [8]u8 = undefined;
        io.random(&name);
        const file = try std.Io.Dir.path.join(a, &.{ data, try a.print("heard-{x}", .{name}) });
        try plain.put("GIT_TRACE_PACKET", file);
        break :heard .{ .file = file, .within = within };
    } else null;
    var ask: Ask = .{ .a = a, .io = io, .pushes = command == .push, .heard = heard, .timeout = settings.timeout, .waiting = if (command != null) .{ .what = what, .remote = remote, .timeout = settings.timeout } else null, .options = .{
        .argv = argv,
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
        .environ_map = plain,
        .stdout_limit = .limited(256 << 20),
        .stderr_limit = .limited(1 << 20),
    } };
    const asked = download.retriedOn(io, retry, &ask, Ask.again);
    if (heard) |it| try unheard(io, it.file);
    asked catch |err| switch (err) {
        error.Unreached, error.Unnamed => {},
        error.RemoteTimeout => try say.fail(io, "{s} did not finish within {f} for {s}; {s} sets how long it may take", .{ what, settings.timeout, remote, network.timeout_variable }),
        else => |e| return e,
    };
    return ask.ran;
}

/// Removes `file`, where a git wrote what came of its remote, however that git ended: a cancel
/// waits for it, and stays its caller's to see. One that cannot be removed is named, since it holds
/// what the remote listed.
fn unheard(io: Io, file: []const u8) Io.Writer.Error!void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    Io.Dir.cwd().deleteFile(io, file) catch |err| switch (err) {
        // Of a git that never began.
        error.FileNotFound => {},
        else => |e| try say.note(io, "{s} holds what a remote listed and could not be removed: {t}", .{ file, e }),
    };
}

test "what a git wrote of its remote is removed though a cancel comes, which its caller still sees" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "heard", .data = "refs" });
    const file = try std.Io.Dir.path.join(arena.allocator(), &.{ try tmp.dir.realPathFileAlloc(io, ".", arena.allocator()), "heard" });
    const Canceled = struct {
        fn run(on: Io, path: []const u8) anyerror!void {
            // The cancel has come, and nothing has taken it yet.
            on.sleep(.fromSeconds(60), .awake) catch |err| switch (err) {
                error.Canceled => on.recancel(),
            };
            try unheard(on, path);
            try std.testing.expectError(error.Canceled, on.checkCancel());
        }
    };
    var task = try io.concurrent(Canceled.run, .{ io, file });
    try task.cancel(io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "heard", .{}));
    // Nothing there is as good.
    try unheard(io, file);
}

/// Whether `url` is one git alone reaches, and Zig's own fetch does not.
pub fn handles(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "git+ssh://") or std.mem.startsWith(u8, url, "git+file://");
}

/// The forges that serve a repository at one path over SSH and over https, to anyone who may
/// read it: what Go's `cmd/go` resolves by the host alone.
const forges = [_][]const u8{ "github.com", "gitlab.com", "codeberg.org", "bitbucket.org" };

/// The URL a manifest records for `url`, a pin bay fetched: a forge's repository fetched over
/// SSH (`git+ssh://[user@]<forge>/<path>`) as its public `git+https://<forge>/<path>`, which
/// every consumer and every hosted job fetches without the keys that fetched it here, as Go
/// records a module's path and leaves the transport to the machine. The commit, and so the
/// hash, are the same either way. Any other URL as it is: another host's SSH path has no
/// https form bay can know.
pub fn public(a: std.mem.Allocator, url: []const u8) ![]const u8 {
    const scheme = "git+ssh://";
    if (!std.mem.startsWith(u8, url, scheme)) return url;
    const rest = url[scheme.len..];
    const slash = std.mem.findScalar(u8, rest, '/') orelse return url;
    const authority = rest[0..slash];
    const host = authority[if (std.mem.findScalar(u8, authority, '@')) |at| at + 1 else 0..];
    for (forges) |forge| {
        if (std.ascii.eqlIgnoreCase(host, forge)) return a.print("git+https://{s}{s}", .{ forge, rest[slash..] });
    }
    return url;
}

test "a forge's repository fetched over SSH is recorded by its public https URL, any other remote as it is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const commit = "5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    try std.testing.expectEqualStrings("git+https://github.com/o/r#" ++ commit, try public(a, "git+ssh://git@github.com/o/r#" ++ commit));
    try std.testing.expectEqualStrings("git+https://github.com/o/r.git?ref=v1.0.0#" ++ commit, try public(a, "git+ssh://git@GitHub.com/o/r.git?ref=v1.0.0#" ++ commit));
    try std.testing.expectEqualStrings("git+https://codeberg.org/o/r#" ++ commit, try public(a, "git+ssh://codeberg.org/o/r#" ++ commit));
    // Another host, or a forge reached on another port, has no https form bay can know.
    for ([_][]const u8{ "git+ssh://git@example.org/o/r#" ++ commit, "git+ssh://git@github.com:2222/o/r#" ++ commit, "git+file:///srv/r#" ++ commit, "git+https://github.com/o/r#" ++ commit }) |url| try std.testing.expectEqualStrings(url, try public(a, url));
}

/// A pinned URL's parts: `git+<repository>?ref=<ref>#<fragment>`.
pub const Parts = struct {
    repository: []const u8,
    ref: ?[]const u8,
    /// A commit, or a ref to resolve when no `?ref=` came with it.
    fragment: ?[]const u8,
};

pub fn parts(url: []const u8) Parts {
    const rest = url["git+".len..];
    const end = std.mem.findAny(u8, rest, "?#") orelse rest.len;
    var result: Parts = .{ .repository = rest[0..end], .ref = null, .fragment = null };
    const hash = std.mem.findScalar(u8, rest, '#');
    if (hash) |at| result.fragment = rest[at + 1 ..];
    if (std.mem.find(u8, rest[0 .. hash orelse rest.len], "?ref=")) |at| result.ref = rest[at + "?ref=".len .. hash orelse rest.len];
    return result;
}

/// The tag `ref` names, given whole (`refs/tags/v1.2.0`) or short; a short name may be a
/// branch's, which only the repository's own tags tell apart.
pub fn tagIn(ref: []const u8) []const u8 {
    const under = "refs/tags/";
    return if (std.mem.startsWith(u8, ref, under)) ref[under.len..] else ref;
}

/// What a fetch pinned: the URL as Zig records one, with the ref followed and
/// the commit it named, and the package's hash.
pub const Fetched = struct { url: []const u8, hash: []const u8 };

/// How a git asks for a repository a package comes from: where, and with what environment.
const Asked = struct { url: []const u8, environ: *const std.process.Environ.Map };

/// `repository`, a package's, as the machine's settings have it reached (network.zig): from the
/// mirror that stands for it, and as whoever that host's token says. The token is a header set for
/// this one URL, in the environment of this one git: in no argument, which every program on the
/// machine may read, and in no repository's configuration; the other hosts' are not given it. A git
/// that carries one follows no redirect, as it would take the header along, and traces it to no one,
/// so it is given where its host has the repository now (`servedAt`). What is recorded of the
/// repository, and shown, is the repository.
fn askedOf(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, repository: []const u8) !Asked {
    const settings: network.Settings = try .read(io, environ);
    const placed = try settings.place(a, repository);
    const plain = try network.withoutTokens(a, environ);
    const authorization = try settings.authorization(a, placed) orelse return .{ .url = placed, .environ = plain };
    const url = if (settings.offline) placed else try servedAt(io, a, environ, placed, authorization);
    const known = try a.create(std.process.Environ.Map);
    known.* = try plain.clone(a);
    try configure(a, known, &.{
        .{ try a.print("http.{s}.extraHeader", .{url}), try a.print("Authorization: {s}", .{authorization}) },
        .{ try a.print("http.{s}.followRedirects", .{url}), "false" },
    });
    try known.put("GIT_TRACE_REDACT", "1");
    return .{ .url = url, .environ = known };
}

/// Where the host of `url` has that repository: a forge answers for `/owner/repo` at
/// `/owner/repo.git`, or for one renamed at its new name, by a redirect of the first request git
/// makes, which bay follows in its place. `url` as it is where the host redirects it to another,
/// refuses it or does not answer: git then says so.
fn servedAt(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, url: []const u8, authorization: []const u8) ![]const u8 {
    const listing = "/info/refs?service=git-upload-pack";
    var client: download.Client = try .init(a, io, environ);
    defer client.deinit();
    const at = try download.landed(&client, a, try a.print("{s}{s}", .{ std.mem.trimEnd(u8, url, "/"), listing }), authorization) orelse return url;
    return std.mem.cutSuffix(u8, at, listing) orelse url;
}

/// Adds `settings`, each a name of git's configuration and its value, to what `environ` gives a git:
/// after whatever it gives already, as git takes the last.
fn configure(a: std.mem.Allocator, environ: *std.process.Environ.Map, settings: []const [2][]const u8) !void {
    var set: u32 = std.fmt.parseInt(u16, environ.get("GIT_CONFIG_COUNT") orelse "", 10) catch 0;
    for (settings) |one| {
        try environ.put(try a.print("GIT_CONFIG_KEY_{d}", .{set}), one[0]);
        try environ.put(try a.print("GIT_CONFIG_VALUE_{d}", .{set}), one[1]);
        set += 1;
    }
    try environ.put("GIT_CONFIG_COUNT", try a.print("{d}", .{set}));
}

test "a git is given its host's token for the one URL it asks, after the settings it has, and no other host's" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("GIT_CONFIG_COUNT", "1");
    try environ.put("GIT_CONFIG_KEY_0", "a.b");
    try environ.put("GIT_CONFIG_VALUE_0", "c");
    // No host of these is asked where it has the repository.
    try environ.put(network.offline_variable, "1");
    const plain = try askedOf(io, a, &environ, "https://example.org/o/r");
    try std.testing.expect(plain.environ == &environ);
    try environ.put("BAY_TOKEN_EXAMPLE_ORG", "me:secret");
    try environ.put("BAY_TOKEN_EXAMPLE_NET", "other");
    const known = try askedOf(io, a, &environ, "https://example.org/o/r");
    try std.testing.expectEqualStrings("https://example.org/o/r", known.url);
    for ([_][2][]const u8{
        .{ "GIT_CONFIG_COUNT", "3" },
        .{ "GIT_CONFIG_KEY_0", "a.b" },
        .{ "GIT_CONFIG_KEY_1", "http.https://example.org/o/r.extraHeader" },
        .{ "GIT_CONFIG_VALUE_1", "Authorization: Basic bWU6c2VjcmV0" },
        .{ "GIT_CONFIG_KEY_2", "http.https://example.org/o/r.followRedirects" },
        .{ "GIT_CONFIG_VALUE_2", "false" },
        .{ "GIT_TRACE_REDACT", "1" },
    }) |case| try std.testing.expectEqualStrings(case[1], known.environ.get(case[0]).?);
    const other = try askedOf(io, a, &environ, "https://example.com/o/r");
    try std.testing.expectEqualStrings("1", other.environ.get("GIT_CONFIG_COUNT").?);
    for ([_]Asked{ known, other }) |asked| for ([_][]const u8{ "BAY_TOKEN_EXAMPLE_ORG", "BAY_TOKEN_EXAMPLE_NET" }) |name| try std.testing.expectEqual(null, asked.environ.get(name));
}

test "a git with a token is given the URL its host redirects the repository to, and never another host's" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var forge: download.Loopback = try .init(io);
    defer forge.deinit(io);
    const url = try forge.url(a);
    var environ: std.process.Environ.Map = .init(a);
    try environ.put(try a.print("BAY_TOKEN_127_0_0_1_{s}", .{url["http://127.0.0.1:".len..]}), "t0ken");
    const moved = try a.print("HTTP/1.1 301 Moved\r\nlocation: {s}/r.git/info/refs?service=git-upload-pack\r\ncontent-length: 0\r\nconnection: close\r\n\r\n", .{url});
    const away = try a.print("HTTP/1.1 301 Moved\r\nlocation: http://localhost:{s}/r.git/info/refs?service=git-upload-pack\r\ncontent-length: 0\r\nconnection: close\r\n\r\n", .{url["http://127.0.0.1:".len..]});
    const found = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok";
    const refused = "HTTP/1.1 401 Unauthorized\r\ncontent-length: 0\r\nconnection: close\r\n\r\n";
    const repository = try a.print("{s}/r", .{url});
    const Forge = struct {
        fn answer(server: *download.Loopback, answers: []const []const u8) void {
            for (answers) |one| server.answer(std.testing.io, one);
        }
    };
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{found}, "/r" },
        .{ &.{ moved, found }, "/r.git" },
        .{ &.{ away, found }, "/r" },
        .{ &.{refused}, "/r" },
    }) |case| {
        const thread = try std.Thread.spawn(.{}, Forge.answer, .{ &forge, case[0] });
        const asked = askedOf(io, a, &environ, repository);
        thread.join();
        const wanted = try a.print("{s}{s}", .{ url, case[1] });
        try std.testing.expectEqualStrings(wanted, (try asked).url);
        try std.testing.expectEqualStrings(try a.print("http.{s}.extraHeader", .{wanted}), (try asked).environ.get("GIT_CONFIG_KEY_0").?);
    }
}

/// Fetches `url` at its commit into Zig's cache through a directory under
/// `scratch`; the recorded URL names the commit.
pub fn fetch(io: Io, a: std.mem.Allocator, given: *const std.process.Environ.Map, zig: []const u8, scratch: []const u8, url: []const u8) !Fetched {
    const environ = try fetching(io, a, given);
    const p = parts(url);
    // A commit is taken as it is; a ref is followed to the commit it names now,
    // and recorded as Zig records one.
    var ref: ?[]const u8 = p.ref;
    var commit: []const u8 = undefined;
    if (p.fragment != null and isCommit(p.fragment.?)) {
        commit = p.fragment.?;
    } else {
        if (p.fragment) |fragment| ref = fragment;
        commit = try resolve(io, a, environ, p.repository, ref orelse "HEAD");
    }
    const repository = try std.Io.Dir.path.join(a, &.{ scratch, "repository" });
    const files = try std.Io.Dir.path.join(a, &.{ scratch, "tree" });
    try Io.Dir.cwd().deleteTree(io, scratch);
    try Io.Dir.cwd().createDirPath(io, files);
    _ = try git(io, a, environ, null, &.{ "init", "--quiet", "--bare", repository });
    const from = try askedOf(io, a, environ, p.repository);
    _ = try git(io, a, from.environ, repository, &.{ "fetch", "--quiet", "--depth", "1", from.url, commit });
    try checkout(io, a, environ, repository, commit, files);
    // Hashed and kept in Zig's store by bay itself, as Zig's build keeps a package
    // (zig_store.zig), where Zig looks for what it never fetches.
    const hashed = zig_store.hashTree(io, a, files) catch |err|
        try say.fail(io, "{s} at {s} is not a package Zig can hash: {t}", .{ p.repository, commit, err });
    try zig_store.place(io, a, try toolchain.globalCache(io, a, zig), files, hashed.hash);
    try Io.Dir.cwd().deleteTree(io, scratch);
    return .{
        .url = if (ref) |name| try a.print("git+{s}?ref={s}#{s}", .{ p.repository, name, commit }) else try a.print("git+{s}#{s}", .{ p.repository, commit }),
        .hash = hashed.hash,
    };
}

/// The package at `commit` of the repository whose git directory is `repository`, a clone on this
/// machine, kept in Zig's cache at `global` through a directory at `scratch`, as a fetch of that
/// commit from its remote keeps it (`fetch`), and the hash it has: for a commit no remote holds
/// yet, which nothing could fetch.
pub fn placeFrom(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, global: []const u8, scratch: []const u8, repository: []const u8, commit: []const u8) ![]const u8 {
    try Io.Dir.cwd().deleteTree(io, scratch);
    try Io.Dir.cwd().createDirPath(io, scratch);
    try checkout(io, a, environ, repository, commit, scratch);
    const hashed = zig_store.hashTree(io, a, scratch) catch |err|
        try say.fail(io, "{s} at {s} is not a package Zig can hash: {t}", .{ repository, commit, err });
    try zig_store.place(io, a, global, scratch, hashed.hash);
    try Io.Dir.cwd().deleteTree(io, scratch);
    return hashed.hash;
}

/// What became of a pin git was to bring (`bring`).
pub const Brought = union(enum) {
    /// In Zig's cache, at the hash it hashes to; `tree` is the package, in the scratch directory.
    placed: struct { hash: []const u8, tree: []const u8 },
    /// Not git's to bring: no git is here, or the URL names no commit.
    not_here,
    /// Zig's to fetch after all, and why.
    declined: []const u8,
};

/// The package a `git+https://` (or `git+http://`) `url` pins at a commit, fetched with git, as
/// `anyone` may read it, and kept in Zig's cache at `global` where it hashes to `hash`, or to anything where
/// that is null. Whatever keeps git from it that is not the network (no git, a server that gives no
/// commit by its id, a tree this disk cannot hold, another hash) leaves it to Zig, whose fetch
/// judges the pin. A remote never reached or gone silent, asked `download.package_retry`'s tries, is the end
/// of it: Zig would wait on the same one.
pub fn bring(io: Io, a: std.mem.Allocator, given: *const std.process.Environ.Map, global: []const u8, scratch: []const u8, url: []const u8, hash: ?[]const u8) !Brought {
    const p = parts(url);
    const commit = p.fragment orelse return .not_here;
    if (!isCommit(commit)) return .not_here;
    if (!try present(io, a, given)) return .not_here;
    const environ = try anyone(io, a, given);
    const repository = try std.Io.Dir.path.join(a, &.{ scratch, "repository" });
    const files = try std.Io.Dir.path.join(a, &.{ scratch, "tree" });
    try Io.Dir.cwd().deleteTree(io, scratch);
    try Io.Dir.cwd().createDirPath(io, files);
    try Io.Dir.cwd().createDirPath(io, repository);
    const made = try status(io, a, environ, repository, &.{ "init", "--quiet", "--bare" });
    if (made.code != 0) return .{ .declined = try a.print("git could not make a repository for it ({s})", .{lastLine(made.stderr)}) };
    const from = try askedOf(io, a, environ, p.repository);
    const fetched = try status(io, a, from.environ, repository, &.{ "fetch", "--quiet", "--no-tags", "--depth", "1", from.url, commit });
    if (fetched.code != 0) {
        if (!unreached(fetched.stderr) and !silenced(fetched.stderr)) return .{ .declined = try a.print("git could not fetch it ({s})", .{lastLine(fetched.stderr)}) };
        try say.relay(io, fetched.stderr);
        if (unnamed(fetched.stderr)) try say.fail(io, "could not fetch {s}{s}: the name {s} was not found, in each of {d} tries", .{ url, if (hash) |pinned| try a.print(", pinned as {s}", .{pinned}) else "", hostOf(from.url), download.package_retry.names });
        try say.fail(io, "could not fetch {s}{s}: {s} was not reached or went silent, in each of {d} tries", .{ url, if (hash) |pinned| try a.print(", pinned as {s}", .{pinned}) else "", hostOf(from.url), download.package_retry.tries });
    }
    checkout(io, a, environ, repository, commit, files) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        // Said already.
        error.Reported => return .{ .declined = "its tree could not be written here" },
        else => return .{ .declined = try a.print("its tree could not be written here ({t})", .{err}) },
    };
    const hashed = zig_store.hashTree(io, a, files) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return .{ .declined = try a.print("its tree could not be hashed ({t})", .{err}) },
    };
    if (hash) |pinned| if (!std.mem.eql(u8, hashed.hash, pinned)) return .{ .declined = try a.print("git's copy of it hashes to {s}", .{hashed.hash}) };
    try zig_store.place(io, a, global, files, hashed.hash);
    return .{ .placed = .{ .hash = hashed.hash, .tree = files } };
}

/// `bring` of a `url` that may name a tag or a branch in place of a commit, or neither, which is
/// the repository's head: with the URL Zig records for it. `not_here` for one with a `?ref=` and no
/// commit, whose reading is Zig's.
pub fn bringNamed(io: Io, a: std.mem.Allocator, given: *const std.process.Environ.Map, global: []const u8, scratch: []const u8, url: []const u8) !struct { url: []const u8, brought: Brought } {
    const p = parts(url);
    if (p.fragment != null and isCommit(p.fragment.?)) return .{ .url = url, .brought = try bring(io, a, given, global, scratch, url, null) };
    if (p.fragment == null and p.ref != null) return .{ .url = url, .brought = .not_here };
    if (!try present(io, a, given)) return .{ .url = url, .brought = .not_here };
    const commit = try resolve(io, a, try anyone(io, a, given), p.repository, p.fragment orelse "HEAD");
    const recorded = if (p.fragment) |ref| try a.print("git+{s}?ref={s}#{s}", .{ p.repository, ref, commit }) else try a.print("git+{s}#{s}", .{ p.repository, commit });
    return .{ .url = recorded, .brought = try bring(io, a, given, global, scratch, recorded, null) };
}

/// Whether a git is here to run.
fn present(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) !bool {
    const ran = intake.run(a, io, .{ .argv = &.{ "git", "--version" }, .environ_map = environ, .stdout_limit = .limited(4096), .stderr_limit = .limited(4096) }) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => return false,
    };
    return ran.term == .exited and ran.term.exited == 0;
}

/// `environ` for a git that reads a public pin over https as anyone may, as Zig's fetch does: no
/// program is asked for a password, whatever the person's configuration names (`GIT_ASKPASS`, set
/// and empty, stands before `core.askPass`; a token its host has is added by `askedOf`) and none of its credential helpers (an empty
/// `credential.helper` ends the list, set after whatever the environment sets already). It gives
/// up a silent connection, and tidies no repository, as the one it fetches into is gone at once.
fn anyone(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) !*const std.process.Environ.Map {
    const reads = try unsilent(a, environ, (try network.Settings.read(io, environ)).silence());
    try reads.put("GIT_ASKPASS", "");
    try configure(a, reads, &.{ .{ "credential.helper", "" }, .{ "maintenance.auto", "false" } });
    return reads;
}

/// The host of a repository's URL, for what bay says of it.
fn hostOf(repository: []const u8) []const u8 {
    const start = if (std.mem.find(u8, repository, "://")) |at| at + "://".len else 0;
    const authority = repository[start .. std.mem.findScalarPos(u8, repository, start, '/') orelse repository.len];
    return authority[if (std.mem.findScalarLast(u8, authority, '@')) |at| at + 1 else 0..];
}

/// The last line `text` holds that says something.
fn lastLine(text: []const u8) []const u8 {
    var last: []const u8 = "it said nothing";
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| last = line;
    return last;
}

test "a repository's host is what stands between its scheme and its path, without who asks" {
    try std.testing.expectEqualStrings("github.com", hostOf("https://github.com/o/r"));
    try std.testing.expectEqualStrings("127.0.0.1:8080", hostOf("http://me@127.0.0.1:8080/o/r"));
    try std.testing.expectEqualStrings("example.org", hostOf("https://example.org"));
}

/// The repository's branches and tags, as `git ls-remote --heads --tags` prints them.
pub fn refListing(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, url: []const u8) ![]const u8 {
    const from = try askedOf(io, a, try fetching(io, a, environ), parts(url).repository);
    return git(io, a, from.environ, null, &.{ "ls-remote", "--heads", "--tags", from.url });
}

/// A git pin as a release names one: `?ref=` a version (`v1.2.3`, or without the `v`) and
/// the commit after `#`. Null for a branch, a bare commit or no ref.
pub fn releasePin(url: []const u8) ?struct { ref: []const u8, commit: []const u8, version: std.SemanticVersion } {
    if (!std.mem.startsWith(u8, url, "git+")) return null;
    const p = parts(url);
    const ref = p.ref orelse return null;
    const commit = p.fragment orelse return null;
    const version = std.SemanticVersion.parse(if (std.mem.startsWith(u8, ref, "v")) ref[1..] else ref) catch return null;
    return .{ .ref = ref, .commit = commit, .version = version };
}

/// A git pin that names a version tag beside its commit (`?ref=v1.2.3#<commit>`, or the tag's
/// whole ref): the two say the commit is that release. Null for a branch, a bare commit or a
/// tag alone.
pub fn taggedPin(url: []const u8) ?struct { tag: []const u8, commit: []const u8 } {
    if (!std.mem.startsWith(u8, url, "git+")) return null;
    const p = parts(url);
    const ref = p.ref orelse return null;
    const commit = p.fragment orelse return null;
    if (!isCommit(commit)) return null;
    if (std.mem.startsWith(u8, ref, "refs/tags/")) return .{ .tag = tagIn(ref), .commit = commit };
    _ = std.SemanticVersion.parse(if (std.mem.startsWith(u8, ref, "v")) ref[1..] else ref) catch return null;
    return .{ .tag = ref, .commit = commit };
}

test "a pin names a tag beside its commit by a version or the tag's whole ref, never by a branch, a bare commit or a tag alone" {
    const commit = "38334d1c00a26644e51bd57be38f9c5649c7e9f9";
    const at = "git+https://github.com/o/preflight";
    for ([_][]const u8{ at ++ "?ref=v0.20.0#" ++ commit, at ++ "?ref=refs/tags/v0.20.0#" ++ commit }) |url| {
        const pin = taggedPin(url).?;
        try std.testing.expectEqualStrings("v0.20.0", pin.tag);
        try std.testing.expectEqualStrings(commit, pin.commit);
    }
    for ([_][]const u8{ at ++ "?ref=main#" ++ commit, at ++ "#" ++ commit, at ++ "?ref=v0.20.0", at ++ "#v0.20.0", "https://github.com/o/preflight/archive/v0.20.0.tar.gz" }) |url|
        try std.testing.expect(taggedPin(url) == null);
}

/// The commit a pinned git URL holds and the repository it is fetched from: null for a URL that is
/// no git URL or names no commit.
pub fn commitOf(url: []const u8) ?struct { repository: []const u8, id: []const u8 } {
    if (!std.mem.startsWith(u8, url, "git+")) return null;
    const p = parts(url);
    const id = p.fragment orelse return null;
    if (!isCommit(id)) return null;
    return .{ .repository = p.repository, .id = id };
}

pub fn isCommit(text: []const u8) bool {
    if (text.len != 40 and text.len != 64) return false;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// The commit `ref` names on the remote: a tag's target, named by the tag or its whole ref
/// (`refs/tags/v1.0.0`), a branch's head, or HEAD.
fn resolve(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, repository: []const u8, ref: []const u8) ![]const u8 {
    const from = try askedOf(io, a, environ, repository);
    const listing = try gitTried(io, a, from.environ, null, &.{ "ls-remote", from.url }, download.package_retry);
    const wanted = [_][]const u8{
        try a.print("refs/tags/{s}^{{}}", .{ref}),
        try a.print("refs/tags/{s}", .{ref}),
        try a.print("refs/heads/{s}", .{ref}),
        try a.print("{s}^{{}}", .{ref}),
        ref,
    };
    for (wanted) |name| {
        var lines = std.mem.tokenizeScalar(u8, listing, '\n');
        while (lines.next()) |line| {
            const tab = std.mem.findScalar(u8, line, '\t') orelse continue;
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line[tab + 1 ..], "\r"), name)) return line[0..tab];
        }
    }
    try say.fail(io, "{s} has no ref {s}", .{ repository, ref });
}

/// Writes `commit`'s tree into `into` as git stores it: each blob's bytes, the
/// executable bit, and links; a submodule is no file of the package and is left out. A tree
/// this disk cannot hold as it is, two of its names one to it, is refused: Zig's fetch refuses
/// it here too, and what is left would hash as no other machine hashes the commit.
fn checkout(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, repository: []const u8, commit: []const u8, into: []const u8) !void {
    const listing = try git(io, a, environ, repository, &.{ "ls-tree", "-r", "-z", "--full-tree", commit });
    var out = try Io.Dir.cwd().openDir(io, into, .{ .iterate = true });
    defer out.close(io);
    var reader = try Objects.open(io, a, environ, repository);
    // A tree that fails to write ends git with it; one written lets git end as asked.
    write(io, a, listing, out, reader) catch |err| {
        reader.child.deinit(io);
        return err;
    };
    try reader.finish();
}

fn write(io: Io, a: std.mem.Allocator, listing: []const u8, out: Io.Dir, reader: *Objects) !void {
    var links: std.ArrayList(tree.Link) = .empty;
    var written: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.tokenizeScalar(u8, listing, 0);
    while (entries.next()) |line| {
        // What git lists is the remote's to choose: each entry parsed, its path checked, before
        // anything is written.
        const entry = aegis.input.Untrusted([]const u8).init(line).parse({}, Entry.parse) catch |err| switch (err) {
            error.UnexpectedGitOutput => |e| return e,
            error.OutsideTree => try say.fail(io, "the commit names a file outside its own tree, or by a name this system cannot hold, which no package may: {s}", .{line[(std.mem.findScalar(u8, line, '\t') orelse 0)..]}),
        };
        if (entry.kind == .submodule) continue;
        const path = entry.path.text;
        try written.append(a, path);
        const data = try reader.blob(entry.object);
        if (entry.kind == .link) {
            const target = aegis.input.Untrusted([]const u8).init(data).parse(tree.LinkTarget.Where{ .a = a, .link = path }, tree.LinkTarget.parse) catch |err| switch (err) {
                error.TargetTooLong => try say.fail(io, "{s} is a link whose target is longer than the {d} units a link may have", .{ path, tree.longest_target }),
                error.OutOfMemory => |e| return e,
            };
            try links.append(a, .{ .path = path, .target = target });
            continue;
        }
        // Gone once written: a package may hold more than bay should.
        defer reader.a.free(data);
        if (std.Io.Dir.path.dirname(path)) |parent| out.createDirPath(io, parent) catch |err| switch (err) {
            error.NotDir => try tree.oneName(io, path),
            else => |e| return e,
        };
        out.writeFile(io, .{ .sub_path = path, .data = data, .flags = .{ .exclusive = true, .permissions = if (entry.kind == .executable) .executable_file else .default_file } }) catch |err| switch (err) {
            error.PathAlreadyExists => try tree.oneName(io, path),
            else => |e| return e,
        };
    }
    // Links last, so no file is ever written through one.
    try tree.writeLinks(io, out, links.items);
    try whole(io, a, out, written.items);
}

/// Each path of `written` is in `out` under its own name: a folder the disk took for another
/// spelled otherwise (`Src/` for `src/`) holds what was written in both, under one of them.
fn whole(io: Io, a: std.mem.Allocator, out: Io.Dir, written: []const []const u8) !void {
    var there: std.StringHashMapUnmanaged(void) = .empty;
    var walker = try out.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const path = try a.dupe(u8, entry.path);
        if (std.Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, path, std.Io.Dir.path.sep, '/');
        try there.put(a, path, {});
    }
    for (written) |path| if (!there.contains(path)) try tree.oneName(io, path);
}

/// A path a tree names, which stays inside the tree (`contained`).
const TreePath = struct { text: []const u8 };

/// An entry of `git ls-tree -z`, `<mode> <type> <object>\t<path>`: what it is, its
/// object, and its path inside the tree.
const Entry = struct {
    kind: enum { file, executable, link, submodule },
    object: []const u8,
    path: TreePath,

    const Error = error{ UnexpectedGitOutput, OutsideTree };

    fn parse(_: void, line: []const u8) Error!Entry {
        const tab = std.mem.findScalar(u8, line, '\t') orelse return error.UnexpectedGitOutput;
        var fields = std.mem.tokenizeScalar(u8, line[0..tab], ' ');
        const mode = fields.next() orelse return error.UnexpectedGitOutput;
        _ = fields.next() orelse return error.UnexpectedGitOutput;
        const object = fields.next() orelse return error.UnexpectedGitOutput;
        const path = line[tab + 1 ..];
        if (!tree.contained(path)) return error.OutsideTree;
        const kind: @FieldType(Entry, "kind") = if (std.mem.eql(u8, mode, "160000"))
            .submodule
        else if (std.mem.eql(u8, mode, "120000"))
            .link
        else if (std.mem.eql(u8, mode, "100755"))
            .executable
        else
            .file;
        return .{ .kind = kind, .object = object, .path = .{ .text = path } };
    }
};

/// The most one file of a package holds, as git gives it: a larger one is refused, not read.
const blob_limit: aegis.bounded.Limit(usize) = .init(1 << 30);

/// Blobs read through one `git cat-file --batch`, a request and its answer at a time.
const Objects = struct {
    io: Io,
    a: std.mem.Allocator,
    /// git, which its owner kills unless `finish` ends it as asked.
    child: aegis.own.OwnedIo(std.process.Child, kill),
    in_buffer: [256]u8 = undefined,
    out_buffer: [64 * 1024]u8 = undefined,
    in: Io.File.Writer = undefined,
    out: Io.File.Reader = undefined,

    fn open(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, repository: []const u8) !*Objects {
        const objects = try a.create(Objects);
        objects.* = .{ .io = io, .a = a, .child = .init(try std.process.spawn(io, .{
            .argv = &.{ "git", "-C", repository, itself, "cat-file", "--batch" },
            .environ_map = try environment(a, environ),
            .stdin = .pipe,
            .stdout = .pipe,
        })) };
        const child = objects.child.borrow();
        objects.in = child.stdin.?.writerStreaming(io, &objects.in_buffer); // safe: stdin is piped
        objects.out = intake.readerStreaming(child.stdout.?, io, &objects.out_buffer); // safe: stdout is piped
        return objects;
    }

    fn kill(child: *std.process.Child, io: Io) void {
        child.kill(io);
    }

    fn blob(objects: *Objects, object: []const u8) ![]const u8 {
        try objects.in.interface.print("{s}\n", .{object});
        try objects.in.interface.flush();
        // `<object> blob <size>\n<bytes>\n`, each part read as it arrives.
        const reader = &objects.out.interface;
        const header = std.mem.trimEnd(u8, try reader.takeDelimiterInclusive('\n'), "\n");
        const space = std.mem.findScalarLast(u8, header, ' ') orelse return error.UnexpectedGitOutput;
        if (std.mem.find(u8, header, " blob ") == null) return error.UnexpectedGitOutput;
        const size = std.fmt.parseUnsigned(usize, header[space + 1 ..], 10) catch return error.UnexpectedGitOutput;
        if (blob_limit.exceeds(size)) return error.BlobTooLarge;
        const data = try objects.a.alloc(u8, size);
        try reader.readSliceAll(data);
        if (try reader.takeByte() != '\n') return error.UnexpectedGitOutput;
        return data;
    }

    /// Ends git once every blob is read: it must have ended as asked.
    fn finish(objects: *Objects) !void {
        var child: std.process.Child = undefined;
        objects.child.take(&child);
        child.stdin.?.close(objects.io); // safe: stdin is piped
        child.stdin = null;
        const term = try child.wait(objects.io);
        if (term != .exited or term.exited != 0) return error.GitFailed;
    }
};

/// A package's history as far as its pins need it, in a repository of bay's own: commit objects
/// alone (`--filter=tree:0`, no tree or file), fetched from each pin's own repository, so a fork's
/// commits stand beside the original's. Each commit fetched is kept by a ref of its own
/// (`refs/pins/<commit>`), which no gc takes away and which says it is held without asking the
/// network; the commits below it come with it, and only a commit no ref holds is fetched. Every bay
/// on the machine shares it (a workspace's members built side by side, each a bay), so one makes it
/// or fetches into it at a time (`alone`): git fails at a lock another git holds, and never waits.
pub const History = struct {
    io: Io,
    a: std.mem.Allocator,
    /// The environment its fetch is given, as every git that fetches what bay reads (`fetching`).
    environ: *const std.process.Environ.Map,
    /// `environ` for a git that only reads the history: a partial clone, whose git would fetch
    /// an object it lacks from the remote it came from (its promisor), here fetches nothing
    /// (`GIT_NO_LAZY_FETCH=1`), so a read asks nothing of the network and finds what is held.
    reading: *const std.process.Environ.Map,
    directory: []const u8,

    /// The history kept in `directory`, made empty when it is not there yet.
    pub fn open(io: Io, a: std.mem.Allocator, given: *const std.process.Environ.Map, directory: []const u8) !History {
        const environ = try fetching(io, a, given);
        if (!try made(io, a, directory)) {
            try Io.Dir.cwd().createDirPath(io, directory);
            const held = try alone(io, a, directory);
            defer held.close(io);
            if (!try made(io, a, directory)) _ = try git(io, a, environ, null, &.{ "init", "--quiet", "--bare", directory });
        }
        const reading = try a.create(std.process.Environ.Map);
        reading.* = try environ.clone(a);
        try reading.put("GIT_NO_LAZY_FETCH", "1");
        return .{ .io = io, .a = a, .environ = environ, .reading = reading, .directory = directory };
    }

    /// Whether the repository is in `directory`.
    fn made(io: Io, a: std.mem.Allocator, directory: []const u8) !bool {
        Io.Dir.cwd().access(io, try std.Io.Dir.path.join(a, &.{ directory, "HEAD" }), .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        return true;
    }

    /// The lock of the one bay that changes the repository in `directory`, once whatever holds it
    /// lets it go: a file beside it, which the system lets go when the process ends.
    fn alone(io: Io, a: std.mem.Allocator, directory: []const u8) !Io.File {
        return Io.Dir.cwd().createFile(io, try a.print("{s}.lock", .{directory}), .{ .lock = .exclusive, .truncate = false });
    }

    /// Whether `ref` holds its commit here.
    fn holds(history: History, ref: []const u8) !bool {
        return (try status(history.io, history.a, history.reading, history.directory, &.{ "show-ref", "--verify", "--quiet", ref })).code == 0;
    }

    /// Makes `commit` held, fetching it from `repository` when no ref holds it yet;
    /// `error.FetchFailed` once what git said is passed on.
    pub fn hold(history: History, repository: []const u8, commit: []const u8) !void {
        const ref = try history.a.print("refs/pins/{s}", .{commit});
        if (try history.holds(ref)) return;
        const held = try alone(history.io, history.a, history.directory);
        defer held.close(history.io);
        // Another bay may have fetched it meanwhile.
        if (try history.holds(ref)) return;
        const spec = try history.a.print("{s}:{s}", .{ commit, ref });
        const from = try askedOf(history.io, history.a, history.environ, repository);
        const fetched = try status(history.io, history.a, from.environ, history.directory, &.{ "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--filter=tree:0", from.url, spec });
        if (fetched.code == 0) return;
        try say.relay(history.io, fetched.stderr);
        return error.FetchFailed;
    }

    /// The commits of `commits` that no other of them contains, as git finds them
    /// (`merge-base --independent`): one when they lie on one line, its newest. Every one
    /// must be held.
    pub fn heads(history: History, commits: []const []const u8) ![]const []const u8 {
        const out = try git(history.io, history.a, history.reading, history.directory, try std.mem.concat(history.a, []const u8, &.{ &.{ "merge-base", "--independent" }, commits }));
        var list: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeAny(u8, out, "\r\n");
        while (lines.next()) |line| {
            // What git printed is one of the commits asked about, or nothing bay takes.
            const asked = for (commits) |commit| {
                if (std.mem.eql(u8, commit, line)) break commit;
            } else return error.UnexpectedGitOutput;
            try list.append(history.a, asked);
        }
        if (list.items.len == 0) return error.UnexpectedGitOutput;
        return list.items;
    }
};

/// A tag of a repository, by its name after `refs/tags/`, and when it was made.
pub const Dated = struct { tag: []const u8, made: aegis.units.Instant(.real, .second, i64) };

/// When each tag of `repository` was made: an annotated tag's own date, a lightweight one's
/// commit's, as whoever made it wrote it. Read from the tags' own objects and commits, fetched
/// into the bare repository at `directory`, one kept for this remote, with no tree and no
/// history. A tag of anything else has no date and is not listed. `error.FetchFailed` once what
/// git said is passed on.
pub fn tagDates(io: Io, a: std.mem.Allocator, given: *const std.process.Environ.Map, directory: []const u8, repository: []const u8) ![]const Dated {
    const kept: History = try .open(io, a, given, directory);
    const held = try History.alone(io, a, directory);
    defer held.close(io);
    const from = try askedOf(io, a, kept.environ, repository);
    const fetched = try status(io, a, from.environ, directory, &.{ "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--prune", "--depth=1", "--filter=tree:0", from.url, "+refs/tags/*:refs/tags/*" });
    if (fetched.code != 0) {
        try say.relay(io, fetched.stderr);
        return error.FetchFailed;
    }
    return datesIn(a, try git(io, a, kept.reading, directory, &.{ "for-each-ref", "--format=%(creatordate:unix) %(refname)", "refs/tags" }));
}

/// The dates in a listing of `<seconds> <ref>` lines, in its order.
fn datesIn(a: std.mem.Allocator, listing: []const u8) ![]const Dated {
    var dates: std.ArrayList(Dated) = .empty;
    var lines = std.mem.tokenizeAny(u8, listing, "\r\n");
    while (lines.next()) |line| {
        const seconds, const ref = std.mem.cutScalar(u8, line, ' ') orelse continue;
        const name = std.mem.cutPrefix(u8, ref, "refs/tags/") orelse continue;
        const made = (std.fmt.parseInt(i64, seconds, 10) catch |err| switch (err) {
            // Of a tag with no date git writes nothing, and one past any is none.
            error.InvalidCharacter, error.Overflow => null,
        }) orelse continue;
        try dates.append(a, .{ .tag = name, .made = .fromRaw(made) });
    }
    return dates.items;
}

/// Given to a git in one of bay's own repositories, all bare: the directory is the repository, and
/// one that is none is refused rather than looked for in the folders above it.
const itself = "--git-dir=.";

/// Runs git in `directory`, a repository of bay's own, and returns how it exited and what it
/// said on stderr: for a question git answers by its exit code.
fn status(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, directory: []const u8, args: []const []const u8) !struct { code: u8, stderr: []const u8 } {
    const argv = try std.mem.concat(a, []const u8, &.{ &.{ "git", "-C", directory, itself }, args });
    // A fetch reaches a remote, for a package: run as every git that may (`run`), asked again so.
    const result = runTried(a, io, environ, null, argv, download.package_retry) catch |err| switch (err) {
        error.Reported => |e| return e,
        else => try say.fail(io, "could not run git: {t}", .{err}),
    };
    return switch (result.term) {
        .exited => |code| .{ .code = code, .stderr = result.stderr.readForParse() },
        else => try say.fail(io, "git {s} did not end as asked", .{args[0]}),
    };
}

/// Runs git, in `directory`, a repository of bay's own, when given, and returns its stdout; a
/// failure is reported with what git said.
fn git(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, directory: ?[]const u8, args: []const []const u8) ![]const u8 {
    return gitTried(io, a, environ, directory, args, .{});
}

/// `git`, asked again as `retry` says.
fn gitTried(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, directory: ?[]const u8, args: []const []const u8, retry: download.Retry) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, "git");
    if (directory) |path| try argv.appendSlice(a, &.{ "-C", path, itself });
    try argv.appendSlice(a, args);
    // A git that reaches a remote (ls-remote, fetch) is run as every git that may (`run`).
    const result = runTried(a, io, environ, null, argv.items, retry) catch |err| switch (err) {
        error.Reported => |e| return e,
        else => try say.fail(io, "could not run git: {t}", .{err}),
    };
    if (result.term != .exited or result.term.exited != 0) {
        try say.relay(io, result.stderr.readForParse());
        try say.fail(io, "git {s} failed", .{args[0]});
    }
    return result.stdout.readForParse();
}

test "git that never reached its remote is told from a refusal the remote gave, by what git and ssh said" {
    // The remote never reached, as git, ssh and curl say it: run again.
    for ([_][]const u8{
        // A train's plan, 2026-12-01, a moment without a network.
        "ssh: connect to host github.com port 22: Undefined error: 0\nfatal: Could not read from remote repository.\n\nPlease make sure you have the correct access rights\nand the repository exists.",
        "ssh: connect to host github.com port 22: Connection refused\nfatal: Could not read from remote repository.",
        "ssh: connect to host github.com port 22: Operation timed out\nfatal: Could not read from remote repository.",
        "ssh: Could not resolve hostname github.com: nodename nor servname provided, or not known\nfatal: Could not read from remote repository.",
        "kex_exchange_identification: Connection closed by remote host\nConnection closed by 140.82.121.4 port 22\nfatal: Could not read from remote repository.",
        "kex_exchange_identification: read: Connection reset by peer\nConnection reset by 140.82.121.3 port 22\nfatal: Could not read from remote repository.",
        "ssh: connect to host github.com port 22: Connection timed out\nfatal: Could not read from remote repository.",
        "fatal: unable to access 'https://github.com/owner/repo/': Could not resolve host: github.com",
        "fatal: unable to access 'https://github.com/owner/repo.git/': Failed to connect to github.com port 443 after 75003 ms: Couldn't connect to server",
    }) |said| if (!unreached(said)) {
        std.debug.print("taken for a refusal, where the remote was never reached:\n{s}\n", .{said});
        return error.TestUnexpectedResult;
    };
    // A name not found, in curl's words and in ssh's, is told from a remote that is not there.
    try std.testing.expect(unnamed("fatal: unable to access 'https://example.org/r/': Could not resolve host: example.org"));
    try std.testing.expect(unnamed("ssh: Could not resolve hostname example.org: nodename nor servname provided, or not known"));
    try std.testing.expect(!unnamed("ssh: connect to host example.org port 22: Connection refused"));
    // Said while it waits to ask again: the line that tells why, not git's last.
    try std.testing.expectEqualStrings("unable to access 'https://example.org/r/': Could not resolve host: example.org", whyUnreached("fatal: unable to access 'https://example.org/r/': Could not resolve host: example.org\n"));
    try std.testing.expectEqualStrings("ssh: connect to host example.org port 22: Connection refused", whyUnreached("ssh: connect to host example.org port 22: Connection refused\r\nfatal: Could not read from remote repository.\n"));
    // A refusal the remote gave, or a failure here: never run again.
    for ([_][]const u8{
        "git@github.com: Permission denied (publickey).\nfatal: Could not read from remote repository.\n\nPlease make sure you have the correct access rights\nand the repository exists.",
        "ERROR: Repository not found.\nfatal: Could not read from remote repository.\n\nPlease make sure you have the correct access rights\nand the repository exists.",
        "To github.com:owner/repo.git\n ! [rejected]        main -> main (non-fast-forward)\nerror: failed to push some refs to 'github.com:owner/repo.git'",
        "To github.com:owner/repo.git\n ! [remote rejected] main -> main (protected branch hook declined)\nerror: failed to push some refs to 'github.com:owner/repo.git'",
        "fatal: couldn't find remote ref refs/heads/line/0.9",
        "remote: Repository not found.\nfatal: repository 'https://github.com/owner/missing/' not found",
        "fatal: not a git repository (or any of the parent directories): .git",
    }) |said| if (unreached(said)) {
        std.debug.print("taken for a remote never reached, where it refused or failed here:\n{s}\n", .{said});
        return error.TestUnexpectedResult;
    };
}

/// An environment whose git reads none of the person's configuration, its files in `root`, the
/// path of `dir`; its commits are the test's.
fn testEnvironment(a: std.mem.Allocator, io: Io, dir: Io.Dir, root: []const u8) !std.process.Environ.Map {
    var environ = try std.testing.environ.createMap(a);
    try dir.writeFile(io, .{ .sub_path = "gitconfig", .data = "" });
    try environ.put("GIT_CONFIG_NOSYSTEM", "1");
    try environ.put("GIT_CONFIG_GLOBAL", try std.Io.Dir.path.join(a, &.{ root, "gitconfig" }));
    try environ.put("HOME", root);
    try environ.put("XDG_CONFIG_HOME", root);
    for ([_][]const u8{ "GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME" }) |name| try environ.put(name, "bay test");
    for ([_][]const u8{ "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL" }) |name| try environ.put(name, "test@example.org");
    for ([_][]const u8{ "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT" }) |name| _ = environ.swapRemove(name);
    return environ;
}

test "a git bay runs is in the repository bay names, whatever repository the environment names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const environ = try testEnvironment(a, io, tmp.dir, root);
    const remote = try std.Io.Dir.path.join(a, &.{ root, "remote" });
    const other = try std.Io.Dir.path.join(a, &.{ root, "other" });
    for ([_][]const u8{ remote, other }) |path| {
        _ = try git(io, a, &environ, null, &.{ "init", "--quiet", path });
        _ = try git(io, a, &environ, null, &.{ "-C", path, "commit", "--quiet", "--allow-empty", "-m", path });
    }
    const commit = std.mem.trim(u8, try git(io, a, &environ, null, &.{ "-C", remote, "rev-parse", "HEAD" }), " \r\n");
    const slashed = try std.mem.replaceOwned(u8, a, remote, "\\", "/");
    const url = try a.print("file://{s}{s}", .{ if (slashed[0] == '/') "" else "/", slashed });

    // As a hook in `other` runs bay: git has named that repository to it.
    var hooked = try environ.clone(a);
    const git_dir = try std.Io.Dir.path.join(a, &.{ other, ".git" });
    try hooked.put("GIT_DIR", git_dir);
    try hooked.put("GIT_WORK_TREE", other);
    try hooked.put("GIT_INDEX_FILE", try std.Io.Dir.path.join(a, &.{ git_dir, "index" }));
    const history = try History.open(io, a, &hooked, try std.Io.Dir.path.join(a, &.{ root, "history.git" }));
    try history.hold(url, commit);
    const held = try git(io, a, &environ, history.directory, &.{ "for-each-ref", "--format=%(refname)" });
    try std.testing.expectEqualStrings(try a.print("refs/pins/{s}", .{commit}), std.mem.trim(u8, held, " \r\n"));
    try std.testing.expectEqualStrings("", try git(io, a, &environ, null, &.{ "-C", other, "for-each-ref", "refs/pins" }));
}

test "a tag's date is its own where it is annotated, else its commit's, and one of a tree has none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var environ = try testEnvironment(a, io, tmp.dir, root);
    const remote = try std.Io.Dir.path.join(a, &.{ root, "remote" });
    try environ.put("GIT_COMMITTER_DATE", "1600000000 +0200");
    _ = try git(io, a, &environ, null, &.{ "init", "--quiet", remote });
    _ = try git(io, a, &environ, null, &.{ "-C", remote, "commit", "--quiet", "--allow-empty", "-m", "one" });
    _ = try git(io, a, &environ, null, &.{ "-C", remote, "tag", "v0.1.0" });
    _ = try git(io, a, &environ, null, &.{ "-C", remote, "tag", "of-a-tree", "HEAD^{tree}" });
    try environ.put("GIT_COMMITTER_DATE", "1700000000 -0500");
    _ = try git(io, a, &environ, null, &.{ "-C", remote, "tag", "--annotate", "--message", "two", "v0.2.0" });
    _ = environ.swapRemove("GIT_COMMITTER_DATE");
    const slashed = try std.mem.replaceOwned(u8, a, remote, "\\", "/");
    const url = try a.print("file://{s}{s}", .{ if (slashed[0] == '/') "" else "/", slashed });
    const directory = try std.Io.Dir.path.join(a, &.{ root, "tags.git" });
    const dates = try tagDates(io, a, &environ, directory, url);
    try std.testing.expectEqual(2, dates.len);
    try std.testing.expectEqualStrings("v0.1.0", dates[0].tag);
    try std.testing.expectEqual(1600000000, dates[0].made.raw());
    try std.testing.expectEqualStrings("v0.2.0", dates[1].tag);
    try std.testing.expectEqual(1700000000, dates[1].made.raw());
    // Read again, a tag that is gone is gone, and one moved has its new date.
    _ = try git(io, a, &environ, null, &.{ "-C", remote, "tag", "--delete", "v0.1.0" });
    const again = try tagDates(io, a, &environ, directory, url);
    try std.testing.expectEqual(1, again.len);
    try std.testing.expectEqualStrings("v0.2.0", again[0].tag);
}

test "a listing's lines with no date, no tag or a number past any are passed over" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const dates = try datesIn(arena.allocator(), "12 refs/tags/a b\r\n refs/tags/none\n12 refs/heads/main\n99999999999999999999 refs/tags/far\n-5 refs/tags/before\nrefs/tags/bare\n");
    try std.testing.expectEqual(2, dates.len);
    try std.testing.expectEqualStrings("a b", dates[0].tag);
    try std.testing.expectEqual(-5, dates[1].made.raw());
}

test "bays that want commits of one package at once each find theirs in the history they share" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const environ = try testEnvironment(a, io, tmp.dir, root);
    const remote = try std.Io.Dir.path.join(a, &.{ root, "remote" });
    _ = try git(io, a, &environ, null, &.{ "init", "--quiet", remote });
    // As a forge serves it: a fetch of commits alone, which git records in the history's config.
    _ = try git(io, a, &environ, null, &.{ "-C", remote, "config", "uploadpack.allowFilter", "true" });
    var commits: [4][]const u8 = undefined;
    for (&commits, 0..) |*commit, n| {
        _ = try git(io, a, &environ, null, &.{ "-C", remote, "commit", "--quiet", "--allow-empty", "-m", try a.print("{d}", .{n}) });
        _ = try git(io, a, &environ, null, &.{ "-C", remote, "branch", try a.print("at-{d}", .{n}) });
        commit.* = std.mem.trim(u8, try git(io, a, &environ, null, &.{ "-C", remote, "rev-parse", "HEAD" }), " \r\n");
    }
    const slashed = try std.mem.replaceOwned(u8, a, remote, "\\", "/");
    const url = try a.print("file://{s}{s}", .{ if (slashed[0] == '/') "" else "/", slashed });
    const Bay = struct {
        fn run(given: *const std.process.Environ.Map, directory: []const u8, from: []const u8, commit: []const u8, result: *anyerror!void) void {
            result.* = wants(given, directory, from, commit);
        }

        fn wants(given: *const std.process.Environ.Map, directory: []const u8, from: []const u8, commit: []const u8) anyerror!void {
            var own: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer own.deinit();
            const history = try History.open(std.testing.io, own.allocator(), given, directory);
            try history.hold(from, commit);
        }
    };
    // Each round in a history no bay has made yet.
    for (0..5) |round| {
        const directory = try std.Io.Dir.path.join(a, &.{ root, try a.print("history-{d}.git", .{round}) });
        var results: [commits.len]anyerror!void = undefined;
        var group: Io.Group = .init;
        defer group.cancel(io);
        for (commits, &results) |commit, *result| try group.concurrent(io, Bay.run, .{ &environ, directory, url, commit, result });
        try group.await(io);
        for (results) |result| try result;
        const history = try History.open(io, a, &environ, directory);
        const newest = try history.heads(&commits);
        try std.testing.expectEqual(1, newest.len);
        try std.testing.expectEqualStrings(commits[commits.len - 1], newest[0]);
    }
}

test "a commit's tree whose names this disk takes for one is refused, and written whole where it tells them apart" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const environ = try testEnvironment(a, io, tmp.dir, root);
    try tmp.dir.writeFile(io, .{ .sub_path = "probe", .data = "" });
    const folds = if (tmp.dir.access(io, "PROBE", .{})) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => |e| return e,
    };
    const repository = try std.Io.Dir.path.join(a, &.{ root, "repository" });
    _ = try git(io, a, &environ, null, &.{ "init", "--quiet", "--bare", repository });
    const blob = std.mem.trim(u8, try git(io, a, &environ, repository, &.{ "hash-object", "-w", try std.Io.Dir.path.join(a, &.{ root, "probe" }) }), " \r\n");
    // Two files of one name but for case, and two folders of one.
    for ([_][2][]const u8{ .{ "A", "a" }, .{ "Src/one", "src/two" } }, [_][]const u8{ "files", "folders" }) |names, into| {
        _ = try git(io, a, &environ, repository, &.{ "read-tree", "--empty" });
        for (names) |name| _ = try git(io, a, &environ, repository, &.{ "update-index", "--add", "--cacheinfo", try a.print("100644,{s},{s}", .{ blob, name }) });
        const written = std.mem.trim(u8, try git(io, a, &environ, repository, &.{"write-tree"}), " \r\n");
        try tmp.dir.createDirPath(io, into);
        const done = checkout(io, a, &environ, repository, written, try std.Io.Dir.path.join(a, &.{ root, into }));
        if (folds) {
            try std.testing.expectError(error.Reported, done);
            continue;
        }
        try done;
        for (names) |name| try tmp.dir.access(io, try std.Io.Dir.path.join(a, &.{ into, name }), .{});
    }
}

test "a fetch from a remote that answers 401 fails with git's own error, never waiting on a prompt for a credential" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // git reads none of the person's configuration, so no credential helper or keychain answers,
    // and has no askpass program: only a prompt could ask for the credential.
    var environ = try std.testing.environ.createMap(a);
    try tmp.dir.writeFile(io, .{ .sub_path = "gitconfig", .data = "" });
    try environ.put("GIT_CONFIG_NOSYSTEM", "1");
    try environ.put("GIT_CONFIG_GLOBAL", try std.Io.Dir.path.join(a, &.{ root, "gitconfig" }));
    try environ.put("HOME", root);
    try environ.put("XDG_CONFIG_HOME", root);
    for ([_][]const u8{ "GIT_ASKPASS", "SSH_ASKPASS", "GIT_TERMINAL_PROMPT", "GCM_INTERACTIVE" }) |name| _ = environ.swapRemove(name);
    // Behind a proxy that is not there, and no no_proxy: the git bay runs goes around it to the
    // loopback all the same, as bay does (`proxy.bypassed`).
    for ([_][]const u8{ "no_proxy", "NO_PROXY" }) |name| _ = environ.swapRemove(name);
    try environ.put("http_proxy", "http://127.0.0.1:9");
    try environ.put("HTTPS_PROXY", "http://127.0.0.1:9");

    // A remote that asks every request for a credential.
    const loopback: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try loopback.listen(io, .{});
    defer server.deinit(io);
    const Serve = struct {
        fn run(s: *std.Io.net.Server, done: *std.atomic.Value(bool)) void {
            while (!done.load(.acquire)) {
                const stream = s.accept(std.testing.io) catch return;
                defer stream.close(std.testing.io);
                var in: [4096]u8 = undefined;
                var reader = stream.reader(std.testing.io, &in);
                var tail: [4]u8 = @splat(0);
                while (!std.mem.eql(u8, &tail, "\r\n\r\n")) {
                    const byte = reader.interface.takeByte() catch break;
                    tail = .{ tail[1], tail[2], tail[3], byte };
                }
                var out: [256]u8 = undefined;
                var writer = stream.writer(std.testing.io, &out);
                writer.interface.writeAll("HTTP/1.1 401 Unauthorized\r\nwww-authenticate: Basic realm=\"bay test\"\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch continue;
                writer.interface.flush() catch continue;
            }
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, Serve.run, .{ &server, &done });
    defer {
        // The server's last accept is ended by a connection of its own.
        done.store(true, .release);
        if (server.socket.address.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        thread.join();
    }

    const history = try History.open(io, a, &environ, try std.Io.Dir.path.join(a, &.{ root, "history.git" }));
    const repository = try a.print("http://127.0.0.1:{d}/owner/repo.git", .{server.socket.address.getPort()});
    const commit = "5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    const ran = try run(a, io, history.environ, null, &.{ "git", "-C", history.directory, "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--filter=tree:0", repository, commit ++ ":refs/pins/" ++ commit });
    try std.testing.expect(!(ran.term == .exited and ran.term.exited == 0));
    const said = ran.stderr.readForParse();
    if (std.mem.find(u8, said, "terminal prompts disabled") == null) {
        std.debug.print("git asked for a credential otherwise than failing at once:\n{s}\n", .{said});
        return error.TestUnexpectedResult;
    }
    // Git Credential Manager, where it is git's helper, is told the same.
    try std.testing.expectEqualStrings("never", (try environment(a, &environ)).get("GCM_INTERACTIVE").?);
}

test "a git fetching what bay reads runs an ssh that asks nothing where the person names none, and a release's git keeps the person's ssh" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // git reads none of the person's configuration: only what a case writes in its global one.
    var environ = try std.testing.environ.createMap(a);
    const global = try std.Io.Dir.path.join(a, &.{ root, "gitconfig" });
    try tmp.dir.writeFile(io, .{ .sub_path = "gitconfig", .data = "" });
    try environ.put("GIT_CONFIG_NOSYSTEM", "1");
    try environ.put("GIT_CONFIG_GLOBAL", global);
    for ([_][]const u8{ "GIT_SSH", "GIT_SSH_COMMAND", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT" }) |name| _ = environ.swapRemove(name);
    const history_dir = try std.Io.Dir.path.join(a, &.{ root, "history.git" });
    const sshOf = struct {
        fn of(arena_a: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
            // Read by the shell git runs an alias with, its own expansion and printf, a builtin of
            // every sh: no program of the machine's. The FreeBSD machine has no printenv, and a
            // `|| true` behind it read its "not found" as an ssh unset (nightly 49511750670).
            const ran = try run(arena_a, std.testing.io, env, null, &.{ "git", "-c", "alias.ssh-of=!printf '%s\\n' \"$GIT_SSH_COMMAND\"", "ssh-of" });
            try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
            return std.mem.trim(u8, ran.stdout.readForParse(), " \r\n");
        }
    }.of;

    // The history's fetch, where the person names no ssh: one that asks nothing and gives a silent connection up.
    try std.testing.expectEqualStrings("ssh -o ControlMaster=no -o BatchMode=yes -o ConnectTimeout=60 -o ServerAliveInterval=15 -o ServerAliveCountMax=4", try sshOf(a, (try History.open(io, a, &environ, history_dir)).environ));
    // A release's git: ssh as the person has it.
    try std.testing.expectEqualStrings("", try sshOf(a, &environ));
    // An ssh the person names is theirs, never replaced.
    var named = try environ.clone(a);
    try named.put("GIT_SSH_COMMAND", "ssh -i key");
    try std.testing.expectEqualStrings("ssh -i key", try sshOf(a, (try History.open(io, a, &named, history_dir)).environ));
    var program = try environ.clone(a);
    try program.put("GIT_SSH", "plink");
    try std.testing.expectEqualStrings("", try sshOf(a, (try History.open(io, a, &program, history_dir)).environ));
    try tmp.dir.writeFile(io, .{ .sub_path = "gitconfig", .data = "[core]\n\tsshCommand = ssh -i key\n" });
    try std.testing.expectEqualStrings("", try sshOf(a, (try History.open(io, a, &environ, history_dir)).environ));
}

test "a git whose remote takes its connection and says nothing ends at the seconds the environment gives it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var environ = try testEnvironment(a, io, tmp.dir, root);
    // bay's data directory, where git writes what comes of the remote.
    for ([_][]const u8{ "XDG_DATA_HOME", "LOCALAPPDATA" }) |name| try environ.put(name, root);
    try environ.put(network.timeout_variable, "1");
    // Its connections are taken by the system, and nothing ever reads one.
    var silent: download.Loopback = try .init(io);
    defer silent.deinit(io);
    const url = try a.print("{s}/r", .{try silent.url(a)});
    const started = Io.Clock.awake.now(io);
    const ran = try runTried(a, io, try anyone(io, a, &environ), null, &.{ "git", "ls-remote", url }, .{ .tries = 1 });
    try std.testing.expect(started.durationTo(Io.Clock.awake.now(io)).nanoseconds < 30 * std.time.ns_per_s);
    try std.testing.expect(silenced(ran.stderr.readForParse()));
}

test "a pinned git URL's repository, ref and commit" {
    const pinned = parts("git+ssh://git@example.org/owner/repo.git?ref=v1.2.0#5d2a92141f0298d76dc5fd602526d55a62b4e11a");
    try std.testing.expectEqualStrings("ssh://git@example.org/owner/repo.git", pinned.repository);
    try std.testing.expectEqualStrings("v1.2.0", pinned.ref.?);
    try std.testing.expect(isCommit(pinned.fragment.?));
    const asked = parts("git+file:///srv/repo#main");
    try std.testing.expectEqualStrings("file:///srv/repo", asked.repository);
    try std.testing.expectEqual(null, asked.ref);
    try std.testing.expectEqualStrings("main", asked.fragment.?);
    try std.testing.expect(handles("git+ssh://git@example.org/a"));
    try std.testing.expect(!handles("git+https://example.org/a"));
}

test "a release pin names a version tag and its commit; a branch, a bare commit or no ref does not" {
    const commit = "5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    const pin = releasePin("git+https://github.com/o/r?ref=v1.2.0#" ++ commit).?;
    try std.testing.expectEqualStrings("v1.2.0", pin.ref);
    try std.testing.expectEqualStrings(commit, pin.commit);
    try std.testing.expect(releasePin("git+https://github.com/o/r?ref=0.3.0-rc.1#" ++ commit) != null);
    for ([_][]const u8{
        "git+https://github.com/o/r?ref=aegis-0.2#" ++ commit,
        "git+https://github.com/o/r?ref=main#" ++ commit,
        "git+https://github.com/o/r#" ++ commit,
        "git+https://github.com/o/r?ref=v1.2.0",
        "git+https://github.com/o/r",
        "https://github.com/o/r/archive/v1.2.0.tar.gz",
    }) |url| try std.testing.expect(releasePin(url) == null);
}

test "a pin's commit is its fragment when the fragment is one" {
    const commit = "5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    const at = commitOf("git+https://github.com/o/r?ref=main#" ++ commit).?;
    try std.testing.expectEqualStrings("https://github.com/o/r", at.repository);
    try std.testing.expectEqualStrings(commit, at.id);
    try std.testing.expect(commitOf("git+https://github.com/o/r#main") == null);
    try std.testing.expect(commitOf("https://example.org/r.tar.gz#" ++ commit) == null);
}
