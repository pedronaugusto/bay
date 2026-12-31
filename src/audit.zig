//! `bay audit`: what is known to be wrong with the packages a build selects, its tools' builds
//! among them.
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
const select = @import("select.zig");
const store = @import("store.zig");
const tool_graph = @import("tool_graph.zig");
const upstream = @import("upstream.zig");
const document = @import("document.zig");
const policy = @import("policy.zig");
const almanac = @import("almanac");

/// What an audit finds: said at once where a person reads it, and kept for the document.
pub const Report = struct {
    io: Io,
    a: std.mem.Allocator,
    how: document.How,
    found: std.ArrayList(document.Audit.Finding) = .empty,
    unchecked: std.ArrayList(document.Unchecked) = .empty,
    unused: []const []const u8 = &.{},
    /// Whether nothing found, and nothing left unread that could be a finding, fails the audit.
    clear: bool = true,

    fn add(report: *Report, finding: document.Audit.Finding) !void {
        if (finding.accepted == null or finding.accepted.?.ended) report.clear = false;
        try report.found.append(report.a, finding);
        if (report.how == .text) try say.out(report.io, "{s}", .{try worded(report.a, finding)});
    }

    /// Names in `why` what bay could not check, once each, and says it in `note`'s words.
    fn left(report: *Report, names: []const []const u8, why: []const u8, comptime note: []const u8) !void {
        if (names.len == 0) return;
        for (names) |name| try report.unchecked.append(report.a, .{ .name = name, .why = why });
        try say.note(report.io, note, .{try std.mem.join(report.a, ", ", names)});
    }

    /// Ends the audit of the package `name`, with its document where that is what is written.
    pub fn finish(report: *Report, name: []const u8) !void {
        if (report.found.items.len == 0) try say.note(report.io, "no advisory or retraction {s}holds a selected version", .{if (report.unchecked.items.len == 0) "" else "read "});
        if (report.clear and report.found.items.len != 0) try say.note(report.io, "every advisory found is accepted in the package's .policy", .{});
        if (report.unused.len != 0) try say.note(report.io, "the package's .policy accepts what no version selected has, and can be without: {s}", .{try std.mem.join(report.a, ", ", report.unused)});
        if (report.how == .json) try document.write(report.io, report.a, document.Audit{ .package = name, .clear = report.clear, .findings = report.found.items, .unused = report.unused, .unchecked = report.unchecked.items });
    }
};

/// A finding as a person reads it, on a line of its own and what mends it below.
fn worded(a: std.mem.Allocator, finding: document.Audit.Finding) ![]const u8 {
    if (finding.kind == .tag) return a.print("{s}\n", .{finding.summary});
    const shown = try brought(a, if (finding.version) |version| try a.print("{s} {s}", .{ finding.name, version }) else finding.name, finding.tools);
    const id = finding.id orelse return a.print("{s}: {s}\n", .{ shown, finding.summary });
    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "{s}: {s}{s}{s} ({s}) {s}\n", .{ shown, id, if (finding.cve == null) "" else ", ", finding.cve orelse "", finding.severity orelse "unrated", finding.summary });
    if (finding.patched) |patched| try text.print(a, "    patched: {s}\n", .{patched});
    if (finding.unread_range) |range| try text.print(a, "    its affected versions, \"{s}\", are no range bay can read: whether they hold {s} is for you to say\n", .{ range, finding.version orelse "this one" });
    if (finding.url) |url| try text.print(a, "    {s}\n", .{url});
    if (finding.accepted) |accepted| try text.print(a, "    {s} {s}: {s}\n", .{ if (accepted.ended) "no longer accepted, as it was until" else "accepted until", accepted.until, accepted.reason });
    return text.items;
}

/// The advisories a package's policy accepts, and which of them were found.
const Accepting = struct {
    accepted: []const policy.Accepted,
    found: []bool,
    day: almanac.Date,

    fn init(io: Io, a: std.mem.Allocator, accepted: []const policy.Accepted) !Accepting {
        const found = try a.alloc(bool, accepted.len);
        @memset(found, false);
        return .{ .accepted = accepted, .found = found, .day = try policy.today(io) };
    }

    /// What the policy says of the advisory `id`, by that id or by `cve`, the one it has in the CVE
    /// list; of several entries for it, the one that holds longest.
    fn of(accepting: *Accepting, a: std.mem.Allocator, id: []const u8, cve: ?[]const u8) !?document.Audit.Acceptance {
        var latest: ?policy.Accepted = null;
        for (accepting.accepted, accepting.found) |one, *found| {
            if (!std.ascii.eqlIgnoreCase(one.id, id) and !std.ascii.eqlIgnoreCase(one.id, cve orelse id)) continue;
            found.* = true;
            if (latest == null or one.until.order(latest.?.until) == .gt) latest = one;
        }
        const one = latest orelse return null;
        return .{ .reason = one.reason, .until = try a.print("{f}", .{one.until}), .ended = !one.holds(accepting.day) };
    }

    /// The ids of those no advisory found has.
    fn unused(accepting: Accepting, a: std.mem.Allocator) ![]const []const u8 {
        var left: std.ArrayList([]const u8) = .empty;
        for (accepting.accepted, accepting.found) |one, found| if (!found) try left.append(a, one.id);
        return left.items;
    }
};

/// Finds every pin of the manifest that names a version tag beside its commit and is not at that
/// tag (`remotes.untrueTag`), whichever list it is in. Read from the pins' repositories before
/// any is fetched.
pub fn pinnedTags(report: *Report, environ: *const std.process.Environ.Map, parsed: manifest.Manifest) !void {
    for (parsed.lists(&manifest.Kind.all) ++ [_][]const manifest.Dependency{parsed.overrides}) |list| for (list) |dependency| switch (dependency.source) {
        .path => {},
        .remote => |at| if (try remotes.untrueTag(report.io, report.a, environ, dependency.name, at.url, at.hash)) |untrue|
            try report.add(.{ .kind = .tag, .name = dependency.name, .summary = untrue }),
    };
}

/// A package audited: its revision, the key it is pinned by where it has no manifest, and the
/// tools that bring it; none for one the package's own graph holds.
const Audited = struct { revision: select.Revision, key: ?[]const u8, tools: std.ArrayList([]const u8) = .empty };

/// The packages the builds are made of, by place: the package's own graph's, then each tool and
/// its graph's. A package the root names by an override is a main module of its graph, and is
/// built like any other.
fn packagesOf(a: std.mem.Allocator, r: resolve.Resolution, tools: []const tool_graph.Tool) !std.array_hash_map.String(Audited) {
    var found: std.array_hash_map.String(Audited) = .empty;
    const own_keys = try upstream.keys(a, r.graph);
    for ([_][]const select.Revision{ r.graph.mains.values(), r.graph.selected.values() }) |revisions| for (revisions) |revision| {
        if (revision.place == .remote) try found.put(a, revision.place.key(), .{ .revision = revision, .key = own_keys.get(revision.place.key()) });
    };
    const own = found.count();
    for (tools) |tool| {
        const graph = tool.resolution.graph;
        const keys = try upstream.keys(a, graph);
        for ([_][]const select.Revision{ &.{tool.revision()}, graph.mains.values(), graph.selected.values() }) |revisions| for (revisions) |revision| {
            if (revision.place != .remote) continue;
            const entry = try found.getOrPut(a, revision.place.key());
            if (!entry.found_existing) entry.value_ptr.* = .{ .revision = revision, .key = keys.get(revision.place.key()) };
            if (entry.index >= own) try entry.value_ptr.tools.append(a, tool.entry.name);
        };
    }
    return found;
}

/// `name`, and the tools that bring it where the package's own graph does not: `strand 0.17.0
/// (tool preflight)`.
fn brought(a: std.mem.Allocator, name: []const u8, tools: []const []const u8) ![]const u8 {
    if (tools.len == 0) return name;
    return a.print("{s} (tool{s} {s})", .{ name, if (tools.len == 1) "" else "s", try std.mem.join(a, ", ", tools) });
}

/// Finds what is known to be wrong with each package the build selects, for itself and for each
/// of `tools`: a published advisory whose range holds its version, and a version its newest
/// release retracts. An advisory the package's policy accepts is found and fails nothing, until
/// its day is past. A finding in a package only tools bring names them.
/// A package with no manifest is matched by the tag its URL names, its advisories
/// read from the repository that URL comes from (`upstream.zig`), as a package's
/// pinned by a GitHub archive are, every page of them, from GitHub's API
/// (GITHUB_API_URL, else api.github.com). Its newest release is read from there
/// too; a package whose URL names no repository is named as one whose
/// retractions were not read, and one whose repository could not be read fails
/// the audit, as what it retracts is not known. `token` (GITHUB_TOKEN) lifts GitHub's
/// unauthenticated rate limit and reaches private repositories' advisories.
pub fn audit(report: *Report, r: resolve.Resolution, tools: []const tool_graph.Tool, token: ?[]const u8) !void {
    const a = r.input.a;
    const io = r.input.io;
    const scratch = try std.Io.Dir.path.join(a, &.{ r.input.package, ".zig-cache", "bay", "add" });
    var client: download.Client = try .init(a, io, r.input.environ);
    defer client.deinit();
    const api_base = r.input.environ.get("GITHUB_API_URL") orelse "";
    const api: github.Api = .{ .client = &client, .a = a, .base = if (api_base.len == 0) github.default_api else api_base, .token = token orelse "" };
    var accepting: Accepting = try .init(io, a, r.store.policy.advisories);
    var unread: std.ArrayList([]const u8) = .empty;
    var unmatched: std.ArrayList(document.Unchecked) = .empty;
    var unlisted: std.ArrayList([]const u8) = .empty;
    var unreached: std.ArrayList([]const u8) = .empty;
    for ((try packagesOf(a, r, tools)).values()) |audited| {
        const selected = audited.revision;
        const remote = selected.place.remote; // safe: `packagesOf` gives none reached by a directory
        const from = try upstream.of(a, remote.url);
        const unnamed = store.unnamed(remote.hash);
        const plain = if (unnamed) audited.key orelse remote.hash else selected.identity.name;
        const name = try brought(a, plain, audited.tools.items);
        // A package with no manifest has no version but the tag its URL names, and no
        // release that could retract it.
        const version = if (!unnamed) selected.version else if (from.tag) |tag| upstream.version(tag) orelse {
            try unmatched.append(a, .{ .name = name, .why = try a.print("its tag {s} is not a version", .{tag}) });
            continue;
        } else {
            try unmatched.append(a, .{ .name = name, .why = "its URL names no tag" });
            continue;
        };
        const shown = if (unnamed) from.tag.? else try a.print("{f}", .{version}); // safe: one with no manifest and no tag was passed over above
        // A package pinned by a GitHub archive has its releases in the repository the archive comes from.
        if (!unnamed) if (from.tags) |tags| switch (try published.newest(io, a, r.input.zig, r.store, scratch, tags, .all)) {
            .release => |latest| if (remotes.retractionOf(latest.retracted, version)) |retraction|
                try report.add(.{ .kind = .retraction, .name = plain, .version = shown, .tools = audited.tools.items, .summary = try a.print("retracted by its release {f}{s}{s}", .{ latest.version, if (retraction.reason == null) "" else ": ", retraction.reason orelse "" }) }),
            .none, .young => {},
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
            try report.add(.{
                .kind = .advisory,
                .name = plain,
                .version = shown,
                .tools = audited.tools.items,
                .id = advisory.ghsa_id,
                .cve = advisory.cve_id,
                .severity = advisory.severity,
                .summary = advisory.summary,
                .patched = switch (held) {
                    .affected => |vulnerability| vulnerability.patched_versions,
                    .clear, .unreadable => null,
                },
                .unread_range = switch (held) {
                    .unreadable => |range| range,
                    .clear, .affected => null,
                },
                .url = if (advisory.html_url.len == 0) null else advisory.html_url,
                .accepted = try accepting.of(a, advisory.ghsa_id, advisory.cve_id),
            });
        }
    }
    try report.left(unread.items, "its URL names no repository on GitHub, where advisories are read", "advisories are read from GitHub; not read for {s}");
    if (unmatched.items.len != 0) {
        const names = try a.alloc([]const u8, unmatched.items.len);
        for (names, unmatched.items) |*name, one| name.* = try a.print("{s} ({s})", .{ one.name, one.why });
        try say.note(io, "no version to match advisories against: {s}", .{try std.mem.join(a, "; ", names)});
        try report.unchecked.appendSlice(a, unmatched.items);
    }
    try report.left(unlisted.items, "its URL names no repository, where retractions are read", "retractions are read from a package's repository, which its URL does not name; not read for {s}");
    try report.left(unreached.items, "its newest release could not be read, so whether it retracts the version selected is not known", "the newest release could not be read, so whether it retracts the version selected is not known: {s}");
    if (unreached.items.len != 0) report.clear = false;
    report.unused = try accepting.unused(a);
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

test "a package only a tool brings is named with the tools that do, and one the package's own graph holds is not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: @import("packages_fixture.zig").Packages = try .init(a);
    defer p.deinit();
    const old = try p.pinned("c", "0.1.0", 'A', "");
    const new = try p.pinned("c", "0.2.0", 'A', "");
    const both = try p.pinned("e", "0.1.0", 'A', "");
    const replaced = try p.pinned("d", "0.1.0", 'A', "");
    const replacing = try p.pinned("d", "0.1.1", 'A', "");
    const gate = try p.pinned("gate", "0.1.0", 'A', try a.print(".dependencies = .{{ {s}{s} }}", .{ old, both }));
    const other = try p.pinned("other", "0.1.0", 'A', try a.print(".dependencies = .{{ {s} }}", .{old}));
    try p.write("app", "app", "0.1.0", try a.print(".dependencies = .{{ {s}{s}{s} }}, .overrides = .{{ {s} }}, .tools = .{{ {s}{s} }}", .{ new, both, replaced, replacing, gate, other }));
    const packages = try p.stored();
    const input = try p.input("app");
    const found = try packagesOf(a, try resolve.resolveFrom(input, packages), try tool_graph.resolveAll(input, packages));
    const wanted = [_]struct { []const u8, []const u8 }{
        .{ "c-0.2.0-", "x" },
        .{ "e-0.1.0-", "x" },
        // What an override names is what is built.
        .{ "d-0.1.1-", "x" },
        .{ "gate-0.1.0-", "x (tool gate)" },
        .{ "other-0.1.0-", "x (tool other)" },
        .{ "c-0.1.0-", "x (tools gate, other)" },
    };
    try std.testing.expectEqual(wanted.len, found.count());
    for (wanted) |want| {
        const audited = for (found.keys(), found.values()) |hash, audited| {
            if (std.mem.startsWith(u8, hash, want[0])) break audited;
        } else return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(want[1], try brought(a, "x", audited.tools.items));
    }
}

test "an advisory the policy accepts fails nothing until its day is past, and an acceptance of nothing found is named" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const accepted = [_]policy.Accepted{
        .{ .id = "GHSA-1", .reason = "unused here", .until = try .init(2027, 3, 1) },
        .{ .id = "GHSA-2", .reason = "mended soon", .until = try .init(2026, 1, 31) },
        .{ .id = "GHSA-3", .reason = "gone", .until = try .init(2027, 3, 1) },
        .{ .id = "GHSA-2", .reason = "mended sooner", .until = try .init(2025, 1, 31) },
        .{ .id = "CVE-2026-0005", .reason = "by its other name", .until = try .init(2027, 3, 1) },
    };
    var found: [accepted.len]bool = @splat(false);
    var accepting: Accepting = .{ .accepted = &accepted, .found = &found, .day = try .init(2026, 6, 1) };
    var report: Report = .{ .io = std.testing.io, .a = a, .how = .json };
    const held = (try accepting.of(a, "ghsa-1", null)).?;
    try std.testing.expectEqualStrings("2027-03-01", held.until);
    try std.testing.expect(!held.ended);
    const one: document.Audit.Finding = .{ .kind = .advisory, .name = "c", .version = "0.1.0", .id = "GHSA-1", .summary = "A parser overflows", .accepted = held };
    try report.add(one);
    try std.testing.expect(report.clear);
    try std.testing.expect(std.mem.endsWith(u8, try worded(a, one), "    accepted until 2027-03-01: unused here\n"));
    const ended = (try accepting.of(a, "GHSA-2", "CVE-2026-0002")).?;
    try std.testing.expectEqualStrings("mended soon", ended.reason);
    try std.testing.expect(ended.ended);
    try report.add(.{ .kind = .advisory, .name = "c", .version = "0.1.0", .id = "GHSA-2", .summary = "Another", .accepted = ended });
    try std.testing.expect(!report.clear);
    try std.testing.expectEqual(null, try accepting.of(a, "GHSA-4", "CVE-2026-0004"));
    // One advisory has two names, and either is it.
    try std.testing.expectEqualStrings("by its other name", (try accepting.of(a, "GHSA-5", "cve-2026-0005")).?.reason);
    const left = try accepting.unused(a);
    try std.testing.expectEqual(1, left.len);
    try std.testing.expectEqualStrings("GHSA-3", left[0]);
}

test "a finding is said with what mends it, and one whose range is free text leaves the answer to a person" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        \\c 0.1.0 (tool gate): GHSA-1, CVE-2026-0001 (high) A parser overflows
        \\    patched: 0.1.1
        \\    https://example.org/1
        \\
    , try worded(a, .{ .kind = .advisory, .name = "c", .version = "0.1.0", .tools = &.{"gate"}, .id = "GHSA-1", .cve = "CVE-2026-0001", .severity = "high", .summary = "A parser overflows", .patched = "0.1.1", .url = "https://example.org/1" }));
    try std.testing.expectEqualStrings(
        \\c 0.1.0: GHSA-2 (unrated) Another
        \\    its affected versions, "1.x", are no range bay can read: whether they hold 0.1.0 is for you to say
        \\
    , try worded(a, .{ .kind = .advisory, .name = "c", .version = "0.1.0", .id = "GHSA-2", .summary = "Another", .unread_range = "1.x" }));
    try std.testing.expectEqualStrings("c 0.1.0: retracted by its release 0.2.0\n", try worded(a, .{ .kind = .retraction, .name = "c", .version = "0.1.0", .summary = "retracted by its release 0.2.0" }));
    try std.testing.expectEqualStrings("c (no tag)\n", try worded(a, .{ .kind = .tag, .name = "c", .summary = "c (no tag)" }));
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
        \\[{"ghsa_id":"GHSA-xxxx-yyyy-zzzz","cve_id":"CVE-2026-0001","summary":"A parser overflows","severity":"high","state":"published",
        \\  "html_url":"https://github.com/o/r/security/advisories/GHSA-xxxx-yyyy-zzzz","cwe_ids":["CWE-787"],
        \\  "vulnerabilities":[{"package":{"ecosystem":"other","name":"r"},"vulnerable_version_range":"< 0.4.1","patched_versions":"0.4.1"}]}]
    ;
    const advisories = try github.readAdvisories(arena.allocator(), body);
    try std.testing.expectEqual(1, advisories.len);
    try std.testing.expectEqualStrings("CVE-2026-0001", advisories[0].cve_id.?);
    try std.testing.expect(try affected(advisories[0].vulnerabilities[0].vulnerable_version_range, try std.SemanticVersion.parse("0.4.0")));
    try std.testing.expect(!try affected(advisories[0].vulnerabilities[0].vulnerable_version_range, try std.SemanticVersion.parse("0.4.1")));
}
