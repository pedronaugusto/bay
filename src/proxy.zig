//! Which hosts bay reaches around the environment's proxy, as curl reads
//! `no_proxy`. std.http's client takes `http_proxy`, `https_proxy` and
//! `all_proxy` from the environment and reads no `no_proxy` at all, so bay
//! decides each request's route itself (`download.Client`).
const std = @import("std");
const IpAddress = std.Io.net.IpAddress;

/// The `no_proxy` list the environment holds: `no_proxy`, else `NO_PROXY`, as
/// curl reads them; empty where neither is set.
pub fn list(environ: *const std.process.Environ.Map) []const u8 {
    for ([_][]const u8{ "no_proxy", "NO_PROXY" }) |name| {
        const value = environ.get(name) orelse continue;
        if (value.len != 0) return value;
    }
    return "";
}

/// Whether a request to `host` goes straight to it, not through a proxy:
/// always for `localhost`, a name under `.localhost` and a loopback address;
/// else where `no_proxy` names it as curl reads the list. Entries are split at
/// commas, blanks around them dropped. `*` alone names every host. A name
/// names itself and every host under it, its leading dot ignored
/// (`example.com` and `.example.com` both take `www.example.com`, neither
/// `notexample.com`), in any case, a trailing dot on either side ignored. An
/// address names itself, and an address with `/bits` the range it starts.
/// `host` is as a URL holds it: an IPv6 address may be in brackets.
pub fn bypassed(no_proxy: []const u8, host: []const u8) bool {
    const name = trimDot(std.mem.trim(u8, host, "[]"));
    const address: ?IpAddress = IpAddress.parse(name, 0) catch null;
    if (address) |a| {
        if (loopback(a)) return true;
    } else if (std.ascii.eqlIgnoreCase(name, "localhost") or std.ascii.endsWithIgnoreCase(name, ".localhost")) return true;
    var entries = std.mem.splitScalar(u8, no_proxy, ',');
    while (entries.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " \t\r\n");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (address) |a| {
            if (inRange(a, entry)) return true;
            continue;
        }
        const domain = trimDot(std.mem.trimStart(u8, entry, "."));
        if (domain.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(name, domain)) return true;
        if (name.len > domain.len and name[name.len - domain.len - 1] == '.' and std.ascii.endsWithIgnoreCase(name, domain)) return true;
    }
    return false;
}

/// The loopback as a `no_proxy` list names it to a program that reads one as curl does, which
/// proxies the loopback where the list does not name it: bay's git (`git.environment`).
pub const loopback_list = "localhost,127.0.0.1,127.0.0.0/8,::1";

/// `no_proxy` with the loopback named after what it names already, for a program bay runs, so
/// that it goes around the proxy where bay itself would.
pub fn withLoopback(a: std.mem.Allocator, no_proxy: []const u8) ![]const u8 {
    if (no_proxy.len == 0) return loopback_list;
    return std.mem.concat(a, u8, &.{ no_proxy, ",", loopback_list });
}

fn trimDot(name: []const u8) []const u8 {
    return std.mem.trimEnd(u8, name, ".");
}

fn loopback(a: IpAddress) bool {
    return switch (a) {
        .ip4 => |v4| v4.bytes[0] == 127,
        .ip6 => |v6| std.mem.eql(u8, &v6.bytes, &(@as([15]u8, @splat(0)) ++ [_]u8{1})) or
            // An IPv4 loopback address mapped into IPv6 (`::ffff:127.0.0.1`).
            (std.mem.eql(u8, v6.bytes[0..12], &(@as([10]u8, @splat(0)) ++ [_]u8{ 0xff, 0xff })) and v6.bytes[12] == 127),
    };
}

/// Whether `entry`, an address or an address and `/bits`, names `a`: false for an entry
/// that is neither, or of the other family.
fn inRange(a: IpAddress, entry: []const u8) bool {
    const slash = std.mem.findScalar(u8, entry, '/');
    const text = std.mem.trim(u8, entry[0 .. slash orelse entry.len], "[]");
    const start = IpAddress.parse(text, 0) catch return false;
    const ours: []const u8, const theirs: []const u8 = switch (a) {
        .ip4 => |v4| switch (start) {
            .ip4 => |s| .{ &v4.bytes, &s.bytes },
            .ip6 => return false,
        },
        .ip6 => |v6| switch (start) {
            .ip6 => |s| .{ &v6.bytes, &s.bytes },
            .ip4 => return false,
        },
    };
    const width = ours.len * 8;
    const bits: usize = if (slash) |at| std.fmt.parseInt(u8, entry[at + 1 ..], 10) catch return false else width;
    if (bits > width) return false;
    const whole = bits / 8;
    if (!std.mem.eql(u8, ours[0..whole], theirs[0..whole])) return false;
    const rest: u3 = @intCast(bits % 8);
    if (rest == 0) return true;
    const mask: u8 = @as(u8, 0xff) << @intCast(8 - @as(u4, rest));
    return ours[whole] & mask == theirs[whole] & mask;
}

test "loopback and localhost are never proxied, whatever no_proxy says" {
    for ([_][]const u8{ "127.0.0.1", "127.8.9.10", "::1", "[::1]", "::ffff:127.0.0.1", "localhost", "LocalHost", "localhost.", "api.localhost" }) |host| {
        try std.testing.expect(bypassed("", host));
        try std.testing.expect(bypassed("example.com", host));
    }
    for ([_][]const u8{ "128.0.0.1", "::2", "localhost.example.com", "notlocalhost" }) |host| {
        try std.testing.expect(!bypassed("", host));
    }
}

test "no_proxy is read as curl reads it: a comma list of names, their hosts under them, a leading dot, a star, addresses and ranges" {
    const Case = struct { list: []const u8, host: []const u8, bypassed: bool };
    const cases = [_]Case{
        .{ .list = "*", .host = "example.com", .bypassed = true },
        .{ .list = "a.test, *", .host = "example.com", .bypassed = true },
        .{ .list = "*.example.com", .host = "www.example.com", .bypassed = false },
        .{ .list = "example.com", .host = "example.com", .bypassed = true },
        .{ .list = "example.com", .host = "www.example.com", .bypassed = true },
        .{ .list = "example.com", .host = "a.b.example.com", .bypassed = true },
        .{ .list = "example.com", .host = "notexample.com", .bypassed = false },
        .{ .list = "example.com", .host = "example.com.evil.test", .bypassed = false },
        .{ .list = ".example.com", .host = "www.example.com", .bypassed = true },
        .{ .list = ".example.com", .host = "example.com", .bypassed = true },
        .{ .list = "EXAMPLE.com", .host = "www.Example.COM", .bypassed = true },
        .{ .list = "example.com.", .host = "www.example.com", .bypassed = true },
        .{ .list = "example.com", .host = "www.example.com.", .bypassed = true },
        .{ .list = "a.test,example.com", .host = "example.com", .bypassed = true },
        .{ .list = " a.test , example.com ", .host = "example.com", .bypassed = true },
        .{ .list = "a.test,,b.test", .host = "example.com", .bypassed = false },
        .{ .list = "", .host = "example.com", .bypassed = false },
        .{ .list = ".", .host = "example.com", .bypassed = false },
        .{ .list = "10.1.2.3", .host = "10.1.2.3", .bypassed = true },
        .{ .list = "10.1.2.3", .host = "10.1.2.4", .bypassed = false },
        .{ .list = "10.0.0.0/8", .host = "10.200.3.4", .bypassed = true },
        .{ .list = "10.0.0.0/8", .host = "11.0.0.1", .bypassed = false },
        .{ .list = "192.168.0.0/17", .host = "192.168.127.1", .bypassed = true },
        .{ .list = "192.168.0.0/17", .host = "192.168.128.1", .bypassed = false },
        .{ .list = "10.0.0.0/33", .host = "10.0.0.1", .bypassed = false },
        .{ .list = "2001:db8::1", .host = "[2001:db8::1]", .bypassed = true },
        .{ .list = "[2001:db8::1]", .host = "2001:db8::1", .bypassed = true },
        .{ .list = "2001:db8::/32", .host = "2001:db8:ffff::9", .bypassed = true },
        .{ .list = "2001:db8::/32", .host = "2001:db9::9", .bypassed = false },
        .{ .list = "10.0.0.0/8", .host = "2001:db8::1", .bypassed = false },
        // A name never names an address, nor an address a name.
        .{ .list = "example.com", .host = "10.0.0.1", .bypassed = false },
        .{ .list = "10.0.0.1", .host = "ten.example.com", .bypassed = false },
    };
    for (cases) |case| {
        std.testing.expectEqual(case.bypassed, bypassed(case.list, case.host)) catch |err| {
            std.debug.print("no_proxy \"{s}\", host {s}\n", .{ case.list, case.host });
            return err;
        };
    }
}

test "the loopback is added to a program's no_proxy, after what the environment names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(loopback_list, try withLoopback(arena.allocator(), ""));
    const both = try withLoopback(arena.allocator(), "example.com");
    try std.testing.expectEqualStrings("example.com," ++ loopback_list, both);
    for ([_][]const u8{ "localhost", "127.0.0.1", "127.0.0.2", "::1", "www.example.com" }) |host| try std.testing.expect(bypassed(both, host));
}

test "no_proxy is taken from no_proxy, else NO_PROXY, and an empty one is not set" {
    const gpa = std.testing.allocator;
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try std.testing.expectEqualStrings("", list(&environ));
    try environ.put("NO_PROXY", "upper.test");
    try std.testing.expectEqualStrings("upper.test", list(&environ));
    try environ.put("no_proxy", "");
    // Windows' environment has one variable for both names, so it is that one which is empty.
    try std.testing.expectEqualStrings(if (@import("builtin").target.os.tag == .windows) "" else "upper.test", list(&environ));
    try environ.put("no_proxy", "lower.test");
    try std.testing.expectEqualStrings("lower.test", list(&environ));
}
