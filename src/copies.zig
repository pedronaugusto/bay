//! The machine's one unpacked copy of each package, `packages/<hash>` in bay's data directory,
//! from which bay fills each tree's `zig-pkg` by copy-on-write clones (`clonefile` on APFS,
//! `FICLONE` on btrfs and xfs): the trees share the blocks of what none of them has changed. What is
//! in a tree are files of its own, neither links nor second names, so an edit there reaches no
//! other tree and no copy of the machine's.
//!
//! Zig never hashes again what it finds in `zig-pkg`. So a copy is unpacked from the archive Zig
//! keeps and never taken from a tree, whose files anyone may have edited, and every clone of it is
//! hashed as Zig hashes a package before it is given its name: a copy changed since, half gone or
//! going at that moment makes no package, and is unpacked again. Each has a lock beside it,
//! `<hash>.lock`, held while it is made, cloned from or removed, whose time is when it was last
//! used: one that filled no tree for `kept_unused` goes when another is added.
//!
//! On a file system that makes no clones there is no copy either: a second whole one would save
//! nothing. There, and wherever this fails, Zig unpacks into `zig-pkg` as it does without bay.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const airlock = @import("airlock");
const warp = @import("warp");
const archive = @import("archive.zig");
const dirs = @import("dirs.zig");
const intake = @import("intake.zig");
const say = @import("say.zig");
const tree = @import("tree.zig");
const zig_store = @import("zig_store.zig");
const Io = std.Io;

/// Whether bay fills a tree from a copy of the machine's on this system, where its file system
/// makes clones.
pub const supported = switch (builtin.target.os.tag) {
    .macos, .linux => true,
    else => false,
};

/// Where the copies are, in bay's data directory.
pub const directory_name = "packages";

/// How long a copy that fills no tree is kept. Each release a package is moved past leaves one
/// that nothing asks for again, and one taken away too soon costs one unpacking.
pub const kept_unused: Io.Duration = aegis.units.Duration(.day, u16).fromRaw(14).toIoDuration();

/// Where a package is put together in a tree's `zig-pkg`, beside the name it is then given.
const staging_name = ".tmp-bay";

/// A file of no package, cloned to learn whether the two places share a file system that clones.
const probe_name = "probe";

/// A clone or `error.CloneUnsupported`, never a second copy of the bytes. Nothing is synced: what is
/// lost with the machine is made again.
const as_clone: airlock.CopyOptions = .{ .clone = .always, .commit = .{ .level = .none } };

pub const Copies = struct {
    io: Io,
    a: std.mem.Allocator,
    /// Zig's global cache, whose `p` holds the archives the copies are unpacked from.
    global: []const u8,
    /// The directory of the copies, absolute.
    directory: []const u8,

    /// Gives `packages`, a tree's `zig-pkg`, each package of `hashes` it lacks and Zig keeps
    /// archived, whole under its name or not there. What is there is left as it is. The caller
    /// holds the tree's store lock. `error.CloneUnsupported` where no file of the copies has a
    /// clone there, and then no copy was made.
    pub fn fill(copies: Copies, packages: []const u8, hashes: []const []const u8) !void {
        try Io.Dir.cwd().createDirPath(copies.io, packages);
        const staging = try std.Io.Dir.path.join(copies.a, &.{ packages, staging_name });
        const outcome = copies.fillEach(packages, staging, hashes);
        // What a cancel leaves goes at the next fill, as what a kill leaves does.
        if (outcome) |_| {} else |err| if (err == error.Canceled) return err;
        // So does what cannot be removed now, which changes nothing of what was filled.
        Io.Dir.cwd().deleteTree(copies.io, staging) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => try say.note(copies.io, "bay could not remove {s} ({t}): it tries again when it next fills that folder", .{ staging, err }),
        };
        return outcome;
    }

    fn fillEach(copies: Copies, packages: []const u8, staging: []const u8, hashes: []const []const u8) !void {
        try copies.probe(staging);
        var added = false;
        for (hashes) |hash| {
            const destination = try std.Io.Dir.path.join(copies.a, &.{ packages, hash });
            // Another bay, or a Zig, may have put it there since it was found lacking.
            if (try present(copies.io, destination)) continue;
            if (try copies.fillOne(staging, destination, hash)) added = true;
        }
        if (added) try copies.removeUnused();
    }

    /// Clones a file of the copies' directory into `staging`, made anew, or says it has no clone.
    fn probe(copies: Copies, staging: []const u8) !void {
        const io = copies.io;
        // What a fill that stopped left.
        try Io.Dir.cwd().deleteTree(io, staging);
        var from = try Io.Dir.cwd().createDirPathOpen(io, copies.directory, .{});
        defer from.close(io);
        var to = try Io.Dir.cwd().createDirPathOpen(io, staging, .{});
        defer to.close(io);
        // Another bay may write it at this moment: put there whole, by a rename. On macOS a plain create
        // through a directory's handle finds no file where another makes the same name.
        _ = try airlock.writeFile(io, from, probe_name, "bay\n", .{ .commit = .{ .level = .none } });
        _ = try airlock.copyFile(io, from, probe_name, to, probe_name, as_clone);
    }

    /// Puts the package `hash` at `destination` by way of `staging`, or leaves it to Zig where it
    /// keeps no archive of it bay can unpack. Whether the machine's copy was added for it.
    fn fillOne(copies: Copies, staging: []const u8, destination: []const u8, hash: []const u8) !bool {
        const io = copies.io;
        // One bay at a time makes, clones or removes this copy: another waits, then finds it.
        const held = try copies.lock(hash, .wait);
        defer held.close(io);
        const made = !try copies.cloned(staging, hash);
        if (made) {
            if (!try copies.make(hash)) return false;
            if (!try copies.cloned(staging, hash)) return error.CopyChanged;
        }
        // No hash says which files are programs.
        try tree.markExecutables(io, copies.a, staging);
        dirs.settleNew(io, staging, destination) catch |err| switch (err) {
            // A Zig at work in the tree put it there meanwhile: what is there stays.
            error.PathAlreadyExists => {},
            else => |e| return e,
        };
        try held.setTimestampsNow(io);
        return made;
    }

    /// Clones the copy of `hash` into `staging`, made anew, and hashes the clone: false where there
    /// is no copy, or what it gave is not the package its name says.
    fn cloned(copies: Copies, staging: []const u8, hash: []const u8) !bool {
        try Io.Dir.cwd().deleteTree(copies.io, staging);
        copies.cloneTree(try copies.pathOf(hash), staging) catch |err| if (damaged(err)) return false else return err;
        return zig_store.holds(copies.io, copies.a, staging, hash) catch |err| if (damaged(err)) return false else return err;
    }

    /// Every directory, file and link in `from` made in `to`, the files as clones.
    fn cloneTree(copies: Copies, from: []const u8, to: []const u8) !void {
        const io = copies.io;
        var source = try Io.Dir.cwd().openDir(io, from, .{ .iterate = true, .follow_symlinks = false });
        defer source.close(io);
        var target = try Io.Dir.cwd().createDirPathOpen(io, to, .{});
        defer target.close(io);
        var walker = try source.walk(copies.a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| switch (entry.kind) {
            .directory => try target.createDirPath(io, entry.path),
            .file => _ = try airlock.copyFile(io, source, entry.path, target, entry.path, as_clone),
            .sym_link => {
                var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const length = try intake.readLink(source, io, entry.path, &buffer);
                // A system with clones makes one kind of link, whatever it leads to.
                try target.symLink(io, buffer[0..length], entry.path, .{});
            },
            else => return error.IllegalFileType,
        };
    }

    /// Makes the copy of `hash` from Zig's archive, in place of what has its name; false where Zig
    /// keeps none, or one that is not that package, said, which Zig then judges. The caller holds
    /// its lock.
    fn make(copies: Copies, hash: []const u8) !bool {
        var at = try copies.pathOf(hash);
        try copies.discard(hash, &at);
        switch (try unpack(copies.io, copies.a, copies.global, hash, try copies.pathOf(hash))) {
            .none => return false,
            .placed => return true,
            .refused => |why| {
                try say.note(copies.io, "{s}", .{why});
                return false;
            },
        }
    }

    /// Removes the copy of `hash`, and what an unpacking of it that stopped left: under another
    /// name first, so what has a package's name is never a part of it. The caller holds its lock.
    /// Where it fails, `at` is the path it failed on.
    fn discard(copies: Copies, hash: []const u8, at: *[]const u8) !void {
        const copy = try copies.pathOf(hash);
        const going = try copies.a.print("{s}" ++ partial_ending, .{copy});
        at.* = going;
        try Io.Dir.cwd().deleteTree(copies.io, going);
        at.* = copy;
        dirs.settle(copies.io, copy, going) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        at.* = going;
        try Io.Dir.cwd().deleteTree(copies.io, going);
    }

    /// Removes each copy that filled no tree for `kept_unused`, and what an unpacking that stopped
    /// left as long ago. The caller holds no copy's lock. What cannot be removed is said, in one
    /// note, and tried again when the next copy is added: it stops neither the others' removal nor
    /// a fill.
    fn removeUnused(copies: Copies) !void {
        var stuck: std.ArrayList([]const u8) = .empty;
        const hashes: []const []const u8 = copies.kept() catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => none: {
                try stuck.append(copies.a, try copies.a.print("{s} ({t})", .{ copies.directory, err }));
                break :none &.{};
            },
        };
        for (hashes) |hash| {
            var at = try copies.pathOf(hash);
            copies.removeIfUnused(hash, &at) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                else => try stuck.append(copies.a, try copies.a.print("{s} ({t})", .{ at, err })),
            };
        }
        if (stuck.items.len != 0) try say.note(copies.io, "bay could not remove packages' copies that fill no project any more: {s}", .{try std.mem.join(copies.a, ", ", stuck.items)});
    }

    /// The hash of each copy there is, whole or not.
    fn kept(copies: Copies) ![]const []const u8 {
        const io = copies.io;
        var dir = try Io.Dir.cwd().openDir(io, copies.directory, .{ .iterate = true });
        defer dir.close(io);
        var hashes: std.array_hash_map.String(void) = .empty;
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const name = try copies.a.dupe(u8, entry.name);
            try hashes.put(copies.a, std.mem.cutSuffix(u8, name, partial_ending) orelse name, {});
        }
        return hashes.keys();
    }

    /// Removes the copy of `hash` if it filled no tree for `kept_unused`; one whose lock another bay
    /// holds is in use. `at` is as `discard` sets it.
    fn removeIfUnused(copies: Copies, hash: []const u8, at: *[]const u8) !void {
        const io = copies.io;
        const held = copies.lock(hash, .now) catch |err| switch (err) {
            error.WouldBlock => return,
            else => |e| return e,
        };
        defer held.close(io);
        const last_used = (try held.stat(io)).mtime;
        if (last_used.addDuration(kept_unused).compare(.lt, Io.Clock.real.now(io))) try copies.discard(hash, at);
    }

    /// The lock of the copy of `hash`, held. It stays when the copy goes: removed, one bay could hold
    /// it while another holds a new one of its name.
    fn lock(copies: Copies, hash: []const u8, when: enum { now, wait }) !Io.File {
        const path = try copies.a.print("{s}.lock", .{try copies.pathOf(hash)});
        return Io.Dir.cwd().createFile(copies.io, path, .{ .lock = .exclusive, .lock_nonblocking = when == .now, .truncate = false });
    }

    fn pathOf(copies: Copies, hash: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(copies.a, &.{ copies.directory, hash });
    }
};

/// Whether `err`, from cloning a copy or hashing the clone, says the copy is not there whole. What
/// the tree's own directory could fail with the probe met before.
fn damaged(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop, error.AccessDenied, error.IllegalFileType, error.InvalidManifest => true,
        else => false,
    };
}

/// Whether anything is at `path`.
pub fn present(io: Io, path: []const u8) !bool {
    Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

/// What follows a package's name while it is unpacked, or removed.
const partial_ending = ".partial";

/// What unpacking Zig's archive of a package came to.
pub const Unpacked = union(enum) {
    /// Zig keeps no archive of it.
    none,
    /// It is where it was to be, hashed to its name.
    placed,
    /// The archive does not hold it: why, in a sentence.
    refused: []const u8,
};

/// Unpacks the archive of `hash` in Zig's global cache at `global`, as Zig unpacks it, beside
/// `destination` and then renamed there, so no reader sees half a package.
pub fn unpack(io: Io, a: std.mem.Allocator, global: []const u8, hash: []const u8, destination: []const u8) !Unpacked {
    const path = try std.Io.Dir.path.join(a, &.{ global, "p", try a.print("{s}.tar.gz", .{hash}) });
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .none,
        else => |e| return e,
    };
    defer file.close(io);
    const partial = try a.print("{s}" ++ partial_ending, .{destination});
    try Io.Dir.cwd().deleteTree(io, partial);
    try Io.Dir.cwd().createDirPath(io, partial);
    var out = try Io.Dir.cwd().openDir(io, partial, .{});
    defer out.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var reader = intake.reader(file, io, &buffer);
    const options: warp.Inflate.Options = .{ .accept = .gzip };
    var decompress = warp.Inflate.Reader.init(&reader.interface, try a.alloc(u8, options.windowLen() + 4096), options) catch |err| switch (err) {
        error.InvalidOptions, error.BufferTooSmall => aegis.assert.never("gzip at the default window, in a buffer of its length and the reader's 4 KiB"),
    };
    archive.extractTar(io, a, out, &decompress.interface, null) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        error.ReadFailed => if (reader.err) |cause| return cause else return .{ .refused = try a.print("{s} did not unpack: {t}", .{ path, decompress.err() orelse err }) },
        else => return .{ .refused = try a.print("{s} did not unpack: {t}", .{ path, err }) },
    };
    // An archive holding one directory holds the package in it: `<hash>/`, as Zig keeps one.
    const root = if (try zig_store.onlyDirectory(io, a, partial)) |top| try std.Io.Dir.path.join(a, &.{ partial, top }) else partial;
    // Hashed again, as every build that reads it hashes it: an entry whose content is not
    // its name (`zig fetch` of an archive under one top directory keeps one so) is named
    // here, never left for each build to refuse.
    const held = zig_store.hashTree(io, a, root) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => return .{ .refused = try a.print("{s} holds no package Zig can hash ({t}): remove it, and bay fetches the pin again", .{ path, err }) },
    };
    if (!std.mem.eql(u8, held.hash, hash)) return .{ .refused = try a.print("{s} holds a package whose content hashes to {s}, not {s}, its name: every build that reads it refuses the pin. Remove it, and bay fetches the pin again", .{ path, held.hash, hash }) };
    try tree.markExecutables(io, a, root);
    try dirs.settle(io, root, destination);
    if (root.len != partial.len) try Io.Dir.cwd().deleteTree(io, partial);
    return .placed;
}

/// A package with no manifest whose first file says `text`, archived in the Zig cache under `top`,
/// a test's directory: its hash. It has a folder, a program and a link besides.
fn archivedPackage(a: std.mem.Allocator, top: []const u8, text: []const u8) ![]const u8 {
    const io = std.testing.io;
    const from = try std.Io.Dir.path.join(a, &.{ top, "made", text });
    var dir = try Io.Dir.cwd().createDirPathOpen(io, from, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "folder");
    try dir.writeFile(io, .{ .sub_path = "said", .data = text });
    try dir.writeFile(io, .{ .sub_path = "folder/run", .data = "#!/bin/sh\n" });
    try dir.symLink(io, "folder/run", "link", .{});
    const named = try zig_store.hashTree(io, a, from);
    try zig_store.place(io, a, try std.Io.Dir.path.join(a, &.{ top, "global" }), from, named.hash);
    return named.hash;
}

/// The copies in a test's directory `top`, made from the Zig cache there.
fn copiesIn(io: Io, a: std.mem.Allocator, top: []const u8) !Copies {
    return .{ .io = io, .a = a, .global = try std.Io.Dir.path.join(a, &.{ top, "global" }), .directory = try std.Io.Dir.path.join(a, &.{ top, "machine" }) };
}

/// Fills the tree `name` under `top`; a test where the disk makes no clones is skipped.
fn fillTree(a: std.mem.Allocator, top: []const u8, name: []const u8, hashes: []const []const u8) !void {
    const copies = try copiesIn(std.testing.io, a, top);
    copies.fill(try std.Io.Dir.path.join(a, &.{ top, name }), hashes) catch |err| switch (err) {
        error.CloneUnsupported => return error.SkipZigTest,
        else => |e| return e,
    };
}

/// The names in the directory at `path` but for locks and the probe.
fn heldIn(a: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    const io = std.testing.io;
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".lock") or std.mem.eql(u8, entry.name, probe_name)) continue;
        try names.append(a, try a.dupe(u8, entry.name));
    }
    return names.items;
}

test "a tree is filled with clones of one copy, and an edit in it reaches neither the copy nor another tree" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const hash = try archivedPackage(a, top, "one");
    try fillTree(a, top, "first", &.{hash});
    const first = try std.Io.Dir.path.join(a, &.{ top, "first", hash });
    const copy = try std.Io.Dir.path.join(a, &.{ top, "machine", hash });
    try std.testing.expect(try zig_store.holds(io, a, first, hash));
    // Nothing else is there, under any name.
    try std.testing.expectEqual(1, (try heldIn(a, try std.Io.Dir.path.join(a, &.{ top, "first" }))).len);
    try std.testing.expectEqual(1, (try heldIn(a, try std.Io.Dir.path.join(a, &.{ top, "machine" }))).len);
    const said = try a.print("first/{s}/said", .{hash});
    const stat = try tmp.dir.statFile(io, said, .{ .follow_symlinks = false });
    try std.testing.expectEqual(.file, stat.kind);
    try std.testing.expectEqual(1, stat.nlink);
    try std.testing.expect((try tmp.dir.statFile(io, try a.print("first/{s}/folder/run", .{hash}), .{})).permissions.toMode() & 0o100 != 0);
    try tmp.dir.writeFile(io, .{ .sub_path = said, .data = "edited" });
    try std.testing.expect(try zig_store.holds(io, a, copy, hash));
    try fillTree(a, top, "second", &.{hash});
    try std.testing.expect(try zig_store.holds(io, a, try std.Io.Dir.path.join(a, &.{ top, "second", hash }), hash));
    // Filled again, the edited tree stays as it is.
    try fillTree(a, top, "first", &.{hash});
    try std.testing.expectEqualStrings("edited", try tmp.dir.readFileAlloc(io, said, a, .limited(64)));
    // What Zig keeps no archive of is Zig's to bring.
    try fillTree(a, top, "first", &.{"N-V-nowhere"});
    try std.testing.expectEqual(1, (try heldIn(a, try std.Io.Dir.path.join(a, &.{ top, "first" }))).len);
}

test "a copy that is damaged or half made fills no tree, and is made again" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const hash = try archivedPackage(a, top, "one");
    try fillTree(a, top, "before", &.{hash});
    const copy = try a.print("machine/{s}", .{hash});
    const Harm = enum { edited, short, folder_gone, no_folder };
    for ([_]Harm{ .edited, .short, .folder_gone, .no_folder }) |harm| {
        switch (harm) {
            .edited => try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/said", .{copy}), .data = "two" }),
            .short => try tmp.dir.deleteFile(io, try a.print("{s}/said", .{copy})),
            .folder_gone => try tmp.dir.deleteTree(io, try a.print("{s}/folder", .{copy})),
            .no_folder => {
                try tmp.dir.deleteTree(io, copy);
                try tmp.dir.writeFile(io, .{ .sub_path = copy, .data = "" });
            },
        }
        // What a bay killed at its work left: an unpacking, and a clone in the tree.
        try tmp.dir.createDirPath(io, try a.print("{s}.partial/left", .{copy}));
        const name = @tagName(harm);
        try tmp.dir.createDirPath(io, try a.print("{s}/" ++ staging_name ++ "/left", .{name}));
        try fillTree(a, top, name, &.{hash});
        for ([_][]const u8{ name, "machine" }) |place| {
            const held = try heldIn(a, try std.Io.Dir.path.join(a, &.{ top, place }));
            try std.testing.expectEqual(1, held.len);
            try std.testing.expectEqualStrings(hash, held[0]);
            try std.testing.expect(try zig_store.holds(io, a, try std.Io.Dir.path.join(a, &.{ top, place, hash }), hash));
        }
    }
}

test "a copy that goes while a tree is filled from it leaves the tree the whole package" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const hash = try archivedPackage(a, top, "one");
    try fillTree(a, top, "before", &.{hash});
    // The copy goes as the first of its files is opened.
    const Going = struct {
        var copy: ?[]const u8 = null;

        fn openFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
            const file = try std.testing.io.vtable.dirOpenFile(userdata, dir, path, options);
            if (std.mem.eql(u8, path, probe_name)) return file;
            const going = copy orelse return file;
            copy = null;
            Io.Dir.cwd().deleteTree(std.testing.io, going) catch |err| return if (err == error.Canceled) error.Canceled else error.Unexpected;
            return file;
        }
    };
    Going.copy = try std.Io.Dir.path.join(a, &.{ top, "machine", hash });
    var calls = io.vtable.*;
    calls.dirOpenFile = Going.openFile;
    const copies = try copiesIn(.{ .userdata = io.userdata, .vtable = &calls }, a, top);
    try copies.fill(try std.Io.Dir.path.join(a, &.{ top, "tree" }), &.{hash});
    try std.testing.expectEqual(null, Going.copy);
    try std.testing.expect(try zig_store.holds(io, a, try std.Io.Dir.path.join(a, &.{ top, "tree", hash }), hash));
    try std.testing.expectEqual(1, (try heldIn(a, try std.Io.Dir.path.join(a, &.{ top, "tree" }))).len);
}

test "two fills of one package at once give each tree the whole of it, from one copy" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const hash = try archivedPackage(a, top, "one");
    const Filler = struct {
        top: []const u8,
        name: []const u8,
        hash: []const u8,
        outcome: anyerror!void = {},

        fn run(filler: *@This()) void {
            var own: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer own.deinit();
            filler.outcome = fillTree(own.allocator(), filler.top, filler.name, &.{filler.hash});
        }
    };
    var fillers: [2]Filler = .{ .{ .top = top, .name = "first", .hash = hash }, .{ .top = top, .name = "second", .hash = hash } };
    const thread = try std.Thread.spawn(.{}, Filler.run, .{&fillers[0]});
    fillers[1].run();
    thread.join();
    for (fillers) |filler| try filler.outcome;
    for ([_][]const u8{ "first", "second", "machine" }) |place| {
        try std.testing.expectEqual(1, (try heldIn(a, try std.Io.Dir.path.join(a, &.{ top, place }))).len);
        try std.testing.expect(try zig_store.holds(io, a, try std.Io.Dir.path.join(a, &.{ top, place, hash }), hash));
    }
}

test "a copy that filled no tree for two weeks goes when another is added, one in use or used since stays" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const old = try archivedPackage(a, top, "old");
    const busy = try archivedPackage(a, top, "busy");
    const again = try archivedPackage(a, top, "again");
    const recent = try archivedPackage(a, top, "recent");
    const added = try archivedPackage(a, top, "added");
    try fillTree(a, top, "first", &.{ old, busy, again, recent });
    try std.testing.expectEqual(4, (try heldIn(a, try std.Io.Dir.path.join(a, &.{ top, "machine" }))).len);
    const long_ago = Io.Clock.real.now(io).subDuration(kept_unused).subDuration(.fromSeconds(60));
    for ([_][]const u8{ old, busy, again }) |hash| {
        const file = try tmp.dir.openFile(io, try a.print("machine/{s}.lock", .{hash}), .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = long_ago } });
    }
    // Another bay holds the lock of one.
    const copies = try copiesIn(io, a, top);
    const held = try copies.lock(busy, .wait);
    defer held.close(io);
    try tmp.dir.createDirPath(io, try a.print("machine/{s}.partial", .{old}));
    try fillTree(a, top, "second", &.{ again, added });
    const left = try heldIn(a, try std.Io.Dir.path.join(a, &.{ top, "machine" }));
    try std.testing.expectEqual(4, left.len);
    for (left) |name| try std.testing.expect(!std.mem.startsWith(u8, name, old));
    // The tree filled from the one that went has it still.
    try std.testing.expect(try zig_store.holds(io, a, try std.Io.Dir.path.join(a, &.{ top, "first", old }), old));
}

test "where files have no clones nothing is copied, for the machine or the tree" {
    if (!supported) return error.SkipZigTest;
    const seam = @import("airlock.testing");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const hash = try archivedPackage(a, top, "one");
    const disk = try seam.Seam.create(std.testing.allocator, std.testing.io, .{ .plan = &.{seam.always(.clone, .XDEV)} });
    defer disk.destroy();
    const copies = try copiesIn(disk.io(), a, top);
    const packages = try std.Io.Dir.path.join(a, &.{ top, "tree" });
    try std.testing.expectError(error.CloneUnsupported, copies.fill(packages, &.{hash}));
    try std.testing.expectEqual(1, disk.count(.clone));
    for ([_][]const u8{ packages, copies.directory }) |path| try std.testing.expectEqual(0, (try heldIn(a, path)).len);
}
