//! How bay reaches a network (docs/design.md, Reaching a network): what holds for each request
//! it makes, each git it runs against a remote and each fetch it has Zig make. The settings are
//! the environment's, a machine's and no package's; what bay runs inherits them.
const std = @import("std");
const Io = std.Io;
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

/// What the variable that holds one host's token starts with: `BAY_TOKEN_GIT_EXAMPLE_ORG` is
/// git.example.org's (`tokenName`).
pub const token_prefix = "BAY_TOKEN_";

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
    /// The environment that holds a token; null where none does. A token is read where it is sent,
    /// and kept nowhere else.
    tokens: ?*const std.process.Environ.Map = null,

    /// What `environ` sets; a value bay cannot use is said, by its variable, and refused.
    pub fn read(io: Io, environ: *const std.process.Environ.Map) say.Failure!Settings {
        var settings: Settings = .{};
        const offline = environ.get(offline_variable) orelse "";
        if (offline.len != 0) settings.offline = truthOf(offline) orelse
            try say.fail(io, "{s} is 1 or 0, true or false, yes or no, on or off, and not {s}", .{ offline_variable, offline });
        const seconds = environ.get(timeout_variable) orelse "";
        if (seconds.len != 0) settings.timeout = timeoutOf(seconds) orelse
            try say.fail(io, "{s} is the seconds one request or one git may take, from 1 to {d}, and not {s}", .{ timeout_variable, most_seconds, seconds });
        // Only the variable is named: what is wrong with a token is no reason to print it.
        for (environ.keys(), environ.values()) |name, token| if (isToken(name) and token.len != 0) {
            for (token) |byte| if (byte <= ' ' or byte >= 0x7f)
                try say.fail(io, "{s} holds a space or a byte that is not printable ASCII, which no token has", .{name});
            settings.tokens = environ;
        };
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

    /// What bay says it is to the host of `url`, where it is asked (`place`): the value of an
    /// `Authorization` header, of that host's token. Null where the host has none, and for a URL
    /// whose request others could read: only https is asked as anyone, and http on this machine
    /// alone. It is for the origin of `url`, its scheme, host and port: not for another one a
    /// redirect leads to.
    pub fn authorization(settings: Settings, a: std.mem.Allocator, url: []const u8) error{OutOfMemory}!?[]const u8 {
        const environ = settings.tokens orelse return null;
        const parts = prefix.Parts.of(prefix.bare(url)) orelse return null;
        const port: u16 = if (std.ascii.eqlIgnoreCase(parts.scheme, "https")) 443 else if (std.ascii.eqlIgnoreCase(parts.scheme, "http") and onLoopback(parts.host)) 80 else return null;
        const token = environ.get(try tokenName(a, parts.host, port) orelse return null) orelse return null;
        if (token.len == 0) return null;
        // No bearer token has a colon in it (RFC 6750), and Basic's user and password are parted by one.
        if (std.mem.findScalar(u8, token, ':') == null) return try a.print("Bearer {s}", .{token});
        const encoder = std.base64.standard.Encoder;
        const encoded = try a.alloc(u8, encoder.calcSize(token.len));
        return try a.print("Basic {s}", .{encoder.encode(encoded, token)});
    }

    /// Refuses to leave `url`, which bay could not bring itself, to Zig's own fetch where that
    /// would ask another host than bay does, or ask as no one.
    pub fn leave(settings: Settings, io: Io, a: std.mem.Allocator, url: []const u8) !void {
        const placed = try settings.place(a, url);
        if (std.mem.eql(u8, placed, url)) {
            if (try settings.authorization(a, url) == null) return;
            try say.fail(io, "{s} could not be brought with its host's token, and Zig, which is given none, is not left to fetch it; bay brings a repository with git, at a tag, a branch or a commit after #", .{url});
        }
        try say.fail(io, "{s} could not be brought from {s}, where {s} has it asked for, and Zig, which knows no mirror, is not left to fetch it; bay brings a repository with git, at a tag, a branch or a commit after #", .{ url, placed, mirror_variable });
    }

    /// What is said after why bay could not bring `url` itself: that Zig fetches it, unless it is
    /// not left to (`leave`), which says so next.
    pub fn next(settings: Settings, a: std.mem.Allocator, url: []const u8) error{OutOfMemory}![]const u8 {
        const zigs = std.mem.eql(u8, try settings.place(a, url), url) and try settings.authorization(a, url) == null;
        return if (zigs) "; Zig fetches it" else "";
    }

    /// Whether bay reaches a network otherwise than Zig would, so that Zig is to fetch nothing
    /// itself: bay brings what a build takes, or says what is not here.
    pub fn apart(settings: Settings) bool {
        return settings.offline or settings.mirror.len != 0 or settings.tokens != null;
    }

    /// The environment of a Zig that only configures or unpacks: `environ` without tokens
    /// (`withoutTokens`), and where bay reaches a network otherwise (`apart`) with proxies at which
    /// nothing listens. Zig 0.17 has no way to be told to fetch nothing, and reaches no host but
    /// through the proxy it is given.
    pub fn forZig(settings: Settings, a: std.mem.Allocator, environ: *const std.process.Environ.Map) error{OutOfMemory}!*const std.process.Environ.Map {
        if (!settings.apart()) return environ;
        const closed = try a.create(std.process.Environ.Map);
        closed.* = try (try withoutTokens(a, environ)).clone(a);
        for ([_][]const u8{ "https_proxy", "HTTPS_PROXY", "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" }) |name| try closed.put(name, nowhere);
        for ([_][]const u8{ "no_proxy", "NO_PROXY" }) |name| _ = closed.swapRemove(name);
        return closed;
    }

    /// The environment of a Zig a package is left to (`leave`), which fetches what that package
    /// depends on along with it. A host with a token refuses that Zig, which bay then says; a
    /// host a mirror stands for would answer it, so with a mirror it reaches none, as offline.
    pub fn forFetch(settings: Settings, a: std.mem.Allocator, environ: *const std.process.Environ.Map) error{OutOfMemory}!*const std.process.Environ.Map {
        return if (settings.offline or settings.mirror.len != 0) settings.forZig(a, environ) else withoutTokens(a, environ);
    }
};

/// `environ` for a program that is no bay: a build runs what its packages wrote, and a token is for
/// a host and none of them.
pub fn withoutTokens(a: std.mem.Allocator, environ: *const std.process.Environ.Map) error{OutOfMemory}!*const std.process.Environ.Map {
    for (environ.keys()) |name| {
        if (isToken(name)) break;
    } else return environ;
    const plain = try a.create(std.process.Environ.Map);
    plain.* = try environ.clone(a);
    for (environ.keys()) |name| if (isToken(name)) {
        _ = plain.swapRemove(name);
    };
    return plain;
}

/// Whether the variable `name` holds a token; in any case, as Windows has one.
fn isToken(name: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, token_prefix);
}

/// The variable of the token of `host`, as a URL writes it, `port` being its scheme's own: a dot is
/// `_`, a hyphen `__`, and a port that is another follows after `_`, so git.example-two.org:8443 is
/// `BAY_TOKEN_GIT_EXAMPLE__TWO_ORG_8443`. Null for a host two of which could have one name: one with
/// a hyphen at a label's end, an empty label or another character, or whose last label is a number
/// and which is no IPv4 address. An IPv6 address has none.
fn tokenName(a: std.mem.Allocator, host: []const u8, port: u16) error{OutOfMemory}!?[]const u8 {
    const colon = std.mem.findScalar(u8, host, ':') orelse host.len;
    var name: std.ArrayList(u8) = .empty;
    try name.appendSlice(a, token_prefix);
    var labels = std.mem.splitScalar(u8, host[0..colon], '.');
    var count: usize = 0;
    var numbers: usize = 0;
    var last_is_number = false;
    while (labels.next()) |label| : (count += 1) {
        if (label.len == 0 or label[0] == '-' or label[label.len - 1] == '-') return null;
        if (count != 0) try name.append(a, '_');
        last_is_number = true;
        for (label) |byte| {
            if (byte == '-') try name.appendSlice(a, "__") else if (std.ascii.isAlphanumeric(byte)) try name.append(a, std.ascii.toUpper(byte)) else return null;
            if (!std.ascii.isDigit(byte)) last_is_number = false;
        }
        if (last_is_number) numbers += 1;
    }
    if (last_is_number and (count != 4 or numbers != 4)) return null;
    if (colon == host.len) return name.items;
    const digits = host[colon + 1 ..];
    if (digits.len == 0) return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    const own = std.fmt.parseUnsigned(u16, digits, 10) catch return null;
    if (own != port) try name.appendSlice(a, try a.print("_{d}", .{own}));
    return name.items;
}

/// Whether `host`, as a URL writes it, is this machine: by an address, or by the one name that is
/// never looked up elsewhere.
fn onLoopback(host: []const u8) bool {
    const name = host[0 .. std.mem.findScalar(u8, host, ':') orelse host.len];
    if (std.ascii.eqlIgnoreCase(name, "localhost")) return true;
    const address = std.Io.net.IpAddress.parse(name, 0) catch return false;
    return address == .ip4 and address.ip4.bytes[0] == 127;
}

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
            const taken = if (say.note(io, "{f}", .{waiting.after(waited)})) true else |err| switch (err) {
                // Canceled while it wrote, or stderr takes no more and there is nobody to tell:
                // the program's own end says how it went.
                error.WriteFailed => false,
            };
            if (!taken) return;
            try io.sleep(next_word.toIoDuration(), .awake);
            waited = waited.saturatingAdd(next_word);
        }
    }

    /// What is said once, before the program runs, where nothing can run beside it to say more.
    pub fn format(waiting: Waiting, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{s} may wait for {s}; it is given up at {f} ({s} sets it)", .{ waiting.what, waiting.remote, waiting.timeout, timeout_variable });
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
    try std.testing.expectEqualStrings("", try settings.next(a, "git+https://github.com/o/r"));
    try std.testing.expectEqualStrings("; Zig fetches it", try settings.next(a, "git+https://codeberg.org/o/r"));
    try settings.leave(io, a, "git+https://codeberg.org/o/r");
    for ([_][]const u8{ "https://github.com", "https://github.com=", "=https://a.org", "github.com=a.org", "https://github.com=https://me:secret@a.org", "https://github.com=file:///srv", "https://a.org=https://b.org x" }) |text| {
        try environ.put(mirror_variable, text);
        try std.testing.expectError(error.Reported, Settings.read(io, &environ));
    }
}

test "a token is its own host's, sent over https or on this machine, and named by a variable no other host has" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("KEPT", "1");
    try std.testing.expect(try withoutTokens(a, &environ) == &environ);
    try environ.put("BAY_TOKEN_GIT_EXAMPLE__TWO_ORG", "abc.DEF-1");
    try environ.put("BAY_TOKEN_GIT_EXAMPLE__TWO_ORG_8443", "me:secret");
    try environ.put("BAY_TOKEN_127_0_0_1", "here");
    try environ.put("BAY_TOKEN_EMPTY_ORG", "");
    const settings: Settings = try .read(io, &environ);
    try std.testing.expect(settings.apart());
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "https://git.example-two.org/o/r", "Bearer abc.DEF-1" },
        .{ "git+https://GIT.example-two.org:443/o/r?ref=v1#0", "Bearer abc.DEF-1" },
        // RFC 7617's encoding of `me:secret`.
        .{ "bay+https://git.example-two.org:8443/a.zip", "Basic bWU6c2VjcmV0" },
        .{ "http://127.0.0.1:80/r", "Bearer here" },
        .{ "http://127.0.0.1/r", "Bearer here" },
        // Another host, another port, or a line others read.
        .{ "https://git.example-two.org.evil.org/o/r", null },
        .{ "https://example-two.org/o/r", null },
        .{ "https://git.example-two.org:8444/o/r", null },
        .{ "http://git.example-two.org/o/r", null },
        .{ "http://127.0.0.1:8080/r", null },
        .{ "https://git.example-two.org@evil.org/o/r", null },
        .{ "https://evil.org\\@git.example-two.org/o/r", null },
        .{ "https://git.example-two.org.:443/o/r", null },
        .{ "git+ssh://git@git.example-two.org/o/r", null },
        .{ "https://empty.org/", null },
    }) |case| {
        const said = try settings.authorization(a, case[0]);
        if (case[1]) |expected| try std.testing.expectEqualStrings(expected, said.?) else try std.testing.expectEqual(null, said);
    }
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "a-b.org", "BAY_TOKEN_A__B_ORG" },
        .{ "localhost:8080", "BAY_TOKEN_LOCALHOST_8080" },
        .{ "10.0.0.1:0443", "BAY_TOKEN_10_0_0_1" },
        // Each would share its name with another host's, or is written as none may be.
        .{ "a-.b", null },
        .{ "a.-b", null },
        .{ "a..b", null },
        .{ "a_b.org", null },
        .{ "a.8443", null },
        .{ "10.0.0.1.8443", null },
        .{ "a%2eb.org", null },
        .{ "[::1]", null },
        .{ "a.org:", null },
        .{ "a.org:+443", null },
        .{ "a.org:99999", null },
    }) |case| {
        const name = try tokenName(a, case[0], 443);
        if (case[1]) |expected| try std.testing.expectEqualStrings(expected, name.?) else try std.testing.expectEqual(null, name);
    }
    // What a build runs sees none of them.
    const plain = try withoutTokens(a, &environ);
    try std.testing.expectEqual(1, plain.count());
    try std.testing.expectEqualStrings("1", plain.get("KEPT").?);
    const configuring = try settings.forZig(a, &environ);
    try std.testing.expectEqual(null, configuring.get("BAY_TOKEN_127_0_0_1"));
    try std.testing.expectEqualStrings(nowhere, configuring.get("https_proxy").?);
    // Left to fetch a package of a host with no token, Zig reaches it.
    const fetching = try settings.forFetch(a, &environ);
    try std.testing.expectEqual(null, fetching.get("BAY_TOKEN_127_0_0_1"));
    try std.testing.expectEqual(null, fetching.get("https_proxy"));
    try std.testing.expectError(error.Reported, settings.leave(io, a, "https://git.example-two.org/o/r"));
    try settings.leave(io, a, "https://example.org/o/r");
    for ([_][]const u8{ "two words", "line\r\nx-more: 1", "caf\xc3\xa9" }) |token| {
        try environ.put("BAY_TOKEN_EXAMPLE_ORG", token);
        try std.testing.expectError(error.Reported, Settings.read(io, &environ));
    }
}

test "a wait says what runs, how long it has waited, for which remote and when it ends" {
    const waiting: Waiting = .{ .what = "git fetch", .remote = "https://example.org/r", .timeout = .literal("20s") };
    const said = try std.testing.allocator.print("{f}", .{waiting.after(first_word)});
    defer std.testing.allocator.free(said);
    try std.testing.expectEqualStrings("git fetch has waited 10s for https://example.org/r; it is given up at 20s (BAY_NETWORK_TIMEOUT sets it)", said);
    try std.testing.expectFmt("git fetch may wait for https://example.org/r; it is given up at 20s (BAY_NETWORK_TIMEOUT sets it)", "{f}", .{waiting});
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
