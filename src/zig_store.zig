//! Zig's package store as bay writes and reads it. A package's tree is hashed as Zig 0.17
//! hashes it (lib/compiler/Maker/Fetch.zig, `computeHash`), and kept in Zig's global cache as
//! Zig's own build keeps it: `p/<hash>.tar.gz`, the tree under `<hash>/`.
//!
//! bay never stores a package through `zig fetch`. Run outside a project, Zig 0.17.1's fetch
//! hashes an archive's tree with its one top directory taken away, then keeps the tree with that
//! directory still in. The entry is named by a hash its content does not have, and every later
//! build that reads it refuses the pin ("hash mismatch: manifest declares … but the fetched
//! package has …"). bay hashes and places each entry itself. An entry bay reads is hashed
//! again, and one whose content is not its name is named where it is found.
const std = @import("std");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Ast = std.zig.Ast;
const aegis = @import("aegis");
const airlock = @import("airlock");
const hold = @import("hold");
const warp = @import("warp");
const intake = @import("intake.zig");
const Tree = @import("zon.zig").Tree;

/// A package as Zig names it: `name-version-<id, size and digest>`, or `N-V-…` for one
/// with no manifest, and the bytes of the files it holds.
pub const Named = struct { hash: []const u8, size: u64 };

/// What hashing a package's tree as Zig does can fail with.
pub const Error = error{
    OutOfMemory,
    /// The tree holds something other than a file, a directory or a link.
    IllegalFileType,
    /// Its `build.zig.zon` is not a manifest Zig reads: a name, a version or a fingerprint it
    /// refuses or misses, `paths` that are no list of strings, or no manifest at all.
    InvalidManifest,
};

/// The hash Zig names the package in `root` by. As Zig does, every file the manifest's
/// `paths` leave out is deleted from `root` first, then each directory left empty.
pub fn hashTree(io: Io, a: std.mem.Allocator, root: []const u8) !Named {
    var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    const identity = try identityOf(io, a, dir);
    var kept: std.ArrayList(File) = .empty;
    var left_out: std.ArrayList([]const u8) = .empty;
    {
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind == .directory) continue;
            const path = try normalized(a, entry.path);
            if (!includes(identity.paths, path)) {
                try left_out.append(a, try a.dupe(u8, entry.path));
                continue;
            }
            const kind: File.Kind = switch (entry.kind) {
                .file => .file,
                .sym_link => .link,
                else => return error.IllegalFileType,
            };
            try kept.append(a, .{ .fs_path = try a.dupe(u8, entry.path), .path = path, .kind = kind });
        }
    }
    try leaveOut(io, a, dir, left_out.items);
    // Unique: two entries of one tree never share a path.
    std.mem.sortUnstable(File, kept.items, {}, File.lessThan);
    var whole = Sha256.init(.{});
    var size: u64 = 0;
    for (kept.items) |*file| {
        try file.hash(io, dir);
        whole.update(&file.digest);
        size += file.size;
    }
    return .{ .hash = try name(a, whole.finalResult(), identity, size), .size = size };
}

/// Whether the package in `root` hashes to `hash`, as Zig checks a pin; `hashTree` says what
/// it hashes to.
pub fn holds(io: Io, a: std.mem.Allocator, root: []const u8, hash: []const u8) !bool {
    return std.mem.eql(u8, (try hashTree(io, a, root)).hash, hash);
}

/// Keeps the package in `root`, hashed to `hash` (`hashTree`), in Zig's global cache at
/// `global`, as Zig's build keeps one: `p/<hash>.tar.gz`, its files and links in gzip'd tar
/// under `<hash>/`, sorted by path. The archive is written whole beside its place and synced,
/// then moved there (airlock).
pub fn place(io: Io, a: std.mem.Allocator, global: []const u8, root: []const u8, hash: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var entries: std.ArrayList(File) = .empty;
    {
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            const kind: File.Kind = switch (entry.kind) {
                .directory => continue,
                .file => .file,
                .sym_link => .link,
                else => return error.IllegalFileType,
            };
            try entries.append(a, .{ .fs_path = try a.dupe(u8, entry.path), .path = try normalized(a, entry.path), .kind = kind });
        }
    }
    // Unique: two entries of one tree never share a path.
    std.mem.sortUnstable(File, entries.items, {}, File.lessThan);
    var cache = try Io.Dir.cwd().createDirPathOpen(io, try std.Io.Dir.path.join(a, &.{ global, "p" }), .{});
    defer cache.close(io);
    var pending = try airlock.create(io, cache, try a.print("{s}.tar.gz", .{hash}), .{});
    defer pending.discard(io);
    var write_buffer: [4096]u8 = undefined;
    const out = pending.writer(io, &write_buffer);
    var deflate = warp.Deflate.init(a, .{ .level = 9, .container = .gzip }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidOptions => aegis.assert.never("gzip at level 9, in the default window"),
    };
    defer deflate.deinit();
    var deflate_buffer: [16 * 1024]u8 = undefined;
    var compress = warp.Deflate.Writer.init(&deflate, out, &deflate_buffer) catch aegis.assert.never("16 KiB is past the writer's least");
    var staged: [4096]u8 = undefined;
    // GNU's, which keeps a name of any length as its bytes are.
    var archive: hold.tar.Writer = .init(&compress.interface, &staged, .{ .format = .gnu });
    var read_buffer: [4096]u8 = undefined;
    var link_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    for (entries.items) |entry| {
        const kept = try std.mem.concat(a, u8, &.{ hash, "/", entry.path });
        switch (entry.kind) {
            .link => {
                const target = link_buffer[0..try intake.readLink(dir, io, entry.fs_path, &link_buffer)];
                try archive.add(.{ .entry = .{ .kind = .symlink, .name = kept, .link = target } }, "");
            },
            .file => {
                var file = try dir.openFile(io, entry.fs_path, .{});
                defer file.close(io);
                var reader = intake.reader(file, io, &read_buffer);
                const size = try reader.getSize();
                try archive.begin(.{ .entry = .{ .name = kept, .size = size } });
                reader.interface.streamExact64(archive.contents(), size) catch |err| switch (err) {
                    error.ReadFailed => return reader.err.?,
                    else => |e| return e,
                };
                try archive.end();
            },
        }
    }
    // No end-of-archive blocks, as Zig writes none.
    try compress.finish();
    try out.flush();
    _ = try pending.commit(io, .{});
}

/// The one directory the directory at `path` holds, when it holds nothing else: an archive's
/// top directory, which Zig takes away from the tree it hashes.
pub fn onlyDirectory(io: Io, a: std.mem.Allocator, path: []const u8) !?[]const u8 {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    const first = try it.next(io) orelse return null;
    if (first.kind != .directory or try it.next(io) != null) return null;
    return try a.dupe(u8, first.name);
}

/// What names a package beside its digest, read from its manifest as Zig reads it.
const Identity = struct {
    name: []const u8,
    version: []const u8,
    id: u32,
    paths: []const []const u8,

    /// A package without a manifest: Zig names it `N-V-…`, id 0xffff, and holds every file.
    const nameless: Identity = .{ .name = "N", .version = "V", .id = 0xffff, .paths = &.{} };
};

/// The longest manifest Zig reads, and the longest name and version in one (`Manifest.zig`).
const manifest_limit: aegis.units.Bytes(u64) = .fromRaw(10 << 20);
const name_limit = 32;
const version_limit = 32;

fn identityOf(io: Io, a: std.mem.Allocator, dir: Io.Dir) !Identity {
    const read = intake.readFile(io, dir, "build.zig.zon", a, manifest_limit) catch |err| switch (err) {
        error.FileNotFound => return .nameless,
        else => |e| return e,
    };
    return identityIn(a, try a.dupeSentinel(u8, read.readForParse(), 0));
}

/// The identity a manifest's text gives its package, by the rules of Zig's own reader
/// (lib/compiler/Maker/Package/Manifest.zig): the fields that name a package are held to
/// them, and a field Zig ignores is ignored. `manifest.parse` reads what bay needs of a
/// manifest and holds it to bay's rules, so it is no judge of what Zig hashes. The
/// dependencies, which no hash depends on, are left to the build that fetches them. Text that
/// nests past what bay reads is refused before the parse, which recurses.
fn identityIn(a: std.mem.Allocator, source: [:0]const u8) Error!Identity {
    if (Tree.tooDeep(source) != null) return error.InvalidManifest;
    const ast = try Ast.parse(a, source, .{ .mode = .zon });
    if (ast.errors.len != 0) return error.InvalidManifest;
    var buffer: [2]Ast.Node.Index = undefined;
    const fields = ast.fullStructInit(&buffer, ast.nodeData(.root).node) orelse return error.InvalidManifest;
    var package_name: ?[]const u8 = null;
    var version: ?[]const u8 = null;
    var fingerprint: ?u64 = null;
    // A fetched package that says nothing of its paths holds every file.
    var paths: std.ArrayList([]const u8) = .empty;
    for (fields.ast.fields) |field| {
        const written = ast.tokenSlice(ast.firstToken(field) - 2);
        const key = if (written[0] == '@') try literal(a, written[1..]) else written;
        if (std.mem.eql(u8, key, "name")) {
            package_name = ast.tokenSlice(ast.nodeMainToken(field));
            // A bare identifier: `.@"name"` is none.
            if (ast.nodeTag(field) != .enum_literal or package_name.?[0] == '@') return error.InvalidManifest; // safe: set above
        } else if (std.mem.eql(u8, key, "version")) {
            version = try semantic(a, try string(a, &ast, field));
        } else if (std.mem.eql(u8, key, "minimum_zig_version")) {
            _ = try semantic(a, try string(a, &ast, field));
        } else if (std.mem.eql(u8, key, "fingerprint")) {
            if (ast.nodeTag(field) != .number_literal) return error.InvalidManifest;
            fingerprint = switch (std.zig.parseNumberLiteral(ast.tokenSlice(ast.nodeMainToken(field)))) {
                .int => |int| int,
                .big_int, .float, .failure => return error.InvalidManifest,
            };
        } else if (std.mem.eql(u8, key, "paths")) {
            var elements: [2]Ast.Node.Index = undefined;
            // `.{}` is no list to Zig, which refuses it.
            const list = ast.fullArrayInit(&elements, field) orelse return error.InvalidManifest;
            for (list.ast.elements) |element| try paths.append(a, try included(a, try string(a, &ast, element)));
        }
    }
    const identity: Identity = .{
        .name = package_name orelse return error.InvalidManifest,
        .version = version orelse return error.InvalidManifest,
        // The fingerprint's id is its low half, as Zig's `Fingerprint` packs it.
        .id = @truncate(fingerprint orelse return error.InvalidManifest),
        .paths = paths.items,
    };
    if (identity.name.len > name_limit) return error.InvalidManifest;
    // Its high half is the name's checksum, and two ids name no package.
    if (identity.id == 0 or identity.id == std.math.maxInt(u32)) return error.InvalidManifest;
    if (warp.Crc32.hash(identity.name) != fingerprint.? >> 32) return error.InvalidManifest; // safe: refused above when absent
    return identity;
}

/// The string literal at `node`; a multiline one is none to Zig.
fn string(a: std.mem.Allocator, ast: *const Ast, node: Ast.Node.Index) Error![]const u8 {
    if (ast.nodeTag(node) != .string_literal) return error.InvalidManifest;
    return literal(a, ast.tokenSlice(ast.nodeMainToken(node)));
}

fn literal(a: std.mem.Allocator, quoted: []const u8) Error![]const u8 {
    return std.zig.string_literal.parseAlloc(a, quoted) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidLiteral => return error.InvalidManifest,
    };
}

/// A version as Zig writes it into a hash: `{f}` of the semantic version it reads.
fn semantic(a: std.mem.Allocator, text: []const u8) Error![]const u8 {
    if (text.len > version_limit) return error.InvalidManifest;
    return a.print("{f}", .{std.SemanticVersion.parse(text) catch return error.InvalidManifest});
}

/// One of a manifest's `paths` as Zig compares it with a file's: resolved as this system
/// resolves a path, so `src/`, `./src` and `src/../src` are each `src`, then `normalized`.
fn included(a: std.mem.Allocator, path: []const u8) Error![]const u8 {
    return normalized(a, try std.Io.Dir.path.resolveAlloc(a, &.{path}));
}

/// Zig's `Package.Hash.init`: the name, the version, then the id, the size (at most a u32's)
/// and the first 25 bytes of the digest in URL-safe base64.
fn name(a: std.mem.Allocator, digest: [Sha256.digest_length]u8, identity: Identity, size: u64) ![]const u8 {
    var plus: [33]u8 = undefined;
    std.mem.writeInt(u32, plus[0..4], identity.id, .little);
    std.mem.writeInt(u32, plus[4..8], std.math.cast(u32, size) orelse std.math.maxInt(u32), .little);
    plus[8..].* = digest[0..25].*;
    var encoded: [44]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&encoded, &plus);
    return a.print("{s}-{s}-{s}", .{ identity.name, identity.version, &encoded });
}

/// Whether `paths`, a manifest's (`included`), holds the file at `path`: every file where empty or naming
/// the root, else one a path names or one under a directory a path names.
fn includes(paths: []const []const u8, path: []const u8) bool {
    if (paths.len == 0) return true;
    for (paths) |one| if (one.len == 0 or std.mem.eql(u8, one, ".")) return true;
    var at: ?[]const u8 = path;
    while (at) |here| : (at = std.Io.Dir.path.dirnamePosix(here)) {
        for (paths) |one| if (std.mem.eql(u8, one, here)) return true;
    }
    return false;
}

/// Deletes each file of `left_out`, then each directory that leaves empty, deepest first.
fn leaveOut(io: Io, a: std.mem.Allocator, dir: Io.Dir, left_out: []const []const u8) !void {
    var emptied: std.array_hash_map.String(void) = .empty;
    for (left_out) |path| {
        try dir.deleteFile(io, path);
        if (std.Io.Dir.path.dirname(path)) |parent| try emptied.put(a, parent, {});
    }
    // Deepest first, so a directory's children go before it is tried; a parent each deletion
    // adds is shorter, so it goes after them.
    const Deeper = struct {
        keys: []const []const u8,
        pub fn lessThan(c: @This(), x: usize, y: usize) bool {
            return c.keys[y].len < c.keys[x].len;
        }
    };
    emptied.sortUnstable(Deeper{ .keys = emptied.keys() });
    var i: usize = 0;
    while (i < emptied.count()) : (i += 1) {
        const path = emptied.keys()[i];
        dir.deleteDir(io, path) catch |err| switch (err) {
            error.DirNotEmpty, error.FileNotFound => continue,
            else => |e| return e,
        };
        if (std.Io.Dir.path.dirname(path)) |parent| try emptied.put(a, parent, {});
    }
}

/// A path as Zig hashes it: `/` between its parts on every system.
fn normalized(a: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    const copy = try a.dupe(u8, path);
    if (std.Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, copy, std.Io.Dir.path.sep, '/');
    return copy;
}

const File = struct {
    fs_path: []const u8,
    /// Its path as Zig hashes and sorts it (`normalized`).
    path: []const u8,
    kind: Kind,
    digest: [Sha256.digest_length]u8 = undefined,
    size: u64 = 0,

    const Kind = enum { file, link };

    fn lessThan(_: void, x: File, y: File) bool {
        return std.mem.lessThan(u8, x.path, y.path);
    }

    /// Zig's `hashFileFallible`: the path, then a file's two zero bytes (its executable bit,
    /// which Zig hashes as never set) and content, or a link's target with `/` between its
    /// parts.
    fn hash(file: *File, io: Io, dir: Io.Dir) !void {
        var hasher = Sha256.init(.{});
        hasher.update(file.path);
        var buffer: [8000]u8 = undefined;
        switch (file.kind) {
            .file => {
                hasher.update(&.{ 0, 0 });
                var handle = try dir.openFile(io, file.fs_path, .{});
                defer handle.close(io);
                while (true) {
                    const read = try intake.readPositional(handle, io, &.{&buffer}, file.size);
                    if (read == 0) break;
                    file.size += read;
                    hasher.update(buffer[0..read]);
                }
            },
            .link => {
                const target = buffer[0..try intake.readLink(dir, io, file.fs_path, &buffer)];
                if (std.Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, target, std.Io.Dir.path.sep, '/');
                hasher.update(target);
            },
        }
        hasher.final(&file.digest);
    }
};

/// A tree written into `dir`: each file's path and content.
fn writeTree(dir: Io.Dir, files: []const [2][]const u8) !void {
    for (files) |file| {
        if (std.Io.Dir.path.dirnamePosix(file[0])) |parent| try dir.createDirPath(std.testing.io, parent);
        try dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = file[1] });
    }
}

test "a tree hashes as Zig 0.17.1's fetch hashed it: with no manifest, N-V and every file, a link by its target" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(tmp.dir, &.{ .{ "a.txt", "one" }, .{ "sub/b.txt", "two" }, .{ "run.sh", "#!/bin/sh\necho hi\n" } });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    // `zig fetch` of this tree, by Zig 0.17.1.
    try std.testing.expectEqualStrings("N-V-__8AABgAAABFBdPw3VfHiIPxbZVMwq1G3FnKqRGjfAXd", (try hashTree(std.testing.io, a, root)).hash);
    tmp.dir.symLink(std.testing.io, "a.txt", "c", .{}) catch |err| switch (err) {
        // Windows makes a link only with SeCreateSymbolicLinkPrivilege.
        error.AccessDenied, error.PermissionDenied => return,
        else => |e| return e,
    };
    try std.testing.expectEqualStrings("N-V-__8AABgAAADNK8_nnV_0EBE0J28K58_fkhB0LsDVwfu0", (try hashTree(std.testing.io, a, root)).hash);
}

test "a package's manifest names its hash, and the files its paths leave out are deleted, not hashed, as Zig's fetch does" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(tmp.dir, &.{
        .{ "build.zig.zon", ".{\n    .name = .demo,\n    .version = \"1.2.3\",\n    .fingerprint = 0xd642dfa055dcd3e9,\n    .paths = .{ \"build.zig.zon\", \"src\" },\n}\n" },
        .{ "src/x.zig", "pub const x = 1;\n" },
        .{ "notes.md", "notes\n" },
        .{ "docs/d.md", "gone\n" },
    });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    // `zig fetch` of this tree, by Zig 0.17.1.
    try std.testing.expectEqualStrings("demo-1.2.3-6dPcVZIAAAAn1XWDByj0qkGorEIeHzYQ9cJJIiSxt4XX", (try hashTree(std.testing.io, a, root)).hash);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "notes.md", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "docs", .{}));
    try tmp.dir.access(std.testing.io, "src/x.zig", .{});
}

test "a placed entry holds the tree under its hash, which hashes to its name again" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(tmp.dir, &.{ .{ "tree/a.txt", "one" }, .{ "tree/sub/b.txt", "two" }, .{ "tree/run.sh", "#!/bin/sh\necho hi\n" } });
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const tree = try std.Io.Dir.path.join(a, &.{ base, "tree" });
    const named = try hashTree(std.testing.io, a, tree);
    const global = try std.Io.Dir.path.join(a, &.{ base, "cache" });
    try place(std.testing.io, a, global, tree, named.hash);
    // Read back as bay and Zig read an entry: gunzip, untar, its one top directory the tree.
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, try std.Io.Dir.path.join(a, &.{ "cache", "p", try a.print("{s}.tar.gz", .{named.hash}) }), a, .limited(1 << 20));
    var in: Io.Reader = .fixed(bytes);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var gunzip: std.compress.flate.Decompress = .init(&in, .gzip, &window);
    var out = try tmp.dir.createDirPathOpen(std.testing.io, "back", .{});
    defer out.close(std.testing.io);
    try std.tar.extract(std.testing.io, out, &gunzip.reader, .{});
    const back = try std.Io.Dir.path.join(a, &.{ base, "back" });
    try std.testing.expectEqualStrings(named.hash, (try onlyDirectory(std.testing.io, a, back)).?);
    try std.testing.expect(try holds(std.testing.io, a, try std.Io.Dir.path.join(a, &.{ back, named.hash }), named.hash));
}

test "a manifest names its package and its paths by Zig's rules, and one Zig refuses names none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start = ".{ .name = .demo, .fingerprint = 0xd642dfa055dcd3e9, .version = \"1.2.3\"";
    const read = try identityIn(a, start ++ ", .paths = .{ \"src/\", \"./b//c\", \"d/../e\" } }");
    try std.testing.expectEqualStrings("demo", read.name);
    try std.testing.expectEqualStrings("1.2.3", read.version);
    try std.testing.expectEqual(0x55dcd3e9, read.id);
    for ([_][]const u8{ "src", "b/c", "e" }, read.paths) |expected, path| try std.testing.expectEqualStrings(expected, path);
    // A dependency that says nothing of its paths holds every file (Zig's `allow_missing_paths_field`).
    try std.testing.expect(includes((try identityIn(a, start ++ " }")).paths, "any/file"));
    for ([_][:0]const u8{
        "",
        "\"demo\"",
        start ++ ", .paths = .{} }",
        start ++ ", .paths = \"src\" }",
        start ++ ", .paths = .{.src} }",
        start ++ ", .minimum_zig_version = \"new\" }",
        ".{ .name = .demo, .version = \"1.2.3\" }",
        ".{ .name = .demo, .fingerprint = 0xd642dfa055dcd3e9 }",
        ".{ .fingerprint = 0xd642dfa055dcd3e9, .version = \"1.2.3\" }",
        ".{ .name = \"demo\", .fingerprint = 0xd642dfa055dcd3e9, .version = \"1.2.3\" }",
        ".{ .name = .@\"demo\", .fingerprint = 0xd642dfa055dcd3e9, .version = \"1.2.3\" }",
        ".{ .name = .other, .fingerprint = 0xd642dfa055dcd3e9, .version = \"1.2.3\" }",
        ".{ .name = .demo, .fingerprint = 0xd642dfa000000000, .version = \"1.2.3\" }",
        ".{ .name = .demo, .fingerprint = 0xd642dfa055dcd3e9, .version = \"1.2\" }",
        ".{ .name = .demo, .fingerprint = 0xd642dfa055dcd3e9, .version = \"1.2.3-a-prerelease-of-thirty-odd-bytes\" }",
        ".{ .name = .a_name_that_runs_past_thirty_two_bytes, .fingerprint = 0xd642dfa055dcd3e9, .version = \"1.2.3\" }",
    }) |refused| try std.testing.expectError(error.InvalidManifest, identityIn(a, refused));
}

test "a package's manifest is read to 128 braces deep, its own among them, and refused past that" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]usize{ 127, 128 }) |deep| {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(a, ".{ .name = .demo, .fingerprint = 0xd642dfa055dcd3e9, .version = \"1.2.3\", .x = ");
        for (0..deep) |_| try text.appendSlice(a, ".{");
        for (0..deep) |_| try text.append(a, '}');
        try text.appendSlice(a, " }");
        const read = identityIn(a, try a.dupeSentinel(u8, text.items, 0));
        if (deep == 127) try std.testing.expectEqualStrings("demo", (try read).name) else try std.testing.expectError(error.InvalidManifest, read);
    }
}
