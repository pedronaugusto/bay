//! How bay reaches a network (docs/design.md, Reaching a network): what holds for each request
//! it makes, each git it runs against a remote and each fetch it has Zig make. The settings are
//! the environment's, a machine's and no package's; what bay runs inherits them.
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const intake = @import("intake.zig");
const say = @import("say.zig");
const prefix = @import("prefix.zig");
const Prefix = prefix.Prefix;
const Wait = intake.Wait;

/// The seconds one request, or one git, may take in all.
pub const timeout_variable = "BAY_NETWORK_TIMEOUT";

/// Whether no network is reached at all: `--offline` sets it for the run and what it starts.
pub const offline_variable = "BAY_OFFLINE";

/// Where bay asks for what lies under a URL instead: `<prefix>=<prefix>` pairs parted by spaces,
/// `https://github.com=https://mirror.example.org/github`. The first that covers a URL is taken.
pub const mirror_variable = "BAY_MIRROR";

/// The bound where `timeout_variable` sets none: an archive of hundreds of megabytes over a slow
/// link, and no longer. A connection gone silent ends in no error of its own, and what waits on
/// it would wait for good.
const default_timeout: Wait = .literal("15m");

/// The longest `timeout_variable` sets: a day.
const most_seconds = 24 * 60 * 60;

/// How long a remote may send nothing before its connection is taken for a dead one, where the
/// whole bound is no less: a connection gone silent mostly answers when asked anew.
const longest_silence: Wait = .literal("60s");

/// How bay reaches a network, as the environment sets it.
pub const Settings = struct {
    /// The whole time one request, one git, or one of Zig's fetches is given.
    timeout: Wait = default_timeout,
    /// No network is reached: what is not on this machine is refused, by name.
    offline: bool = false,
    /// The pairs of `mirror_variable`, each one bay can use.
    mirror: []const u8 = "",

    /// What `environ` sets; a value bay cannot use is said, by its variable, and refused.
    pub fn read(io: Io, environ: *const std.process.Environ.Map) say.Failure!Settings {
        var settings: Settings = .{};
        const offline = environ.get(offline_variable) orelse "";
        if (offline.len != 0) settings.offline = truthOf(offline) orelse
            try say.fail(io, "{s} is 1 or 0, true or false, yes or no, on or off, and not {s}", .{ offline_variable, offline });
        const seconds = environ.get(timeout_variable) orelse "";
        if (seconds.len != 0) settings.timeout = timeoutOf(seconds) orelse
            try say.fail(io, "{s} is the seconds one request or one git may take, from 1 to {d}, and not {s}", .{ timeout_variable, most_seconds, seconds });
        settings.mirror = environ.get(mirror_variable) orelse "";
        var given = settings.pairs();
        var number: usize = 1;
        // The pair is not repeated: a person may have written a password in it.
        while (given.next()) |pair| : (number += 1) if (Mirror.read(pair) == null)
            try say.fail(io, "{s} holds pairs parted by spaces, each the start of a URL, = and the start of the one asked in its place, as https://github.com=https://mirror.example.org/github is, both http(s) with no user; pair {d} is none", .{ mirror_variable, number });
        return settings;
    }

    /// `wait`, or the whole bound where that is less.
    pub fn within(settings: Settings, wait: Wait) Wait {
        return if (wait.compare(settings.timeout) == .gt) settings.timeout else wait;
    }

    /// How long a remote may send nothing before it is given up.
    pub fn silence(settings: Settings) Wait {
        return settings.within(longest_silence);
    }

    /// How long each try of a fetch Zig makes may take in all. Zig's fetch has no read timeout:
    /// it is given up early and tried again, and the last try has the whole bound, for a line
    /// that is slow and not silent.
    pub fn tries(settings: Settings) [3]Wait {
        return .{ settings.within(.literal("1m")), settings.within(.literal("3m")), settings.timeout };
    }

    /// Refuses `remote`, a URL or another name a git knows one by, where it is on a network and
    /// none is to be reached. Asked before each request, and each program that would make one.
    pub fn reach(settings: Settings, io: Io, remote: []const u8) say.Failure!void {
        if (!settings.offline or onDisk(remote)) return;
        try say.fail(io, "{s} is on a network, and this run reaches none (--offline, or {s})", .{ remote, offline_variable });
    }

    fn pairs(settings: Settings) std.mem.TokenIterator(u8, .any) {
        return std.mem.tokenizeAny(u8, settings.mirror, " \t\r\n");
    }

    /// Where `url` is asked for: under the mirror that stands for it, `git+` or `bay+` kept before
    /// it, or as it is. What it must hash to, its digest and its signature are what they were.
    pub fn place(settings: Settings, a: std.mem.Allocator, url: []const u8) error{OutOfMemory}![]const u8 {
        var mirrors = settings.pairs();
        while (mirrors.next()) |pair| {
            const mirror = Mirror.read(pair) orelse continue; // none: `read` refused it
            const rest = mirror.of.after(url) orelse continue;
            return a.print("{s}{s}{s}", .{ url[0 .. url.len - prefix.bare(url).len], mirror.at.text, rest });
        }
        return url;
    }

    /// Refuses to leave `url`, which bay could not bring itself, to Zig's own fetch where that
    /// would ask another host than bay does.
    pub fn leave(settings: Settings, io: Io, a: std.mem.Allocator, url: []const u8) !void {
        const placed = try settings.place(a, url);
        if (std.mem.eql(u8, placed, url)) return;
        try say.fail(io, "{s} could not be brought from {s}, where {s} has it asked for, and Zig, which knows no mirror, is not left to fetch it; bay brings a repository with git, at a tag, a branch or a commit after #", .{ url, placed, mirror_variable });
    }

    /// Whether bay reaches a network otherwise than Zig would, so that Zig is to fetch nothing
    /// itself: bay brings what a build takes, or says what is not here.
    pub fn apart(settings: Settings) bool {
        return settings.offline or settings.mirror.len != 0;
    }

    /// The environment of a Zig that only configures or unpacks: `environ`, and where bay
    /// reaches a network otherwise (`apart`) with proxies at which nothing listens. Zig 0.17 has
    /// no way to be told to fetch nothing, and reaches no host but through the proxy it is given.
    pub fn forZig(settings: Settings, a: std.mem.Allocator, environ: *const std.process.Environ.Map) error{OutOfMemory}!*const std.process.Environ.Map {
        if (!settings.apart()) return environ;
        const closed = try a.create(std.process.Environ.Map);
        closed.* = try environ.clone(a);
        for ([_][]const u8{ "https_proxy", "HTTPS_PROXY", "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" }) |name| try closed.put(name, nowhere);
        for ([_][]const u8{ "no_proxy", "NO_PROXY" }) |name| _ = closed.swapRemove(name);
        return closed;
    }
};

/// One pair of `mirror_variable`: what is under `of` is asked for under `at`.
const Mirror = struct {
    of: Prefix,
    at: Prefix,

    fn read(pair: []const u8) ?Mirror {
        const own, const other = std.mem.cutScalar(u8, pair, '=') orelse return null;
        const mirror: Mirror = .{ .of = web(own) orelse return null, .at = web(other) orelse return null };
        return mirror;
    }

    /// `text` as a prefix bay makes requests under: git has settings of its own for what it reaches over ssh.
    fn web(text: []const u8) ?Prefix {
        const found = Prefix.init(text) orelse return null;
        for ([_][]const u8{ "https", "http" }) |scheme| if (std.ascii.eqlIgnoreCase(found.parts.scheme, scheme)) return found;
        return null;
    }
};

/// A proxy nothing listens at: port 9 is the discard service's, which no system runs.
const nowhere = "http://127.0.0.1:9";

/// Whether `remote` is a file or a repository on this machine's disk, by its URL as a manifest
/// writes one (`git+file://`) or as git and Zig take it (`file:`).
pub fn onDisk(remote: []const u8) bool {
    return std.mem.startsWith(u8, if (std.mem.startsWith(u8, remote, "git+")) remote["git+".len..] else remote, "file:");
}

/// What a person writes for yes and no, as the command line takes a flag's value.
fn truthOf(text: []const u8) ?bool {
    for ([_][]const u8{ "1", "true", "yes", "on" }) |yes| if (std.ascii.eqlIgnoreCase(text, yes)) return true;
    for ([_][]const u8{ "0", "false", "no", "off" }) |no| if (std.ascii.eqlIgnoreCase(text, no)) return false;
    return null;
}

fn timeoutOf(text: []const u8) ?Wait {
    const seconds = std.fmt.parseUnsigned(u32, text, 10) catch return null;
    if (seconds == 0 or seconds > most_seconds) return null;
    return Wait.literal("1s").saturatingMul(seconds);
}

/// How long a program that reaches a remote runs before bay says what it waits for.
const first_word: Wait = .literal("10s");
/// How often it is said again.
const next_word: Wait = .literal("1m");

/// What a program bay runs against a remote waits for, said while it runs: a git says nothing
/// itself, and a person looking at a silent terminal cannot tell a slow remote from a dead one.
pub const Waiting = struct {
    /// What runs, `git fetch`.
    what: []const u8,
    /// The remote as a person knows it (`shown`).
    remote: []const u8,
    /// When it is given up.
    timeout: Wait,

    /// Says it after `first_word` and each `next_word` from then on, until canceled: run beside
    /// the program it is of.
    pub fn tell(waiting: Waiting, io: Io) Io.Cancelable!void {
        var waited = first_word;
        try io.sleep(first_word.toIoDuration(), .awake);
        while (true) {
            say.note(io, "{f}", .{waiting.after(waited)}) catch |err| switch (err) {
                // stderr takes no more: the program's own end says how it went.
                error.WriteFailed => return,
            };
            try io.sleep(next_word.toIoDuration(), .awake);
            waited = waited.saturatingAdd(next_word);
        }
    }

    const Said = struct {
        waiting: Waiting,
        waited: Wait,

        pub fn format(said: Said, w: *Io.Writer) Io.Writer.Error!void {
            try w.print("{s} has waited {f} for {s}; it is given up at {f} ({s} sets it)", .{ said.waiting.what, said.waited, said.waiting.remote, said.waiting.timeout, timeout_variable });
        }
    };

    fn after(waiting: Waiting, waited: Wait) Said {
        return .{ .waiting = waiting, .waited = waited };
    }
};

/// `remote` for a person to read, without who asks: what stands before the `@` of a URL's host
/// may be a password.
pub fn shown(a: std.mem.Allocator, remote: []const u8) error{OutOfMemory}![]const u8 {
    const scheme = if (std.mem.find(u8, remote, "://")) |at| at + "://".len else return remote;
    const end = std.mem.findAnyPos(u8, remote, scheme, "/?#") orelse remote.len;
    const at = std.mem.findScalarLast(u8, remote[scheme..end], '@') orelse return remote;
    return a.print("{s}{s}", .{ remote[0..scheme], remote[scheme + at + 1 ..] });
}

test "the bound of a request is the environment's seconds, and shortens a silence and a try that are longer" {
    const io = std.testing.io;
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    const unset: Settings = try .read(io, &environ);
    try std.testing.expectEqual(Wait.literal("15m"), unset.timeout);
    try std.testing.expectEqual(Wait.literal("60s"), unset.silence());
    try std.testing.expectEqual([3]Wait{ .literal("1m"), .literal("3m"), .literal("15m") }, unset.tries());
    // Empty is unset, as every variable of bay's is.
    try environ.put(timeout_variable, "");
    try std.testing.expectEqual(unset.timeout, (try Settings.read(io, &environ)).timeout);
    try environ.put(timeout_variable, "20");
    const short: Settings = try .read(io, &environ);
    try std.testing.expectEqual(Wait.literal("20s"), short.timeout);
    try std.testing.expectEqual(Wait.literal("20s"), short.silence());
    try std.testing.expectEqual([3]Wait{ .literal("20s"), .literal("20s"), .literal("20s") }, short.tries());
    try std.testing.expectEqual(Wait.literal("5s"), short.within(.literal("5s")));
    try std.testing.expectEqual(Wait.literal("60s").saturatingMul(60 * 24), timeoutOf("86400").?);
    for ([_][]const u8{ "0", "86401", "4294967296", "-1", "1.5", "60s", " 5", "x" }) |text| try std.testing.expectEqual(null, timeoutOf(text));
}

test "a run that is offline refuses what is on a network, and gives Zig proxies at which nothing listens" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("no_proxy", "example.org");
    try environ.put("KEPT", "1");
    const online: Settings = try .read(io, &environ);
    try std.testing.expect(!online.offline);
    try online.reach(io, "https://example.org/r");
    try std.testing.expect(try online.forZig(a, &environ) == &environ);
    try environ.put(offline_variable, "yes");
    const offline: Settings = try .read(io, &environ);
    try std.testing.expect(offline.offline);
    for ([_][]const u8{ "https://example.org/r", "git+ssh://git@example.org/r", "git@example.org:o/r", "origin" }) |remote| try std.testing.expectError(error.Reported, offline.reach(io, remote));
    for ([_][]const u8{ "file:///srv/r", "git+file:///srv/r", "file:C:/r.tar" }) |remote| try offline.reach(io, remote);
    const closed = try offline.forZig(a, &environ);
    try std.testing.expectEqualStrings(nowhere, closed.get("https_proxy").?);
    try std.testing.expectEqualStrings(nowhere, closed.get("HTTP_PROXY").?);
    try std.testing.expectEqual(null, closed.get("no_proxy"));
    try std.testing.expectEqualStrings("1", closed.get("KEPT").?);
    // The environment given is as it was.
    try std.testing.expectEqualStrings("example.org", environ.get("no_proxy").?);
    try environ.put(offline_variable, "0");
    try std.testing.expect(!(try Settings.read(io, &environ)).offline);
    try environ.put(offline_variable, "maybe");
    try std.testing.expectError(error.Reported, Settings.read(io, &environ));
}

test "a URL is asked for under the first mirror that covers it, and the rest of it is as it was" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try std.testing.expect(!(try Settings.read(io, &environ)).apart());
    try environ.put(mirror_variable, "https://github.com/owner=https://mine.example.org  https://github.com/=https://mirror.example.org/github/");
    const settings: Settings = try .read(io, &environ);
    try std.testing.expect(settings.apart());
    for ([_][2][]const u8{
        .{ "git+https://github.com/owner/r?ref=v1#0", "git+https://mine.example.org/r?ref=v1#0" },
        .{ "https://github.com/owner-two/r/archive/v1.tar.gz", "https://mirror.example.org/github/owner-two/r/archive/v1.tar.gz" },
        .{ "bay+https://github.com/o/r.zip", "bay+https://mirror.example.org/github/o/r.zip" },
        .{ "https://github.com", "https://mirror.example.org/github" },
        .{ "https://codeberg.org/o/r", "https://codeberg.org/o/r" },
        .{ "git+ssh://git@github.com/o/r", "git+ssh://git@github.com/o/r" },
        // Out of the place it names: asked for as it is written.
        .{ "https://github.com/owner/../o/r", "https://github.com/owner/../o/r" },
    }) |case| try std.testing.expectEqualStrings(case[1], try settings.place(a, case[0]));
    try std.testing.expectError(error.Reported, settings.leave(io, a, "git+https://github.com/o/r"));
    try settings.leave(io, a, "git+https://codeberg.org/o/r");
    for ([_][]const u8{ "https://github.com", "https://github.com=", "=https://a.org", "github.com=a.org", "https://github.com=https://me:secret@a.org", "https://github.com=file:///srv", "https://a.org=https://b.org x" }) |text| {
        try environ.put(mirror_variable, text);
        try std.testing.expectError(error.Reported, Settings.read(io, &environ));
    }
}

test "a wait says what runs, how long it has waited, for which remote and when it ends" {
    const waiting: Waiting = .{ .what = "git fetch", .remote = "https://example.org/r", .timeout = .literal("20s") };
    const said = try std.testing.allocator.print("{f}", .{waiting.after(first_word)});
    defer std.testing.allocator.free(said);
    try std.testing.expectEqualStrings("git fetch has waited 10s for https://example.org/r; it is given up at 20s (BAY_NETWORK_TIMEOUT sets it)", said);
}

test "a remote is shown without the user and the password its URL may hold" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("https://example.org/r@2", try shown(a, "https://example.org/r@2"));
    try std.testing.expectEqualStrings("https://example.org:8443/r", try shown(a, "https://me:pa@ss@example.org:8443/r"));
    try std.testing.expectEqualStrings("ssh://example.org", try shown(a, "ssh://git@example.org"));
    for ([_][]const u8{ "origin", "git@example.org:o/r", "file:///srv/r", "://", "" }) |remote| try std.testing.expectEqualStrings(remote, try shown(a, remote));
}
