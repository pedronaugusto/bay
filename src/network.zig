//! How bay reaches a network (docs/design.md, Reaching a network): what holds for each request
//! it makes, each git it runs against a remote and each fetch it has Zig make. The settings are
//! the environment's, a machine's and no package's; what bay runs inherits them.
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const intake = @import("intake.zig");
const say = @import("say.zig");
const Wait = intake.Wait;

/// The seconds one request, or one git, may take in all.
pub const timeout_variable = "BAY_NETWORK_TIMEOUT";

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

    /// What `environ` sets; a value bay cannot use is said, by its variable, and refused.
    pub fn read(io: Io, environ: *const std.process.Environ.Map) say.Failure!Settings {
        var settings: Settings = .{};
        const seconds = environ.get(timeout_variable) orelse "";
        if (seconds.len != 0) settings.timeout = timeoutOf(seconds) orelse
            try say.fail(io, "{s} is the seconds one request or one git may take, from 1 to {d}, and not {s}", .{ timeout_variable, most_seconds, seconds });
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
};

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
