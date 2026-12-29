//! `bay sbom [--dev]`: what a package's builds contain as a software bill of materials, CycloneDX
//! 1.6 in JSON (https://cyclonedx.org/docs/1.6/json/), for the tools that read one. It lists what
//! `bay licenses` lists, and says what bay knows and no more: no time and no serial number, both
//! optional there, so one graph gives the same bytes on every run and on every machine.
const std = @import("std");
const document = @import("document.zig");
const git = @import("git.zig");
const graph = @import("graph.zig");
const licenses = @import("licenses.zig");
const network = @import("network.zig");
const prefix = @import("prefix.zig");
const resolve = @import("resolve.zig");
const spdx = @import("spdx.zig");
const tool_graph = @import("tool_graph.zig");
const upstream = @import("upstream.zig");

/// The document, by CycloneDX's own names. What is null is left out.
const Bom = struct {
    bomFormat: []const u8 = "CycloneDX",
    specVersion: []const u8 = "1.6",
    version: u32 = 1,
    metadata: struct { component: Component },
    components: []const Component,
    dependencies: []const Dependency,

    const Component = struct {
        type: Type,
        @"bom-ref": []const u8,
        name: []const u8,
        version: ?[]const u8 = null,
        scope: ?Scope = null,
        hashes: ?[]const Hash = null,
        licenses: ?[]const License = null,
        purl: ?[]const u8 = null,
        externalReferences: ?[]const Reference = null,
        properties: ?[]const Property = null,
    };

    /// `application` where no closer word is known, as the format has it.
    const Type = enum { application, library };
    /// `excluded`: used to develop the package, and in no build of it.
    const Scope = enum { required, excluded };
    const Hash = struct { alg: []const u8, content: []const u8 };
    const License = struct { expression: []const u8 };
    const Reference = struct { type: enum { vcs, distribution }, url: []const u8 };
    const Property = struct { name: []const u8, value: []const u8 };
    const Dependency = struct { ref: []const u8, dependsOn: []const []const u8 };
};

/// The document's name for the package itself: the directory every other's path is from.
const itself = ".";

/// The property a package's hash is, as Zig writes it: no algorithm the format names.
const hash_property = "bay:zig:hash";

/// Writes the document of what the package's builds contain; `dev` adds what only its development
/// uses, `tools` and their packages among it (none without `dev`).
pub fn write(r: resolve.Resolution, tools: []const tool_graph.Tool, dev: bool) !void {
    const a = r.input.a;
    const packages = try licenses.read(r, tools, dev);
    return document.write(r.input.io, a, try bomOf(a, r.input.root, .{ .name = r.input.parsed.name, .version = r.input.parsed.version }, packages, (try graph.treeDocument(r, tools)).graphs));
}

const Root = struct { name: []const u8, version: []const u8 };

/// The document of `packages`, the package `root` in `directory` being built of them as `graphs`
/// say, its own first.
fn bomOf(a: std.mem.Allocator, directory: []const u8, root: Root, packages: []const document.Licenses.Package, graphs: []const document.Tree.Graph) !Bom {
    // What each is called here, by what a graph calls it.
    var refs: std.array_hash_map.String([]const u8) = .empty;
    for (packages) |package| {
        const id = package.hash orelse package.path orelse continue;
        try refs.put(a, id, package.hash orelse try relative(a, directory, id));
    }
    // A package it is developed with may take it in turn: the document's subject, and none of its parts.
    try refs.put(a, directory, itself);
    const shipped = try reached(a, graphs[0]); // safe: a package's own graph is always there, and first
    var components: std.ArrayList(Bom.Component) = .empty;
    for (packages) |package| {
        const id = package.hash orelse package.path orelse continue;
        const ref = refs.get(id).?; // safe: each with an id was put there
        if (std.mem.eql(u8, ref, itself)) continue;
        try components.append(a, try componentOf(a, package, ref, if (shipped.contains(id)) .required else .excluded));
    }
    // Two graphs may each take a package with others below it, and a document has one entry for
    // it: all it is built with in either.
    var needs: std.array_hash_map.String(std.array_hash_map.String(void)) = .empty;
    try needs.put(a, itself, .empty);
    for (refs.values()) |ref| try needs.put(a, ref, .empty);
    for (graphs) |one| {
        for ([_][]const []const u8{ one.needs, one.develops }) |ids| try add(a, &needs, &refs, itself, ids);
        for (one.packages) |package| try add(a, &needs, &refs, refs.get(package.id) orelse continue, package.needs);
    }
    const dependencies = try a.alloc(Bom.Dependency, needs.count());
    for (dependencies, needs.keys(), needs.values()) |*dependency, ref, *on| {
        std.mem.sortUnstable([]const u8, on.keys(), {}, lessThan);
        dependency.* = .{ .ref = ref, .dependsOn = on.keys() };
    }
    return .{
        .metadata = .{ .component = .{ .type = .application, .@"bom-ref" = itself, .name = root.name, .version = root.version } },
        .components = components.items,
        .dependencies = dependencies,
    };
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// Puts what `ids` are called among what `from` is built with; one that is not listed is left out.
fn add(a: std.mem.Allocator, needs: *std.array_hash_map.String(std.array_hash_map.String(void)), refs: *const std.array_hash_map.String([]const u8), from: []const u8, ids: []const []const u8) !void {
    const on = needs.getPtr(from).?; // safe: every name in `refs`, and the package's own, was put there
    for (ids) |id| try on.put(a, refs.get(id) orelse continue, {});
}

/// What the package's own builds contain, from what it ships with down.
fn reached(a: std.mem.Allocator, own: document.Tree.Graph) !std.array_hash_map.String(void) {
    var below: std.array_hash_map.String([]const []const u8) = .empty;
    for (own.packages) |package| try below.put(a, package.id, package.needs);
    var found: std.array_hash_map.String(void) = .empty;
    var pending: std.ArrayList([]const u8) = .empty;
    try pending.appendSlice(a, own.needs);
    while (pending.pop()) |id| {
        if ((try found.getOrPut(a, id)).found_existing) continue;
        try pending.appendSlice(a, below.get(id) orelse &.{});
    }
    return found;
}

fn componentOf(a: std.mem.Allocator, package: document.Licenses.Package, ref: []const u8, scope: Bom.Scope) !Bom.Component {
    // What a file states that is no expression is left out, as is what bay could not read: the
    // format takes an expression alone, and a guess would be read as one.
    const license = if (package.license) |text| if (spdx.isExpression(text)) text else null else null;
    const reference = if (package.url) |url| try referenceOf(a, url) else null;
    return .{
        .type = .library,
        .@"bom-ref" = ref,
        .name = package.name,
        .version = package.version orelse package.tag,
        .scope = scope,
        .hashes = if (package.sha256) |digest| try a.dupe(Bom.Hash, &.{.{ .alg = "SHA-256", .content = digest }}) else null,
        .licenses = if (license) |text| try a.dupe(Bom.License, &.{.{ .expression = text }}) else null,
        .purl = if (package.url) |url| try purlOf(a, url) else null,
        .externalReferences = if (reference) |known| try a.dupe(Bom.Reference, &.{known}) else null,
        .properties = if (package.hash) |hash| try a.dupe(Bom.Property, &.{.{ .name = hash_property, .value = hash }}) else null,
    };
}

/// Where a pin's URL says the package is had, without what tells bay how to fetch it and without
/// a user; null for one that is no URI reference as it stands, which is all the format takes.
fn referenceOf(a: std.mem.Allocator, url: []const u8) !?Bom.Reference {
    const text = prefix.bare(try network.shown(a, url));
    for (text) |byte| if (byte <= ' ' or byte >= 0x7f or std.mem.findScalar(u8, "<>\"{}|\\^`", byte) != null) return null;
    if (text.len == 0) return null;
    return .{ .type = if (std.mem.startsWith(u8, url, "git+")) .vcs else .distribution, .url = text };
}

/// The package URL of a pin from github.com, the one host of Zig packages the purl specification
/// has a type for: `pkg:github/<owner>/<repo>@<commit or tag>`, owner and repository in lower case.
fn purlOf(a: std.mem.Allocator, url: []const u8) !?[]const u8 {
    if (std.mem.startsWith(u8, url, "bay+")) return null;
    const known = try upstream.of(a, url);
    const slug = known.github orelse return null;
    const at = if (git.commitOf(url)) |commit| commit.id else known.tag orelse return null;
    // Anything else would have to be percent-encoded, and no name or release tag of a Zig package is.
    for ([_][]const u8{ slug, at }) |text| for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "-_./", byte) == null) return null;
    if (std.mem.findScalar(u8, at, '/') != null) return null;
    return try a.print("pkg:github/{s}@{s}", .{ try std.ascii.allocLowerString(a, slug), at });
}

/// `path` from `directory`, its steps parted by `/`: the same on each machine that has the tree.
fn relative(a: std.mem.Allocator, directory: []const u8, path: []const u8) ![]const u8 {
    const from = try std.Io.Dir.path.relativeAlloc(a, directory, null, directory, path);
    if (std.Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, from, std.Io.Dir.path.sep, '/');
    return from;
}

test "a document says each package once, how it is had, what it is built with and what only develops it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const commit = "5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    const sha256 = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08";
    const disk = if (std.Io.Dir.path.sep == '/') "/w" else "C:\\w";
    const root = try std.Io.Dir.path.join(a, &.{ disk, "app" });
    const beside = try std.Io.Dir.path.join(a, &.{ disk, "b" });
    const packages = [_]document.Licenses.Package{
        .{ .name = "a", .version = "0.1.0", .prebuilt = false, .license = "MIT", .url = "git+https://github.com/Owner/a?ref=v0.1.0#" ++ commit, .hash = "a-0.1.0-x" },
        // What `b` is built with, in turn: the document's subject.
        .{ .name = "app", .version = "1.0.0", .prebuilt = false, .license = "MIT", .path = root },
        .{ .name = "b", .version = "0.2.0", .prebuilt = false, .license = "see the file", .path = beside },
        .{ .name = "gate", .version = "1.0.0", .prebuilt = false, .url = "https://me:secret@example.org/gate.tar.gz", .hash = "gate-1.0.0-x" },
        .{ .name = "sdk", .prebuilt = true, .sha256 = sha256, .url = "bay+https://example.org/sdk.zip", .hash = "N-V-x" },
    };
    const graphs = [_]document.Tree.Graph{
        .{ .needs = &.{beside}, .develops = &.{"N-V-x"}, .packages = &.{
            .{ .id = beside, .name = "b", .needs = &.{ "a-0.1.0-x", "a-0.1.0-x", root } },
            .{ .id = root, .name = "app", .needs = &.{beside} },
            .{ .id = "a-0.1.0-x", .name = "a", .needs = &.{} },
            .{ .id = "N-V-x", .name = "sdk", .needs = &.{} },
        } },
        .{ .tool = "gate", .needs = &.{"gate-1.0.0-x"}, .packages = &.{
            .{ .id = "gate-1.0.0-x", .name = "gate", .needs = &.{"a-0.1.0-x"} },
            .{ .id = "a-0.1.0-x", .name = "a", .needs = &.{"N-V-x"} },
        } },
    };
    const text = (try document.textOf(a, try bomOf(a, root, .{ .name = "app", .version = "1.0.0" }, &packages, &graphs), .minified)).?;
    // Written by hand from the format's schema, bom-1.6.schema.json.
    const expected =
        \\{"bomFormat":"CycloneDX","specVersion":"1.6","version":1,
        \\"metadata":{"component":{"type":"application","bom-ref":".","name":"app","version":"1.0.0"}},
        \\"components":[
        \\{"type":"library","bom-ref":"a-0.1.0-x","name":"a","version":"0.1.0","scope":"required","licenses":[{"expression":"MIT"}],"purl":"pkg:github/owner/a@5d2a92141f0298d76dc5fd602526d55a62b4e11a","externalReferences":[{"type":"vcs","url":"https://github.com/Owner/a?ref=v0.1.0#5d2a92141f0298d76dc5fd602526d55a62b4e11a"}],"properties":[{"name":"bay:zig:hash","value":"a-0.1.0-x"}]},
        \\{"type":"library","bom-ref":"../b","name":"b","version":"0.2.0","scope":"required"},
        \\{"type":"library","bom-ref":"gate-1.0.0-x","name":"gate","version":"1.0.0","scope":"excluded","externalReferences":[{"type":"distribution","url":"https://example.org/gate.tar.gz"}],"properties":[{"name":"bay:zig:hash","value":"gate-1.0.0-x"}]},
        \\{"type":"library","bom-ref":"N-V-x","name":"sdk","scope":"excluded","hashes":[{"alg":"SHA-256","content":"
    ++ sha256 ++
        \\"}],"externalReferences":[{"type":"distribution","url":"https://example.org/sdk.zip"}],"properties":[{"name":"bay:zig:hash","value":"N-V-x"}]}],
        \\"dependencies":[
        \\{"ref":".","dependsOn":["../b","N-V-x","gate-1.0.0-x"]},
        \\{"ref":"a-0.1.0-x","dependsOn":["N-V-x"]},
        \\{"ref":"../b","dependsOn":[".","a-0.1.0-x"]},
        \\{"ref":"gate-1.0.0-x","dependsOn":["a-0.1.0-x"]},
        \\{"ref":"N-V-x","dependsOn":[]}]}
    ;
    try std.testing.expectEqualStrings(try std.mem.replaceOwned(u8, a, expected, "\n", ""), text);
}

test "a pin is named by a package URL or a reference only where the text can be one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("pkg:github/o/r@v1.0", (try purlOf(a, "https://github.com/O/R/archive/refs/tags/v1.0.tar.gz")).?);
    for ([_][]const u8{ "git+https://codeberg.org/o/r#5d2a92141f0298d76dc5fd602526d55a62b4e11a", "git+https://github.com/o/r", "https://github.com/o/r/archive/refs/tags/v1+2.tar.gz", "bay+https://github.com/o/r/releases/download/v1/x.zip" }) |url| try std.testing.expectEqual(null, try purlOf(a, url));
    for ([_][]const u8{ "https://example.org/a b.zip", "", "file:C:\\a.zip" }) |url| try std.testing.expectEqual(null, try referenceOf(a, url));
}
