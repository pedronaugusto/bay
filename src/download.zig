//! The HTTP requests bay makes itself, through std.http: Zig's download index
//! and builds, and the ref listings of git remotes.
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const say = @import("say.zig");
const intake = @import("intake.zig");
const network = @import("network.zig");
const proxy = @import("proxy.zig");
pub const Wait = intake.Wait;

/// What a request asks: at most `limit` bytes of body, with `headers` sent
/// beside bay's own (an API's media type) wherever a redirect leads, asked again as `retry` says
/// where the network fails it before an answer or goes silent inside one, given
/// `answer` to answer and `silence` between two bytes of its body, neither longer than the
/// network's own bound (`network.Settings.timeout`), which the whole body has.
pub const Get = struct {
    limit: u64,
    headers: []const std.http.Header = &.{},
    retry: Retry = .{},
    answer: Wait = answer_deadline,
    silence: Wait = silence_deadline,
    /// Whether the URL is one its server made for this request alone, which is its own
    /// authorization: asked for as it is, whatever mirror stands for its host or token it has.
    signed: bool = false,
    /// The hash of the package the body holds, which a failure names beside the URL.
    package: ?[]const u8 = null,
};

/// How long any request bay makes waits for its answer (reached, asked, and its head; all of
/// it, for GitHub's API) before it is given up as unanswered: a connection gone silent ends in
/// no error of its own, and a train once waited on one for an hour, its run long green.
pub const answer_deadline: Wait = .literal("60s");

/// How long a body may bring nothing before its connection is taken for a dead one and the
/// request asked again: a connection gone silent mostly answers when asked anew, and a job of a
/// hosted run has ten minutes in all.
pub const silence_deadline: Wait = .literal("60s");

fn Within(comptime function: anytype) type {
    const returned = @typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union;
    return (returned.error_set || error{Timeout} || Io.ConcurrentError || Io.Cancelable)!returned.payload;
}

/// `function(args)`, given until `deadline`: its result, or `error.Timeout` where it has not
/// returned by then, when it is canceled (a read it is blocked in interrupted) and waited for.
pub fn within(io: Io, deadline: Wait, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) Within(function) {
    const Ends = union(enum) { done: @typeInfo(@TypeOf(function)).@"fn".return_type.?, late: Io.Cancelable!void };
    var buffer: [2]Ends = undefined;
    var select: Io.Select(Ends) = .init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.done, function, args);
    try select.concurrent(.late, Io.sleep, .{ io, deadline.toIoDuration(), .awake });
    return switch (try select.await()) {
        .done => |result| result,
        .late => error.Timeout,
    };
}

/// `function(args)` on `client`, given until `deadline` (`within`), asked once more on a fresh
/// connection where it failed on a connection kept alive from an earlier request before any
/// byte of an answer came (`error.HttpConnectionClosing`): a server closes an idle kept-alive
/// connection when it likes (GitHub's API does, between a release's requests), and a request
/// already on its way over it is answered by nothing. Only an idempotent `method`'s, which
/// HTTP lets a client ask again when its connection closed before the answer (RFC 9110
/// §9.2.2): asking it twice changes nothing asking it once did not. Once, and only where
/// `client` held an idle connection the request could take; where it held none the connection
/// was fresh, and one fresh connection closed unanswered is the server's answer, reported.
/// The second asking takes a new connection: every idle one is closed first, as each may be
/// as stale.
pub fn keptAlive(client: *std.http.Client, method: std.http.Method, deadline: Wait, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) Within(function) {
    const io = client.io;
    const reused = method.idempotent() and try idle(client);
    return within(io, deadline, function, args) catch |err| {
        if (!reused or @as(anyerror, err) != error.HttpConnectionClosing) return err;
        try closeIdle(client);
        return within(io, deadline, function, args);
    };
}

/// Whether `client` holds a connection kept alive and idle, which its next request may take.
fn idle(client: *std.http.Client) Io.Cancelable!bool {
    const pool = &client.connection_pool;
    try pool.mutex.lock(client.io);
    defer pool.mutex.unlock(client.io);
    return pool.free_len != 0;
}

/// Closes every idle connection `client` keeps alive, so its next request opens a new one;
/// the pool keeps its size.
fn closeIdle(client: *std.http.Client) Io.Cancelable!void {
    const pool = &client.connection_pool;
    const size = pool.free_size;
    try pool.resize(client.io, 0);
    try pool.resize(client.io, size);
}

/// How a request the network failed before any answer (`transient`) is asked
/// again: up to `tries` times in all, `wait` before the second and twice as
/// long before each after it.
pub const Retry = struct {
    tries: u8 = 4,
    wait: Wait = .literal("1s"),
    /// The most of them where the host's name is not found.
    names: u8 = 4,

    /// How many tries there are in all where one failed with `err`.
    fn most(retry: Retry, err: anyerror) u8 {
        return for (unnamed_errors) |kind| {
            if (err == kind) break @min(retry.names, retry.tries);
        } else retry.tries;
    }
};

/// How a package is asked for: once more alone where its host's name is not found, as whoever
/// builds with no network, or with the host misspelled, waits to be told.
pub const package_retry: Retry = .{ .names = 2 };

/// The transient errors of a name that was not found; `error.Unnamed` is git's (git.zig).
const unnamed_errors = [_]anyerror{ error.UnknownHostName, error.TemporaryNameServerFailure, error.NameServerFailure, error.Unnamed };

/// The errors of a network that is briefly not there: a name its resolver could
/// not look up then, a route gone, a connection reset or timed out. An answer
/// the server gives (a status, a body that is not the one pinned) is none of
/// them, and is never asked again.
const transient_errors = [_]anyerror{
    error.UnknownHostName,
    error.TemporaryNameServerFailure,
    error.NameServerFailure,
    error.NetworkUnreachable,
    error.HostUnreachable,
    error.NetworkDown,
    error.ConnectionResetByPeer,
    error.ConnectionTimedOut,
    // No answer within its deadline (`within`): a connection gone silent.
    error.Timeout,
};

pub fn transient(err: anyerror) bool {
    for (transient_errors) |kind| if (err == kind) return true;
    return false;
}

/// `ask.once()` until it succeeds: asked again on `io` where it fails with an error `again`
/// takes, as `retry` says, and then failing with that error; any other error is returned at
/// once. A program bay runs against a remote (git) is asked again so, only where it says it
/// never reached it. `ask.waits(err)` is called before each wait: what is waited for is said there.
pub fn retriedOn(io: Io, retry: Retry, ask: anytype, comptime again: fn (anyerror) bool) !void {
    var wait = retry.wait;
    var tries: u8 = 1;
    while (true) : (tries += 1) {
        ask.once() catch |err| {
            if (tries >= retry.most(err) or !again(err)) return err;
            try ask.waits(err);
            try io.sleep(wait.toIoDuration(), .awake);
            wait = wait.saturatingMul(2);
            continue;
        };
        return;
    }
}

/// The HTTP client every request bay makes goes through: std's, twice. One reaches a host
/// through the proxy the environment names (`http_proxy`, `https_proxy`, `all_proxy`), the
/// other reaches it directly, and `route` picks between them for each request and each hop
/// of a redirect, as curl does: directly to the loopback and to a host the environment's
/// `no_proxy` names (`proxy.bypassed`). std's client reads no `no_proxy` at all, so with only
/// it, a proxy set for the world took bay's requests to the loopback and the hosts named
/// around it as well, and a dead one failed them.
pub const Client = struct {
    proxied: std.http.Client,
    direct: std.http.Client,
    no_proxy: []const u8,
    /// How the network is reached (network.zig).
    network: network.Settings,

    /// A client as `environ` says, its proxy settings allocated in `a`, which outlives it.
    /// Proxy settings it cannot read are said and refused.
    pub fn init(a: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map) !Client {
        var c: Client = .{ .proxied = .{ .allocator = a, .io = io }, .direct = .{ .allocator = a, .io = io }, .no_proxy = proxy.list(environ), .network = try .read(io, environ) };
        c.proxied.initDefaultProxies(a, environ) catch |err| try say.fail(io, "the proxy settings are not usable: {t}", .{err});
        return c;
    }

    pub fn deinit(c: *Client) void {
        c.proxied.deinit();
        c.direct.deinit();
    }

    /// The client a request to `uri` goes through: the direct one where the proxy is to be
    /// gone around, else the one through it. A URI with no host goes to the proxied one,
    /// whose request refuses it.
    pub fn route(c: *Client, uri: std.Uri) *std.http.Client {
        var buffer: [Io.net.HostName.max_len]u8 = undefined;
        const host = Io.net.HostName.fromUri(uri, &buffer) catch return &c.proxied;
        return if (proxy.bypassed(c.no_proxy, host.bytes)) &c.direct else &c.proxied;
    }
};

/// How many redirects a request follows: std's own default.
const redirects_followed = 3;

/// How many bytes the body after `head` is declared to be (its Content-Length); null where none
/// is: a chunked body's own framing says where it ends, and one with neither ends as its
/// connection does. std's reader takes the connection's end for the body's whatever was
/// declared, so whoever reads a body holds its length to this. Read before the body is, as
/// `head` is.
pub fn declared(head: *const std.http.Client.Response.Head) ?u64 {
    return if (head.transfer_encoding == .none) head.content_length else null;
}

/// Where a body goes. A request asked again starts it over, so it can be emptied.
pub const Sink = union(enum) {
    memory: *Io.Writer.Allocating,
    /// A file bay made for the body, at its start.
    file: *Io.File.Writer,

    fn writer(sink: Sink) *Io.Writer {
        return switch (sink) {
            .memory => |memory| &memory.writer,
            .file => |file| &file.interface,
        };
    }

    /// Holds nothing again: what an answer that ended early left in it is gone.
    fn empty(sink: Sink, io: Io) !void {
        switch (sink) {
            .memory => |memory| memory.clearRetainingCapacity(),
            .file => |file| {
                file.interface.end = 0;
                try file.seekToUnbuffered(0);
                try file.file.setLength(io, 0);
            },
        }
    }
};

/// Streams the body `url` answers into `sink` and returns its length. Any
/// status but 200, a body longer than `options.limit`, and one shorter than its
/// answer declares (its connection ended early) are refused by name.
/// `error.WriteFailed` is the sink's: its own error says why. A redirect is
/// followed up to `redirects_followed` times, each hop routed on its own
/// (`Client.route`). A request that no answer comes to, or whose body brings
/// nothing for `options.silence`, is asked again from its start, `options.retry`'s
/// tries in all.
pub fn get(client: *Client, url: []const u8, sink: Sink, options: Get) !u64 {
    const Fixed = struct {
        url: []const u8,

        pub fn next(fixed: *const @This()) error{}![]const u8 {
            return fixed.url;
        }
    };
    const fixed: Fixed = .{ .url = url };
    return getFrom(client, &fixed, sink, options);
}

/// `get` of the URL `source.next()` gives for each try: one that holds for a while only (the
/// storage GitHub sends a download to) is asked for anew each time.
pub fn getFrom(client: *Client, source: anytype, sink: Sink, given: Get) !u64 {
    const io = client.proxied.io;
    var options = given;
    options.answer = client.network.within(given.answer);
    options.silence = client.network.within(given.silence);
    var wait = options.retry.wait;
    var tries: u8 = 1;
    while (true) : (tries += 1) {
        const pinned = try source.next();
        const url = if (given.signed) pinned else try client.network.place(client.proxied.allocator, pinned);
        defer if (url.ptr != pinned.ptr) client.proxied.allocator.free(url);
        try client.network.reach(io, url);
        var kept: std.heap.ArenaAllocator = .init(client.proxied.allocator);
        defer kept.deinit();
        const authorization = if (given.signed) null else try client.network.authorization(kept.allocator(), url);
        var stopped: Stopped = .{ .reach = error.Timeout };
        if (once(client, url, authorization, sink, options, &stopped)) |length| return length else |err| if (err != error.Stopped) return err;
        const said: Stopped.Said = .{ .url = url, .stopped = stopped, .options = options };
        if (!stopped.passes()) try say.fail(io, "{f}", .{said});
        if (tries >= stopped.most(options.retry)) try say.fail(io, "{f}, the last of {d} tries", .{ said, tries });
        try say.note(io, "{f}: asking again", .{said});
        try io.sleep(wait.toIoDuration(), .awake);
        wait = wait.saturatingMul(2);
        try sink.empty(io);
    }
}

/// How far a try that the network stopped came, and what stopped it.
const Stopped = union(enum) {
    reach: anyerror,
    ask: anyerror,
    answer: anyerror,
    /// Its body brought nothing more after this many bytes.
    silent: u64,

    /// Whether asking again may be answered.
    fn passes(stopped: Stopped) bool {
        return switch (stopped) {
            .reach, .ask, .answer => |err| transient(err),
            .silent => true,
        };
    }

    /// How many tries there are in all where one stopped so.
    fn most(stopped: Stopped, retry: Retry) u8 {
        return switch (stopped) {
            .reach, .ask, .answer => |err| retry.most(err),
            .silent => retry.tries,
        };
    }

    const Said = struct {
        url: []const u8,
        stopped: Stopped,
        options: Get,

        pub fn format(said: Said, w: *Io.Writer) Io.Writer.Error!void {
            switch (said.stopped) {
                .reach => |err| if (err == error.Timeout) try w.print("could not reach {s} within {f}", .{ said.url, said.options.answer }) else try w.print("could not reach {s}: {t}", .{ said.url, err }),
                .ask => |err| if (err == error.Timeout) try w.print("could not ask {s} within {f}", .{ said.url, said.options.answer }) else try w.print("could not ask {s}: {t}", .{ said.url, err }),
                .answer => |err| if (err == error.Timeout) try w.print("{s} did not answer within {f}", .{ said.url, said.options.answer }) else try w.print("{s} did not answer: {t}", .{ said.url, err }),
                .silent => |bytes| try w.print("{s} sent nothing for {f}, after {d} bytes of its body", .{ said.url, said.options.silence, bytes }),
            }
            if (said.options.package) |hash| try w.print(" (pinned as {s})", .{hash});
        }
    };
};

/// A request on its way to its answer, through each redirect: it stays where it is made, as the
/// answer it ends with points into it.
const Way = struct {
    ask: Ask = undefined,
    /// What was asked last, once `follow` has returned: its text is the URL's, or in `locations`.
    uri: std.Uri = undefined,
    /// Where each redirect's location is copied and resolved.
    locations: [redirects_followed][8 * 1024]u8 = undefined,

    /// One hop: reached, asked and answered, given `Get.answer`.
    const Ask = struct {
        client: *std.http.Client,
        uri: std.Uri,
        headers: []const std.http.Header,
        authorization: ?[]const u8,
        request: std.http.Client.Request = undefined,
        response: std.http.Client.Response = undefined,
        redirect_buffer: [8 * 1024]u8 = undefined,
        /// How far it came, for what a failure says.
        step: enum { reach, ask, answer } = .reach,

        fn head(ask: *Ask) anyerror!void {
            // The body is wanted as the server stores it: a signature or a digest covers those bytes.
            ask.request = try ask.client.request(.GET, ask.uri, .{
                .headers = .{
                    .accept_encoding = .{ .override = "identity" },
                    .authorization = if (ask.authorization) |value| .{ .override = value } else .default,
                },
                .extra_headers = ask.headers,
                // Each hop is asked on its own, routed again (`Client.route`).
                .redirect_behavior = .unhandled,
            });
            errdefer ask.request.deinit();
            ask.step = .ask;
            try ask.request.sendBodiless();
            ask.step = .answer;
            ask.response = try ask.request.receiveHead(&ask.redirect_buffer);
        }
    };

    /// Asks `url` and each place it redirects to, up to the first answer that is no redirect:
    /// `ask`'s, whose request is the caller's to end. `authorization` is for the origin of `url`:
    /// each request goes with it until one leaves that origin, and none after does, as git and
    /// curl send one.
    fn follow(way: *Way, client: *Client, url: []const u8, authorization: ?[]const u8, options: Get, stopped: *Stopped) !void {
        const io = client.proxied.io;
        const origin = std.Uri.parse(url) catch try say.fail(io, "{s} is not a URL", .{url});
        way.uri = origin;
        var held = authorization;
        var hops: usize = 0;
        while (true) : (hops += 1) {
            way.ask = .{ .client = client.route(way.uri), .uri = way.uri, .headers = options.headers, .authorization = held };
            within(io, options.answer, Ask.head, .{&way.ask}) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                stopped.* = switch (way.ask.step) {
                    .reach => .{ .reach = err },
                    .ask => .{ .ask = err },
                    .answer => .{ .answer = err },
                };
                return error.Stopped;
            };
            const head = &way.ask.response.head;
            if (head.status.class() != .redirect) return;
            const location = head.location orelse return;
            if (hops == redirects_followed) {
                way.ask.request.deinit();
                try say.fail(io, "{s} redirected more than {d} times", .{ url, redirects_followed });
            }
            if (location.len > way.locations[hops].len) {
                way.ask.request.deinit();
                try say.fail(io, "{s} redirected to a location longer than {d} bytes", .{ url, way.locations[hops].len });
            }
            var buffer: []u8 = &way.locations[hops];
            @memcpy(buffer[0..location.len], location);
            way.ask.request.deinit();
            way.uri = way.uri.resolveInPlace(location.len, &buffer) catch try say.fail(io, "{s} redirected to a location that is not a URL", .{url});
            if (!sameOrigin(origin, way.uri)) held = null;
        }
    }
};

/// Whether `one` and `other` are asked of the same server over the same scheme: what is sent to the
/// first may be sent to the second. A URL with no host bay can read is asked of none.
fn sameOrigin(one: std.Uri, other: std.Uri) bool {
    var buffers: [2][Io.net.HostName.max_len]u8 = undefined;
    const here = Io.net.HostName.fromUri(one, &buffers[0]) catch return false;
    const there = Io.net.HostName.fromUri(other, &buffers[1]) catch return false;
    if (!std.ascii.eqlIgnoreCase(one.scheme, other.scheme) or !std.ascii.eqlIgnoreCase(here.bytes, there.bytes)) return false;
    return (portOf(one) orelse return false) == (portOf(other) orelse return false);
}

fn portOf(uri: std.Uri) ?u16 {
    if (uri.port) |port| return port;
    return if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) 80 else null;
}

/// Where the server of `url` answers for it, asked with `authorization`, through redirects of its
/// own: `url` as it is where it redirects nowhere. Null where what answers is no 200 or is another
/// server's, and where none does, which whoever asks `url` next finds for itself.
pub fn landed(client: *Client, a: std.mem.Allocator, url: []const u8, authorization: []const u8) !?[]const u8 {
    var stopped: Stopped = .{ .reach = error.Timeout };
    var way: Way = .{};
    way.follow(client, url, authorization, .{ .limit = 0, .answer = client.network.within(answer_deadline) }, &stopped) catch |err| switch (err) {
        error.Stopped => return null,
        else => |e| return e,
    };
    // Its body is not wanted, and is as long as the server likes.
    if (way.ask.request.connection) |connection| connection.closing = true;
    defer way.ask.request.deinit();
    const origin = std.Uri.parse(url) catch return null;
    if (way.ask.response.head.status != .ok or !sameOrigin(origin, way.uri)) return null;
    return try a.print("{f}", .{way.uri.fmt(.{ .scheme = true, .authority = true, .path = true, .query = true })});
}

/// One try of `get`. `error.Stopped` is the network's, `stopped` saying where; any other failure
/// is said already, or the sink's. `authorization` goes with each request to the origin of `url`
/// (`Way.follow`).
fn once(client: *Client, url: []const u8, authorization: ?[]const u8, sink: Sink, options: Get, stopped: *Stopped) !u64 {
    const io = client.proxied.io;
    const limit = options.limit;
    var way: Way = .{};
    try way.follow(client, url, authorization, options, stopped);
    defer way.ask.request.deinit();
    const response = &way.ask.response;
    const status = response.head.status;
    if (status != .ok) try say.fail(io, "{s} answered {d} {s}", .{ url, @backingInt(status), status.phrase() orelse "" });
    if (response.head.content_encoding != .identity) try say.fail(io, "{s} answered {t}-encoded, not as stored", .{ url, response.head.content_encoding });
    const whole = declared(&response.head);
    var body: Body = .{ .from = response, .into = sink.writer(), .most = limit };
    const received = body.taken(io, options.silence, client.network.timeout) catch |err| switch (err) {
        error.Silent => {
            stopped.* = .{ .silent = body.arrived.load(.monotonic).raw() };
            return error.Stopped;
        },
        error.ReadFailed => try say.fail(io, "reading {s} failed: {t}", .{ url, response.bodyErr() orelse error.ReadFailed }),
        error.WriteFailed => return error.WriteFailed,
        error.StreamTooLong => try say.fail(io, "{s} is longer than {d} bytes", .{ url, limit }),
        error.Timeout => try say.fail(io, "{s} sent its head and then not all of its body within {f}, which {s} sets", .{ url, client.network.timeout, network.timeout_variable }),
        else => |e| return e,
    };
    if (whole) |bytes| if (received != bytes) try say.fail(io, "{s} sent {d} of the {d} bytes it declared before its connection ended", .{ url, received, bytes });
    return received;
}

/// A body on its way into a sink, watched as it comes.
const Body = struct {
    from: *std.http.Client.Response,
    into: *Io.Writer,
    most: u64,
    /// The bytes that have come: written by `take`, read by `watch` beside it.
    arrived: aegis.Atomic(Received) = .init(.fromRaw(0)),

    const Received = aegis.units.Bytes(u64);

    /// The whole body's length. `error.Silent` where nothing came for `silence`,
    /// `error.Timeout` where it is not all there within `whole`.
    fn taken(body: *Body, io: Io, silence: Wait, whole: Wait) !u64 {
        const Ends = union(enum) { done: anyerror!u64, given_up: error{ Canceled, Silent, Timeout }!noreturn };
        var buffer: [2]Ends = undefined;
        var select: Io.Select(Ends) = .init(io, &buffer);
        defer select.cancelDiscard();
        try select.concurrent(.done, take, .{body});
        try select.concurrent(.given_up, watch, .{ body, io, silence, whole });
        return switch (try select.await()) {
            .done => |length| length,
            .given_up => |why| try why,
        };
    }

    fn take(body: *Body) anyerror!u64 {
        var transfer_buffer: [64]u8 = undefined;
        const from = body.from.reader(&transfer_buffer);
        var length: u64 = 0;
        while (true) {
            length += from.stream(body.into, .limited64((body.most +| 1) - length)) catch |err| switch (err) {
                error.EndOfStream => return length,
                else => |e| return e,
            };
            if (length > body.most) return error.StreamTooLong;
            body.arrived.store(.fromRaw(length), .monotonic);
        }
    }

    /// Returns once the body is to be given up: looks at what has come, a few times in each
    /// `silence`.
    fn watch(body: *Body, io: Io, silence: Wait, whole: Wait) error{ Canceled, Silent, Timeout }!noreturn {
        const step = silence.divTrunc(6) catch aegis.assert.never("six is not zero, and an unsigned span has no other quotient that fails");
        var quiet: Wait = .fromRaw(0);
        var waited: Wait = .fromRaw(0);
        var seen: Received = .fromRaw(0);
        while (true) {
            try io.sleep(step.toIoDuration(), .awake);
            waited = waited.saturatingAdd(step);
            const arrived = body.arrived.load(.monotonic);
            quiet = if (arrived.eql(seen)) quiet.saturatingAdd(step) else .fromRaw(0);
            seen = arrived;
            if (quiet.compare(silence) != .lt) return error.Silent;
            if (waited.compare(whole) != .lt) return error.Timeout;
        }
    }
};

/// The body `url` answers, at most `options.limit` bytes, in memory.
pub fn getAlloc(client: *Client, a: std.mem.Allocator, url: []const u8, options: Get) ![]u8 {
    var body: Io.Writer.Allocating = .init(a);
    defer body.deinit();
    _ = get(client, url, .{ .memory = &body }, options) catch |err| switch (err) {
        // The only way an allocating writer fails.
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    // Owned at the length written, so the caller frees it with `a` as it would any slice.
    return body.toOwnedSlice();
}

test "a request sends the caller's headers beside bay's, and takes the body up to its limit" {
    const io = std.testing.io;
    const loopback: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try loopback.listen(io, .{});
    defer server.deinit(io);
    const Serve = struct {
        fn run(s: *std.Io.net.Server, saw: *bool) void {
            const stream = s.accept(std.testing.io) catch return;
            defer stream.close(std.testing.io);
            var in: [4096]u8 = undefined;
            var reader = stream.reader(std.testing.io, &in);
            var head: std.ArrayList(u8) = .empty;
            defer head.deinit(std.testing.allocator);
            while (!std.mem.endsWith(u8, head.items, "\r\n\r\n")) {
                const byte = reader.interface.takeByte() catch return;
                head.append(std.testing.allocator, byte) catch return;
            }
            saw.* = std.ascii.findIgnoreCase(head.items, "x-bay-test: asked") != null;
            var out: [256]u8 = undefined;
            var writer = stream.writer(std.testing.io, &out);
            writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok") catch return;
            writer.interface.flush() catch return;
        }
    };
    var saw = false;
    const thread = try std.Thread.spawn(.{}, Serve.run, .{ &server, &saw });
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var client: Client = try .init(std.testing.allocator, io, &environ);
    defer client.deinit();
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    const body = try getAlloc(&client, std.testing.allocator, url, .{ .limit = 2, .headers = &.{.{ .name = "x-bay-test", .value = "asked" }} });
    defer std.testing.allocator.free(body);
    thread.join();
    try std.testing.expectEqualStrings("ok", body);
    try std.testing.expect(saw);
}

test "a request of a run that is offline is refused before a connection is opened" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try environ.put(network.offline_variable, "1");
    var client: Client = try .init(a, io, &environ);
    defer client.deinit();
    // Nothing listens there: a request made would be refused by the system, and asked again.
    const started = Io.Clock.awake.now(io);
    try std.testing.expectError(error.Reported, getAlloc(&client, a, "http://127.0.0.1:9/a", .{ .limit = 1, .retry = .{ .wait = .literal("1m") } }));
    try std.testing.expect(started.durationTo(Io.Clock.awake.now(io)).nanoseconds < 30 * std.time.ns_per_s);
}

test "a request is made of the mirror its environment names, but for an address its server signed" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mirror: Loopback = try .init(io);
    defer mirror.deinit(io);
    var environ: std.process.Environ.Map = .init(a);
    try environ.put(network.mirror_variable, try a.print("http://127.0.0.1:9/far={s}/near", .{try mirror.url(a)}));
    var client: Client = try .init(std.testing.allocator, io, &environ);
    defer client.deinit();
    const quick: Get = .{ .limit = 16, .retry = .{ .tries = 1 } };
    const thread = try std.Thread.spawn(.{}, Loopback.answer, .{ &mirror, io, "HTTP/1.1 200 OK\r\ncontent-length: 4\r\nconnection: close\r\n\r\nnear" });
    const got = getAlloc(&client, a, "http://127.0.0.1:9/far/a", quick);
    thread.join();
    try std.testing.expectEqualStrings("near", try got);
    var signed = quick;
    signed.signed = true;
    try std.testing.expectError(error.Reported, getAlloc(&client, a, "http://127.0.0.1:9/far/a", signed));
}

test "a host's token goes with each request to its origin until a redirect leaves it, and with none from there, back at the origin either" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Answers with each of `answers` in turn, and keeps whether each request had an authorization.
    const Heads = struct {
        server: Loopback,
        answers: [4][]const u8,
        said: [4]?[]const u8 = @splat(null),
        a: std.mem.Allocator,

        fn run(s: *@This()) anyerror!void {
            for (s.answers, &s.said) |answer, *said| {
                const stream = try s.server.server.borrowMut().accept(std.testing.io);
                defer stream.close(std.testing.io);
                var in: [4096]u8 = undefined;
                var reader = intake.readerOfStream(stream, std.testing.io, &in);
                while (true) {
                    const line = std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
                    if (line.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(line, "authorization:")) said.* = try s.a.dupe(u8, std.mem.trim(u8, line["authorization:".len..], " "));
                }
                var out: [256]u8 = undefined;
                var writer = stream.writer(std.testing.io, &out);
                try writer.interface.writeAll(answer);
                try writer.interface.flush();
            }
        }
    };
    var kept: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer kept.deinit();
    var heads: Heads = .{ .server = try .init(io), .answers = undefined, .a = kept.allocator() };
    defer heads.server.deinit(io);
    const url = try heads.server.url(a);
    const port = url["http://127.0.0.1:".len..];
    heads.answers = .{
        "HTTP/1.1 302 Found\r\nlocation: /same\r\ncontent-length: 0\r\nconnection: close\r\n\r\n",
        try a.print("HTTP/1.1 302 Found\r\nlocation: http://localhost:{s}/other\r\ncontent-length: 0\r\nconnection: close\r\n\r\n", .{port}),
        try a.print("HTTP/1.1 302 Found\r\nlocation: {s}/back\r\ncontent-length: 0\r\nconnection: close\r\n\r\n", .{url}),
        "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok",
    };
    var environ: std.process.Environ.Map = .init(a);
    try environ.put(try a.print("BAY_TOKEN_127_0_0_1_{s}", .{port}), "t0ken");
    try environ.put(try a.print("BAY_TOKEN_LOCALHOST_{s}", .{port}), "other");
    var client: Client = try .init(a, io, &environ);
    defer client.deinit();
    var serving = try io.concurrent(Heads.run, .{&heads});
    const got = getAlloc(&client, a, try a.print("{s}/first", .{url}), .{ .limit = 16, .retry = .{ .tries = 1 } });
    // Canceled where a request never came; what it keeps is read once it has ended.
    serving.cancel(io) catch {};
    try std.testing.expectEqualStrings("ok", try got);
    try std.testing.expectEqualStrings("Bearer t0ken", heads.said[0].?);
    try std.testing.expectEqualStrings("Bearer t0ken", heads.said[1].?);
    // Another host's, its own token not sent for it either, and the first host's reached from there.
    try std.testing.expectEqual(null, heads.said[2]);
    try std.testing.expectEqual(null, heads.said[3]);
}

test "a body shorter than its answer declares is refused, and one whole, chunked or ended by its connection is taken" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    var server: Loopback = try .init(io);
    defer server.deinit(io);
    const url = try a.print("{s}/", .{try server.url(a)});
    for ([_]struct { answer: []const u8, body: ?[]const u8, limit: u64 = 16 }{
        .{ .answer = "HTTP/1.1 200 OK\r\ncontent-length: 3\r\nconnection: close\r\n\r\nabc", .body = "abc", .limit = std.math.maxInt(u64) },
        .{ .answer = "HTTP/1.1 200 OK\r\ncontent-length: 10\r\nconnection: close\r\n\r\nabc", .body = null },
        .{ .answer = "HTTP/1.1 200 OK\r\ncontent-length: 10\r\nconnection: close\r\n\r\n", .body = null },
        .{ .answer = "HTTP/1.1 200 OK\r\ncontent-length: 3\r\nconnection: close\r\n\r\nabc", .body = "abc" },
        .{ .answer = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n3\r\nabc\r\n0\r\n\r\n", .body = "abc" },
        .{ .answer = "HTTP/1.1 200 OK\r\nconnection: close\r\n\r\nabc", .body = "abc" },
    }) |case| {
        const thread = try std.Thread.spawn(.{}, Loopback.answer, .{ &server, io, case.answer });
        var client: Client = try .init(a, io, &environ);
        defer client.deinit();
        const got = getAlloc(&client, a, url, .{ .limit = case.limit });
        thread.join();
        if (case.body) |body| try std.testing.expectEqualStrings(body, try got) else try std.testing.expectError(error.Reported, got);
    }
}

test "a request goes straight to the loopback around the environment's proxy, and each redirect's hop is routed again" {
    // A server on the loopback for the routing test: it takes one connection, reads one request
    // head (two through a tunnel it is asked to open) and answers as `role` says, keeping the
    // head's first line. A test that ends before it is reached `poke`s it.
    const Served = struct {
        server: Io.net.Server,
        role: enum { origin, proxy },
        first: [256]u8 = undefined,
        first_len: usize = 0,
        reached: bool = false,

        fn line(s: *const @This()) []const u8 {
            return s.first[0..s.first_len];
        }

        fn url(s: *const @This(), a: std.mem.Allocator) ![]const u8 {
            return a.print("http://127.0.0.1:{d}", .{s.server.socket.address.getPort()});
        }

        fn head(reader: *Io.Reader, buffer: []u8) ![]const u8 {
            var len: usize = 0;
            while (len < 4 or !std.mem.eql(u8, buffer[len - 4 .. len], "\r\n\r\n")) {
                if (len == buffer.len) return error.StreamTooLong;
                buffer[len] = try reader.takeByte();
                len += 1;
            }
            return buffer[0..len];
        }

        fn run(s: *@This()) void {
            const io = std.testing.io;
            const stream = s.server.accept(io) catch return;
            defer stream.close(io);
            var in: [4096]u8 = undefined;
            var reader = stream.reader(io, &in);
            var out: [512]u8 = undefined;
            var writer = stream.writer(io, &out);
            var buffer: [4096]u8 = undefined;
            const asked = head(&reader.interface, &buffer) catch return;
            const first = asked[0 .. std.mem.findScalar(u8, asked, '\r') orelse asked.len];
            s.first_len = @min(first.len, s.first.len);
            @memcpy(s.first[0..s.first_len], first[0..s.first_len]);
            s.reached = true;
            const w = &writer.interface;
            switch (s.role) {
                .origin => w.writeAll("HTTP/1.1 302 Found\r\nlocation: http://far.test/x\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch return,
                .proxy => if (std.mem.find(u8, first, "far.test") == null) {
                    w.writeAll("HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch return;
                } else {
                    if (std.mem.startsWith(u8, first, "CONNECT ")) {
                        w.writeAll("HTTP/1.1 200 Connection established\r\n\r\n") catch return;
                        w.flush() catch return;
                        _ = head(&reader.interface, &buffer) catch return;
                    }
                    w.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 3\r\nconnection: close\r\n\r\nfar") catch return;
                },
            }
            w.flush() catch return;
        }

        // Reaches `s` where the test never did, so that its thread ends.
        fn poke(s: *@This()) void {
            if (s.reached) return;
            const stream = s.server.socket.address.connect(std.testing.io, .{ .mode = .stream }) catch return;
            stream.close(std.testing.io);
        }
    };
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loopback: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var origin: Served = .{ .server = try loopback.listen(io, .{}), .role = .origin };
    defer origin.server.deinit(io);
    var proxy_served: Served = .{ .server = try loopback.listen(io, .{}), .role = .proxy };
    defer proxy_served.server.deinit(io);
    const origin_thread = try std.Thread.spawn(.{}, Served.run, .{&origin});
    const proxy_thread = try std.Thread.spawn(.{}, Served.run, .{&proxy_served});
    defer {
        origin.poke();
        proxy_served.poke();
        origin_thread.join();
        proxy_thread.join();
    }
    // The proxy for the world, as a gate's dead one is, and no no_proxy: the loopback goes
    // around it all the same; the far host the origin redirects to goes through it.
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("http_proxy", try proxy_served.url(a));
    var client: Client = try .init(a, io, &environ);
    const origin_url = try a.print("{s}/", .{try origin.url(a)});
    const body = try getAlloc(&client, a, origin_url, .{ .limit = 16, .retry = .{ .tries = 1 } });
    try std.testing.expectEqualStrings("far", body);
    try std.testing.expectEqualStrings("GET / HTTP/1.1", origin.line());
    try std.testing.expect(std.mem.find(u8, proxy_served.line(), "far.test") != null);
}

test "what the network fails twice is asked again and answers, and what the server refuses is asked once" {
    const io = std.testing.io;
    const quick: Retry = .{ .wait = .literal("1ms") };
    // A fetch whose first tries fail as `fails` says, and whose next one answers.
    const Stub = struct {
        fails: []const anyerror,
        tries: usize = 0,
        waited: usize = 0,

        fn waits(stub: *@This(), err: anyerror) !void {
            try std.testing.expectEqual(stub.fails[stub.tries - 1], err);
            stub.waited += 1;
        }

        fn once(stub: *@This()) !void {
            stub.tries += 1;
            if (stub.tries <= stub.fails.len) return stub.fails[stub.tries - 1];
        }
    };
    var blips: Stub = .{ .fails = &.{ error.TemporaryNameServerFailure, error.ConnectionResetByPeer } };
    try retriedOn(io, quick, &blips, transient);
    try std.testing.expectEqual(3, blips.tries);
    try std.testing.expectEqual(2, blips.waited);
    // A refusal (a status said, a hash that is not the one pinned) is the answer: never asked again.
    var refused: Stub = .{ .fails = &.{error.Reported} };
    try std.testing.expectError(error.Reported, retriedOn(io, quick, &refused, transient));
    try std.testing.expectEqual(1, refused.tries);
    try std.testing.expectEqual(0, refused.waited);
    // A network that stays away fails with its own error once the tries are spent.
    var down: Stub = .{ .fails = &.{ error.NetworkUnreachable, error.NetworkUnreachable, error.NetworkUnreachable, error.NetworkUnreachable, error.NetworkUnreachable } };
    try std.testing.expectError(error.NetworkUnreachable, retriedOn(io, quick, &down, transient));
    try std.testing.expectEqual(4, down.tries);
    // A name that is not found is asked for as often as any, and for a package once more alone.
    for ([_]Retry{ quick, .{ .wait = quick.wait, .names = package_retry.names } }, [_]usize{ 4, 2 }) |retry, tries| {
        for (unnamed_errors[0..3]) |unnamed| {
            var nameless: Stub = .{ .fails = &@as([5]anyerror, @splat(unnamed)) };
            try std.testing.expectError(unnamed, retriedOn(io, retry, &nameless, transient));
            try std.testing.expectEqual(tries, nameless.tries);
        }
    }
}

/// A server on the loopback, for the tests of what a request does. It accepts nothing until a
/// test has it `answer`: the system completes each connection from its backlog, and the request
/// sent on it waits for good, as on a connection gone silent.
pub const Loopback = struct {
    server: aegis.own.Server,

    pub fn init(io: Io) !Loopback {
        const loopback: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        return .{ .server = .init(try loopback.listen(io, .{})) };
    }

    pub fn url(s: *Loopback, a: std.mem.Allocator) ![]const u8 {
        return a.print("http://127.0.0.1:{d}", .{s.server.borrow().socket.address.getPort()});
    }

    /// Takes one connection, reads its request to its blank line, so the close after the answer
    /// resets nothing, and sends `response` as it is written: a thread's work beside the request.
    pub fn answer(s: *Loopback, io: Io, response: []const u8) void {
        s.answered(io, response) catch |err| switch (err) {
            // The request was given up before its answer was through: the test looks at the request.
            error.ConnectionAborted, error.ReadFailed, error.EndOfStream, error.WriteFailed => {},
            else => aegis.assert.never("a server that listens on the loopback takes a connection"),
        };
    }

    fn answered(s: *Loopback, io: Io, response: []const u8) !void {
        const stream = try s.server.borrowMut().accept(io);
        defer stream.close(io);
        var in: [4096]u8 = undefined;
        var reader = intake.readerOfStream(stream, io, &in);
        var last: [4]u8 = @splat(0);
        while (!std.mem.eql(u8, &last, "\r\n\r\n")) {
            @memmove(last[0..3], last[1..4]);
            last[3] = try reader.interface.takeByte();
        }
        var out: [256]u8 = undefined;
        var writer = stream.writer(io, &out);
        try writer.interface.writeAll(response);
        try writer.interface.flush();
    }

    pub fn deinit(s: *Loopback, io: Io) void {
        s.server.deinit(io);
    }
};

test "a request whose connection goes silent is unanswered at its deadline, asked again, and then refused, where it waited for good" {
    const io = std.testing.io;
    var silent: Loopback = try .init(io);
    defer silent.deinit(io);
    // A request given up leaves its connection to the arena, as bay's own allocator holds it.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environ: std.process.Environ.Map = .init(arena.allocator());
    var client: Client = try .init(arena.allocator(), io, &environ);
    const url = try silent.url(arena.allocator());
    const started = Io.Clock.awake.now(io);
    const asked = getAlloc(&client, arena.allocator(), url, .{ .limit = 16, .answer = .literal("200ms"), .retry = .{ .tries = 2, .wait = .literal("1ms") } });
    const waited = started.durationTo(Io.Clock.awake.now(io));
    try std.testing.expectError(error.Reported, asked);
    // Two tries, each given up at its own deadline and neither at the minute that is the default.
    try std.testing.expect(waited.nanoseconds < 30 * std.time.ns_per_s);
}

test "a server that stalls before its head, inside its body or before its last byte is given up at the silence allowed, asked again, and its next answer taken whole" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const whole = "HTTP/1.1 200 OK\r\ncontent-length: 10\r\nconnection: close\r\n\r\n0123456789";
    // Answers its first connection with the first `sent` bytes of an answer, holds it open, and
    // answers the next one whole where `mends` says.
    const Stalls = struct {
        server: Loopback,
        sent: usize,
        mends: bool,
        asked: std.atomic.Value(usize) = .init(0),

        fn run(s: *@This()) anyerror!void {
            var held: [8]Io.net.Stream = undefined;
            var open: usize = 0;
            defer for (held[0..open]) |stream| stream.close(std.testing.io);
            while (open < held.len) {
                const stream = try s.server.server.borrowMut().accept(std.testing.io);
                held[open] = stream;
                open += 1;
                var in: [4096]u8 = undefined;
                var reader = intake.readerOfStream(stream, std.testing.io, &in);
                while ((try reader.interface.takeDelimiterInclusive('\n')).len > 2) {}
                var out: [256]u8 = undefined;
                var writer = stream.writer(std.testing.io, &out);
                const again = s.asked.fetchAdd(1, .monotonic) != 0;
                try writer.interface.writeAll(if (again and s.mends) whole else whole[0..s.sent]);
                try writer.interface.flush();
            }
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var environ: std.process.Environ.Map = .init(a);
    const quick: Get = .{ .limit = 16, .answer = .literal("300ms"), .silence = .literal("300ms"), .retry = .{ .tries = 2, .wait = .literal("1ms") } };
    for ([_]usize{ 0, 20, whole.len - 10, whole.len - 5, whole.len - 1 }) |sent| for ([_]bool{ true, false }) |mends| {
        var stalls: Stalls = .{ .server = try .init(io), .sent = sent, .mends = mends };
        defer stalls.server.deinit(io);
        var serving = try io.concurrent(Stalls.run, .{&stalls});
        defer serving.cancel(io) catch {};
        const url = try stalls.server.url(a);
        var client: Client = try .init(a, io, &environ);
        const started = Io.Clock.awake.now(io);
        const got = getAlloc(&client, a, url, quick);
        if (mends) try std.testing.expectEqualStrings("0123456789", try got) else try std.testing.expectError(error.Reported, got);
        try std.testing.expectEqual(2, stalls.asked.load(.monotonic));
        try std.testing.expect(started.durationTo(Io.Clock.awake.now(io)).nanoseconds < 30 * std.time.ns_per_s);
        if (!mends) continue;
        // Into a file, which holds the whole answer and nothing of the one given up.
        stalls.asked.store(0, .monotonic);
        var file = try tmp.dir.createFile(io, "body", .{ .read = true });
        defer file.close(io);
        var buffer: [4]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try std.testing.expectEqual(10, try get(&client, url, .{ .file = &writer }, quick));
        try writer.interface.flush();
        try std.testing.expectEqualStrings("0123456789", try tmp.dir.readFileAlloc(io, "body", a, .limited(64)));
    };
}

test "a body that keeps coming is waited for, however long it takes beside the silence allowed" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Slow = struct {
        fn run(server: *Loopback) anyerror!void {
            const stream = try server.server.borrowMut().accept(std.testing.io);
            defer stream.close(std.testing.io);
            var in: [4096]u8 = undefined;
            var reader = intake.readerOfStream(stream, std.testing.io, &in);
            while ((try reader.interface.takeDelimiterInclusive('\n')).len > 2) {}
            var out: [256]u8 = undefined;
            var writer = stream.writer(std.testing.io, &out);
            try writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 10\r\nconnection: close\r\n\r\n");
            for ("0123456789") |byte| {
                try writer.interface.writeByte(byte);
                try writer.interface.flush();
                try std.testing.io.sleep(.fromMilliseconds(200), .awake);
            }
        }
    };
    var server: Loopback = try .init(io);
    defer server.deinit(io);
    var serving = try io.concurrent(Slow.run, .{&server});
    defer serving.cancel(io) catch {};
    var environ: std.process.Environ.Map = .init(a);
    var client: Client = try .init(a, io, &environ);
    // Two seconds in all, and one of silence allowed.
    try std.testing.expectEqualStrings("0123456789", try getAlloc(&client, a, try server.url(a), .{ .limit = 16, .silence = .literal("1s"), .retry = .{ .tries = 1 } }));
}

test "a try given up says what stopped it, the package it was for and the host it asked" {
    const options: Get = .{ .limit = 16, .package = "aegis-0.1.0-x" };
    try std.testing.expectFmt("https://example.org/a.tar.gz sent nothing for 1m, after 3 bytes of its body (pinned as aegis-0.1.0-x)", "{f}", .{Stopped.Said{ .url = "https://example.org/a.tar.gz", .stopped = .{ .silent = 3 }, .options = options }});
    try std.testing.expectFmt("https://example.org/a.tar.gz did not answer within 1m (pinned as aegis-0.1.0-x)", "{f}", .{Stopped.Said{ .url = "https://example.org/a.tar.gz", .stopped = .{ .answer = error.Timeout }, .options = options }});
}
