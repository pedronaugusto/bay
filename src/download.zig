//! The HTTP requests bay makes itself, through std.http: Zig's download index
//! and builds, and the ref listings of git remotes.
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const say = @import("say.zig");
const intake = @import("intake.zig");
const proxy = @import("proxy.zig");
pub const Wait = intake.Wait;

/// What a request asks: at most `limit` bytes of body, with `headers` sent
/// beside bay's own (an API's media type, a token), asked again as `retry` says
/// where the network fails it before an answer, and given `answer` to answer.
pub const Get = struct {
    limit: u64,
    headers: []const std.http.Header = &.{},
    retry: Retry = .{},
    answer: Wait = answer_deadline,
};

/// How long any request bay makes waits for its answer (reached, asked, and its head; all of
/// it, for GitHub's API) before it is given up as unanswered: a connection gone silent ends in
/// no error of its own, and a train once waited on one for an hour, its run long green.
pub const answer_deadline: Wait = .literal("60s");

/// How long a body may take to arrive once its head has: an archive of hundreds of megabytes
/// over a slow link, and no longer.
pub const body_deadline: Wait = .literal("15m");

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
};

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

/// `ask.once()` until it succeeds: asked again on `io` where it fails with a
/// transient error (`transient`), as `retry` says, and then failing with that
/// error; any other error is returned at once.
pub fn retried(io: Io, retry: Retry, ask: anytype) !void {
    return retriedOn(io, retry, ask, transient);
}

/// As `retried`, asked again where `again` takes the error: a program bay runs against a
/// remote (git) is asked again only where it says it never reached it.
pub fn retriedOn(io: Io, retry: Retry, ask: anytype, comptime again: fn (anyerror) bool) !void {
    var wait = retry.wait;
    var tries: u8 = 1;
    while (true) : (tries += 1) {
        ask.once() catch |err| {
            if (tries >= retry.tries or !again(err)) return err;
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

    /// A client as `environ` says, its proxy settings allocated in `a`, which outlives it.
    /// Proxy settings it cannot read are said and refused.
    pub fn init(a: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map) !Client {
        var c: Client = .{ .proxied = .{ .allocator = a, .io = io }, .direct = .{ .allocator = a, .io = io }, .no_proxy = proxy.list(environ) };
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

/// Streams the body `url` answers into `sink` and returns its length. Any
/// status but 200, a body longer than `options.limit`, and one shorter than its
/// answer declares (its connection ended early) are refused by name.
/// `error.WriteFailed` is the sink's: its own error says why. A redirect is
/// followed up to `redirects_followed` times, each hop routed on its own
/// (`Client.route`).
pub fn get(client: *Client, url: []const u8, sink: *Io.Writer, options: Get) !u64 {
    const io = client.proxied.io;
    const limit = options.limit;
    const headers = options.headers;
    var uri = std.Uri.parse(url) catch try say.fail(io, "{s} is not a URL", .{url});
    // Reached, asked and answered as one try, given `deadline`, asked again while the network fails it.
    const Ask = struct {
        client: *std.http.Client,
        uri: std.Uri,
        headers: []const std.http.Header,
        deadline: Wait,
        request: std.http.Client.Request = undefined,
        response: std.http.Client.Response = undefined,
        redirect_buffer: [8 * 1024]u8 = undefined,
        /// How far the last try came, for what a failure says.
        step: enum { reach, ask, answer } = .reach,

        fn once(ask: *@This()) !void {
            return within(ask.client.io, ask.deadline, unbounded, .{ask});
        }

        fn unbounded(ask: *@This()) anyerror!void {
            ask.step = .reach;
            // The body is wanted as the server stores it: a signature or a digest covers those bytes.
            ask.request = try ask.client.request(.GET, ask.uri, .{
                .headers = .{ .accept_encoding = .{ .override = "identity" } },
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
    // Where each redirect's location is copied and resolved: the URI it gives points into it.
    var locations: [redirects_followed][8 * 1024]u8 = undefined;
    var ask: Ask = undefined;
    var hops: usize = 0;
    while (true) : (hops += 1) {
        ask = .{ .client = client.route(uri), .uri = uri, .headers = headers, .deadline = options.answer };
        retried(io, options.retry, &ask) catch |err| switch (ask.step) {
            .reach => try say.fail(io, "could not reach {s}: {t}", .{ url, err }),
            .ask => try say.fail(io, "could not ask {s}: {t}", .{ url, err }),
            .answer => try say.fail(io, "{s} did not answer: {t}", .{ url, err }),
        };
        if (ask.response.head.status.class() != .redirect) break;
        const location = ask.response.head.location orelse break;
        if (hops == redirects_followed) {
            ask.request.deinit();
            try say.fail(io, "{s} redirected more than {d} times", .{ url, redirects_followed });
        }
        if (location.len > locations[hops].len) {
            ask.request.deinit();
            try say.fail(io, "{s} redirected to a location longer than {d} bytes", .{ url, locations[hops].len });
        }
        var buffer: []u8 = &locations[hops];
        @memcpy(buffer[0..location.len], location);
        ask.request.deinit();
        uri = uri.resolveInPlace(location.len, &buffer) catch try say.fail(io, "{s} redirected to a location that is not a URL", .{url});
    }
    defer ask.request.deinit();
    const response = &ask.response;
    const status = response.head.status;
    if (status != .ok) try say.fail(io, "{s} answered {d} {s}", .{ url, @backingInt(status), status.phrase() orelse "" });
    if (response.head.content_encoding != .identity) try say.fail(io, "{s} answered {t}-encoded, not as stored", .{ url, response.head.content_encoding });
    const whole = declared(&response.head);
    // The body, given `body_deadline`: a stream gone silent ends as one that failed.
    const Body = struct {
        fn take(from: *std.http.Client.Response, into: *Io.Writer, most: u64) anyerror!u64 {
            var transfer_buffer: [64]u8 = undefined;
            const body = from.reader(&transfer_buffer);
            var length: u64 = 0;
            while (true) {
                length += body.stream(into, .limited64((most +| 1) - length)) catch |err| switch (err) {
                    error.EndOfStream => return length,
                    else => |e| return e,
                };
                if (length > most) return error.StreamTooLong;
            }
        }
    };
    const received = within(io, body_deadline, Body.take, .{ response, sink, limit }) catch |err| switch (err) {
        error.ReadFailed => try say.fail(io, "reading {s} failed: {t}", .{ url, response.bodyErr() orelse error.ReadFailed }),
        error.WriteFailed => return error.WriteFailed,
        error.StreamTooLong => try say.fail(io, "{s} is longer than {d} bytes", .{ url, limit }),
        error.Timeout => try say.fail(io, "{s} sent its head and then not all of its body within {f}", .{ url, body_deadline }),
        else => |e| return e,
    };
    if (whole) |bytes| if (received != bytes) try say.fail(io, "{s} sent {d} of the {d} bytes it declared before its connection ended", .{ url, received, bytes });
    return received;
}

/// The body `url` answers, at most `options.limit` bytes, in memory.
pub fn getAlloc(client: *Client, a: std.mem.Allocator, url: []const u8, options: Get) ![]u8 {
    var body: Io.Writer.Allocating = .init(a);
    defer body.deinit();
    _ = get(client, url, &body.writer, options) catch |err| switch (err) {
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
    const body = try getAlloc(&client, a, origin_url, .{ .limit = 16, .answer = .literal("5s"), .retry = .{ .tries = 1 } });
    try std.testing.expectEqualStrings("far", body);
    try std.testing.expectEqualStrings("GET / HTTP/1.1", origin.line());
    try std.testing.expect(std.mem.find(u8, proxy_served.line(), "far.test") != null);
}

test "a fetch the network fails twice is asked again and answers, and one the server refuses is asked once" {
    const io = std.testing.io;
    const quick: Retry = .{ .wait = .literal("1ms") };
    // A fetch whose first tries fail as `fails` says, and whose next one answers.
    const Stub = struct {
        fails: []const anyerror,
        tries: usize = 0,

        fn once(stub: *@This()) !void {
            stub.tries += 1;
            if (stub.tries <= stub.fails.len) return stub.fails[stub.tries - 1];
        }
    };
    var blips: Stub = .{ .fails = &.{ error.TemporaryNameServerFailure, error.ConnectionResetByPeer } };
    try retried(io, quick, &blips);
    try std.testing.expectEqual(3, blips.tries);
    // A refusal (a status said, a hash that is not the one pinned) is the answer: never asked again.
    var refused: Stub = .{ .fails = &.{error.Reported} };
    try std.testing.expectError(error.Reported, retried(io, quick, &refused));
    try std.testing.expectEqual(1, refused.tries);
    // A network that stays away fails with its own error once the tries are spent.
    var down: Stub = .{ .fails = &.{ error.NetworkUnreachable, error.NetworkUnreachable, error.NetworkUnreachable, error.NetworkUnreachable, error.NetworkUnreachable } };
    try std.testing.expectError(error.NetworkUnreachable, retried(io, quick, &down));
    try std.testing.expectEqual(4, down.tries);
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
        // glint-ignore: Z026 -- the request may be given up before its answer is through, and the test looks at the request
        s.answered(io, response) catch {};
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
    // Two tries, each given up at its deadline: well inside a few seconds, and never for good.
    try std.testing.expect(waited.nanoseconds < 5 * std.time.ns_per_s);
}
