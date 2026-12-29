//! Zig toolchains, kept as Go's `toolchain` line and rustup keep theirs: an
//! exact Zig version's official build for this host, downloaded from
//! ziglang.org, its digest and minisign signature verified, unpacked under bay's
//! data directory in `zig/<version>`, and used from there without the network.
const std = @import("std");
const strand = @import("strand");
const intake = @import("intake.zig");
const network = @import("network.zig");
const archive_ = @import("archive.zig");
const warp = @import("warp");
const builtin = @import("builtin");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const dirs = @import("dirs.zig");
const download = @import("download.zig");
const minisign = @import("minisign.zig");
const say = @import("say.zig");
const manifest = @import("manifest.zig");

/// The key Zig signs its builds with, as ziglang.org/download publishes it.
const zig_key = minisign.PublicKey.parse("RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U") catch
    @compileError("Zig's public key does not parse");
const index_url = "https://ziglang.org/download/index.json";
/// This host as the index names builds: `aarch64-macos`, `x86_64-linux`, ...
const host = @tagName(builtin.target.cpu.arch) ++ "-" ++ @tagName(builtin.target.os.tag);
const executable = if (builtin.target.os.tag == .windows) "zig.exe" else "zig";

/// The longest version a Zig is installed by: it names a directory, and one beside it.
const longest_version = 128;

/// The oldest Zig bay builds with.
const oldest: std.SemanticVersion = .{ .major = 0, .minor = 17, .patch = 0 };

/// The Zig a package builds with: `ZIG` when set; else exactly the version its
/// manifest names (`.zig_version`, else `.minimum_zig_version`), installed from
/// ziglang.org on first use; else `unpinned`.
pub fn forPackage(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, package: []const u8) ![]const u8 {
    if (environ.get("ZIG")) |zig| return zig;
    const version = try versionFor(io, a, package) orelse return unpinned(io, a, environ);
    return path(io, a, environ, version);
}

/// The version of Zig the manifest in `package` names, one bay builds with; null where it names none.
pub fn versionFor(io: Io, a: std.mem.Allocator, package: []const u8) !?[]const u8 {
    const manifest_path = try std.Io.Dir.path.join(a, &.{ package, "build.zig.zon" });
    const text = (try intake.readFile(io, Io.Dir.cwd(), manifest_path, a, .fromRaw(1 << 20))).readForParse();
    const parsed = manifest.parse(a, try a.dupeSentinel(u8, text, 0)) catch |err| switch (err) {
        error.InvalidManifest => try say.fail(io, "{s} is not a manifest bay can read", .{manifest_path}),
        error.AbsolutePath, error.NamedTwice => |refused| try say.fail(io, "{s}: {s}", .{ manifest_path, manifest.why(refused) }),
        error.OutOfMemory => |e| return e,
    };
    const version = parsed.zig_version orelse parsed.minimum_zig_version orelse return null;
    // bay resolves through what Zig 0.17 added: --fork, archived packages, the project's zig-pkg.
    const named = std.SemanticVersion.parse(version) catch try say.fail(io, "{s}: {s} is not a Zig version", .{ manifest_path, version });
    if (named.order(oldest) == .lt) try say.fail(io, "{s} names Zig {s}; bay builds with Zig {f} or newer: raise .minimum_zig_version", .{ manifest_path, version, oldest });
    return version;
}

/// The Zig for what names none, such as a package not made yet: `ZIG` when
/// set; else the zig on the PATH; else the release bay was built with,
/// installed as any other, so bay alone is enough to start.
pub fn unpinned(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    if (environ.get("ZIG")) |zig| return zig;
    if (try onPath(io, a, environ)) |zig| return zig;
    return path(io, a, environ, builtin.zig_version_string);
}

/// `named`, a program as a person names it here, for a run in any directory: a path from here
/// made absolute, as a program run in another directory is looked for from that one. A bare name
/// is left, which the PATH finds.
pub fn fromHere(io: Io, a: std.mem.Allocator, named: []const u8) ![]const u8 {
    if (std.Io.Dir.path.isAbsolute(named)) return named;
    for (named) |byte| {
        if (std.Io.Dir.path.isSep(byte)) break;
    } else return named;
    return std.Io.Dir.path.join(a, &.{ try Io.Dir.cwd().realPathFileAlloc(io, ".", a), named });
}

test "a Zig named by a path from here is absolute, and one named alone is left to the PATH" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const here = try Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ "./zig-out/bin/zig", "../zig", "bin/zig" }) |named|
        try testing.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ here, named }), try fromHere(io, a, named));
    try testing.expectEqualStrings("zig-0.17", try fromHere(io, a, "zig-0.17"));
    const absolute = try std.Io.Dir.path.join(a, &.{ here, "zig" });
    try testing.expectEqualStrings(absolute, try fromHere(io, a, absolute));
}

/// The zig the PATH names, if any: the first entry's that holds a program of that name, an
/// entry that cannot be read passed over, as a shell finds one, and one that is a path from
/// here taken from here.
fn onPath(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) !?[]const u8 {
    const list = environ.get("PATH") orelse return null;
    var directories = std.mem.tokenizeScalar(u8, list, std.Io.Dir.path.delimiter);
    while (directories.next()) |directory| {
        const candidate = try std.Io.Dir.path.join(a, &.{ directory, executable });
        const found = program(io, candidate) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.NotDir, error.IsDir, error.BadPathName, error.NameTooLong, error.SymLinkLoop, error.NetworkNotFound => false,
            // What std gives for a name Windows refuses, as an entry in quotes.
            error.Unexpected => false,
            else => |e| return e,
        };
        if (found) return try fromHere(io, a, candidate);
    }
    return null;
}

/// Whether `file` is a file this process may run.
fn program(io: Io, file: []const u8) (Io.Dir.AccessError || Io.Dir.StatFileError)!bool {
    try Io.Dir.cwd().access(io, file, .{ .execute = true });
    return (try Io.Dir.cwd().statFile(io, file, .{})).kind == .file;
}

test "the zig on the PATH is the first one that can be run, whatever else its entries hold" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    // A folder of that name, an entry that is a file, and one that is not there.
    try tmp.dir.createDirPath(io, "folder/" ++ executable);
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "" });
    var entries: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "folder", "file", "missing" }) |entry| try entries.append(a, try std.Io.Dir.path.join(a, &.{ top, entry }));
    const bits = Io.File.Permissions.has_executable_bit;
    if (bits) {
        // One whose name is too long. On Windows std's Debug build panics at a name the system refuses.
        try entries.append(a, try std.Io.Dir.path.join(a, &.{ top, &@as([5000]u8, @splat('x')) }));
        // One that is not a program, and one in a folder that may not be searched.
        for ([_][]const u8{ "plain", "shut" }) |entry| {
            try tmp.dir.createDirPath(io, entry);
            try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/zig", .{entry}), .data = "" });
            try entries.append(a, try std.Io.Dir.path.join(a, &.{ top, entry }));
        }
        try tmp.dir.setFilePermissions(io, "shut", .fromMode(0), .{});
    }
    defer if (bits) tmp.dir.setFilePermissions(io, "shut", .default_dir, .{}) catch |err| std.debug.panic("the test's folder could not be opened again: {t}", .{err});
    var environ: std.process.Environ.Map = .init(a);
    const separator: []const u8 = &.{std.Io.Dir.path.delimiter};
    try environ.put("PATH", try std.mem.join(a, separator, entries.items));
    try testing.expect(try onPath(io, a, &environ) == null);
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/" ++ executable, .data = "", .flags = .{ .permissions = .executable_file } });
    const real = try std.Io.Dir.path.join(a, &.{ top, "real" });
    try entries.append(a, real);
    try environ.put("PATH", try std.mem.join(a, separator, entries.items));
    try testing.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ real, executable }), (try onPath(io, a, &environ)).?);
}

/// The zig executable of exactly `version`, installed first if it is not yet.
/// A version already installed is used without the network.
pub fn path(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, version: []const u8) ![]const u8 {
    // A version is also a directory name: only what semantic versions allow reaches the file system.
    _ = std.SemanticVersion.parse(version) catch try say.fail(io, "{s} is not a Zig version", .{version});
    if (version.len > longest_version) try say.fail(io, "{s} is longer than the {d} characters of a Zig version", .{ version, longest_version });
    const toolchains = try std.Io.Dir.path.join(a, &.{ try dirs.data(io, a, environ), "zig" });
    const home = try std.Io.Dir.path.join(a, &.{ toolchains, version });
    const zig = try std.Io.Dir.path.join(a, &.{ home, executable });
    if (try exists(io, zig)) return zig;
    try Io.Dir.cwd().createDirPath(io, toolchains);
    // One install at a time: another bay installing waits here, then finds that install's Zig.
    const lock = try Io.Dir.cwd().createFile(io, try std.Io.Dir.path.join(a, &.{ toolchains, "install.lock" }), .{ .lock = .exclusive, .truncate = false });
    defer lock.close(io);
    if (try exists(io, zig)) return zig;
    if ((try network.Settings.read(io, environ)).offline) try say.fail(io, "Zig {s} is not installed, and this run reaches no network to install it from (--offline, or {s})", .{ version, network.offline_variable });
    var client: download.Client = try .init(a, io, environ);
    defer client.deinit();
    try install(io, a, &client, version, home);
    return zig;
}

/// Downloads `version`'s build for this host, verifies it, and unpacks it to
/// `home` in one rename: a bay that finds `home` finds the whole toolchain.
fn install(io: Io, a: std.mem.Allocator, client: *download.Client, version: []const u8, home: []const u8) !void {
    const index = try download.getAlloc(client, a, index_url, .{ .limit = 16 << 20 });
    const build = lookup(a, index, version, host) catch |err| switch (err) {
        error.UnknownVersion => try say.fail(io, "ziglang.org has no Zig {s}; its index has {s}", .{ version, try known(a, index) }),
        error.NoBuildForHost => try say.fail(io, "Zig {s} has no build for {s} on ziglang.org", .{ version, host }),
        error.InvalidIndex => try say.fail(io, "{s} is not an index bay can read", .{index_url}),
        error.InvalidBuild => try say.fail(io, "{s} lists Zig {s} for {s} without a tarball, sha256 and size bay can read", .{ index_url, version, host }),
        error.OutOfMemory => |e| return e,
    };
    const file = try archiveName(a, version, host);
    const signature_url = try a.print("{s}.minisig", .{build.url});
    const signature_text = try download.getAlloc(client, a, signature_url, .{ .limit = 4096 });
    const signature = minisign.Signature.parse(signature_text) catch |err|
        try say.fail(io, "{s} is not a minisign signature: {t}", .{ signature_url, err });
    var verifier = minisign.Verifier.init(signature, zig_key) catch |err|
        try say.fail(io, "{s} is not Zig's signature: {t}", .{ signature_url, err });
    // A signature for another of Zig's files is still Zig's: the trusted comment names the file it
    // signs, held to the one asked for, never to the index's URL, which no signature covers.
    if (!minisign.signs(signature.trusted_comment, file)) try say.fail(io, "{s} signs another file than {s}: {s}", .{ signature_url, file, signature.trusted_comment });

    // Beside the toolchains, so the last step is a rename within one file system.
    const partial = try a.print("{s}.partial", .{home});
    // What an install that stopped left; the lock says no other is using it.
    try Io.Dir.cwd().deleteTree(io, partial);
    try Io.Dir.cwd().createDirPath(io, partial);
    // Named by bay, not by the index's URL, which no signature covers.
    const archive = try std.Io.Dir.path.join(a, &.{ partial, if (builtin.target.os.tag == .windows) "archive.zip" else "archive.tar.xz" });
    try say.note(io, "downloading Zig {s} for {s}", .{ version, host });
    try fetch(io, client, build, archive);
    try check(io, archive, build, &verifier);
    const tree = try std.Io.Dir.path.join(a, &.{ partial, "tree" });
    try unpack(io, a, archive, tree);
    const root = try std.Io.Dir.path.join(a, &.{ tree, try onlyDirectory(io, a, tree, file) });
    if (!try exists(io, try std.Io.Dir.path.join(a, &.{ root, executable }))) try say.fail(io, "{s} holds no {s}", .{ file, executable });
    Io.Dir.rename(.cwd(), root, .cwd(), home, io) catch |err| switch (err) {
        // Windows answers AccessDenied where POSIX answers DirNotEmpty.
        error.DirNotEmpty, error.AccessDenied => if (try exists(io, home))
            try say.fail(io, "{s} is in the way: it is not a whole Zig {s}; remove it", .{ home, version })
        else
            return err,
        else => |e| return e,
    };
    try Io.Dir.cwd().deleteTree(io, partial);
    try say.note(io, "Zig {s} installed in {s}", .{ version, home });
}

/// The file Zig publishes and signs as `version`'s build for `target` (`aarch64-macos`).
fn archiveName(a: std.mem.Allocator, version: []const u8, target: []const u8) ![]const u8 {
    return a.print("zig-{s}-{s}{s}", .{ target, version, if (std.mem.endsWith(u8, target, "-windows")) ".zip" else ".tar.xz" });
}

/// One build in ziglang.org's index.
pub const Build = struct {
    url: []const u8,
    sha256: [Sha256.digest_length]u8,
    size: u64,
};

pub const LookupError = error{ UnknownVersion, NoBuildForHost, InvalidIndex, InvalidBuild, OutOfMemory };

/// The build of `version` for `target` (`aarch64-macos`) in the index `text`.
/// A release is found by its version; a development version only as the
/// index's `master`, when that is exactly it.
pub fn lookup(a: std.mem.Allocator, text: []const u8, version: []const u8, target: []const u8) LookupError!Build {
    const index = (strand.json.parseStdValue(a, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.InvalidIndex,
    }).value;
    if (index != .object) return error.InvalidIndex;
    const release = if (index.object.get("master")) |master| match: {
        if (master != .object) return error.InvalidIndex;
        const master_version = master.object.get("version") orelse return error.InvalidIndex;
        if (master_version == .string and std.mem.eql(u8, master_version.string, version)) break :match master;
        break :match index.object.get(version);
    } else index.object.get(version);
    const entry = release orelse return error.UnknownVersion;
    if (entry != .object) return error.InvalidIndex;
    const build = entry.object.get(target) orelse return error.NoBuildForHost;
    if (build != .object) return error.InvalidBuild;
    const url = string(build, "tarball") orelse return error.InvalidBuild;
    var digest: [Sha256.digest_length]u8 = undefined;
    const sha = string(build, "shasum") orelse return error.InvalidBuild;
    if (sha.len != 2 * digest.len) return error.InvalidBuild;
    _ = std.fmt.hexToBytes(&digest, sha) catch return error.InvalidBuild;
    const size = std.fmt.parseUnsigned(u64, string(build, "size") orelse return error.InvalidBuild, 10) catch return error.InvalidBuild;
    return .{ .url = url, .sha256 = digest, .size = size };
}

fn string(object: std.json.Value, field: []const u8) ?[]const u8 {
    const value = object.object.get(field) orelse return null;
    return if (value == .string) value.string else null;
}

/// The versions the index `text` has, newest first as it lists them; master by
/// the development version it is.
fn known(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const index = (strand.json.parseStdValue(a, text, .{}) catch return "nothing bay can read").value;
    if (index != .object) return "nothing bay can read";
    var list: std.ArrayList(u8) = .empty;
    var it = index.object.iterator();
    while (it.next()) |entry| {
        if (list.items.len != 0) try list.appendSlice(a, ", ");
        const name = if (std.mem.eql(u8, entry.key_ptr.*, "master") and entry.value_ptr.* == .object) string(entry.value_ptr.*, "version") orelse "master" else entry.key_ptr.*;
        try list.appendSlice(a, name);
    }
    return list.items;
}

/// Downloads `build` to `archive`, no longer than the index says it is.
fn fetch(io: Io, client: *download.Client, build: Build, archive: []const u8) !void {
    const file = try Io.Dir.cwd().createFile(io, archive, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    const length = download.get(client, build.url, .{ .file = &writer }, .{ .limit = build.size }) catch |err| switch (err) {
        error.WriteFailed => return writer.err orelse err,
        else => |e| return e,
    };
    try writer.flush();
    if (length != build.size) try say.fail(io, "{s} is {d} bytes; the index says {d}", .{ build.url, length, build.size });
}

/// Refuses `archive` unless it is the build the index names and Zig signed.
fn check(io: Io, archive: []const u8, build: Build, verifier: *minisign.Verifier) !void {
    const file = try Io.Dir.cwd().openFile(io, archive, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = intake.readerStreaming(file, io, &.{});
    var sha256: Sha256 = .init(.{});
    while (true) {
        try io.checkCancel();
        const n = reader.interface.readSliceShort(&buffer) catch return reader.err orelse error.ReadFailed;
        sha256.update(buffer[0..n]);
        verifier.update(buffer[0..n]);
        if (n < buffer.len) break;
    }
    if (!std.mem.eql(u8, &sha256.finalResult(), &build.sha256)) try say.fail(io, "{s}'s sha256 is not the one ziglang.org's index gives", .{build.url});
    verifier.verify() catch |err| try say.fail(io, "{s} is not the file Zig signed: {t}", .{ build.url, err });
}

/// Unpacks the archive: a tar.xz, or on Windows a zip.
fn unpack(io: Io, a: std.mem.Allocator, archive: []const u8, into: []const u8) !void {
    var dir = try Io.Dir.cwd().createDirPathOpen(io, into, .{});
    defer dir.close(io);
    const file = try Io.Dir.cwd().openFile(io, archive, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = intake.reader(file, io, &buffer);
    if (builtin.target.os.tag == .windows) {
        archive_.extractZip(io, a, dir, &reader, null) catch |err| switch (err) {
            error.ReadFailed => try say.fail(io, "could not read {s}: {t}", .{ archive, reader.err orelse err }),
            else => try say.fail(io, "could not unzip {s}: {t}", .{ archive, err }),
        };
        return;
    }
    var xz_buffer: [16 * 1024]u8 = undefined;
    var xz: warp.xz.Decompress.Reader = .init(a, &reader.interface, &xz_buffer, warp.xz.Decompress.windowLength(archive_.xz_dictionary_max), .{});
    defer xz.deinit();
    archive_.extractTar(io, a, dir, &xz.interface, null) catch |err| switch (err) {
        error.ReadFailed => {
            if (reader.err) |cause| try say.fail(io, "could not read {s}: {t}", .{ archive, cause });
            if (xz.err()) |cause| try say.fail(io, "{s} is not the xz it should be: {t}", .{ archive, cause });
            try say.fail(io, "could not unpack {s}: {t}", .{ archive, err });
        },
        else => try say.fail(io, "could not unpack {s}: {t}", .{ archive, err }),
    };
}

/// The one directory `tree` holds, as Zig's archives hold their build.
fn onlyDirectory(io: Io, a: std.mem.Allocator, tree: []const u8, archive: []const u8) ![]const u8 {
    var dir = try Io.Dir.cwd().openDir(io, tree, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    const first = try it.next(io) orelse try say.fail(io, "{s} is empty", .{archive});
    if (first.kind != .directory or try it.next(io) != null) try say.fail(io, "{s} does not hold one directory", .{archive});
    return a.dupe(u8, first.name);
}

fn exists(io: Io, file: []const u8) !bool {
    Io.Dir.cwd().access(io, file, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

const testing = std.testing;

/// Two entries of ziglang.org's index as it read on 2026-10-11, trimmed to two hosts.
const recorded_index =
    \\{
    \\  "master": {
    \\    "version": "0.18.0-dev.146+35accc06e",
    \\    "date": "2026-10-09",
    \\    "aarch64-macos": {
    \\      "tarball": "https://ziglang.org/builds/zig-aarch64-macos-0.18.0-dev.146+35accc06e.tar.xz",
    \\      "shasum": "7200a37ab074878c28e4baa3608667b99ceef2bdccd7fa8009014a71f529a242",
    \\      "size": "55278412"
    \\    }
    \\  },
    \\  "0.17.0": {
    \\    "date": "2026-10-01",
    \\    "aarch64-macos": {
    \\      "tarball": "https://ziglang.org/download/0.17.0/zig-aarch64-macos-0.17.0.tar.xz",
    \\      "shasum": "b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a",
    \\      "size": "53985220"
    \\    },
    \\    "x86_64-windows": {
    \\      "tarball": "https://ziglang.org/download/0.17.0/zig-x86_64-windows-0.17.0.zip",
    \\      "shasum": "b5663f69581dcf391293fbf16c06cb80d81d806545ce618b4d0bab7f0eb8c428",
    \\      "size": "100268137"
    \\    }
    \\  }
    \\}
;

test "a release is found by its version, a development version only as master" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const release = try lookup(a, recorded_index, "0.17.0", "x86_64-windows");
    try testing.expectEqualStrings("https://ziglang.org/download/0.17.0/zig-x86_64-windows-0.17.0.zip", release.url);
    try testing.expectEqual(100268137, release.size);
    try testing.expectEqual(0xb5, release.sha256[0]);
    const master = try lookup(a, recorded_index, "0.18.0-dev.146+35accc06e", "aarch64-macos");
    try testing.expectEqualStrings("https://ziglang.org/builds/zig-aarch64-macos-0.18.0-dev.146+35accc06e.tar.xz", master.url);
    try testing.expectError(error.UnknownVersion, lookup(a, recorded_index, "0.18.0-dev.140+0123abcde", "aarch64-macos"));
    try testing.expectError(error.UnknownVersion, lookup(a, recorded_index, "0.9.0", "aarch64-macos"));
    try testing.expectError(error.NoBuildForHost, lookup(a, recorded_index, "0.17.0", "riscv64-linux"));
    try testing.expectError(error.InvalidIndex, lookup(a, "[]", "0.17.0", "aarch64-macos"));
    try testing.expectError(error.InvalidBuild, lookup(a, "{\"0.17.0\": {\"aarch64-macos\": {\"tarball\": \"x\", \"shasum\": \"00\", \"size\": \"1\"}}}", "0.17.0", "aarch64-macos"));
    try testing.expectEqualStrings("0.18.0-dev.146+35accc06e, 0.17.0", try known(a, recorded_index));
}

test "a build is held to the name Zig signs for the version and system asked for, whatever file the index names" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // As the index names each build it lists.
    for ([_][2][]const u8{ .{ "0.17.0", "aarch64-macos" }, .{ "0.17.0", "x86_64-windows" }, .{ "0.18.0-dev.146+35accc06e", "aarch64-macos" } }) |asked| {
        const build = try lookup(a, recorded_index, asked[0], asked[1]);
        try testing.expectEqualStrings(std.Io.Dir.path.basenamePosix(build.url), try archiveName(a, asked[0], asked[1]));
    }
    const wanted = try archiveName(a, "0.17.1", "x86_64-linux");
    try testing.expect(minisign.signs("timestamp:1\tfile:zig-x86_64-linux-0.17.1.tar.xz\thashed", wanted));
    // An older build, and another system's: Zig's own, and not what was asked for.
    for ([_][]const u8{ "zig-x86_64-linux-0.13.0.tar.xz", "zig-aarch64-linux-0.17.1.tar.xz" }) |other|
        try testing.expect(!minisign.signs(try a.print("timestamp:1\tfile:{s}\thashed", .{other}), wanted));
}

test {
    _ = minisign;
}

/// Zig's global cache, as `zig env` reports it.
pub fn globalCache(io: Io, a: std.mem.Allocator, zig: []const u8) ![]const u8 {
    const result = intake.run(a, io, .{ .argv = &.{ zig, "env" }, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(1 << 20) }) catch |err|
        try say.fail(io, "could not run {s} env: {t}", .{ zig, err });
    const Env = struct { global_cache_dir: []const u8 };
    const env = strand.zon.parseLeaky(Env, a, result.stdout.readForParse(), .{ .ignore_unknown_fields = true }) catch
        try say.fail(io, "could not read {s} env", .{zig});
    return env.global_cache_dir;
}
