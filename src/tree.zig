//! A package's tree as bay writes it itself, from a git commit (`git.zig`) or a
//! prebuilt archive (`archive.zig`): one set of rules for the paths a source names
//! and the links it holds, and one way of writing them, links last, so no file is
//! ever written through a link. What Zig's own fetch does to a tree (the
//! executable bit from a file's first bytes) is done here too, so what bay writes
//! hashes as Zig's fetch of the same files.
const std = @import("std");
const intake = @import("intake.zig");
const builtin = @import("builtin");
const airlock = @import("airlock");
const Io = std.Io;
const say = @import("say.zig");

/// The longest path one a package names may be, and the longest name in it, in UTF-16 units
/// (`units`): Linux's longest path and every bay host's longest file name, which leave room in
/// Windows' longest for the directory they are joined to.
pub const longest_path = 4096;
pub const longest_name = 255;

/// The longest target a link of a package may have, in UTF-16 units: what each system bay runs on
/// makes a link to.
pub const longest_target = 4091;

/// `text`'s length as Windows counts a name's, in UTF-16 units; its bytes where it is no text Windows
/// has a name for.
pub fn units(text: []const u8) usize {
    if (!std.unicode.wtf8ValidateSlice(text)) return text.len;
    return std.unicode.calcWtf16LeLen(text) catch text.len;
}

/// Whether every system bay builds on can hold `part` as one file name: no
/// separator or drive mark, no control byte, no Windows device name, no trailing
/// dot or space, which Windows takes away, and no longer than a name may be. What Windows reads
/// otherwise is airlock's to say.
pub fn portable(part: []const u8) bool {
    if (!std.unicode.wtf8ValidateSlice(part) or units(part) > longest_name) return false;
    for (part) |byte| if (byte < 0x20 or byte == 0x7f or std.mem.findScalar(u8, "\\:*?\"<>|", byte) != null) return false;
    return airlock.windowsEscapes(part) == null;
}

/// Whether `path`, one a manifest or a workspace names that may lead out of its directory or be
/// absolute, is one this system can be asked for: no longer than a path may be, no name of it longer than a
/// name may be and, on Windows, each a name there.
pub fn nameable(path: []const u8) bool {
    if (units(path) > longest_path) return false;
    const windows = builtin.target.os.tag == .windows;
    // A drive before the rest, `C:`, is no name of the path.
    const drive = windows and path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
    var names = std.mem.splitAny(u8, if (drive) path[2..] else path, if (windows) "/\\" else "/");
    while (names.next()) |name| {
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (units(name) > longest_name or (windows and !portable(name))) return false;
    }
    return true;
}

/// Whether a path a tree names stays inside the tree: relative, with no empty,
/// `.` or `..` part, no `.git`, and nothing a Windows path reads as a drive or
/// separator. git's own checkout refuses the same. It is no longer than a path may be, no name of
/// it longer than a name may be and, on Windows, each a name there.
pub fn contained(path: []const u8) bool {
    if (path.len == 0 or !nameable(path)) return false;
    var names = std.mem.splitScalar(u8, path, '/');
    while (names.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (std.ascii.eqlIgnoreCase(part, ".git")) return false;
        if (std.mem.findAny(u8, part, "\\:") != null) return false;
    }
    return true;
}

/// A path a tree names that stays inside it (`contained`), read from what another
/// wrote: a prebuilt pin's licence or key file, by its package's manifest.
pub const Inside = struct {
    path: []const u8,

    pub const Error = error{Outside};

    pub fn parse(_: void, text: []const u8) Error!Inside {
        if (!contained(text)) return error.Outside;
        return .{ .path = text };
    }
};

/// A link's target as the tree stores it, written as it is, and the path inside the
/// tree it reaches when it stays inside: `..` and `.` resolved by name from the link's
/// folder. A target that leaves the tree, or is absolute, reaches nothing here.
pub const LinkTarget = struct {
    text: []const u8,
    within: ?[]const u8,

    pub const Where = struct { a: std.mem.Allocator, link: []const u8 };

    pub const Error = error{ OutOfMemory, TargetTooLong };

    /// `error.TargetTooLong` for one longer than a link may have (`longest_target`).
    pub fn parse(where: Where, text: []const u8) Error!LinkTarget {
        if (units(text) > longest_target) return error.TargetTooLong;
        if (text.len == 0 or text[0] == '/' or std.mem.findAny(u8, text, "\\:") != null) return .{ .text = text, .within = null };
        var reached: std.ArrayList([]const u8) = .empty;
        var folders = std.mem.splitScalar(u8, std.Io.Dir.path.dirname(where.link) orelse "", '/');
        while (folders.next()) |folder| if (folder.len != 0) try reached.append(where.a, folder);
        var names = std.mem.splitScalar(u8, text, '/');
        while (names.next()) |name| {
            if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                if (reached.pop() == null) return .{ .text = text, .within = null };
            } else try reached.append(where.a, name);
        }
        const within = try std.mem.join(where.a, "/", reached.items);
        return .{ .text = text, .within = if (within.len == 0 or !contained(within)) null else within };
    }
};

/// A link to write at `path`, a path inside the tree.
pub const Link = struct { path: []const u8, target: LinkTarget };

/// Refuses a tree with `path` and another name this disk takes for the same one.
pub fn oneName(io: Io, path: []const u8) !noreturn {
    try say.fail(io, "{s} and another path of its tree have one name on this disk, which does not tell upper case from lower: the package cannot be written here as it is", .{path});
}

/// Writes `links` into `out`, once every file is there. A link refused for want of
/// the right to make one names the link and the right.
pub fn writeLinks(io: Io, out: Io.Dir, links: []const Link) !void {
    for (links) |link| {
        if (std.Io.Dir.path.dirname(link.path)) |parent| {
            // A folder on the way that is an earlier link (`A` where the file system
            // takes `a` for it) would carry this one outside the tree.
            if (try throughLink(io, out, parent)) try say.fail(io, "{s} is a link inside another link, which would leave its tree", .{link.path});
            out.createDirPath(io, parent) catch |err| switch (err) {
                error.NotDir => try oneName(io, link.path),
                else => |e| return e,
            };
        }
        // Windows makes a link to a directory apart from one to a file: what it reaches in the
        // tree says which, and a link that leaves the tree is kept as a link to a file.
        const to_directory = if (link.target.within) |reached| try leadsToDirectory(io, out, reached) else false;
        out.symLink(io, link.target.text, link.path, .{ .is_directory = to_directory }) catch |err| switch (err) {
            error.PermissionDenied => if (builtin.target.os.tag == .windows)
                try say.fail(io, "{s} is a link, to {s}, that this account may not make: Windows makes one only for an account with SeCreateSymbolicLinkPrivilege, the \"Create symbolic links\" right", .{ link.path, link.target.text })
            else
                return err,
            error.PathAlreadyExists => try oneName(io, link.path),
            else => |e| return e,
        };
    }
}

/// Whether `path` in `dir`, a link or what one names, leads to a directory. A link to nothing is kept as a link to a file:
/// to a name that is not there, or to one longer than the file system's names may be, which none can be.
pub fn leadsToDirectory(io: Io, dir: Io.Dir, path: []const u8) !bool {
    const stat = airlock.stat(io, dir, path, .{ .follow_symlinks = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.NameTooLong => return false,
        else => |e| return e,
    };
    return stat.kind == .directory;
}

/// Whether a folder on `path`, as `dir` resolves it, is a link.
fn throughLink(io: Io, dir: Io.Dir, path: []const u8) !bool {
    var end: usize = 0;
    while (end < path.len) {
        end = std.mem.findScalarPos(u8, path, end + 1, '/') orelse path.len;
        const stat = airlock.stat(io, dir, path[0..end], .{}) catch |err| switch (err) {
            // What is not there yet is made as a folder, or refused where a file has its name or the name is too long.
            error.FileNotFound, error.NotDir, error.NameTooLong => return false,
            else => |e| return e,
        };
        if (stat.kind == .sym_link) return true;
    }
    return false;
}

/// Gives each file in `path` that starts as a program does (`#!`, ELF, Mach-O)
/// the executable bit, as Zig 0.17 does when it unpacks a package: an archive's
/// own modes are ignored by both, so what bay copies from here is what Zig unpacks.
pub fn markExecutables(io: Io, a: std.mem.Allocator, path: []const u8) !void {
    if (!Io.File.Permissions.has_executable_bit) return;
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const file = try dir.openFile(io, entry.path, .{});
        defer file.close(io);
        var header: [4]u8 = undefined;
        const length = try intake.readPositional(file, io, &.{&header}, 0);
        if (startsAsProgram(header[0..length])) try file.setPermissions(io, .executable_file);
    }
}

fn startsAsProgram(header: []const u8) bool {
    if (std.mem.startsWith(u8, header, "#!")) return true;
    if (std.mem.startsWith(u8, header, std.elf.MAGIC)) return true;
    if (header.len < 4) return false;
    const magic = std.mem.readInt(u32, header[0..4], builtin.target.cpu.arch.endian());
    return switch (magic) {
        std.macho.MH_MAGIC, std.macho.MH_MAGIC_64, std.macho.FAT_MAGIC, std.macho.FAT_MAGIC_64, std.macho.MH_CIGAM, std.macho.MH_CIGAM_64, std.macho.FAT_CIGAM, std.macho.FAT_CIGAM_64 => true,
        else => false,
    };
}

test "a file is a program by its first bytes, as Zig takes it" {
    try std.testing.expect(startsAsProgram("#!/bin/sh"));
    try std.testing.expect(startsAsProgram("\x7fELF"));
    try std.testing.expect(!startsAsProgram("pub "));
    try std.testing.expect(!startsAsProgram("#"));
}

test "a tree's path stays inside the tree" {
    try std.testing.expect(contained("src/root.zig"));
    try std.testing.expect(contained("a/.gitignore"));
    for ([_][]const u8{ "", "/etc/passwd", "../x", "a/../../x", "a//b", "./a", ".git/hooks/pre-commit", "a/.GIT/config", "C:x", "a\\b" }) |path|
        try std.testing.expect(!contained(path));
}

test "a path and each name in it is as long as every system holds, counted as Windows counts" {
    const name: [longest_name]u8 = @splat('n');
    try std.testing.expect(contained(&name));
    try std.testing.expect(contained("a/" ++ &name ++ "/b"));
    try std.testing.expect(!contained("a/" ++ &name ++ "n/b"));
    // Two bytes of UTF-8 are one unit, and four are two.
    var accented: [longest_name * 2]u8 = undefined;
    for (0..longest_name) |at| accented[at * 2 ..][0..2].* = "\u{e9}".*;
    try std.testing.expect(contained(&accented));
    try std.testing.expectEqual(1, units("\u{e9}"));
    try std.testing.expectEqual(2, units("\u{1f600}"));
    // Cut inside a character, or no character: its bytes.
    for ([_][]const u8{ "a\xc3", "\xf0\x9f\x98", "\xff" }) |cut| try std.testing.expectEqual(cut.len, units(cut));
    // Names of one letter, a separator between each two.
    var long: [longest_path + 1]u8 = @splat('a');
    for (0..longest_path / 2) |at| long[at * 2 + 1] = '/';
    try std.testing.expect(contained(long[0 .. longest_path - 1]));
    try std.testing.expect(nameable(long[0..longest_path]));
    try std.testing.expect(!nameable(&long));
    try std.testing.expect(!contained(&long));
}

test "a path that may leave its directory is held to what this system names" {
    for ([_][]const u8{ "../lib", "lib", ".", "../../a b/c-1.0", "" }) |path| try std.testing.expect(nameable(path));
    const past: [longest_name + 1]u8 = @splat('n');
    try std.testing.expect(!nameable("../" ++ &past));
    const windows = builtin.target.os.tag == .windows;
    for ([_][]const u8{ "../a?b", "a:b/c", "a*", "../nul" }) |path| try std.testing.expectEqual(!windows, nameable(path));
    if (windows) try std.testing.expect(nameable("C:\\work\\lib"));
}

test "a link's target is no longer than a link may have" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const where: LinkTarget.Where = .{ .a = arena.allocator(), .link = "link" };
    const long: [longest_target + 1]u8 = @splat('t');
    try std.testing.expectEqualStrings(long[1..], (try LinkTarget.parse(where, long[1..])).text);
    try std.testing.expectError(error.TargetTooLong, LinkTarget.parse(where, &long));
}

test "a link's target reaches a path inside the tree, or nothing when it leaves it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { link: []const u8, target: []const u8, within: ?[]const u8 };
    for ([_]Case{
        .{ .link = "a/b/link", .target = "../c", .within = "a/c" },
        .{ .link = "a/link", .target = "./x/../y", .within = "a/y" },
        .{ .link = "link", .target = "src", .within = "src" },
        .{ .link = "a/link", .target = "../../outside", .within = null },
        .{ .link = "a/link", .target = "..", .within = null },
        .{ .link = "link", .target = "/etc", .within = null },
        .{ .link = "link", .target = "C:x", .within = null },
        .{ .link = "link", .target = "a/.git/config", .within = null },
    }) |case| {
        const target = try LinkTarget.parse(.{ .a = a, .link = case.link }, case.target);
        try std.testing.expectEqualStrings(case.target, target.text);
        if (case.within) |within| try std.testing.expectEqualStrings(within, target.within.?) else try std.testing.expectEqual(null, target.within);
    }
}

test "a link's target made of steps up and names reaches the path they lead to, or nothing past the tree's root" {
    const shakedown = @import("shakedown");
    const property = struct {
        fn body(_: void, case: *shakedown.Case) anyerror!void {
            var arena: std.heap.ArenaAllocator = .init(case.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            // The link sits `depth` folders down; its target climbs `up` of them, then names `down` more.
            const depth = shakedown.gen.intRange(case.source, usize, 0, 4);
            const up = shakedown.gen.intRange(case.source, usize, 0, depth + 2);
            const down = shakedown.gen.intRange(case.source, usize, 0, 3);
            var link: std.ArrayList(u8) = .empty;
            var folders: std.ArrayList([]const u8) = .empty;
            for (0..depth) |n| {
                const folder = try a.print("f{d}", .{n});
                try folders.append(a, folder);
                try link.print(a, "{s}/", .{folder});
            }
            try link.appendSlice(a, "link");
            // Steps that go nowhere (`.`, a doubled `/`) between the others, never first: a target
            // starting with `/` is absolute.
            var target: std.ArrayList(u8) = .empty;
            var names: std.ArrayList([]const u8) = .empty;
            const steps = up + down;
            for (0..steps) |n| {
                if (n != 0) {
                    try target.append(a, '/');
                    switch (shakedown.gen.intRange(case.source, u8, 0, 3)) {
                        0 => try target.appendSlice(a, "./"),
                        1 => try target.append(a, '/'),
                        else => {},
                    }
                }
                if (n < up) try target.appendSlice(a, "..") else {
                    const name = try a.print("n{d}", .{n});
                    try names.append(a, name);
                    try target.appendSlice(a, name);
                }
            }
            if (steps == 0) try target.append(a, '.');
            errdefer std.debug.print("link {s} -> {s}\n", .{ link.items, target.items });
            const parsed = try LinkTarget.parse(.{ .a = a, .link = link.items }, target.items);
            try std.testing.expectEqualStrings(target.items, parsed.text);
            if (up > depth) return std.testing.expectEqual(null, parsed.within);
            const reached = try std.mem.join(a, "/", try std.mem.concat(a, []const u8, &.{ folders.items[0 .. depth - up], names.items }));
            if (reached.len == 0) return std.testing.expectEqual(null, parsed.within);
            try std.testing.expectEqualStrings(reached, parsed.within orelse return error.TestUnexpectedResult);
        }
    };
    try shakedown.check(std.testing.allocator, {}, property.body, .{});
}

test "a folder that is a link is found on a path" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/inner");
    // A link to a folder any account makes: on Windows a junction, which std's stat
    // takes for a link, as it takes any name-surrogate reparse point.
    const a = std.testing.allocator;
    const where = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(where);
    const target = try std.Io.Dir.path.join(a, &.{ where, "real" });
    defer a.free(target);
    const link = try std.Io.Dir.path.join(a, &.{ where, "link" });
    defer a.free(link);
    try @import("link").folder(io, target, link);
    try std.testing.expect(try throughLink(io, tmp.dir, "link"));
    try std.testing.expect(try throughLink(io, tmp.dir, "link/inner"));
    try std.testing.expect(!try throughLink(io, tmp.dir, "real/inner"));
    try std.testing.expect(!try throughLink(io, tmp.dir, "missing/inner"));
}

test "a link to a name longer than any is kept as one to nothing, as a tree is written and as it is copied" {
    // Not every account may make a link on Windows.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "from/folder");
    const from = try tmp.dir.openDir(io, "from", .{});
    defer from.close(io);
    const past: [256]u8 = @splat('n');
    var links: std.ArrayList(Link) = .empty;
    for ([_][2][]const u8{ .{ "long", &past }, .{ "under", "folder/" ++ &past ++ "/x" }, .{ "none", "missing" }, .{ "there", "folder" } }) |link| {
        try links.append(a, .{ .path = link[0], .target = try .parse(.{ .a = a, .link = link[0] }, link[1]) });
    }
    try writeLinks(io, from, links.items);
    try std.testing.expect(!try throughLink(io, from, "folder/" ++ &past));

    const where = try tmp.dir.realPathFileAlloc(io, ".", a);
    const to = try std.Io.Dir.path.join(a, &.{ where, "to" });
    try @import("resolve.zig").copyTree(io, a, try std.Io.Dir.path.join(a, &.{ where, "from" }), to);
    var copy = try Io.Dir.cwd().openDir(io, to, .{});
    defer copy.close(io);
    for (links.items) |link| {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try std.testing.expectEqualStrings(link.target.text, buffer[0..try intake.readLink(copy, io, link.path, &buffer)]);
        try std.testing.expectEqual(std.mem.eql(u8, link.path, "there"), try leadsToDirectory(io, copy, link.path));
    }
}
