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
//! bay reads a package it selects from `.zig-cache/bay/packages`, a folder filled the same way.
//!
//! On a file system that makes no clones there is no copy either: a second whole one would save
//! nothing. There, and wherever this fails, Zig unpacks into `zig-pkg` as it does without bay, and
//! bay unpacks what it reads beside it.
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

/// What the name begins with under which a package is put together in a tree, beside the one it is
/// then given. The rest is random: two bays may fill one tree at once, the lock of one of them gone
/// with the `.zig-cache` it was in.
const staging_start = ".tmp-bay-";

/// How old a staging folder is when the bay that made it has ended: one package is put together in
/// seconds, in a folder made for it.
const staging_kept: Io.Duration = aegis.units.Duration(.day, u16).fromRaw(1).toIoDuration();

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

    /// Gives `packages`, a tree's folder of them, each package of `hashes` it lacks and Zig keeps
    /// archived, whole under its name or not there. What is there is left as it is. Those whose
    /// archive is not the package are returned, each with why, and are not there. The caller holds
    /// the tree's store lock. `error.CloneUnsupported` where no file of the copies has a clone
    /// there, and then no copy was made.
    pub fn fill(copies: Copies, packages: []const u8, hashes: []const []const u8) ![]const Refusal {
        try Io.Dir.cwd().createDirPath(copies.io, packages);
        const staging = try stagingIn(copies.io, copies.a, packages);
        const outcome = copies.fillEach(packages, staging, hashes);
        try removeOwn(copies.io, staging);
        return outcome;
    }

    fn fillEach(copies: Copies, packages: []const u8, staging: []const u8, hashes: []const []const u8) ![]const Refusal {
        try copies.probe(staging);
        var refused: std.ArrayList(Refusal) = .empty;
        var added = false;
        for (hashes) |hash| {
            const destination = try std.Io.Dir.path.join(copies.a, &.{ packages, hash });
            // Another bay, or a Zig, may have put it there since it was found lacking.
            if (try present(copies.io, destination)) continue;
            switch (try copies.fillOne(staging, destination, hash)) {
                .cloned, .not_kept => {},
                .added => added = true,
                .refused => |refusal| try refused.append(copies.a, refusal),
            }
        }
        if (added) try copies.removeUnused();
        return refused.items;
    }

    /// Clones a file of the copies' directory into `staging`, a new folder, or says it has no clone.
    fn probe(copies: Copies, staging: []const u8) !void {
        const io = copies.io;
        var from = try Io.Dir.cwd().createDirPathOpen(io, copies.directory, .{});
        defer from.close(io);
        var to = try Io.Dir.cwd().createDirPathOpen(io, staging, .{});
        defer to.close(io);
        _ = airlock.copyFile(io, from, probe_name, to, probe_name, as_clone) catch |err| switch (err) {
            error.FileNotFound => {
                // The first fill on this machine. Put there whole and never in place of one that is
                // there: on macOS a file replaced while another bay clones it is not found.
                _ = try airlock.writeFile(io, from, probe_name, "bay\n", .{ .commit = .{ .level = .none, .publish = .keep_existing } });
                _ = try airlock.copyFile(io, from, probe_name, to, probe_name, as_clone);
            },
            else => |e| return e,
        };
    }

    /// What became of one package of a fill: cloned from a copy that was there, cloned from one
    /// added for it, or left to Zig, which keeps no archive of it or one that is not it.
    const Filled = union(enum) { cloned, added, not_kept, refused: Refusal };

    /// Puts the package `hash` at `destination` by way of `staging`, where bay can.
    fn fillOne(copies: Copies, staging: []const u8, destination: []const u8, hash: []const u8) !Filled {
        const io = copies.io;
        // One bay at a time makes, clones or removes this copy: another waits, then finds it.
        const held = try copies.lock(hash, .wait);
        defer held.close(io);
        const there = try copies.cloned(staging, hash);
        if (!there) {
            switch (try copies.make(hash)) {
                .none => return .not_kept,
                .refused => |refusal| return .{ .refused = refusal },
                .placed => {},
            }
            if (!try copies.cloned(staging, hash)) return error.CopyChanged;
        }
        // No hash says which files are programs.
        try tree.markExecutables(io, copies.a, staging);
        dirs.settleNew(io, staging, destination) catch |err| switch (err) {
            // Another put it there meanwhile, a Zig at work in the tree: what is there stays.
            error.PathAlreadyExists => {},
            else => |e| return e,
        };
        try held.setTimestampsNow(io);
        return if (there) .cloned else .added;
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

    /// Makes the copy of `hash` from Zig's archive, in place of what has its name. The caller holds
    /// its lock.
    fn make(copies: Copies, hash: []const u8) !Unpacked {
        const copy = try copies.pathOf(hash);
        var at = copy;
        try copies.discard(hash, &at);
        return unpack(copies.io, copies.a, copies.global, hash, try copies.a.print("{s}" ++ partial_ending, .{copy}), copy);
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

/// A folder of its own in `folder`, a tree's, for a package to be put together in: its path.
pub fn stagingIn(io: Io, a: std.mem.Allocator, folder: []const u8) ![]const u8 {
    var drawn: [8]u8 = undefined;
    io.random(&drawn);
    return std.Io.Dir.path.join(a, &.{ folder, try a.print(staging_start ++ "{x}", .{&drawn}) });
}

/// Removes what a bay that was killed left in `folder`, a tree's: each staging folder `staging_kept`
/// old. Under a name of this bay's first, so that one whose maker lives after all is gone for it
/// whole, never in part. What cannot be removed is said, and stops nothing.
pub fn removeLeftovers(io: Io, a: std.mem.Allocator, folder: []const u8) !void {
    const names: []const []const u8 = leftIn(io, a, folder) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        error.FileNotFound => return,
        else => {
            try say.note(io, "bay could not look for what another left in {s}: {t}", .{ folder, err });
            return;
        },
    };
    for (names) |name| {
        const going = try stagingIn(io, a, folder);
        dirs.settle(io, try std.Io.Dir.path.join(a, &.{ folder, name }), going) catch |err| switch (err) {
            error.Canceled => |e| return e,
            // Another bay removes it.
            error.FileNotFound => continue,
            else => {
                try say.note(io, "bay could not remove {s} from {s} ({t}): it tries again at its next build there", .{ name, folder, err });
                continue;
            },
        };
        try removeOwn(io, going);
    }
}

/// The names of the staging folders in `folder` that are `staging_kept` old.
fn leftIn(io: Io, a: std.mem.Allocator, folder: []const u8) ![]const []const u8 {
    var dir = try Io.Dir.cwd().openDir(io, folder, .{ .iterate = true });
    defer dir.close(io);
    const now = Io.Clock.real.now(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, staging_start)) continue;
        const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            // It has its package's name by now.
            error.FileNotFound => continue,
            else => |e| return e,
        };
        if (stat.mtime.addDuration(staging_kept).compare(.lt, now)) try names.append(a, try a.dupe(u8, entry.name));
    }
    return names.items;
}

/// Removes the folder at `path`, where this bay put a package together, if it is still there. Where
/// it cannot, that is said: it changes nothing of what was put together.
fn removeOwn(io: Io, path: []const u8) !void {
    Io.Dir.cwd().deleteTree(io, path) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => try say.note(io, "bay could not remove {s} ({t}): it tries again later", .{ path, err }),
    };
}

/// What follows a package's name while a copy of it is unpacked, or removed.
const partial_ending = ".partial";

/// An archive of Zig's that is not the package it is kept as.
pub const Refusal = struct {
    /// What is wrong with it, in a sentence that names it.
    why: []const u8,
    fault: Fault,

    pub const Fault = enum {
        /// It is damaged, or holds another package: no build that reads it goes on.
        content,
        /// A link in it leads out of the package, which Zig unpacks and bay does not.
        link_out,
    };
};

/// What unpacking Zig's archive of a package came to.
pub const Unpacked = union(enum) {
    /// Zig keeps no archive of it.
    none,
    /// It is where it was to be, hashed to its name.
    placed,
    /// The archive does not hold it.
    refused: Refusal,
};

/// Unpacks the archive of `hash` in Zig's global cache at `global`, as Zig unpacks it, in `partial`
/// and then renamed to `destination`, so no reader sees half a package. Whatever it comes to,
/// `partial` is gone. An error is the machine's (a full disk, a folder one may not write to), never
/// the archive's.
pub fn unpack(io: Io, a: std.mem.Allocator, global: []const u8, hash: []const u8, partial: []const u8, destination: []const u8) !Unpacked {
    const path = try std.Io.Dir.path.join(a, &.{ global, "p", try a.print("{s}.tar.gz", .{hash}) });
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .none,
        else => |e| return e,
    };
    defer file.close(io);
    const outcome = unpackBy(io, a, path, file, hash, partial, destination);
    try removeOwn(io, partial);
    return outcome;
}

/// `unpack` of `file`, the archive at `path`; what it does not place it leaves in `partial`.
fn unpackBy(io: Io, a: std.mem.Allocator, path: []const u8, file: Io.File, hash: []const u8, partial: []const u8, destination: []const u8) !Unpacked {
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
    archive.extractTar(io, a, out, &decompress.interface, null) catch |err| {
        // What the disk said of reading the archive, whatever it came to above.
        if (reader.err) |cause| return cause;
        if (err != error.ReadFailed and !archivesOwn(err)) return err;
        return .{ .refused = .{
            .why = try a.print("{s} did not unpack: {t}", .{ path, decompress.err() orelse err }),
            .fault = if (err == error.UnsafeLink) .link_out else .content,
        } };
    };
    // An archive holding one directory holds the package in it: `<hash>/`, as Zig keeps one.
    const root = if (try zig_store.onlyDirectory(io, a, partial)) |top| try std.Io.Dir.path.join(a, &.{ partial, top }) else partial;
    // Hashed again, as every build that reads it hashes it: an entry whose content is not
    // its name (`zig fetch` of an archive under one top directory keeps one so) is named
    // here, never left for each build to refuse.
    const held = zig_store.hashTree(io, a, root) catch |err| switch (err) {
        error.IllegalFileType, error.InvalidManifest, error.StreamTooLong => return .{ .refused = .{
            .why = try a.print("{s} holds no package Zig can hash ({t}): remove it, and bay fetches the pin again", .{ path, err }),
            .fault = .content,
        } },
        else => |e| return e,
    };
    if (!std.mem.eql(u8, held.hash, hash)) return .{ .refused = .{
        .why = try a.print("{s} holds a package whose content hashes to {s}, not {s}, its name: every build that reads it refuses the pin. Remove it, and bay fetches the pin again", .{ path, held.hash, hash }),
        .fault = .content,
    } };
    try tree.markExecutables(io, a, root);
    try dirs.settle(io, root, destination);
    return .placed;
}

/// Whether `err`, from unpacking an archive, is the archive's own doing; else the machine's.
fn archivesOwn(err: archive.ExtractError) bool {
    return switch (err) {
        error.Invalid, error.Truncated, error.Corrupt, error.LimitExceeded => true,
        error.UnsafeName, error.UnsafeLink, error.ThroughLink, error.Special => true,
        error.UnsupportedMethod, error.UnsupportedEncryption, error.Unsupported, error.PasswordRequired, error.WrongPassword => true,
        else => false,
    };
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
    const refused = copies.fill(try std.Io.Dir.path.join(a, &.{ top, name }), hashes) catch |err| switch (err) {
        error.CloneUnsupported => return error.SkipZigTest,
        else => |e| return e,
    };
    try std.testing.expectEqual(0, refused.len);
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
        // What a bay killed at its work left.
        try tmp.dir.createDirPath(io, try a.print("{s}.partial/left", .{copy}));
        const name = @tagName(harm);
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
    try std.testing.expectEqual(0, (try copies.fill(try std.Io.Dir.path.join(a, &.{ top, "tree" }), &.{hash})).len);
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

/// Fills the tree `top`/tree with `hash`, and runs `other` once in the middle of it: the package is
/// found lacking and cloned, and has no name there yet.
fn fillAmid(a: std.mem.Allocator, top: []const u8, hash: []const u8, other: anytype) !void {
    const Amid = struct {
        var waiting: ?@TypeOf(other) = null;
        var outcome: anyerror!void = {};

        /// The clone's programs are marked last of all before it is given its name.
        fn setPermissions(userdata: ?*anyopaque, file: Io.File, permissions: Io.File.Permissions) Io.File.SetPermissionsError!void {
            if (waiting) |due| {
                waiting = null;
                outcome = due.run();
            }
            return std.testing.io.vtable.fileSetPermissions(userdata, file, permissions);
        }
    };
    Amid.waiting = other;
    var calls = std.testing.io.vtable.*;
    calls.fileSetPermissions = Amid.setPermissions;
    const copies = try copiesIn(.{ .userdata = std.testing.io.userdata, .vtable = &calls }, a, top);
    const refused = try copies.fill(try std.Io.Dir.path.join(a, &.{ top, "tree" }), &.{hash});
    try std.testing.expect(Amid.waiting == null);
    try Amid.outcome;
    try std.testing.expectEqual(0, refused.len);
}

test "two bays that fill one tree at once take nothing from each other" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const one = try archivedPackage(a, top, "one");
    const two = try archivedPackage(a, top, "two");
    // The machine has them, and this disk makes clones.
    try fillTree(a, top, "before", &.{ one, two });
    // The tree's lock went with its `.zig-cache`: a second bay works there beside the first.
    const Second = struct {
        a: std.mem.Allocator,
        top: []const u8,
        hash: []const u8,

        fn run(second: @This()) !void {
            return fillTree(second.a, second.top, "tree", &.{second.hash});
        }
    };
    try fillAmid(a, top, one, Second{ .a = a, .top = top, .hash = two });
    const tree_path = try std.Io.Dir.path.join(a, &.{ top, "tree" });
    for ([_][]const u8{ one, two }) |hash| try std.testing.expect(try zig_store.holds(io, a, try std.Io.Dir.path.join(a, &.{ tree_path, hash }), hash));
    try std.testing.expectEqual(2, (try heldIn(a, tree_path)).len);
}

test "what has a package's name in the tree by the time it is filled stays" {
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
    const package = try a.print("tree/{s}", .{hash});
    const said = try a.print("{s}/said", .{package});
    const Zig = struct {
        dir: Io.Dir,
        package: []const u8,
        said: []const u8,

        fn run(zig: @This()) !void {
            try zig.dir.createDirPath(std.testing.io, zig.package);
            try zig.dir.writeFile(std.testing.io, .{ .sub_path = zig.said, .data = "a Zig's" });
        }
    };
    try fillAmid(a, top, hash, Zig{ .dir = tmp.dir, .package = package, .said = said });
    try std.testing.expectEqualStrings("a Zig's", try tmp.dir.readFileAlloc(io, said, a, .limited(64)));
    try std.testing.expectEqual(1, (try heldIn(a, try std.Io.Dir.path.join(a, &.{ top, "tree" }))).len);
}

test "an archive that is not its package is refused for what is wrong with it, leaves nothing, and stops no other" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const good = try archivedPackage(a, top, "good");
    const global = try std.Io.Dir.path.join(a, &.{ top, "global" });
    // Cut short; another package under this name; and one with a link out of it, which Zig takes.
    const whole = try tmp.dir.readFileAlloc(io, try a.print("global/p/{s}.tar.gz", .{good}), a, .limited(1 << 20));
    try tmp.dir.writeFile(io, .{ .sub_path = "global/p/N-V-cut.tar.gz", .data = whole[0 .. whole.len / 2] });
    try zig_store.place(io, a, global, try std.Io.Dir.path.join(a, &.{ top, "made", "good" }), "N-V-other");
    try tmp.dir.createDirPath(io, "made/out");
    try tmp.dir.symLink(io, "../../elsewhere", "made/out/link", .{});
    const out = try std.Io.Dir.path.join(a, &.{ top, "made", "out" });
    const leading = (try zig_store.hashTree(io, a, out)).hash;
    try zig_store.place(io, a, global, out, leading);
    const copies = try copiesIn(io, a, top);
    const packages = try std.Io.Dir.path.join(a, &.{ top, "tree" });
    const refused = copies.fill(packages, &.{ "N-V-cut", "N-V-other", leading, good }) catch |err| switch (err) {
        error.CloneUnsupported => return error.SkipZigTest,
        else => |e| return e,
    };
    try std.testing.expectEqual(3, refused.len);
    for (refused, [_]Refusal.Fault{ .content, .content, .link_out }, [_][]const u8{ "N-V-cut.tar.gz did not unpack", "holds a package whose content hashes to", "did not unpack: UnsafeLink" }) |refusal, fault, says| {
        try std.testing.expectEqual(fault, refusal.fault);
        try std.testing.expect(std.mem.find(u8, refusal.why, says) != null);
    }
    for ([_][]const u8{ packages, copies.directory }) |place| {
        const held = try heldIn(a, place);
        try std.testing.expectEqual(1, held.len);
        try std.testing.expectEqualStrings(good, held[0]);
    }
}

test "a full disk is no fault of the archive's, and leaves no part of the package" {
    if (!supported) return error.SkipZigTest;
    const seam = @import("airlock.testing");
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const hash = try archivedPackage(a, top, "one");
    const destination = try std.Io.Dir.path.join(a, &.{ top, "unpacked" });
    const disk = try seam.Seam.create(std.testing.allocator, io, .{ .plan = &.{seam.always(.create_temp, .NOSPC)} });
    defer disk.destroy();
    const global = try std.Io.Dir.path.join(a, &.{ top, "global" });
    const partial = try std.Io.Dir.path.join(a, &.{ top, "partial" });
    try std.testing.expectError(error.NoSpaceLeft, unpack(disk.io(), a, global, hash, partial, destination));
    for ([_][]const u8{ partial, destination }) |path| try std.testing.expect(!try present(io, path));
    // The same archive, once there is room.
    try std.testing.expect(try unpack(io, a, global, hash, partial, destination) == .placed);
    try std.testing.expect(try zig_store.holds(io, a, destination, hash));
    try std.testing.expect(!try present(io, partial));
}
