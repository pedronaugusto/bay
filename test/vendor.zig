//! bay end to end over where packages come from: a vendored project built with no cache
//! and no network, every host's packages vendored, an archive under one top directory, lazy
//! pins with no manifest never fetched to resolve, an upstream with no manifest known by its
//! tags, overrides by directory and by revision, packages named as the real Zig names them, and
//! pins at a commit fetched with git from a server on this machine's loopback address.
//! Each test works in a directory of its
//! own, as resolution.zig's do.
const std = @import("std");
const Io = std.Io;
const options = @import("options");
const zig_store = @import("zig_store");
const fixture = @import("fixture.zig");
const Fixture = fixture.Fixture;
const succeeded = fixture.succeeded;
const refused = fixture.refused;
const resolution_world = @import("resolution_world.zig");
const shared = resolution_world.shared;
const main_ab = resolution_world.main_ab;
const diamond = resolution_world.diamond;
const writeImage = resolution_world.writeImage;
const imageWithoutLink = resolution_world.imageWithoutLink;
const developedWithImage = resolution_world.developedWithImage;
const overridden = resolution_world.overridden;

test "a vendored package resolves and builds with its packages in no cache and no remote" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    // A development tool too: the development build reads the same zig-pkg.
    try f.package("tl", "tl", "0.1.0", "", &.{}, "pub const tool = true;");
    const pins = try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b") });
    try f.application("app", pins, &.{ "a", "b" }, main_ab);
    const manifest = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    const close = std.mem.findLast(u8, manifest, "}").?; // safe: the fixture's manifest ends in a brace
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .dev_dependencies = .{{ {s} }} }}\n", .{ std.mem.trimEnd(u8, manifest[0..close], " "), try f.pin("tl", "tl") }));
    const build = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig", f.a, .limited(1 << 20));
    try f.write("app", "build.zig", try f.a.print("{s}pub fn dev(b: *std.Build, tools: type) void {{\n    _ = tools;\n    _ = b.step(\"tool\", \"\");\n}}\n", .{build}));
    try std.testing.expect(succeeded(try f.bay("app", &.{"vendor"})));
    try f.tmp.dir.deleteTree(f.io, "app/.zig-cache");
    // The cache keeps what Zig compiled, which is no package: each package vendored
    // is taken out of it, extracted or archived.
    const packages = try std.Io.Dir.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p" });
    var vendored = try f.tmp.dir.openDir(f.io, "app/zig-pkg", .{ .iterate = true });
    defer vendored.close(f.io);
    var count: usize = 0;
    var entries = vendored.iterate();
    while (try entries.next(f.io)) |entry| {
        count += 1;
        try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, entry.name }));
        try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{entry.name}) }));
    }
    try std.testing.expect(count >= 3);
    // No remote: the fixtures' URLs are files that are no longer there.
    for ([_][]const u8{ "a", "b", "c1", "c2", "tl" }) |dir| try f.tmp.dir.deleteTree(f.io, dir);
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "total 3") != null);
    // The development build, with its tool, configures from zig-pkg alone.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "dev", "-l" })));
}

test "an offline run builds what is here, and names what is not before anything is built" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b") }), &.{ "a", "b" }, main_ab);
    const built = try f.bay("app", &.{ "--offline", "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "total 3") != null);
    // Two packages that are nowhere here, and on no network the run may ask: both are named.
    const pins = ".one = .{ .url = \"http://127.0.0.1:9/one.tar.gz\", .hash = \"one-0.1.0-AAAA\" }, .two = .{ .url = \"git+http://127.0.0.1:9/two#5d2a92141f0298d76dc5fd602526d55a62b4e11a\", .hash = \"two-0.1.0-AAAA\" },";
    try f.package("apart", "apart", "0.1.0", pins, &.{}, "");
    try f.env.put("BAY_OFFLINE", "1");
    const missing = try f.bay("apart", &.{"build"});
    try std.testing.expect(refused(missing));
    for ([_][]const u8{ "one-0.1.0-AAAA is not here: http://127.0.0.1:9/one.tar.gz", "two-0.1.0-AAAA is not here", "packages are not on this machine" }) |said| try std.testing.expect(std.mem.find(u8, missing.stderr, said) != null);
    try std.testing.expect(std.mem.find(u8, missing.stderr, "fetching") == null);
    // What asks a network whatever is here is refused by its name.
    const audited = try f.bay("app", &.{"audit"});
    try std.testing.expect(refused(audited));
    try std.testing.expect(std.mem.find(u8, audited.stderr, "bay audit asks a network") != null);
    // The command line stands before the variable, whose value bay reads or refuses.
    try std.testing.expect(std.mem.find(u8, (try f.bay("apart", &.{ "--no-offline", "build" })).stderr, "is not here") == null);
    try f.env.put("BAY_OFFLINE", "perhaps");
    try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{"list"})).stderr, "BAY_OFFLINE is 1 or 0") != null);
}

test "a package archived under one top directory, with a package nested by path, is fetched as Zig builds it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const hash = try underOneTop(&f, "\"\"");
    const pin = try f.a.print(".t = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ try Fixture.fileUrl(f.a, try std.Io.Dir.path.join(f.a, &.{ f.root, "t.tar" })), hash });
    try f.application("app", pin, &.{"t"}, t_main);
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "t 1.0.0") != null);
}

/// As a forge serves a commit: package t's files under one directory, `t-1.0`, in `t.tar`, with
/// a package of its own inside taken by a relative path, as ghostty takes its pkg/. Its hash,
/// the hash Zig gives the package: its files', the directory's as the archive's. Taken in the
/// tests' cache, whose build runner is built already (a cache of its own builds it again, past
/// the watchdog on a hosted runner); the package is then taken out of the cache.
/// `paths` is the package's manifest's, as it writes them.
fn underOneTop(f: *Fixture, paths: []const u8) ![]const u8 {
    try f.package("t-1.0/sub", "sub", "0.1.0", "", &.{}, "pub const n = 1;");
    try f.package("t-1.0", "t", "1.0.0", ".sub = .{ .path = \"sub\" },", &.{"sub"}, "pub const version = \"1.0.0\"; pub const n = @import(\"sub\").n;");
    try f.write("t-1.0", "build.zig.zon", try f.a.print(".{{ .name = .t, .version = \"1.0.0\", .fingerprint = 0x{x}, .paths = .{{ {s} }}, .dependencies = .{{ .sub = .{{ .path = \"sub\" }} }} }}\n", .{ fixture.fingerprint("t"), paths }));
    var archive_file = try f.tmp.dir.createFile(f.io, "t.tar", .{});
    var buffer: [4096]u8 = undefined;
    var file_writer = archive_file.writer(f.io, &buffer);
    var archive: std.tar.Writer = .{ .underlying_writer = &file_writer.interface };
    try archive.setRoot("t-1.0");
    for (t_files) |name| {
        try archive.writeFileBytes(name, try f.tmp.dir.readFileAlloc(f.io, try std.Io.Dir.path.join(f.a, &.{ "t-1.0", name }), f.a, .limited(1 << 16)), .{});
    }
    try archive.finishPedantically();
    try file_writer.interface.flush();
    archive_file.close(f.io);
    const hashed = try std.process.run(f.a, f.io, .{ .argv = &.{ options.zig, "fetch", try std.Io.Dir.path.join(f.a, &.{ f.root, "t-1.0" }) }, .environ_map = &f.env });
    try std.testing.expect(succeeded(hashed));
    const hash = std.mem.trim(u8, hashed.stdout, "\r\n");
    const packages = try std.Io.Dir.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p" });
    try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, hash }));
    try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{hash}) }));
    return hash;
}

const t_files = [_][]const u8{ "build.zig", "build.zig.zon", "src/root.zig", "sub/build.zig", "sub/build.zig.zon", "sub/src/root.zig" };

const t_main = "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"t {s}\\n\", .{@import(\"t\").version}); }";

test "bay add of an archive under one top directory keeps it in Zig's store as Zig's build reads it, by its name, with nothing left to fetch" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const hash = try underOneTop(&f, "\"\"");
    const url = try Fixture.fileUrl(f.a, try std.Io.Dir.path.join(f.a, &.{ f.root, "t.tar" }));
    try f.application("app", "", &.{}, "pub fn main() void {}");
    const added = try f.bay("app", &.{ "add", url });
    try std.testing.expect(succeeded(added));
    try std.testing.expect(std.mem.find(u8, try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 16)), hash) != null);
    // The archive gone: the build reads the entry bay add kept, by its name, as it hashes it.
    // bay wrote it (zig_store.zig); `zig fetch` of the archive outside a project keeps the files
    // under `t-1.0/` in it, which every build refuses ("hash mismatch").
    try f.tmp.dir.deleteFile(f.io, "t.tar");
    try f.application("app", try f.a.print(".t = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ url, hash }), &.{"t"}, t_main);
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "t 1.0.0") != null);
}

test "an entry in Zig's store whose content is not its name is named where bay reads it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const hash = try underOneTop(&f, "\"\"");
    // The entry `zig fetch` of t.tar keeps: the files under `<hash>/t-1.0/`, one directory
    // deeper than the hash's.
    const entry = try std.Io.Dir.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p", try f.a.print("{s}.tar.gz", .{hash}) });
    {
        var file = try Io.Dir.cwd().createFile(f.io, entry, .{});
        defer file.close(f.io);
        var buffer: [4096]u8 = undefined;
        var file_writer = file.writer(f.io, &buffer);
        const window = try f.a.alloc(u8, std.compress.flate.max_window_len);
        var compress: std.compress.flate.Compress = try .init(&file_writer.interface, window, .gzip, .default);
        var archive: std.tar.Writer = .{ .underlying_writer = &compress.writer, .prefix = try f.a.print("{s}/t-1.0", .{hash}) };
        for (t_files) |name| try archive.writeFileBytes(name, try f.tmp.dir.readFileAlloc(f.io, try std.Io.Dir.path.join(f.a, &.{ "t-1.0", name }), f.a, .limited(1 << 16)), .{});
        try compress.finish();
        try file_writer.interface.flush();
    }
    try f.tmp.dir.deleteFile(f.io, "t.tar");
    const url = try Fixture.fileUrl(f.a, try std.Io.Dir.path.join(f.a, &.{ f.root, "t.tar" }));
    try f.application("app", try f.a.print(".t = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ url, hash }), &.{"t"}, t_main);
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(!succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, try f.a.print("{s} holds a package whose content hashes to", .{entry})) != null);
    try std.testing.expect(std.mem.find(u8, built.stderr, try f.a.print("not {s}, its name", .{hash})) != null);
}

test "a lazy pin with no manifest is not fetched to resolve, as it pins nothing to select" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // Files with no build.zig.zon, as a machine image is (preflight pins Alpine's root
    // file system lazily for its riscv64 machine): Zig names such a hash N-V-. Its archive
    // is gone and so is Zig's copy, so a fetch fails; a build that never asks for it must
    // not need it. Before, resolution fetched every pin it reached, so any host that could
    // not unpack such an archive (Windows refuses its symlinks without the privilege)
    // could build nothing that reached it.
    try f.tmp.dir.createDirPath(f.io, "image/etc");
    try f.write("image", "etc/os-release", "NAME=image\n");
    const hashed = try std.process.run(f.a, f.io, .{ .argv = &.{ options.zig, "fetch", try std.Io.Dir.path.join(f.a, &.{ f.root, "image" }) }, .environ_map = &f.env });
    try std.testing.expect(succeeded(hashed));
    const hash = std.mem.trim(u8, hashed.stdout, "\r\n");
    try std.testing.expect(std.mem.startsWith(u8, hash, "N-V-"));
    const packages = try std.Io.Dir.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p" });
    try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, hash }));
    try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{hash}) }));
    const pin = try f.a.print(".image = .{{ .url = \"{s}\", .hash = \"{s}\", .lazy = true }},", .{ try Fixture.fileUrl(f.a, try std.Io.Dir.path.join(f.a, &.{ f.root, "image.tar.gz" })), hash });
    try f.application("app", pin, &.{}, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"built without the image\\n\", .{}); }");
    const built = try f.bay("app", &.{ "build", "run" });
    if (!succeeded(built)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "built without the image") != null);
}

test "an upstream with no manifest is known by its key and tag: outdated compares its tags, licenses and tree name it, audit says what it cannot read" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // Headers in a repository with no build.zig.zon, released by tag, as a C library is.
    // Before, Zig's hash alone named it (`N-V-…`), and outdated said every package was at
    // its newest release.
    try f.tmp.dir.createDirPath(f.io, "headers/include");
    try f.write("headers", "include/h.h", "#define H 1\n");
    try f.write("headers", "LICENSE", "MIT License\n\nPermission is hereby granted, free of charge, to any person obtaining a copy\nof this software and associated documentation files (the \"Software\"), to deal in the Software without restriction\n");
    for ([_][]const []const u8{ &.{ "git", "init", "--quiet", "--initial-branch=main" }, &.{ "git", "add", "." }, &.{ "git", "commit", "--quiet", "-m", "1.0.0" }, &.{ "git", "tag", "v1.0.0" } }) |argv|
        try std.testing.expect(succeeded(try f.run("headers", argv)));
    // Files whose URL names no tag: what bay cannot compare it names.
    try f.tmp.dir.createDirPath(f.io, "blob");
    try f.write("blob", "data.txt", "blob\n");
    try f.application("app", try f.pin("blob", "blob"), &.{}, "pub fn main() void {}");
    const url = try f.a.print("git+file://{s}{s}", .{ if (f.root[0] == '/') "" else "/", try std.mem.replaceOwned(u8, f.a, try std.Io.Dir.path.join(f.a, &.{ f.root, "headers" }), "\\", "/") });
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", "--name", "headers", try f.a.print("{s}#v1.0.0", .{url}) })));
    // A release after it, and a pre-release, which is none.
    for ([_][]const u8{ "v1.1.0", "v1.2.0-rc1" }) |tag| {
        try f.write("headers", "include/h.h", try f.a.print("#define H \"{s}\"\n", .{tag}));
        for ([_][]const []const u8{ &.{ "git", "commit", "--quiet", "-am", tag }, &.{ "git", "tag", tag } }) |argv|
            try std.testing.expect(succeeded(try f.run("headers", argv)));
    }
    const outdated = try f.bay("app", &.{"outdated"});
    try std.testing.expect(succeeded(outdated));
    try std.testing.expect(std.mem.find(u8, outdated.stdout, "headers v1.0.0 -> v1.1.0 (an upstream with no manifest)") != null);
    // A series retrofit applies over it, kept in patches/<key>: outdated counts it.
    try f.tmp.dir.createDirPath(f.io, "app/patches/headers");
    for ([_][]const u8{ "0001-a.patch", "0002-b.patch" }) |name| try f.write("app/patches/headers", name, "--- a/include/h.h\n+++ b/include/h.h\n");
    try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{"outdated"})).stdout, "headers v1.0.0 + 2 patches -> v1.1.0 (an upstream with no manifest; retrofit applies its patches to the new tag only if each still applies exactly)") != null);
    try std.testing.expect(std.mem.find(u8, outdated.stderr, "not checked: blob (its URL names no tag)") != null);
    try std.testing.expect(std.mem.find(u8, outdated.stderr, "every package is at its newest release") == null);
    const licenses = try f.bay("app", &.{"licenses"});
    try std.testing.expect(succeeded(licenses));
    try std.testing.expect(std.mem.find(u8, licenses.stdout, "headers v1.0.0  MIT\n") != null);
    try std.testing.expect(std.mem.find(u8, licenses.stdout, "blob  no license found\n") != null);
    try std.testing.expect(std.mem.find(u8, licenses.stdout, "N-V-") == null);
    const tree = try f.bay("app", &.{"tree"});
    try std.testing.expect(succeeded(tree));
    try std.testing.expect(std.mem.find(u8, tree.stdout, "  headers v1.0.0 N-V-") != null);
    // Neither is on GitHub, whose advisories bay reads, and one has no version to match.
    const audit = try f.bay("app", &.{"audit"});
    try std.testing.expect(succeeded(audit));
    try std.testing.expect(std.mem.find(u8, audit.stderr, "not read for headers") != null);
    try std.testing.expect(std.mem.find(u8, audit.stderr, "no version to match advisories against: blob (its URL names no tag)") != null);
}

test "a build, a fetch and a vendoring each fill zig-pkg from the machine's one copy of a package, and so does bay what it reads" {
    // The tests' own disk makes clones there (APFS); elsewhere it need not.
    if (@import("builtin").target.os.tag != .macos) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("lib", "lib", "0.1.0", "", &.{}, "pub const lib = true;");
    // No manifest: only Zig reads it, and only from zig-pkg.
    try f.tmp.dir.createDirPath(f.io, "plain");
    try f.write("plain", "said", "plain");
    const lib = try f.pin("lib", "lib");
    const plain = try f.pin("plain", "plain");
    try f.package("app", "app", "0.1.0", try f.a.print("{s} {s}", .{ lib, plain }), &.{}, "");
    try f.write("app", "build.zig",
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.dependency("lib", .{}).module("lib");
        \\    b.getInstallStep().dependOn(&b.addInstallFile(b.dependency("plain", .{}).path("said"), "said").step);
        \\}
        \\
    );
    const Held = struct { hash: []const u8, file: []const u8 };
    const held = [_]Held{ .{ .hash = hashIn(lib), .file = "src/root.zig" }, .{ .hash = hashIn(plain), .file = "said" } };
    for ([_][]const u8{ "build", "fetch", "vendor" }) |command| {
        try f.tmp.dir.deleteTree(f.io, "app/zig-pkg");
        try std.testing.expect(succeeded(try f.bay("app", &.{command})));
        for (held) |one| std.testing.expect(try f.cloned("app/zig-pkg", one.hash, one.file)) catch |err| {
            std.debug.print("bay {s} left {s} to Zig\n", .{ command, one.hash });
            return err;
        };
    }
    try std.testing.expect(try f.cloned("app/.zig-cache/bay/packages", held[0].hash, held[0].file));
}

/// The hash in `pin`, a dependency entry of the fixture's.
fn hashIn(pin: []const u8) []const u8 {
    const at = std.mem.find(u8, pin, ".hash = \"").? + ".hash = \"".len; // safe: `Fixture.pin` writes one
    return pin[at..][0..std.mem.findScalar(u8, pin[at..], '"').?]; // safe: and closes it
}

test "a dependency's lazy pin with no manifest is never fetched: the development build configures, fetches and vendors without it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // A host whose builds never ask for the image must never unpack it; its pin fails
    // every fetch, so one would show.
    const image_hash = try imageWithoutLink(&f);
    const t_hash = try developedWithImage(&f, image_hash);
    try std.testing.expect(succeeded(try f.bay("app", &.{ "dev", "-l" })));
    try std.testing.expect(succeeded(try f.bay("app", &.{"fetch"})));
    try std.testing.expect(succeeded(try f.bay("app", &.{"vendor"})));
    // What the builds take is vendored, `t` among it; the image they never ask for is not.
    try f.tmp.dir.access(f.io, try std.Io.Dir.path.join(f.a, &.{ "app", "zig-pkg", t_hash }), .{});
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, try std.Io.Dir.path.join(f.a, &.{ "app", "zig-pkg", image_hash }), .{}));
}

test "bay vendor --all-hosts vendors what a build on any host may ask for, or refuses by name a link this account may not make" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // Where this account can make the image's link, Zig hashes it and every host's bundle
    // holds it; where it cannot, nothing can unpack the image here, and its pin is one
    // no fetch satisfies.
    try writeImage(&f, "image.tar");
    const probed = try std.process.run(f.a, f.io, .{ .argv = &.{ options.zig, "fetch", try std.Io.Dir.path.join(f.a, &.{ f.root, "image.tar" }) }, .environ_map = &f.env });
    const links = succeeded(probed);
    if (!links) try std.testing.expect(std.mem.find(u8, probed.stderr, "unable to create symlink from 'bin/sh' to 'busybox': PermissionDenied") != null);
    const image_hash = if (links) std.mem.trim(u8, probed.stdout, "\r\n") else try imageWithoutLink(&f);
    const t_hash = try developedWithImage(&f, image_hash);
    // This host's packages: `t`, and not the image its builds never ask for.
    const this_host = try f.bay("app", &.{"vendor"});
    if (!succeeded(this_host)) std.debug.print("{s}\n", .{this_host.stderr});
    try std.testing.expect(succeeded(this_host));
    try f.tmp.dir.access(f.io, try std.Io.Dir.path.join(f.a, &.{ "app", "zig-pkg", t_hash }), .{});
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, try std.Io.Dir.path.join(f.a, &.{ "app", "zig-pkg", image_hash }), .{}));
    const all_hosts = try f.bay("app", &.{ "vendor", "--all-hosts" });
    if (links) {
        if (!succeeded(all_hosts)) std.debug.print("{s}\n", .{all_hosts.stderr});
        try std.testing.expect(succeeded(all_hosts));
        try f.tmp.dir.access(f.io, try std.Io.Dir.path.join(f.a, &.{ "app", "zig-pkg", image_hash }), .{});
    } else {
        // Refused by the package's name and the link's, with the right it needs, and not
        // buried under Zig's note for every link.
        try std.testing.expect(!succeeded(all_hosts));
        try std.testing.expect(std.mem.find(u8, all_hosts.stderr, "t, with every package below it, lazy ones included, holds a link this account may not make, from 'bin/sh' to 'busybox'") != null);
        try std.testing.expect(std.mem.find(u8, all_hosts.stderr, "SeCreateSymbolicLinkPrivilege") != null);
        try std.testing.expect(std.mem.find(u8, all_hosts.stderr, "unable to create symlink") == null);
    }
}

test "an override with a directory builds the local checkout wherever the graph pins the package" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const manifest = try overridden(&f);
    try f.package("local", "c", "0.1.1", "", &.{}, "pub const version = \"local\"; " ++ shared);
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .overrides = .{{ .c = .{{ .path = \"../local\" }} }} }}\n", .{manifest}));
    const local = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(local));
    try std.testing.expect(std.mem.find(u8, local.stderr, "a sees local, b sees local") != null);
}

test "an override with a revision builds it, below what the graph pins, because the package says so" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const manifest = try overridden(&f);
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .overrides = .{{ {s} }} }}\n", .{ manifest, try f.pin("c", "c1") }));
    const older = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(older));
    try std.testing.expect(std.mem.find(u8, older.stderr, "a sees 0.1.0, b sees 0.1.0") != null);
}

/// A manifest's fields after its name and fingerprint, each named by what it tries. Zig 0.17.1
/// hashes each of these packages, whose tree is `hashed_tree`.
const hashed_manifests = [_][2][]const u8{
    .{ "plain names", ".version = \"1.2.3\", .paths = .{ \"build.zig.zon\", \"src\" }" },
    .{ "a directory with a trailing slash, as ghostty's zig_js has it", ".version = \"0.0.0\", .minimum_zig_version = \"0.15.1\", .paths = .{ \"src/\", \"build.zig.zon\", \"notes.md\" }, .dependencies = .{}" },
    .{ "a file with a trailing slash", ".version = \"1.2.3\", .paths = .{ \"build.zig.zon\", \"notes.md/\" }" },
    .{ "a leading ./", ".version = \"1.2.3\", .paths = .{ \"./build.zig.zon\", \"./src/deep\" }" },
    .{ "doubled and repeated slashes", ".version = \"1.2.3\", .paths = .{ \"build.zig.zon\", \"src//deep///\" }" },
    .{ "a . part", ".version = \"1.2.3\", .paths = .{ \"build.zig.zon\", \"src/./deep/.\" }" },
    .{ "a .. part", ".version = \"1.2.3\", .paths = .{ \"build.zig.zon\", \"src/../docs\" }" },
    .{ "a path out of the package", ".version = \"1.2.3\", .paths = .{ \"build.zig.zon\", \"../src\" }" },
    .{ "an absolute path", ".version = \"1.2.3\", .paths = .{ \"build.zig.zon\", \"/src\" }" },
    .{ "a name a directory only begins with", ".version = \"1.2.3\", .paths = .{ \"build.zig.zon\", \"sr\", \"src/de\" }" },
    .{ "the root as nothing", ".version = \"1.2.3\", .paths = .{\"\"}" },
    .{ "the root as .", ".version = \"1.2.3\", .paths = .{\".\"}" },
    .{ "the root as ./", ".version = \"1.2.3\", .paths = .{\"./\"}" },
    .{ "the root through ..", ".version = \"1.2.3\", .paths = .{\"src/..\"}" },
    .{ "one path twice", ".version = \"1.2.3\", .paths = .{ \"build.zig.zon\", \"src\", \"src/\" }" },
    .{ "an escape in a path", ".version = \"1.2.3\", .paths = .{ \"build.zig.zon\", \"s\\x72c/\" }" },
    .{ "a quoted field name", ".version = \"1.2.3\", .@\"paths\" = .{ \"build.zig.zon\", \"src/\" }" },
    .{ "a manifest its paths leave out", ".version = \"1.2.3\", .paths = .{\"src/\"}" },
    .{ "a version with a prerelease and a build", ".version = \"1.2.3-dev.4+ab\", .paths = .{\"\"}" },
    .{ "fields Zig does not know", ".version = \"1.2.3\", .paths = .{\"\"}, .zig_version = 17, .retracted = 'r', .dev_dependencies = 3" },
    .{ "a dependency of a field Zig does not know, one lazy and one with no hash", ".version = \"1.2.3\", .paths = .{\"\"}, .dependencies = .{ .x = .{ .path = \"x\", .tag = 1.5, .lazy = true }, .y = .{ .url = \"https://example.org/y.tar.gz\" } }" },
};

const hashed_tree = [_][]const u8{ "notes.md", "src/root.zig", "src/deep/leaf.zig", "docs/guide.md" };

test "a package is named as the real Zig names it, whatever form its manifest writes its paths in" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    for (hashed_manifests, 0..) |case, index| {
        const dir = try f.a.print("hashed-{d}", .{index});
        for (hashed_tree) |path| {
            try f.tmp.dir.createDirPath(f.io, try std.Io.Dir.path.join(f.a, &.{ dir, std.Io.Dir.path.dirnamePosix(path) orelse "" }));
            try f.write(dir, path, path);
        }
        try f.write(dir, "build.zig.zon", try f.a.print(".{{ .name = .demo, .fingerprint = 0x{x}, {s} }}\n", .{ fixture.fingerprint("demo"), case[1] }));
        const root = try std.Io.Dir.path.join(f.a, &.{ f.root, dir });
        const fetched = try f.run(".", &.{ options.zig, "fetch", root });
        errdefer std.debug.print("{s}\n{s}", .{ case[0], fetched.stderr });
        try std.testing.expect(succeeded(fetched));
        const named = try zig_store.hashTree(f.io, f.a, root);
        try std.testing.expectEqualStrings(std.mem.trim(u8, fetched.stdout, "\r\n"), named.hash);
        // What is left of the tree is what Zig hashed: named again, its name is the same, but
        // where its manifest is itself left out.
        if (!std.mem.eql(u8, case[0], "a manifest its paths leave out")) try std.testing.expect(try zig_store.holds(f.io, f.a, root, named.hash));
    }
}

test "bay add keeps every file a package's paths name with a trailing slash, under the hash Zig gives it, and a build takes it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const hash = try underOneTop(&f, "\"src/\", \"sub/\", \"./build.zig\", \"build.zig.zon\"");
    const url = try Fixture.fileUrl(f.a, try std.Io.Dir.path.join(f.a, &.{ f.root, "t.tar" }));
    try f.application("app", "", &.{}, "pub fn main() void {}");
    const added = try f.bay("app", &.{ "add", url });
    errdefer std.debug.print("{s}", .{added.stderr});
    try std.testing.expect(succeeded(added));
    try std.testing.expect(std.mem.find(u8, try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 16)), hash) != null);
    // The entry holds each file the archive held, read as Zig reads it, and is its name.
    {
        var entry = try Io.Dir.cwd().openFile(f.io, try std.Io.Dir.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p", try f.a.print("{s}.tar.gz", .{hash}) }), .{});
        defer entry.close(f.io);
        var buffer: [4096]u8 = undefined;
        var reader = entry.reader(f.io, &buffer);
        var gunzip: std.compress.flate.Decompress = .init(&reader.interface, .gzip, try f.a.alloc(u8, std.compress.flate.max_window_len));
        var out = try f.tmp.dir.createDirPathOpen(f.io, "entry", .{});
        defer out.close(f.io);
        try std.tar.extract(f.io, out, &gunzip.reader, .{});
        for (t_files) |name| try out.access(f.io, try std.Io.Dir.path.join(f.a, &.{ hash, name }), .{});
        try std.testing.expect(try zig_store.holds(f.io, f.a, try std.Io.Dir.path.join(f.a, &.{ f.root, "entry", hash }), hash));
    }
    // The archive gone, bay and Zig's build read that entry.
    try f.tmp.dir.deleteFile(f.io, "t.tar");
    try f.application("app", try f.a.print(".t = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ url, hash }), &.{"t"}, t_main);
    const built = try f.bay("app", &.{ "build", "run" });
    errdefer std.debug.print("{s}", .{built.stderr});
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "t 1.0.0") != null);
}

/// The fixture's repositories, each served as a forge serves one over http, by git's own `upload-pack`, from this
/// machine's loopback address.
const GitServer = struct {
    f: *Fixture,
    /// What its gits are run with: a copy, since a test changes the fixture's while this answers.
    env: std.process.Environ.Map,
    listener: Io.net.Server,
    /// How many of the first connections are held open with no whole answer: the first is sent
    /// nothing, the second the start of one, and so in turn.
    silent: usize = 0,
    /// How many of the first connections are taken before any is answered: requests that must be
    /// under way at once.
    gathers: usize = 0,
    /// The authorization a request must have, where the repositories are private; any other is
    /// answered 401, and counted.
    authorization: ?[]const u8 = null,
    unauthorized: std.atomic.Value(usize) = .init(0),
    /// How many packs git asked for, and how many anyone else did: Zig's fetch, as bay itself asks
    /// for the listing alone.
    git: std.atomic.Value(usize) = .init(0),
    others: std.atomic.Value(usize) = .init(0),
    /// How many connections are taken.
    taken: std.atomic.Value(usize) = .init(0),
    /// Set by `stop`, before it cancels.
    stopping: std.atomic.Value(bool) = .init(false),

    fn init(f: *Fixture) !GitServer {
        return .{ .f = f, .env = try f.env.clone(f.a), .listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(f.io, .{}) };
    }

    /// The repository in the fixture's directory `name`.
    fn url(s: *GitServer, name: []const u8) ![]const u8 {
        return s.f.a.print("git+http://127.0.0.1:{d}/{s}", .{ s.listener.socket.address.getPort(), name });
    }

    /// Ends `serve`, begun as `serving`. A cancel that reaches it as it reads or writes comes out as
    /// that read's or write's own failure, which `serve` takes for a client that hung up, and no
    /// second one follows: what it looks at before it takes another connection is `stopping`.
    fn stop(s: *GitServer, serving: *Io.Future(anyerror!void)) void {
        s.stopping.store(true, .release);
        serving.cancel(s.f.io) catch {};
    }

    /// Answers until stopped (`stop`).
    fn serve(s: *GitServer) anyerror!void {
        const io = s.f.io;
        var held: std.ArrayList(Io.net.Stream) = .empty;
        defer for (held.items) |stream| stream.close(io);
        var gathered: [8]Io.net.Stream = undefined;
        for (gathered[0..s.gathers]) |*stream| stream.* = try s.listener.accept(io);
        for (gathered[0..s.gathers]) |stream| {
            defer stream.close(io);
            try s.answer(stream);
        }
        while (!s.stopping.load(.acquire)) {
            const stream = try s.listener.accept(io);
            _ = s.taken.fetchAdd(1, .monotonic);
            if (held.items.len < s.silent) {
                try held.append(std.heap.page_allocator, stream);
                if (held.items.len % 2 == 1) continue;
                var out: [256]u8 = undefined;
                var writer = stream.writer(io, &out);
                writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-type: application/x-git-upload-pack-advertisement\r\ncontent-length: 1000\r\n\r\n000eversion 2\n") catch continue;
                writer.interface.flush() catch continue;
                continue;
            }
            defer stream.close(io);
            // One that hangs up is asked again by whoever it was, or fails there.
            s.answer(stream) catch |err| if (err == error.Canceled) return err;
        }
    }

    fn answer(s: *GitServer, stream: Io.net.Stream) !void {
        const io = s.f.io;
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var in: [16 * 1024]u8 = undefined;
        var out: [16 * 1024]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try http.receiveHead();
        var headers = request.iterateHeaders();
        var git = false;
        var protocol: ?[]const u8 = null;
        var admitted = s.authorization == null;
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) if (s.authorization) |wanted| {
                admitted = std.mem.eql(u8, header.value, wanted);
            };
            if (std.ascii.eqlIgnoreCase(header.name, "user-agent")) git = std.mem.startsWith(u8, header.value, "git/");
            if (std.ascii.eqlIgnoreCase(header.name, "git-protocol")) protocol = try a.dupe(u8, header.value);
        }
        if (!admitted) {
            _ = s.unauthorized.fetchAdd(1, .monotonic);
            return request.respond("", .{ .status = .unauthorized, .keep_alive = false, .extra_headers = &.{.{ .name = "www-authenticate", .value = "Basic realm=\"private\"" }} });
        }
        const listing = request.head.method == .GET;
        const target = request.head.target[1..];
        const repository = try std.Io.Dir.path.join(a, &.{ s.f.root, target[0 .. std.mem.findScalar(u8, target, '/') orelse target.len] });
        if (!listing) _ = (if (git) &s.git else &s.others).fetchAdd(1, .monotonic);
        var environ = try s.env.clone(a);
        _ = environ.swapRemove("GIT_PROTOCOL");
        if (protocol) |asked| try environ.put("GIT_PROTOCOL", asked);
        var child = try std.process.spawn(io, .{
            .argv = if (listing) &.{ "git", "upload-pack", "--stateless-rpc", "--http-backend-info-refs", repository } else &.{ "git", "upload-pack", "--stateless-rpc", repository },
            .environ_map = &environ,
            .stdin = .pipe,
            .stdout = .pipe,
        });
        defer child.kill(io);
        if (!listing) {
            var buffer: [4096]u8 = undefined;
            const body = try (try request.readerExpectContinue(&buffer)).allocRemaining(a, .limited(1 << 20));
            try child.stdin.?.writeStreamingAll(io, body); // safe: stdin is piped
        }
        child.stdin.?.close(io); // safe: stdin is piped
        child.stdin = null;
        var buffer: [4096]u8 = undefined;
        var said = child.stdout.?.readerStreaming(io, &buffer); // safe: stdout is piped
        const answered = try said.interface.allocRemaining(a, .limited(1 << 24));
        const kind = if (listing) "application/x-git-upload-pack-advertisement" else "application/x-git-upload-pack-result";
        // As git's own http-backend answers one that asks for no version of the protocol.
        const preface = if (listing and protocol == null) "001e# service=git-upload-pack\n0000" else "";
        try request.respond(try std.mem.concat(a, u8, &.{ preface, answered }), .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = kind }} });
    }
};

/// Package `lib` in a repository with a release, `v1.0.0`, whose attributes ask git for other line
/// endings than it stores, and a commit after it: the release's commit.
fn released(f: *Fixture) ![]const u8 {
    try f.package("lib", "lib", "1.0.0", "", &.{}, "pub const version = \"1.0.0\";\n");
    try f.write("lib", ".gitattributes", "* text eol=crlf\n");
    try f.write("lib", "run.sh", "#!/bin/sh\n");
    for ([_][]const []const u8{
        &.{ "git", "init", "--quiet", "--initial-branch=main" },
        &.{ "git", "add", "." },
        &.{ "git", "update-index", "--chmod=+x", "run.sh" },
        &.{ "git", "commit", "--quiet", "-m", "1.0.0" },
        &.{ "git", "tag", "-a", "v1.0.0", "-m", "1.0.0" },
        &.{ "git", "commit", "--quiet", "--allow-empty", "-m", "after" },
    }) |argv| try std.testing.expect(succeeded(try f.run("lib", argv)));
    const commit = try f.run("lib", &.{ "git", "rev-parse", "v1.0.0^{commit}" });
    try std.testing.expect(succeeded(commit));
    return std.mem.trim(u8, commit.stdout, "\r\n");
}

const lib_main = "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"lib {s}\\n\", .{@import(\"lib\").version}); }";

/// Zig's cache with no package in it, and `dir` with none unpacked.
fn forget(f: *Fixture, dir: []const u8) !void {
    try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p" }));
    for ([_][]const u8{ "zig-pkg", ".zig-cache" }) |name| try f.tmp.dir.deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ dir, name }));
}

/// A PATH with no git on it. On a Mac it leads to the two programs Zig asks for the system's SDK:
/// where it finds none, Zig compiles for another target, its own Maker first.
fn gitless(f: *Fixture) ![]const u8 {
    try f.tmp.dir.createDirPath(f.io, "gitless");
    if (@import("builtin").target.os.tag == .macos) for ([_][]const u8{ "xcode-select", "xcrun" }) |name| {
        try f.tmp.dir.symLink(f.io, try std.Io.Dir.path.join(f.a, &.{ "/usr/bin", name }), try std.Io.Dir.path.join(f.a, &.{ "gitless", name }), .{});
    };
    return std.Io.Dir.path.join(f.a, &.{ f.root, "gitless" });
}

/// The fixture reaching its loopback server from Zig too, whose fetch goes around no proxy.
fn unproxied(f: *Fixture) void {
    for ([_][]const u8{ "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy" }) |name| _ = f.env.swapRemove(name);
}

test "a pin at a commit over http is fetched with git, its files as git stores them, under the hash Zig gives it, and by Zig where there is no git" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    unproxied(&f);
    const commit = try released(&f);
    var server: GitServer = try .init(&f);
    defer server.listener.deinit(f.io);
    var serving = try f.io.concurrent(GitServer.serve, .{&server});
    defer server.stop(&serving);
    const at = try server.url("lib");
    const pinned = try f.a.print("{s}?ref=v1.0.0#{s}", .{ at, commit });
    // What Zig itself makes of the commit.
    const by_zig = try f.run(".", &.{ options.zig, "fetch", pinned });
    try std.testing.expect(succeeded(by_zig));
    const hash = std.mem.trim(u8, by_zig.stdout, "\r\n");
    try std.testing.expect(server.others.load(.monotonic) != 0);

    // Added by its tag, by its commit, by a branch and by none, which is its newest release:
    // recorded as Zig records each, with the hash Zig gives it.
    const head = std.mem.trim(u8, (try f.run("lib", &.{ "git", "rev-parse", "HEAD" })).stdout, "\r\n");
    server.others.store(0, .monotonic);
    for ([_][2][]const u8{
        .{ try f.a.print("{s}#v1.0.0", .{at}), pinned },
        .{ try f.a.print("{s}#{s}", .{ at, commit }), try f.a.print("{s}#{s}", .{ at, commit }) },
        .{ try f.a.print("{s}#main", .{at}), try f.a.print("{s}?ref=main#{s}", .{ at, head }) },
        .{ at, pinned },
    }) |case| {
        try f.application("app", "", &.{"lib"}, lib_main);
        try forget(&f, "app");
        try std.testing.expect(succeeded(try f.bay("app", &.{ "add", case[0] })));
        const manifest = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
        try std.testing.expect(std.mem.find(u8, manifest, try f.a.print("\"{s}\"", .{case[1]})) != null);
        try std.testing.expect(std.mem.find(u8, manifest, try f.a.print("\"{s}\"", .{hash})) != null);
    }
    // Pinned and in no cache, it is built from what git brings.
    try f.application("app", try f.a.print(".lib = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ pinned, hash }), &.{"lib"}, lib_main);
    try forget(&f, "app");
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "lib 1.0.0") != null);
    try std.testing.expectEqual(0, server.others.load(.monotonic));

    // A pin of other content is Zig's to refuse, and bay says why it is asked.
    const other = try f.a.dupe(u8, hash);
    other[other.len - 1] = if (other[other.len - 1] == 'A') 'B' else 'A';
    try f.application("other", try f.a.print(".lib = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ pinned, other }), &.{"lib"}, lib_main);
    try forget(&f, "other");
    const mismatched = try f.bay("other", &.{"build"});
    try std.testing.expect(refused(mismatched));
    try std.testing.expect(std.mem.find(u8, mismatched.stderr, try f.a.print("git's copy of it hashes to {s}; Zig fetches it", .{hash})) != null);
    try std.testing.expect(server.others.load(.monotonic) != 0);

    // With no git here Zig fetches it, as it always could. The server's git is the machine's.
    var bare = try f.env.clone(f.a);
    try bare.put("PATH", try gitless(&f));
    server.others.store(0, .monotonic);
    server.git.store(0, .monotonic);
    try forget(&f, "app");
    const without = try std.process.run(f.a, f.io, .{ .argv = &.{ f.bay_path, "build", "run" }, .cwd = .{ .path = try std.Io.Dir.path.join(f.a, &.{ f.root, "app" }) }, .environ_map = &bare });
    try std.testing.expect(succeeded(without));
    try std.testing.expect(std.mem.find(u8, without.stderr, "lib 1.0.0") != null);
    try std.testing.expect(server.others.load(.monotonic) != 0);
    try std.testing.expectEqual(0, server.git.load(.monotonic));

    // With no release, one named by neither is pinned at the head.
    try std.testing.expect(succeeded(try f.run("lib", &.{ "git", "tag", "-d", "v1.0.0" })));
    try f.application("app", "", &.{"lib"}, lib_main);
    try forget(&f, "app");
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", at })));
    const manifest = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    try std.testing.expect(std.mem.find(u8, manifest, try f.a.print("\"{s}#{s}\"", .{ at, head })) != null);
}

test "packages are asked of the mirror that stands for their host, pinned at their own, and one that is not what its pin says is not left to Zig" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const commit = try released(&f);
    var server: GitServer = try .init(&f);
    defer server.listener.deinit(f.io);
    var serving = try f.io.concurrent(GitServer.serve, .{&server});
    defer server.stop(&serving);
    // Nothing answers for far.test: what is had is the mirror's.
    try f.env.put("BAY_MIRROR", try f.a.print("https://far.test/o={s}", .{(try server.url(""))["git+".len..]}));
    try f.application("app", "", &.{"lib"}, lib_main);
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", "https://far.test/o/lib" })));
    const manifest = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    try std.testing.expect(std.mem.find(u8, manifest, try f.a.print("\"git+https://far.test/o/lib?ref=v1.0.0#{s}\"", .{commit})) != null);
    try std.testing.expect(std.mem.find(u8, manifest, "127.0.0.1") == null);
    try forget(&f, "app");
    const built = try f.bay("app", &.{ "build", "run" });
    errdefer std.debug.print("{s}", .{built.stderr});
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "lib 1.0.0") != null);
    try f.application("other", try f.a.print(".lib = .{{ .url = \"git+https://far.test/o/lib#{s}\", .hash = \"lib-1.0.0-AAAA\" }},", .{commit}), &.{"lib"}, lib_main);
    const mismatched = try f.bay("other", &.{"build"});
    try std.testing.expect(refused(mismatched));
    try std.testing.expect(std.mem.find(u8, mismatched.stderr, "is not left to fetch it") != null);
    try std.testing.expectEqual(0, server.others.load(.monotonic));
}

/// Whether a file below the fixture's `dir` holds `text`.
fn holds(f: *Fixture, dir: []const u8, text: []const u8) !bool {
    var folder = try f.tmp.dir.openDir(f.io, dir, .{ .iterate = true });
    defer folder.close(f.io);
    var walker = try folder.walk(f.a);
    defer walker.deinit();
    while (try walker.next(f.io)) |entry| {
        if (std.mem.find(u8, entry.path, text) != null) return true;
        if (entry.kind != .file) continue;
        // No file bay writes is near this long; what Zig built is.
        const held = folder.readFileAlloc(f.io, entry.path, f.a, .limited(4 << 20)) catch |err| switch (err) {
            error.StreamTooLong => continue,
            else => |e| return e,
        };
        if (std.mem.find(u8, held, text) != null) return true;
    }
    return false;
}

test "a private repository over http(s) is had with its host's token, which is in no file, no message and no build" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    _ = try released(&f);
    var server: GitServer = try .init(&f);
    defer server.listener.deinit(f.io);
    // `me:s3cretword`, as RFC 7617 has it encoded.
    const encoded = "bWU6czNjcmV0d29yZA==";
    server.authorization = "Basic " ++ encoded;
    var serving = try f.io.concurrent(GitServer.serve, .{&server});
    defer server.stop(&serving);
    const variable = try f.a.print("BAY_TOKEN_127_0_0_1_{d}", .{server.listener.socket.address.getPort()});
    const main = try f.a.print("const std = @import(\"std\"); pub fn main(init: std.process.Init) void {{ std.debug.print(\"lib {{s}}, {{s}}\\n\", .{{ @import(\"lib\").version, if (init.environ_map.get(\"{s}\") == null) \"no token\" else \"a token\" }}); }}", .{variable});
    try f.application("app", "", &.{"lib"}, main);
    // As no one it is refused.
    try std.testing.expect(refused(try f.bay("app", &.{ "add", try server.url("lib") })));
    try std.testing.expect(server.unauthorized.load(.monotonic) != 0);
    server.unauthorized.store(0, .monotonic);
    try f.env.put(variable, "me:s3cretword");
    const added = try f.bay("app", &.{ "add", try server.url("lib") });
    errdefer std.debug.print("{s}", .{added.stderr});
    try std.testing.expect(succeeded(added));
    try forget(&f, "app");
    const built = try f.bay("app", &.{ "build", "run" });
    errdefer std.debug.print("{s}", .{built.stderr});
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "lib 1.0.0, no token") != null);
    try std.testing.expectEqual(0, server.unauthorized.load(.monotonic));
    // A token that is refused is not shown either, and Zig is not sent after it.
    try f.env.put(variable, "me:wr0ngword");
    try forget(&f, "app");
    const wrong = try f.bay("app", &.{"build"});
    try std.testing.expect(refused(wrong));
    try std.testing.expectEqual(0, server.others.load(.monotonic));
    for ([_][]const u8{ "s3cretword", "wr0ngword", encoded }) |text| {
        for ([_]std.process.RunResult{ added, built, wrong }) |ran| for ([_][]const u8{ ran.stdout, ran.stderr }) |said| try std.testing.expect(std.mem.find(u8, said, text) == null);
        for ([_][]const u8{ "app", try f.dataDir(&.{}) }) |dir| try std.testing.expect(!try holds(&f, dir, text));
    }
}

test "a git server that goes silent before its answer or inside it is given up and asked again, and one that stays silent is named with the package" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const commit = try released(&f);
    try f.env.put("GIT_HTTP_LOW_SPEED_LIMIT", "1");
    // One silent once in each way, and one silent for good, each way in turn. Where bay gives a
    // minute of silence, the first is given five seconds, in which a busy machine still answers
    // the tries after it, and the second, which nothing answers, one.
    for ([_]usize{ 2, std.math.maxInt(usize) }, [_][]const u8{ "5", "1" }) |silent, seconds| {
        try f.env.put("GIT_HTTP_LOW_SPEED_TIME", seconds);
        var server: GitServer = try .init(&f);
        defer server.listener.deinit(f.io);
        server.silent = silent;
        var serving = try f.io.concurrent(GitServer.serve, .{&server});
        defer server.stop(&serving);
        const url = try f.a.print("{s}#{s}", .{ try server.url("lib"), commit });
        try f.application("app", "", &.{"lib"}, lib_main);
        try forget(&f, "app");
        const added = try f.bay("app", &.{ "add", url });
        if (silent == 2) {
            try std.testing.expect(succeeded(added));
            continue;
        }
        try std.testing.expect(refused(added));
        try std.testing.expect(std.mem.find(u8, added.stderr, try f.a.print("could not fetch {s}", .{url})) != null);
        try std.testing.expect(std.mem.find(u8, added.stderr, "127.0.0.1") != null);
        try std.testing.expect(std.mem.find(u8, added.stderr, "in each of 4 tries") != null);
    }
}

test "the tests' git server ends when it is stopped as it reads from a client that says nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    var server: GitServer = try .init(&f);
    defer server.listener.deinit(f.io);
    var serving = try f.io.concurrent(GitServer.serve, .{&server});
    const mute = server.listener.socket.address.connect(f.io, .{ .mode = .stream }) catch |err| {
        server.stop(&serving);
        return err;
    };
    defer mute.close(f.io);
    // Taken, its request is what `serve` waits for next.
    while (server.taken.load(.monotonic) == 0) f.io.sleep(.fromMilliseconds(1), .awake) catch break;
    server.stop(&serving);
}

test "the packages of a graph are fetched at once, and each is what its pin says" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // Given up soon where one waits for another: the server answers none until all have asked.
    try f.env.put("GIT_HTTP_LOW_SPEED_LIMIT", "1");
    try f.env.put("GIT_HTTP_LOW_SPEED_TIME", "20");
    var server: GitServer = try .init(&f);
    defer server.listener.deinit(f.io);
    const names = [_][]const u8{ "one", "two", "three" };
    server.gathers = names.len;
    var pins: std.ArrayList(u8) = .empty;
    for (names) |name| {
        try f.package(name, name, "1.0.0", "", &.{}, try f.a.print("pub const n = \"{s}\";\n", .{name}));
        const hash = try f.pin(name, name);
        for ([_][]const []const u8{ &.{ "git", "init", "--quiet", "--initial-branch=main" }, &.{ "git", "add", "." }, &.{ "git", "commit", "--quiet", "-m", "1.0.0" }, &.{ "git", "tag", "v1.0.0" } }) |argv|
            try std.testing.expect(succeeded(try f.run(name, argv)));
        const commit = std.mem.trim(u8, (try f.run(name, &.{ "git", "rev-parse", "HEAD" })).stdout, "\r\n");
        const at = std.mem.find(u8, hash, ".hash = ").?; // safe: a pin has its hash
        try pins.appendSlice(f.a, try f.a.print(".{s} = .{{ .url = \"{s}?ref=v1.0.0#{s}\", {s}", .{ name, try server.url(name), commit, hash[at..] }));
    }
    try f.application("app", pins.items, &names, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"{s} {s} {s}\\n\", .{ @import(\"one\").n, @import(\"two\").n, @import(\"three\").n }); }");
    try forget(&f, "app");
    var serving = try f.io.concurrent(GitServer.serve, .{&server});
    defer server.stop(&serving);
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "one two three") != null);
    try std.testing.expectEqual(names.len, server.git.load(.monotonic));
    try std.testing.expectEqual(0, server.others.load(.monotonic));
}
