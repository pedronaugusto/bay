//! What `--json` writes: one document a command, each a type here, on one line of standard output.
//! `form` is raised when a field is removed or means something else, and a field added raises
//! nothing, so a reader passes over the names it does not know. A field with nothing to say is
//! left out. Versions are the package's own; a package with no manifest has the tag its URL names.
const std = @import("std");
const Io = std.Io;
const strand = @import("strand");
const say = @import("say.zig");

/// How a command's result is written: for a person, or as its document.
pub const How = enum { text, json };

/// The form of every document below.
pub const form = 1;

/// `bay list`: the manifest's own lists.
pub const List = struct {
    form: u32 = form,
    command: []const u8 = "list",
    /// The package's name.
    package: []const u8,
    dependencies: []const Dependency,

    pub const Dependency = struct {
        /// The name it is pinned by.
        name: []const u8,
        /// The manifest's field it is in: `dependencies`, `dev_dependencies` or `tools`.
        list: []const u8,
        lazy: bool,
        /// Whether it is an archive bay fetches and checks (`bay+https://`).
        prebuilt: bool,
        url: ?[]const u8 = null,
        hash: ?[]const u8 = null,
        /// The directory of one taken from a directory, as the manifest names it.
        path: ?[]const u8 = null,
    };
};

/// `bay tree`: the graph of the package's builds, then each tool's own.
pub const Tree = struct {
    form: u32 = form,
    command: []const u8 = "tree",
    package: []const u8,
    graphs: []const Graph,

    /// A graph flat: each package once, and what it takes by `id`.
    pub const Graph = struct {
        /// The name in `.tools` whose graph it is; none for the package's own.
        tool: ?[]const u8 = null,
        /// What the root takes: a tool's own package alone, for a tool's graph.
        needs: []const []const u8,
        /// What only the root's development takes.
        develops: []const []const u8 = &.{},
        packages: []const Package,
    };

    pub const Package = struct {
        /// What says which one: its hash, or the directory it is taken from.
        id: []const u8,
        name: []const u8,
        version: ?[]const u8 = null,
        /// The tag its URL names, for a package with no manifest.
        tag: ?[]const u8 = null,
        url: ?[]const u8 = null,
        hash: ?[]const u8 = null,
        path: ?[]const u8 = null,
        needs: []const []const u8,
    };
};

/// `bay outdated`: the packages with a newer release, or retracted at the version built.
pub const Outdated = struct {
    form: u32 = form,
    command: []const u8 = "outdated",
    package: []const u8,
    packages: []const Behind,
    /// What bay could not compare, and why.
    unchecked: []const Unchecked,
    /// The prebuilts, by the names they are pinned by: no version bay reads is common to them.
    prebuilts: []const []const u8,

    pub const Behind = struct {
        name: []const u8,
        /// The version built, or the tag of a package with no manifest.
        version: []const u8,
        /// The newest release, where it is newer.
        newest: ?[]const u8 = null,
        /// The newest release's tag.
        tag: ?[]const u8 = null,
        /// Whether the newest release may break what the version built does not.
        new_line: bool = false,
        /// The release that withdraws the version built.
        retracted_by: ?[]const u8 = null,
        /// Why, where that release says.
        reason: ?[]const u8 = null,
        /// Whether it is an upstream with no manifest, compared by its tags.
        upstream: bool = false,
        /// How many patches the package keeps over it.
        patches: ?u64 = null,
    };
};

/// What bay could not check, and why.
pub const Unchecked = struct { name: []const u8, why: []const u8 };

/// `bay licenses`: each package a build contains, with the licence its files state.
pub const Licenses = struct {
    form: u32 = form,
    command: []const u8 = "licenses",
    package: []const u8,
    packages: []const Package,

    pub const Package = struct {
        name: []const u8,
        version: ?[]const u8 = null,
        tag: ?[]const u8 = null,
        prebuilt: bool,
        /// What its files state, as SPDX writes it; none where bay reads none.
        license: ?[]const u8 = null,
        /// What bay could not read of its licence.
        unread: ?[]const u8 = null,
        /// Whether the package's policy allows it; none where that names no licences.
        allowed: ?bool = null,
        /// Why it is taken though bay read no licence of it, or not all, as the policy says.
        reason: ?[]const u8 = null,
        /// The digest of a prebuilt's archive, as its pin has it.
        sha256: ?[]const u8 = null,
        url: ?[]const u8 = null,
        hash: ?[]const u8 = null,
        path: ?[]const u8 = null,
    };
};

/// `bay audit`: what is known to be wrong with a package selected.
pub const Audit = struct {
    form: u32 = form,
    command: []const u8 = "audit",
    package: []const u8,
    /// Whether nothing fails the audit.
    clear: bool,
    findings: []const Finding,
    /// The ids of the advisories the package's policy accepts and nothing selected has.
    unused: []const []const u8 = &.{},
    /// What bay could not check, and why.
    unchecked: []const Unchecked,

    pub const Finding = struct {
        kind: Kind,
        name: []const u8,
        version: ?[]const u8 = null,
        /// The tools that bring it, where the package's own graph does not.
        tools: []const []const u8 = &.{},
        /// An advisory's id, as its publisher gives it.
        id: ?[]const u8 = null,
        /// The same advisory's id in the CVE list.
        cve: ?[]const u8 = null,
        severity: ?[]const u8 = null,
        /// What is wrong, in a sentence.
        summary: []const u8,
        /// The versions that mend it, as an advisory writes them.
        patched: ?[]const u8 = null,
        /// The affected versions of an advisory that writes them as no range bay reads, so
        /// whether they hold the version is a person's to say.
        unread_range: ?[]const u8 = null,
        url: ?[]const u8 = null,
        /// The package's own word on an advisory (`.policy`): one accepted fails nothing.
        accepted: ?Acceptance = null,
    };

    pub const Acceptance = struct {
        reason: []const u8,
        /// The last day it is accepted, `YYYY-MM-DD`.
        until: []const u8,
        /// Whether that day is past, and the advisory fails the audit again.
        ended: bool,
    };

    pub const Kind = enum {
        /// A published security advisory whose versions hold the one selected.
        advisory,
        /// The package's newest release withdraws the version selected.
        retraction,
        /// A pin names a tag that is not at its commit.
        tag,
    };
};

/// Writes `document`, one of the types above, as one line of standard output.
pub fn write(io: Io, a: std.mem.Allocator, document: anytype) !void {
    const text = try textOf(a, document, .minified) orelse try say.fail(io, "a name or a path in it is not UTF-8, which JSON is", .{});
    try say.out(io, "{s}\n", .{text});
}

/// `document` as JSON, what is null left out; null where a text in it is not UTF-8.
pub fn textOf(a: std.mem.Allocator, document: anytype, whitespace: strand.json.Whitespace) error{ OutOfMemory, WriteFailed }!?[]const u8 {
    var out: Io.Writer.Allocating = .init(a);
    defer out.deinit();
    // What bay writes is its own, however many packages a graph has.
    const limits: strand.core.Limits = .sized(1 << 30);
    strand.json.write(&out.writer, document, .{ .gpa = a, .nulls = .omit, .whitespace = whitespace, .limits = limits }) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return try out.toOwnedSlice();
}

test "each document is written in the form it is stated in" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Written here by hand: what a reader of form 1 was given stays what it reads.
    const cases = .{
        .{
            List{ .package = "app", .dependencies = &.{
                .{ .name = "a", .list = "dependencies", .lazy = true, .prebuilt = false, .url = "git+https://example.org/a#1", .hash = "a-0.1.0-x" },
                .{ .name = "b", .list = "tools", .lazy = false, .prebuilt = false, .path = "../b" },
            } },
            \\{"form":1,"command":"list","package":"app","dependencies":[{"name":"a","list":"dependencies","lazy":true,"prebuilt":false,"url":"git+https://example.org/a#1","hash":"a-0.1.0-x"},{"name":"b","list":"tools","lazy":false,"prebuilt":false,"path":"../b"}]}
            ,
        },
        .{
            Tree{ .package = "app", .graphs = &.{.{ .needs = &.{"a-0.1.0-x"}, .develops = &.{"/w/b"}, .packages = &.{
                .{ .id = "a-0.1.0-x", .name = "a", .version = "0.1.0", .url = "https://example.org/a", .hash = "a-0.1.0-x", .needs = &.{"N-V-y"} },
                .{ .id = "N-V-y", .name = "zlib", .tag = "v1.3.1", .url = "https://example.org/z", .hash = "N-V-y", .needs = &.{} },
                .{ .id = "/w/b", .name = "b", .version = "0.2.0", .path = "/w/b", .needs = &.{} },
            } }} },
            \\{"form":1,"command":"tree","package":"app","graphs":[{"needs":["a-0.1.0-x"],"develops":["/w/b"],"packages":[{"id":"a-0.1.0-x","name":"a","version":"0.1.0","url":"https://example.org/a","hash":"a-0.1.0-x","needs":["N-V-y"]},{"id":"N-V-y","name":"zlib","tag":"v1.3.1","url":"https://example.org/z","hash":"N-V-y","needs":[]},{"id":"/w/b","name":"b","version":"0.2.0","path":"/w/b","needs":[]}]}]}
            ,
        },
        .{
            Outdated{ .package = "app", .packages = &.{.{ .name = "a", .version = "0.1.0", .newest = "0.2.0", .tag = "v0.2.0", .new_line = true, .retracted_by = "0.2.0", .reason = "loses writes" }}, .unchecked = &.{.{ .name = "c", .why = "its URL names no tag" }}, .prebuilts = &.{"p"} },
            \\{"form":1,"command":"outdated","package":"app","packages":[{"name":"a","version":"0.1.0","newest":"0.2.0","tag":"v0.2.0","new_line":true,"retracted_by":"0.2.0","reason":"loses writes","upstream":false}],"unchecked":[{"name":"c","why":"its URL names no tag"}],"prebuilts":["p"]}
            ,
        },
        .{
            Licenses{ .package = "app", .packages = &.{.{ .name = "a", .version = "0.1.0", .prebuilt = false, .license = "MIT", .hash = "a-0.1.0-x" }} },
            \\{"form":1,"command":"licenses","package":"app","packages":[{"name":"a","version":"0.1.0","prebuilt":false,"license":"MIT","hash":"a-0.1.0-x"}]}
            ,
        },
        .{
            Audit{ .package = "app", .clear = false, .findings = &.{.{ .kind = .advisory, .name = "a", .version = "0.1.0", .tools = &.{"gate"}, .id = "GHSA-1", .severity = "high", .summary = "A \"parser\" overflows", .patched = "0.1.1", .accepted = .{ .reason = "not parsed here", .until = "2027-03-01", .ended = true } }}, .unused = &.{"GHSA-2"}, .unchecked = &.{} },
            \\{"form":1,"command":"audit","package":"app","clear":false,"findings":[{"kind":"advisory","name":"a","version":"0.1.0","tools":["gate"],"id":"GHSA-1","severity":"high","summary":"A \"parser\" overflows","patched":"0.1.1","accepted":{"reason":"not parsed here","until":"2027-03-01","ended":true}}],"unused":["GHSA-2"],"unchecked":[]}
            ,
        },
    };
    inline for (cases) |case| try std.testing.expectEqualStrings(case[1], (try textOf(a, case[0], .minified)).?);
}

test "a text that is not UTF-8 makes no document, and memory running out is said as itself" {
    const document: List = .{ .package = "app", .dependencies = &.{.{ .name = "a", .list = "tools", .lazy = false, .prebuilt = false, .path = "caf\xe9" }} };
    try std.testing.expectEqual(null, try textOf(std.testing.allocator, document, .minified));
    var none: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, textOf(none.allocator(), List{ .package = "app", .dependencies = &.{} }, .minified));
}
