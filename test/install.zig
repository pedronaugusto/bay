//! bay end to end as a program people run: an install of what a package ships, from a
//! directory or a repository's URL, under a prefix another install recorded, over a
//! program that is running; its version and manual; a development build run from
//! anywhere, fetching lazy packages as it configures; and commit pins ordered by a
//! package's history. Each test works in a directory of its own, as resolution.zig's do.
const std = @import("std");
const Io = std.Io;
const options = @import("options");
const fixture = @import("fixture.zig");
const Fixture = fixture.Fixture;
const fingerprint = fixture.fingerprint;
const refused = fixture.refused;
const succeeded = fixture.succeeded;
const resolution_world = @import("resolution_world.zig");
const shared = resolution_world.shared;
const diamond = resolution_world.diamond;
const gitUrl = resolution_world.gitUrl;
const manifestOf = resolution_world.manifestOf;
const git = resolution_world.git;
const commitAll = resolution_world.commitAll;
const gitPin = resolution_world.gitPin;
const cloak = resolution_world.cloak;

test "an install builds what the package ships, whatever its development pins" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    // Two contents of c 0.1.2 among the app's development tools: its development cannot resolve.
    try f.package("c3", "c", "0.1.2", "", &.{}, "pub const version = \"three\"; " ++ shared);
    try f.package("c4", "c", "0.1.2", "", &.{}, "pub const version = \"four\"; " ++ shared);
    try f.application("app", try f.pin("c", "c2"), &.{}, "pub fn main() void {}");
    const manifest = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    const close = std.mem.findLast(u8, manifest, "}").?; // safe: the fixture's manifest ends in a brace
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .dev_dependencies = .{{ {s} {s} }} }}\n", .{ std.mem.trimEnd(u8, manifest[0..close], " "), try f.pin("three", "c3"), try f.pin("four", "c4") }));
    try std.testing.expect(refused(try f.bay("app", &.{"tidy"})));
    const installed = try f.bay("app", &.{ "install", "--prefix", try std.Io.Dir.path.join(f.a, &.{ f.root, "prefix" }) });
    try std.testing.expect(succeeded(installed));
    try f.tmp.dir.access(f.io, if (@import("builtin").target.os.tag == .windows) "prefix/bin/app.exe" else "prefix/bin/app", .{});
}

test "an install of a name recorded under another prefix is refused, naming that install, unless --force moves it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.application("app", "", &.{}, "pub fn main() void {}");
    const program = if (@import("builtin").target.os.tag == .windows) "bin/app.exe" else "bin/app";
    const first = try std.Io.Dir.path.join(f.a, &.{ f.root, "first" });
    const second = try std.Io.Dir.path.join(f.a, &.{ f.root, "second" });
    try std.testing.expect(succeeded(try f.bay("app", &.{ "install", "--prefix", first })));
    // The same name under another prefix: the install under the first stays, its program too.
    const moved = try f.bay("app", &.{ "install", "--prefix", second });
    try std.testing.expect(refused(moved));
    try std.testing.expect(std.mem.find(u8, moved.stderr, try f.a.print("app is installed under {s}", .{first})) != null);
    try std.testing.expect(std.mem.find(u8, moved.stderr, "--force moves it here") != null);
    try f.tmp.dir.access(f.io, try std.Io.Dir.path.join(f.a, &.{ "first", program }), .{});
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, try std.Io.Dir.path.join(f.a, &.{ "second", program }), .{}));
    // Beside it under another name, both stay.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "install", "--prefix", second, "--name", "app_second" })));
    try f.tmp.dir.access(f.io, try std.Io.Dir.path.join(f.a, &.{ "first", program }), .{});
    // --force moves the install: the first prefix's program goes, the record names the second.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "uninstall", "app_second" })));
    try std.testing.expect(succeeded(try f.bay("app", &.{ "install", "--prefix", second, "--force" })));
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, try std.Io.Dir.path.join(f.a, &.{ "first", program }), .{}));
    try f.tmp.dir.access(f.io, try std.Io.Dir.path.join(f.a, &.{ "second", program }), .{});
}

test "bay clean empties the package's cache or the machine's, and leaves the installs, the Zig in use and the manifest" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("lib", "lib", "0.1.0", "", &.{}, "");
    try f.application("app", try f.pin("lib", "lib"), &.{}, "pub fn main() void {}");
    try std.testing.expect(succeeded(try f.bay("app", &.{"build"})));
    const before = try manifestOf(&f, "app");
    try f.write("app", ".zig-cache/bay/left/file", "0123456789");
    const counted = try f.bay("app", &.{ "clean", "--dry-run" });
    try std.testing.expect(succeeded(counted));
    try std.testing.expect(std.mem.find(u8, counted.stderr, "would be removed") != null);
    try f.tmp.dir.access(f.io, "app/.zig-cache/bay/left/file", .{});
    const cleaned = try f.bay("app", &.{"clean"});
    try std.testing.expect(succeeded(cleaned));
    try std.testing.expect(std.mem.find(u8, cleaned.stdout, ".zig-cache") != null);
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, "app/.zig-cache/bay/left", .{}));
    try std.testing.expectEqualStrings(before, try manifestOf(&f, "app"));
    // It builds again, and an install outlives the caches it was built in.
    try std.testing.expect(succeeded(try f.bay("app", &.{"build"})));
    try std.testing.expect(succeeded(try f.bay("app", &.{ "install", "--prefix", try std.Io.Dir.path.join(f.a, &.{ f.root, "prefix" }) })));
    try f.write(try f.dataDir(&.{"history"}), "x.git/HEAD", "ref: refs/heads/main\n");
    try f.write(try f.dataDir(&.{"packages"}), "x/file", "0123456789");
    try f.write(try f.dataDir(&.{"zig"}), "0.17.0/zig", "");
    const kept = try f.dataDir(&.{ "zig", @import("builtin").zig_version_string });
    try f.write(try f.dataDir(&.{"zig"}), @import("builtin").zig_version_string ++ "/mark", "");
    const emptied = try f.bay(".", &.{ "clean", "--global", "--zig" });
    try std.testing.expect(succeeded(emptied));
    try std.testing.expect(std.mem.find(u8, emptied.stdout, "packages") != null);
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, try f.dataDir(&.{ "packages", "x" }), .{}));
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, try f.dataDir(&.{ "history", "x.git" }), .{}));
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, try f.dataDir(&.{ "zig", "0.17.0" }), .{}));
    try f.tmp.dir.access(f.io, try std.Io.Dir.path.join(f.a, &.{ kept, "mark" }), .{});
    const program = if (@import("builtin").target.os.tag == .windows) "prefix/bin/app.exe" else "prefix/bin/app";
    try f.tmp.dir.access(f.io, program, .{});
    try std.testing.expect(std.mem.find(u8, (try f.bay(".", &.{ "install", "--list" })).stdout, "app") != null);
    // Outside a package there is nothing of a package's to clean. The fixture's own folder is in
    // this package's, whose cache a clean run there would empty: asked from the disk's root.
    const top = if (@import("builtin").target.os.tag == .windows) f.root[0.."C:\\".len] else "/";
    const nowhere = try std.process.run(f.a, f.io, .{ .argv = &.{ f.bay_path, "clean" }, .cwd = .{ .path = top }, .environ_map = &f.env });
    try std.testing.expect(refused(nowhere));
    try std.testing.expect(std.mem.find(u8, nowhere.stderr, "no build.zig.zon here") != null);
}

test "bay exec runs a package's program with its arguments and its exit code, building a release once, and installs nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const says =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !u8 {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    for (args[1..]) |arg| std.debug.print("[{s}]", .{arg});
        \\    return 7;
        \\}
    ;
    try f.application("app", "", &.{}, says);
    for ([_][]const []const u8{ &.{ "git", "init", "--quiet", "--initial-branch=main" }, &.{ "git", "add", "." }, &.{ "git", "commit", "--quiet", "-m", "0.1.0" }, &.{ "git", "tag", "v0.1.0" } }) |argv|
        try std.testing.expect(succeeded(try f.run("app", argv)));
    const programs = try f.dataDir(&.{"programs"});
    for ([_][]const u8{ try std.Io.Dir.path.join(f.a, &.{ f.root, "app" }), try gitUrl(&f, "app"), try gitUrl(&f, "app") }, 0..) |source, round| {
        // Kept from the first run of the release: a mark left in it is there after the second.
        const ran = try f.bay(".", &.{ "exec", source, "--flag", "a b" });
        try std.testing.expectEqual(7, ran.term.exited);
        try std.testing.expect(std.mem.endsWith(u8, ran.stderr, "[--flag][a b]"));
        var dir = try f.tmp.dir.openDir(f.io, programs, .{ .iterate = true });
        defer dir.close(f.io);
        var count: usize = 0;
        var marked: usize = 0;
        var entries = dir.iterate();
        while (try entries.next(f.io)) |entry| {
            count += 1;
            const mark = try f.a.print("{s}/mark", .{entry.name});
            if (dir.access(f.io, mark, .{})) |_| marked += 1 else |_| try dir.writeFile(f.io, .{ .sub_path = mark, .data = "" });
        }
        // The directory's and the release's, each its own; the third run built neither.
        try std.testing.expectEqual(@min(round + 1, 2), count);
        try std.testing.expectEqual(round, marked);
    }
    const listed = try f.bay(".", &.{ "install", "--list" });
    try std.testing.expect(std.mem.find(u8, listed.stderr, "nothing installed") != null);
    const none = try f.bay(".", &.{ "exec", "--program", "other", "app" });
    try std.testing.expect(refused(none));
    try std.testing.expect(std.mem.find(u8, none.stderr, "app installs no program named other; it has app") != null);
}

test "an update of an install replaces no file bay did not install" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.application("app", "", &.{}, "pub fn main() void {}");
    const prefix = try std.Io.Dir.path.join(f.a, &.{ f.root, "prefix" });
    try std.testing.expect(succeeded(try f.bay("app", &.{ "install", "--prefix", prefix })));
    // The person's own file, where the package's next build installs one of its own.
    try f.write("prefix/bin", "second", "the person's own");
    const build = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig", f.a, .limited(1 << 20));
    try f.write("app", "build.zig", try std.mem.replaceOwned(u8, f.a, build, "    b.installArtifact(exe);\n", "    b.installArtifact(exe);\n    b.installFile(\"src/main.zig\", \"bin/second\");\n"));
    const updated = try f.bay(".", &.{ "install", "--update", "app" });
    try std.testing.expect(refused(updated));
    try std.testing.expect(std.mem.find(u8, updated.stderr, "exists and bay did not install it; --force replaces it") != null);
    try std.testing.expectEqualStrings("the person's own", try f.tmp.dir.readFileAlloc(f.io, "prefix/bin/second", f.a, .limited(1 << 10)));
    // An update names what is installed, each name read before any is built.
    const unknown = try f.bay(".", &.{ "install", "--update", "app", "nothing" });
    try std.testing.expect(refused(unknown));
    try std.testing.expect(std.mem.find(u8, unknown.stderr, "nothing is not installed; bay install --list names what is") != null);
    // Asked for, it is replaced, and then the install's own to update.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "install", "--prefix", prefix, "--force" })));
    try std.testing.expect(succeeded(try f.bay(".", &.{ "install", "--update", "app" })));
}

test "an install made at a release is updated to the newest release on its line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.application("app", "", &.{}, "pub fn main() void {}");
    _ = try git(&f, "app", &.{ "init", "--quiet", "--initial-branch=main" });
    _ = try commitAll(&f, "app", "0.1.0", "v0.1.0");
    const url = try gitUrl(&f, "app");
    try std.testing.expect(succeeded(try f.bay(".", &.{ "install", "--prefix", try std.Io.Dir.path.join(f.a, &.{ f.root, "prefix" }), try f.a.print("{s}#v0.1.0", .{url}) })));
    // A fix on the line, and a new line after it, which an update does not take.
    var previous: []const u8 = "0.1.0";
    for ([_][]const u8{ "0.1.1", "0.2.0" }) |version| {
        try f.write("app", "build.zig.zon", try std.mem.replaceOwned(u8, f.a, try manifestOf(&f, "app"), try f.a.print("\"{s}\"", .{previous}), try f.a.print("\"{s}\"", .{version})));
        _ = try commitAll(&f, "app", version, try f.a.print("v{s}", .{version}));
        previous = version;
    }
    try std.testing.expect(succeeded(try f.bay(".", &.{ "install", "--update", "app" })));
    const listed = try f.bay(".", &.{ "install", "--list" });
    try std.testing.expect(std.mem.find(u8, listed.stdout, "?ref=v0.1.1#") != null);
}

test "an install of a directory builds with the packages its paths name, as they are now, and with its overrides" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const prefix = try std.Io.Dir.path.join(f.a, &.{ f.root, "prefix" });
    const program = try std.Io.Dir.path.join(f.a, &.{ prefix, "bin", if (@import("builtin").target.os.tag == .windows) "app.exe" else "app" });
    const says = "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"lib is {s}\\n\", .{@import(\"lib\").version}); }";
    try f.package("lib", "lib", "0.1.0", "", &.{}, "pub const version = \"the first\";");
    // lib installs a file of its own, so it can be installed under its name before app is.
    const lib_build = try f.tmp.dir.readFileAlloc(f.io, "lib/build.zig", f.a, .limited(1 << 20));
    const close_build = std.mem.findLast(u8, lib_build, "}").?; // safe: the fixture's build function ends in a brace
    try f.write("lib", "build.zig", try f.a.print("{s}    b.installFile(\"src/root.zig\", \"share/lib.zig\");\n}}\n", .{lib_build[0..close_build]}));
    try std.testing.expect(succeeded(try f.bay("lib", &.{ "install", "--prefix", prefix })));
    try f.write("lib", "src/root.zig", "pub const version = \"as it is now\";");
    try f.application("app", ".lib = .{ .path = \"../lib\" },", &.{"lib"}, says);
    try std.testing.expect(succeeded(try f.bay("app", &.{ "install", "--prefix", prefix })));
    try std.testing.expectEqualStrings("lib is as it is now\n", (try f.run(".", &.{program})).stderr);
    // The copy it was built in and what it built are gone.
    for ([_][]const u8{ "work", "stage" }) |place| try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, try f.dataDir(&.{ place, "app" }), .{}));

    // Pinned at a release, with the directory beside it overriding it.
    try f.package("released", "lib", "0.1.0", "", &.{}, "pub const version = \"the release\";");
    try f.application("app", try f.pin("lib", "released"), &.{"lib"}, says);
    const manifest = try manifestOf(&f, "app");
    const close = std.mem.findLast(u8, manifest, "}").?; // safe: the fixture's manifest ends in a brace
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .overrides = .{{ .lib = .{{ .path = \"../lib\" }} }} }}\n", .{std.mem.trimEnd(u8, manifest[0..close], " ")}));
    try std.testing.expect(succeeded(try f.bay("app", &.{ "install", "--prefix", prefix })));
    try std.testing.expectEqualStrings("lib is as it is now\n", (try f.run(".", &.{program})).stderr);
}

test "an install that stops part way is recorded with every file it was to put in place, and --force takes another's file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const program = if (@import("builtin").target.os.tag == .windows) "prefix/bin/app.exe" else "prefix/bin/app";
    const prefix = try std.Io.Dir.path.join(f.a, &.{ f.root, "prefix" });
    try f.application("app", "", &.{}, "pub fn main() void {}");
    const build = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig", f.a, .limited(1 << 20));
    try f.write("app", "build.zig", try std.mem.replaceOwned(u8, f.a, build, "    b.installArtifact(exe);\n", "    b.installArtifact(exe);\n    b.installFile(\"src/main.zig\", \"share/notes\");\n"));
    // A file where the install needs a directory: what it installs cannot all be put there.
    try f.tmp.dir.createDirPath(f.io, "prefix");
    try f.write("prefix", "share", "a file");
    const stopped = try f.bay("app", &.{ "install", "--prefix", prefix, "--force" });
    try std.testing.expect(refused(stopped));
    const listed = try f.bay(".", &.{ "install", "--list" });
    try std.testing.expect(std.mem.find(u8, listed.stdout, "notes") != null);
    // So an uninstall takes away what it did put there, and nothing else.
    try std.testing.expect(succeeded(try f.bay(".", &.{ "uninstall", "app" })));
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, program, .{}));
    try f.tmp.dir.access(f.io, "prefix/share", .{});

    // Two installs of one program: the second takes it only with --force, and the first is then none.
    try f.tmp.dir.deleteFile(f.io, "prefix/share");
    try std.testing.expect(succeeded(try f.bay("app", &.{ "install", "--prefix", prefix, "--name", "first" })));
    const shut = try f.bay("app", &.{ "install", "--prefix", prefix, "--name", "second" });
    try std.testing.expect(refused(shut));
    try std.testing.expect(std.mem.find(u8, shut.stderr, "belongs to first: bay uninstall first first, or --force takes it from that install") != null);
    try std.testing.expect(succeeded(try f.bay("app", &.{ "install", "--prefix", prefix, "--name", "second", "--force" })));
    try std.testing.expect(refused(try f.bay(".", &.{ "uninstall", "first" })));
    try f.tmp.dir.access(f.io, program, .{});
}

test "a workspace's members installed at once are each recorded, and each uninstalled" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const names = [_][]const u8{ "one", "two" };
    for (names) |name| {
        try f.package(name, name, "0.1.0", "", &.{}, "");
        try f.write(name, "build.zig", try f.a.print(
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void {{
            \\    const target = b.standardTargetOptions(.{{}});
            \\    const optimize = b.standardOptimizeOption(.{{}});
            \\    b.installArtifact(b.addExecutable(.{{ .name = "{s}", .root_module = b.createModule(.{{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize }}) }}));
            \\}}
            \\
        , .{name}));
        try f.write(name, "src/main.zig", "pub fn main() void {}");
    }
    try f.write(".", "bay.work", ".{ .members = .{ \"one\", \"two\" } }\n");
    const installed = try f.bay(".", &.{ "--workspace", "--jobs", "2", "install", "--prefix", try std.Io.Dir.path.join(f.a, &.{ f.root, "prefix" }) });
    if (!succeeded(installed)) std.debug.print("bay said:\n{s}\n", .{installed.stderr});
    try std.testing.expect(succeeded(installed));
    const listed = try f.bay(".", &.{ "install", "--list" });
    const suffix = if (@import("builtin").target.os.tag == .windows) ".exe" else "";
    for (names) |name| try std.testing.expect(std.mem.find(u8, listed.stdout, try f.a.print("{s}  ", .{name})) != null);
    for (names) |name| {
        const program = try f.a.print("prefix/bin/{s}{s}", .{ name, suffix });
        try f.tmp.dir.access(f.io, program, .{});
        try std.testing.expect(succeeded(try f.bay(".", &.{ "uninstall", name })));
        try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, program, .{}));
    }
}

test "an install puts a library's versioned names, links to it, beside it, and an uninstall removes them" {
    const os = @import("builtin").target.os.tag;
    if (os == .windows) return error.SkipZigTest; // a library's versioned names are no links there
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("versioned", "versioned", "1.2.3", "", &.{}, "export fn answer() u32 { return 42; }");
    try f.write("versioned", "build.zig",
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    b.installArtifact(b.addLibrary(.{
        \\        .linkage = .dynamic,
        \\        .name = "versioned",
        \\        .version = .{ .major = 1, .minor = 2, .patch = 3 },
        \\        .root_module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize }),
        \\    }));
        \\}
        \\
    );
    const mac = os.isDarwin();
    const whole = if (mac) "libversioned.1.2.3.dylib" else "libversioned.so.1.2.3";
    const major = if (mac) "libversioned.1.dylib" else "libversioned.so.1";
    const plain = if (mac) "libversioned.dylib" else "libversioned.so";
    const prefix = try std.Io.Dir.path.join(f.a, &.{ f.root, "prefix" });
    // Installed again over itself: what it put in place is its own to replace.
    for (0..2) |_| {
        const installed = try f.bay("versioned", &.{ "install", "--prefix", prefix });
        if (!succeeded(installed)) std.debug.print("bay said:\n{s}\n", .{installed.stderr});
        try std.testing.expect(succeeded(installed));
        var lib = try f.tmp.dir.openDir(f.io, "prefix/lib", .{});
        defer lib.close(f.io);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try std.testing.expectEqualStrings(whole, buffer[0..try lib.readLink(f.io, major, &buffer)]);
        try std.testing.expectEqualStrings(major, buffer[0..try lib.readLink(f.io, plain, &buffer)]);
        try lib.access(f.io, plain, .{});
    }
    try std.testing.expect(succeeded(try f.bay(".", &.{ "uninstall", "versioned" })));
    for ([_][]const u8{ whole, major, plain }) |name|
        try std.testing.expectError(error.FileNotFound, f.tmp.dir.statFile(f.io, try std.Io.Dir.path.join(f.a, &.{ "prefix", "lib", name }), .{ .follow_symlinks = false }));
}

test "an install from a repository's URL builds its newest release, as add pins it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // app released as v0.1.0, and a commit after it on main that no release holds.
    try f.application("app", "", &.{}, "pub fn main() void {}");
    for ([_][]const []const u8{ &.{ "git", "init", "--quiet", "--initial-branch=main" }, &.{ "git", "add", "." }, &.{ "git", "commit", "--quiet", "-m", "0.1.0" }, &.{ "git", "tag", "v0.1.0" } }) |argv|
        try std.testing.expect(succeeded(try f.run("app", argv)));
    try f.write("app", "src/main.zig", "pub fn main() void {} // unreleased");
    try std.testing.expect(succeeded(try f.run("app", &.{ "git", "commit", "--quiet", "-am", "After the release" })));
    const installed = try f.bay(".", &.{ "install", "--prefix", try std.Io.Dir.path.join(f.a, &.{ f.root, "prefix" }), try gitUrl(&f, "app") });
    try std.testing.expect(succeeded(installed));
    const listed = try f.bay(".", &.{ "install", "--list" });
    try std.testing.expect(succeeded(listed));
    try std.testing.expect(std.mem.find(u8, listed.stdout, "?ref=v0.1.0#") != null);
    // bay add pins the same URL at the same release.
    try f.package("user", "user", "0.1.0", "", &.{}, "");
    try std.testing.expect(succeeded(try f.bay("user", &.{ "add", try gitUrl(&f, "app") })));
    try std.testing.expect(std.mem.find(u8, try manifestOf(&f, "user"), "?ref=v0.1.0#") != null);
}

test "an install replaces a program that is running, and names what still runs from the install before" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // The app runs until its stdin closes, so it is running while bay installs over it,
    // as bay is when it installs itself.
    const waits =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) void {
        \\    var buffer: [64]u8 = undefined;
        \\    var stdin = std.Io.File.stdin().readerStreaming(init.io, &buffer);
        \\    while (true) _ = stdin.interface.takeByte() catch return;
        \\}
        \\
    ;
    try f.application("app", "", &.{}, waits);
    const prefix = try std.Io.Dir.path.join(f.a, &.{ f.root, "prefix" });
    try std.testing.expect(succeeded(try f.bay("app", &.{ "install", "--prefix", prefix })));
    const windows = @import("builtin").target.os.tag == .windows;
    const program = try std.Io.Dir.path.join(f.a, &.{ prefix, "bin", if (windows) "app.exe" else "app" });
    var first = try std.process.spawn(f.io, .{ .argv = &.{program}, .stdin = .pipe });
    defer {
        if (first.stdin) |stdin| stdin.close(f.io);
        first.stdin = null;
        _ = first.wait(f.io) catch {};
    }
    // Changed, so the install places a program of its own.
    try f.write("app", "src/main.zig", waits ++ "// again\n");
    const again = try f.bay("app", &.{ "install", "--prefix", prefix });
    if (!succeeded(again)) std.debug.print("bay said:\n{s}\n", .{again.stderr});
    try std.testing.expect(succeeded(again));
    try f.tmp.dir.access(f.io, if (windows) "prefix/bin/app.exe" else "prefix/bin/app", .{});
    if (!windows) return;
    // On Windows the first program, moved aside, runs on: a third install says it does.
    try f.write("app", "src/main.zig", waits ++ "// a third time\n");
    const third = try f.bay("app", &.{ "install", "--prefix", prefix });
    try std.testing.expect(refused(third));
    try std.testing.expect(std.mem.find(u8, third.stderr, "app.exe.old still runs from an earlier install") != null);
}

test "a word that is no command and no step is answered with the steps there are" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.application("app", "", &.{}, "pub fn main() void {}\n");
    const mistyped = try f.bay("app", &.{"instal"});
    try std.testing.expect(refused(mistyped));
    try std.testing.expect(std.mem.find(u8, mistyped.stderr, "there is no step 'instal', nor is it a command (bay --help names those); the package's steps are install, uninstall, run\n") != null);
    // A package with a development build is answered with that build's, which has its own steps as well.
    try f.package("c", "c", "0.1.0", "", &.{}, "");
    const build = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig", f.a, .limited(1 << 16));
    try f.write("app", "build.zig", try f.a.print("{s}\npub fn dev(b: *std.Build, tools: type) void {{\n    _ = tools;\n    b.step(\"lint\", \"Read it\").dependOn(&b.addFail(\"a finding\").step);\n}}\n", .{build}));
    try f.write("app", "build.zig.zon", try f.a.print(".{{ .name = .app, .version = \"0.1.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"" ++ fixture.zig_version ++ "\", .paths = .{{\"\"}}, .dependencies = .{{}}, .dev_dependencies = .{{ {s} }} }}\n", .{ fingerprint("app"), try f.pin("c", "c") }));
    const developed = try f.bay("app", &.{"lnt"});
    try std.testing.expect(!succeeded(developed));
    const answer = "the package's steps in development are ";
    const at = std.mem.find(u8, developed.stderr, answer) orelse {
        std.debug.print("bay said:\n{s}\n", .{developed.stderr});
        return error.Unanswered;
    };
    try std.testing.expect(std.mem.find(u8, developed.stderr[at..], "lint") != null);
    // A step that is there and fails is not taken for one that is not.
    const failed = try f.bay("app", &.{"lint"});
    try std.testing.expect(!succeeded(failed));
    try std.testing.expect(std.mem.find(u8, failed.stderr, "a finding") != null);
    try std.testing.expect(std.mem.find(u8, failed.stderr, answer) == null);
}

test "bay names its version, the one its manifest gives" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    for ([_][]const u8{ "version", "--version" }) |command| {
        const said = try f.bay(".", &.{command});
        try std.testing.expect(succeeded(said));
        try std.testing.expectEqualStrings("bay " ++ options.version ++ "\n", said.stdout);
    }
}

test "a new package's .gitignore names what Zig and bay write in it, and init leaves one that is there alone" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const names = ".zig-cache/\nzig-out/\nzig-pkg/\n";
    try std.testing.expect(succeeded(try f.bay(".", &.{ "new", "fresh" })));
    try std.testing.expectEqualStrings(names, try f.tmp.dir.readFileAlloc(f.io, "fresh/.gitignore", f.a, .limited(1 << 10)));
    // What a newcomer's first `git add` takes once the package was built.
    for ([_][]const u8{ ".zig-cache/o/made", "zig-out/bin/made", "zig-pkg/fetched" }) |made| try f.write("fresh", made, "");
    _ = try git(&f, "fresh", &.{ "init", "--quiet", "--initial-branch=main" });
    _ = try git(&f, "fresh", &.{ "add", "--all" });
    try std.testing.expectEqualStrings(".gitignore\nbuild.zig\nbuild.zig.zon\nsrc/main.zig\nsrc/root.zig", std.mem.trim(u8, try git(&f, "fresh", &.{"ls-files"}), "\r\n"));
    try f.application("own", "", &.{}, "pub fn main() void {}");
    try f.write("own", ".gitignore", "notes/\n");
    try std.testing.expect(succeeded(try f.bay("own", &.{"init"})));
    try std.testing.expectEqualStrings("notes/\n", try f.tmp.dir.readFileAlloc(f.io, "own/.gitignore", f.a, .limited(1 << 10)));
    try f.application("bare", "", &.{}, "pub fn main() void {}");
    try std.testing.expect(succeeded(try f.bay("bare", &.{"init"})));
    try std.testing.expectEqualStrings(names, try f.tmp.dir.readFileAlloc(f.io, "bare/.gitignore", f.a, .limited(1 << 10)));
}

test "bay writes its manual: a command's page, or every page into a directory as man finds them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const own = try f.bay(".", &.{"man"});
    try std.testing.expect(succeeded(own));
    try std.testing.expect(std.mem.startsWith(u8, own.stdout, ".TH \"BAY\" \"1\""));
    try std.testing.expect(std.mem.find(u8, own.stdout, "bay " ++ options.version) != null);
    const add = try f.bay(".", &.{ "man", "add" });
    try std.testing.expect(succeeded(add));
    try std.testing.expect(std.mem.startsWith(u8, add.stdout, ".TH \"BAY\\-ADD\" \"1\""));
    const unknown = try f.bay(".", &.{ "man", "nothing" });
    try std.testing.expect(refused(unknown));
    try std.testing.expect(std.mem.find(u8, unknown.stderr, "bay has no command `nothing`") != null);
    const pages = try f.bay(".", &.{ "man", "--directory", "pages" });
    try std.testing.expect(succeeded(pages));
    for ([_][]const u8{ "pages/bay.1", "pages/bay-add.1", "pages/bay-dev.1", "pages/bay-man.1" }) |path| {
        const text = try f.tmp.dir.readFileAlloc(f.io, path, f.a, .limited(1 << 20));
        try std.testing.expect(std.mem.startsWith(u8, text, ".TH \"BAY"));
    }
}

test "a development build runs what it builds in the package's directory, wherever bay is run from" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("work", "w", "0.1.0", "", &.{}, "pub const x = 1;");
    try f.write("work", "build.zig.zon", try f.a.print(".{{ .name = .w, .version = \"0.1.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"" ++ fixture.zig_version ++ "\", .paths = .{{\"\"}}, .dependencies = .{{}}, .dev_dependencies = .{{}} }}\n", .{fingerprint("w")}));
    try f.write("work", "marker.txt", "the package's own file\n");
    try f.write("work/src", "keep.txt", "");
    try f.write("work", "build.zig",
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.addModule("w", .{ .root_source_file = b.path("src/root.zig"), .target = b.standardTargetOptions(.{}), .optimize = b.standardOptimizeOption(.{}) });
        \\}
        \\pub fn dev(b: *std.Build, tools: type) void {
        \\    _ = tools;
        \\    const read = b.addWriteFiles().add("read.zig", "const std = @import(\"std\"); pub fn main(init: std.process.Init) !void { const text = try std.Io.Dir.cwd().readFileAlloc(init.io, \"marker.txt\", init.arena.allocator(), .limited(64)); std.debug.print(\"read: {s}\", .{text}); }");
        \\    const exe = b.addExecutable(.{ .name = "read", .root_module = b.createModule(.{ .root_source_file = read, .target = b.graph.host }) });
        \\    b.step("read", "Read the package's marker").dependOn(&b.addRunArtifact(exe).step);
        \\}
        \\
    );
    for ([_][]const u8{ "work", "work/src" }) |from| {
        const read = try f.bay(from, &.{ "dev", "read" });
        if (!succeeded(read)) std.debug.print("{s}\n", .{read.stderr});
        try std.testing.expect(succeeded(read));
        try std.testing.expect(std.mem.find(u8, read.stderr, "read: the package's own file") != null);
    }
}

test "a development build that fetches lazy packages while it configures builds the package under development where bay forked it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // A tool that pins the package under development, and builds a lazy package of its own.
    // Two levels of lazy packages: Zig fetches one, configures again, fetches the other
    // and configures a third time.
    try f.package("deeper", "deeper", "0.1.0", "", &.{}, "pub const y = 2;");
    const deeper_pin = try f.pin("deeper", "deeper");
    try f.package("lazy", "lazy", "0.1.0", try std.mem.concat(f.a, u8, &.{ deeper_pin[0 .. deeper_pin.len - 2], ", .lazy = true }," }), &.{}, "pub const x = 1;");
    try f.write("lazy", "build.zig",
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.addModule("lazy", .{ .root_source_file = b.path("src/root.zig") });
        \\    if (b.lazyDependency("deeper", .{})) |deeper| _ = deeper.module("deeper");
        \\}
        \\
    );
    try f.package("c1", "c", "0.1.0", "", &.{}, "pub const version = \"0.1.0\";");
    const lazy_pin = try f.pin("lazy", "lazy");
    try f.package("tool", "tool", "0.1.0", try std.mem.concat(f.a, u8, &.{ try f.pin("c", "c1"), lazy_pin[0 .. lazy_pin.len - 2], ", .lazy = true }," }), &.{"c"}, "pub const seen = @import(\"c\").version;");
    try f.write("tool", "build.zig",
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const c = b.dependency("c", .{}).module("c");
        \\    _ = b.addModule("tool", .{ .root_source_file = b.path("src/root.zig"), .imports = &.{.{ .name = "c", .module = c }} });
        \\    if (b.lazyDependency("lazy", .{})) |lazy| _ = lazy.module("lazy");
        \\}
        \\
    );
    try f.package("work", "c", "0.2.0", "", &.{}, "pub const version = \"0.2.0 working\";");
    try f.write("work", "build.zig.zon", try f.a.print(".{{ .name = .c, .version = \"0.2.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"" ++ fixture.zig_version ++ "\", .paths = .{{\"\"}}, .dependencies = .{{}}, .dev_dependencies = .{{ {s} }} }}\n", .{ fingerprint("c"), try f.pin("tool", "tool") }));
    try f.write("work", "build.zig",
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.addModule("c", .{ .root_source_file = b.path("src/root.zig") });
        \\}
        \\pub fn dev(b: *std.Build, tools: type) void {
        \\    _ = tools;
        \\    const tool = b.dependency("tool", .{}).module("tool");
        \\    const check = b.addWriteFiles().add("check.zig", "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"the tool sees {s}\\n\", .{@import(\"tool\").seen}); }");
        \\    const exe = b.addExecutable(.{ .name = "check", .root_module = b.createModule(.{ .root_source_file = check, .target = b.graph.host, .imports = &.{.{ .name = "tool", .module = tool }} }) });
        \\    b.step("check", "Run the tool").dependOn(&b.addRunArtifact(exe).step);
        \\}
        \\
    );
    // Zig's cache without the lazy package: the build fetches it and configures again.
    const hash = lazy_pin[std.mem.find(u8, lazy_pin, "lazy-0.1.0-").?..std.mem.findScalarPos(u8, lazy_pin, std.mem.find(u8, lazy_pin, "lazy-0.1.0-").?, '"').?];
    const deeper_hash = deeper_pin[std.mem.find(u8, deeper_pin, "deeper-0.1.0-").?..std.mem.findScalarPos(u8, deeper_pin, std.mem.find(u8, deeper_pin, "deeper-0.1.0-").?, '"').?];
    for ([_][]const u8{ hash, deeper_hash }) |each| try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p", each }));
    const checked = try f.bay("work", &.{ "dev", "check" });
    if (!succeeded(checked)) std.debug.print("{s}\n", .{checked.stderr});
    try std.testing.expect(succeeded(checked));
    try std.testing.expect(std.mem.find(u8, checked.stderr, "the tool sees 0.2.0 working") != null);
}

test "commit pins of one package are ordered by its history: a fix's commit and a release diverge, a commit containing both is selected" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try cloak(&f);
    const seen = "const cloak = @import(\"cloak\"); pub const seen = cloak.version ++ \" \" ++ cloak.fix;";
    // clearance takes the fix's commit, whose manifest says 0.22.2; uplink the release v0.23.0.
    try f.package("clearance", "clearance", "0.1.0", try gitPin(&f, "cloak", try f.a.print("{s}#{s}", .{ repository.url, repository.fix })), &.{"cloak"}, seen);
    try f.package("uplink", "uplink", "0.1.0", try gitPin(&f, "cloak", try f.a.print("{s}#v0.23.0", .{repository.url})), &.{"cloak"}, seen);
    const main = "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"clearance sees {s}, uplink sees {s}\\n\", .{ @import(\"clearance\").seen, @import(\"uplink\").seen }); }";
    const consumers = try std.mem.concat(f.a, u8, &.{ try f.pin("clearance", "clearance"), try f.pin("uplink", "uplink") });
    try f.application("app", consumers, &.{ "clearance", "uplink" }, main);
    // Neither contains the other: refused, each named with who pins it, none picked.
    const diverged = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(refused(diverged));
    try std.testing.expect(std.mem.find(u8, diverged.stderr, "cloak is pinned at commits that diverge") != null);
    try std.testing.expect(std.mem.find(u8, diverged.stderr, "Pin a commit that contains both") != null);
    try std.testing.expect(std.mem.find(u8, diverged.stderr, try f.a.print("cloak at {s} (", .{repository.fix[0..12]})) != null);
    try std.testing.expect(std.mem.find(u8, diverged.stderr, "pinned by clearance 0.1.0") != null);
    try std.testing.expect(std.mem.find(u8, diverged.stderr, " (a release) (") != null);
    try std.testing.expect(std.mem.find(u8, diverged.stderr, "pinned by uplink 0.1.0") != null);
    // And the chain from the root that reaches each.
    try std.testing.expect(std.mem.find(u8, diverged.stderr, "reached by app 0.1.0 (at ") != null);
    // The root's directory as the system spells it: `\` before `app` on Windows.
    try std.testing.expect(std.mem.find(u8, diverged.stderr, std.Io.Dir.path.sep_str ++ "app) > clearance 0.1.0") != null);
    try std.testing.expect(std.mem.find(u8, diverged.stderr, std.Io.Dir.path.sep_str ++ "app) > uplink 0.1.0") != null);
    // strict contains both: it is selected, though its manifest says 0.23.0 as the tag's does and
    // a line above the fix's 0.22.2.
    try f.application("app", try std.mem.concat(f.a, u8, &.{ consumers, try gitPin(&f, "cloak", try f.a.print("{s}#strict", .{repository.url})) }), &.{ "clearance", "uplink" }, main);
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "clearance sees 0.23.0 with the fix, uplink sees 0.23.0 with the fix") != null);
}

test "two commits that say one version are no longer two contents: the newer one is selected" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // The integration head and an older commit both say 0.7.5.
    try f.package("glint", "glint", "0.7.5", "", &.{}, "pub const text = \"older\";");
    _ = try git(&f, "glint", &.{ "init", "--quiet", "--initial-branch=main" });
    const older = try commitAll(&f, "glint", "Older", null);
    try f.write("glint", "src/root.zig", "pub const text = \"between\";");
    _ = try commitAll(&f, "glint", "Between", null);
    try f.write("glint", "src/root.zig", "pub const text = \"the integration head\";");
    _ = try commitAll(&f, "glint", "The integration head", null);
    const url = try gitUrl(&f, "glint");
    const seen = "pub const seen = @import(\"glint\").text;";
    // preflight pins the older commit, gantry the head by its branch.
    try f.package("preflight", "preflight", "0.1.0", try gitPin(&f, "glint", try f.a.print("{s}#{s}", .{ url, older })), &.{"glint"}, seen);
    try f.package("gantry", "gantry", "0.1.0", try gitPin(&f, "glint", try f.a.print("{s}#main", .{url})), &.{"glint"}, seen);
    const main = "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"preflight sees {s}, gantry sees {s}\\n\", .{ @import(\"preflight\").seen, @import(\"gantry\").seen }); }";
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("preflight", "preflight"), try f.pin("gantry", "gantry") }), &.{ "preflight", "gantry" }, main);
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "preflight sees the integration head, gantry sees the integration head") != null);
    // The history fetched is kept: commit objects alone, under bay's data directory.
    const history = try f.dataDirPath(&.{ "history", try f.a.print("glint-{x}.git", .{fingerprint("glint")}) });
    try std.testing.expect(succeeded(try f.run(".", &.{ "git", "-C", history, "cat-file", "-e", try f.a.print("{s}^{{commit}}", .{older}) })));
}

test "a Zig killed before it exits is named with its signal, so no build fails without a sentence" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // no signals
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("p", "p", "0.1.0", "", &.{}, "pub const x = 1;");
    const killed = try Io.Dir.cwd().realPathFileAlloc(f.io, options.killed, f.a);
    try f.env.put("KILLED_ZIG", options.zig);
    try f.env.put("ZIG", killed);
    // The build bay runs (`bay build`, `bay dev`), and the listing a step is looked up in (`bay <step>`).
    for ([_][]const []const u8{ &.{ "build", "install" }, &.{"check-imports"} }) |args| {
        const ended = try f.bay("p", args);
        try std.testing.expect(refused(ended));
        try std.testing.expect(ended.term == .exited and ended.term.exited == 1);
        if (std.mem.find(u8, ended.stderr, "was ended by signal 9 (KILL) before it exited") == null) std.debug.print("bay {s}:\n{s}\n", .{ args[0], ended.stderr });
        try std.testing.expect(std.mem.find(u8, ended.stderr, "was ended by signal 9 (KILL) before it exited") != null);
        try std.testing.expect(std.mem.find(u8, ended.stderr, killed) != null);
    }
}

test "a package a workspace does not list builds with its own pins, though the workspace's file is above it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("c1", "c", "0.1.0", "", &.{}, "pub const version = \"0.1.0\";");
    try f.package("c2", "c", "0.1.1", "", &.{}, "pub const version = \"0.1.1\";");
    // c2 is developed in a workspace whose file sits above a scratch clone of
    // app, which the workspace does not list and is no member's checkout.
    try f.write(".", "bay.work", ".{ .members = .{ \"c2\" } }\n");
    try f.application("scratch/app", try f.pin("c", "c1"), &.{"c"}, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"app sees c {s}\\n\", .{@import(\"c\").version}); }");
    const built = try f.bay("scratch/app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    if (std.mem.find(u8, built.stderr, "app sees c 0.1.0") == null) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(std.mem.find(u8, built.stderr, "app sees c 0.1.0") != null);
    // A member, run from the workspace, still develops with it.
    try f.application("member", try f.pin("c", "c1"), &.{"c"}, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"member sees c {s}\\n\", .{@import(\"c\").version}); }");
    try f.write(".", "bay.work", ".{ .members = .{ \"c2\", \"member\" } }\n");
    const developed = try f.bay("member", &.{ "build", "run" });
    if (!succeeded(developed) or std.mem.find(u8, developed.stderr, "member sees c 0.1.1") == null) std.debug.print("{s}\n", .{developed.stderr});
    try std.testing.expect(std.mem.find(u8, developed.stderr, "member sees c 0.1.1") != null);
}
