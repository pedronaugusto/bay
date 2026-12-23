//! `bay audit`: what is known to be wrong with the packages a build selects.
//! Each package's published security advisories, read from its repository's
//! forge, matched against the version selected; and a version the package's
//! newest release retracts; and a pin of the package's own that names a tag its
//! repository has not at the pinned commit. Exits non-zero on any finding, so CI can gate on it.
const std = @import("std");
const Io = std.Io;
const manifest = @import("manifest.zig");
const resolve = @import("resolve.zig");
const remotes = @import("remote.zig");
const published = @import("published.zig");
const download = @import("download.zig");
const github = @import("github.zig");
const say = @import("say.zig");
const store = @import("store.zig");
const upstream = @import("upstream.zig");

/// Whether every pin of the manifest that names a version tag beside its commit is at that tag
/// (`remotes.untrueTag`), its development pins too; each that is not is a finding. Read from
/// the pins' repositories before any is fetched.
pub fn pinnedTags(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, parsed: manifest.Manifest) !bool {
    var held = true;
    for (parsed.lists(&manifest.Kind.graph) ++ [_][]const manifest.Dependency{parsed.overrides}) |list| for (list) |dependency| switch (dependency.source) {
        .path => {},
        .remote => |at| if (try remotes.untrueTag(io, a, environ, dependency.name, at.url, at.hash)) |untrue| {
            held = false;
            try say.out(io, "{s}\n", .{untrue});
        },
    };
    return held;
}

/// Whether every package the build selects is clear: no published advisory
/// whose range holds its version, and no version its newest release retracts.
/// A package with no manifest is matched by the tag its URL names, its advisories
/// read from the repository that URL comes from (`upstream.zig`), as a package's
/// pinned by a GitHub archive are, every page of them, from GitHub's API
/// (GITHUB_API_URL, else api.github.com). Its newest release is read from there
/// too; a package whose URL names no repository is named as one whose
/// retractions were not read, and one whose repository could not be read fails
/// the audit, as what it retracts is not known. `token` (GITHUB_TOKEN) lifts GitHub's
/// unauthenticated rate limit and reaches private repositories' advisories.
pub fn audit(r: resolve.Resolution, token: ?[]const u8) !bool {
    const a = r.input.a;
    const io = r.input.io;
    const scratch = try std.Io.Dir.path.join(a, &.{ r.input.package, ".zig-cache", "bay", "add" });
    var client: download.Client = try .init(a, io, r.input.environ);
    defer client.deinit();
    const api_base = r.input.environ.get("GITHUB_API_URL") orelse "";
    const api: github.Api = .{ .client = &client, .a = a, .base = if (api_base.len == 0) github.default_api else api_base, .token = token orelse "" };
    const named = try upstream.keys(a, r.graph);
    var findings: usize = 0;
    var unread: std.ArrayList([]const u8) = .empty;
    var unmatched: std.ArrayList([]const u8) = .empty;
    var unlisted: std.ArrayList([]const u8) = .empty;
    var unreached: std.ArrayList([]const u8) = .empty;
    for (r.graph.selected.values()) |selected| {
        const remote = switch (selected.place) {
            .remote => |remote| remote,
            .directory => continue,
        };
        const from = try upstream.of(a, remote.url);
        const unnamed = store.unnamed(remote.hash);
        const name = if (unnamed) named.get(remote.hash) orelse remote.hash else selected.identity.name;
        // A package with no manifest has no version but the tag its URL names, and no
        // release that could retract it.
        const version = if (!unnamed) selected.version else if (from.tag) |tag| upstream.version(tag) orelse {
            try unmatched.append(a, try a.print("{s} (its tag {s} is not a version)", .{ name, tag }));
            continue;
        } else {
            try unmatched.append(a, try a.print("{s} (its URL names no tag)", .{name}));
            continue;
        };
        const shown = if (unnamed) try upstream.label(a, name, remote.url) else try a.print("{s} {f}", .{ name, version });
        // A package pinned by a GitHub archive has its releases in the repository the archive comes from.
        if (!unnamed) if (from.tags) |tags| switch (try published.newest(io, a, r.input.zig, r.store, scratch, tags)) {
            .release => |latest| if (remotes.isRetracted(latest.retracted, version)) {
                findings += 1;
                try say.out(io, "{s}: retracted by its release {f}\n", .{ shown, latest.version });
            },
            .none => {},
            .unread => try unreached.append(a, name),
        } else try unlisted.append(a, name);
        const repository = from.github orelse {
            try unread.append(a, name);
            continue;
        };
        var problem: github.Problem = .{};
        const advisories = github.advisories(api, repository, &problem) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.GitHub => try say.fail(io, "{s}", .{problem.what}),
        };
        for (advisories) |advisory| {
            if (!std.mem.eql(u8, advisory.state, "published")) continue;
            const held = holds(advisory, version);
            if (held == .clear) continue;
            findings += 1;
            try say.out(io, "{s}: {s} ({s}) {s}\n", .{ shown, advisory.ghsa_id, advisory.severity orelse "unrated", advisory.summary });
            switch (held) {
                .clear => {},
                .affected => |vulnerability| if (vulnerability.patched_versions) |patched| try say.out(io, "    patched: {s}\n", .{patched}),
                .unreadable => |range| try say.out(io, "    its affected versions, \"{s}\", are no range bay can read: whether they hold {f} is for you to say\n", .{ range, version }),
            }
            if (advisory.html_url.len != 0) try say.out(io, "    {s}\n", .{advisory.html_url});
        }
    }
    if (unread.items.len != 0) try say.note(io, "advisories are read from GitHub; not read for {s}", .{try std.mem.join(a, ", ", unread.items)});
    if (unmatched.items.len != 0) try say.note(io, "no version to match advisories against: {s}", .{try std.mem.join(a, "; ", unmatched.items)});
    if (unlisted.items.len != 0) try say.note(io, "retractions are read from a package's repository, which its URL does not name; not read for {s}", .{try std.mem.join(a, ", ", unlisted.items)});
    if (unreached.items.len != 0) try say.note(io, "the newest release could not be read, so whether it retracts the version selected is not known: {s}", .{try std.mem.join(a, ", ", unreached.items)});
    const all = unread.items.len + unmatched.items.len + unlisted.items.len + unreached.items.len == 0;
    if (findings == 0) try say.note(io, "no advisory or retraction {s}holds a selected version", .{if (all) "" else "read "});
    return findings == 0 and unreached.items.len == 0;
}

/// What an advisory says of a version.
const Holds = union(enum) {
    /// No range of it holds the version.
    clear,
    /// This one does.
    affected: github.Advisory.Vulnerability,
    /// None that bay can read does, and this range it cannot: its maintainer wrote it as
    /// free text, so the version may be affected.
    unreadable: []const u8,
};

fn holds(advisory: github.Advisory, version: std.SemanticVersion) Holds {
    var said: Holds = .clear;
    for (advisory.vulnerabilities) |vulnerability| {
        const inside = affected(vulnerability.vulnerable_version_range, version) catch |err| switch (err) {
            error.InvalidRange => {
                said = .{ .unreadable = vulnerability.vulnerable_version_range.? }; // safe: a missing range is read
                continue;
            },
        };
        if (inside) return .{ .affected = vulnerability };
    }
    return said;
}

/// Whether `version` lies in a GitHub version range: constraints joined by
/// commas, each `<`, `<=`, `>`, `>=` or `=` and a version, a leading `v`
/// allowed and a missing number 0 (`< 1.2`). A missing range holds every version.
fn affected(range: ?[]const u8, version: std.SemanticVersion) error{InvalidRange}!bool {
    const text = range orelse return true;
    var constraints = std.mem.tokenizeScalar(u8, text, ',');
    while (constraints.next()) |raw| {
        const c = std.mem.trim(u8, raw, " ");
        if (c.len == 0) continue;
        const op_len: usize = if (c.len > 1 and (c[1] == '=')) 2 else if (c[0] == '<' or c[0] == '>' or c[0] == '=') 1 else 0;
        const op = c[0..op_len];
        var spelled = std.mem.trim(u8, c[op_len..], " ");
        if (spelled.len != 0 and spelled[0] == 'v') spelled = spelled[1..];
        const bound = boundOf(spelled) orelse return error.InvalidRange;
        const order = version.order(bound);
        const met = if (op.len == 0 or std.mem.eql(u8, op, "=")) order == .eq else if (std.mem.eql(u8, op, "<")) order == .lt else if (std.mem.eql(u8, op, "<=")) order != .gt else if (std.mem.eql(u8, op, ">")) order == .gt else if (std.mem.eql(u8, op, ">=")) order != .lt else return error.InvalidRange;
        if (!met) return false;
    }
    return true;
}

/// A range's bound as its version: a semantic one, or up to three numbers joined by
/// `.`, a missing one 0, as a tag is read (`upstream.version`).
fn boundOf(text: []const u8) ?std.SemanticVersion {
    if (remotes.semantic(text)) |version| return version;
    const numbers = upstream.numbered(text) orelse return null;
    if (numbers.prefix.len != 0 or numbers.separator != '.') return null;
    return upstream.version(text);
}

test "a version is affected when every constraint of the range holds" {
    const v = try std.SemanticVersion.parse("1.2.3");
    try std.testing.expect(try affected("< 1.2.4", v));
    try std.testing.expect(!try affected("< 1.2.3", v));
    try std.testing.expect(try affected(">= 1.0.0, < 1.3.0", v));
    try std.testing.expect(!try affected(">= 1.2.4, < 2.0.0", v));
    try std.testing.expect(try affected("= 1.2.3", v));
    try std.testing.expect(try affected("<= v1.2.3", v));
    try std.testing.expect(!try affected("> 1.2.3", v));
    try std.testing.expect(try affected(null, v));
    // Two numbers or one, as upstreams that tag so write a bound: a missing number is 0.
    try std.testing.expect(try affected("< 1.3", v));
    try std.testing.expect(!try affected("< 1.2", v));
    try std.testing.expect(!try affected("< 1.2", .{ .major = 1, .minor = 2, .patch = 0 }));
    try std.testing.expect(try affected("< 1.2", .{ .major = 1, .minor = 1, .patch = 0 }));
    try std.testing.expect(try affected(">= v1, <= 1.2.3", v));
    for ([_][]const u8{ "~> 1.2", "< 1.x", "< 1.2.3.4", "1.0 - 1.5", "< 1-2", "all versions", "<" }) |range| try std.testing.expectError(error.InvalidRange, affected(range, v));
}

test "an advisory whose range bay cannot read holds the version until someone says, unless another range of it does" {
    const v = try std.SemanticVersion.parse("1.2.3");
    const clear: github.Advisory = .{ .ghsa_id = "GHSA-1", .vulnerabilities = &.{.{ .vulnerable_version_range = "< 1.2" }} };
    try std.testing.expect(holds(clear, v) == .clear);
    const unreadable: github.Advisory = .{ .ghsa_id = "GHSA-2", .vulnerabilities = &.{ .{ .vulnerable_version_range = "1.x" }, .{ .vulnerable_version_range = "< 1.0.0" } } };
    try std.testing.expectEqualStrings("1.x", holds(unreadable, v).unreadable);
    const both: github.Advisory = .{ .ghsa_id = "GHSA-3", .vulnerabilities = &.{ .{ .vulnerable_version_range = "1.x" }, .{ .vulnerable_version_range = "< 1.3", .patched_versions = "1.3.0" } } };
    try std.testing.expectEqualStrings("1.3.0", holds(both, v).affected.patched_versions.?);
}

test "advisories are read for github.com repositories only, an archive's from the repository it comes from" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("o/r", (try upstream.of(a, "git+https://github.com/o/r.git#abc")).github.?);
    try std.testing.expectEqualStrings("microsoft/DirectX-Headers", (try upstream.of(a, "https://github.com/microsoft/DirectX-Headers/archive/refs/tags/v1.619.5.tar.gz")).github.?);
    try std.testing.expectEqual(null, (try upstream.of(a, "git+https://codeberg.org/o/r#abc")).github);
    try std.testing.expectEqual(null, (try upstream.of(a, "git+https://github.com/o/r/tree/main#abc")).github);
}

test "GitHub's advisory listing is read, unknown fields left" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const body =
        \\[{"ghsa_id":"GHSA-xxxx-yyyy-zzzz","summary":"A parser overflows","severity":"high","state":"published",
        \\  "html_url":"https://github.com/o/r/security/advisories/GHSA-xxxx-yyyy-zzzz","cwe_ids":["CWE-787"],
        \\  "vulnerabilities":[{"package":{"ecosystem":"other","name":"r"},"vulnerable_version_range":"< 0.4.1","patched_versions":"0.4.1"}]}]
    ;
    const advisories = try github.readAdvisories(arena.allocator(), body);
    try std.testing.expectEqual(1, advisories.len);
    try std.testing.expect(try affected(advisories[0].vulnerabilities[0].vulnerable_version_range, try std.SemanticVersion.parse("0.4.0")));
    try std.testing.expect(!try affected(advisories[0].vulnerabilities[0].vulnerable_version_range, try std.SemanticVersion.parse("0.4.1")));
}
