const std = @import("std");
/// airlock's build, for its test seam.
const airlock_build = @import("airlock");
const zon = @import("build.zig.zon");

/// The bay program: std, aegis, airlock, almanac, ensign, hold, strand and warp; the `changelog`
/// module, std and aegis; and `zig_store`, aegis, airlock, hold and warp. Its tests are its
/// development build's (`bay test`).
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const exe = b.addExecutable(.{ .name = "bay", .root_module = program(b, b, target, optimize) });
    b.installArtifact(exe);
    b.step("run", "Run bay").dependOn(&b.addRunArtifact(exe).step);
    dist(b);
    // CHANGELOG.md as bay releases it, for a tool that checks a package against it (preflight).
    // Its imports are its own: a consumer adds none (preflight's compiled-API check builds it so).
    _ = b.addModule("changelog", .{ .root_source_file = b.path("src/changelog.zig"), .target = target, .optimize = optimize, .imports = &.{
        .{ .name = "aegis", .module = b.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
    } });
    // Zig's package store as bay keeps it (src/zig_store.zig), for a tool that keeps a package in it
    // without `zig fetch` (preflight's held toolchains and its graph check); held to what this
    // build gives it by test/zig_store.zig.
    _ = b.addModule("zig_store", .{ .root_source_file = b.path("src/zig_store.zig"), .target = target, .optimize = optimize, .imports = &.{
        .{ .name = "aegis", .module = b.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
        .{ .name = "airlock", .module = b.dependency("airlock", .{ .target = target, .optimize = optimize }).module("airlock") },
        .{ .name = "hold", .module = b.dependency("hold", .{ .target = target, .optimize = optimize }).module("hold") },
        .{ .name = "warp", .module = b.dependency("warp", .{ .target = target, .optimize = optimize }).module("warp") },
    } });
}

/// The programs a release carries, one per host bay runs on, built ReleaseSafe
/// and stripped: `zig-out/dist/bay-<arch>-<os>`, static on Linux. With one, bay
/// needs no Zig installed first; it installs the Zig each package names.
fn dist(b: *std.Build) void {
    const step = b.step("dist", "Build the release programs for every host into zig-out/dist");
    const hosts = [_][]const u8{ "x86_64-linux-musl", "aarch64-linux-musl", "x86_64-macos", "aarch64-macos", "x86_64-windows-gnu", "aarch64-windows-gnu" };
    for (hosts) |triple| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch |err| std.debug.panic("the release host {s} is no target triple: {t}", .{ triple, err });
        const target = b.resolveTargetQuery(query);
        const module = program(b, b, target, .safe);
        // Safety checks stay; the debug information a person has no use for does not.
        module.strip = true;
        const exe = b.addExecutable(.{ .name = "bay", .root_module = module });
        const os = @tagName(target.result.os.tag);
        const name = b.fmt("bay-{s}-{s}{s}", .{ @tagName(target.result.cpu.arch), os, target.result.exeFileExt() });
        step.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = "dist" } }, .dest_sub_path = name, .pdb_dir = .disabled }).step);
    }
}

/// The end-to-end tests `test-ci` runs, and `test-release`'s.
const ci_roots = [_][]const u8{ "test/resolution.zig", "test/tools.zig", "test/vendor.zig", "test/upgrade.zig", "test/fix.zig", "test/pin_tags.zig", "test/print.zig" };
const release_roots = [_][]const u8{ "test/release.zig", "test/train.zig", "test/train_plan.zig", "test/workspace.zig", "test/install.zig", "test/prebuilt.zig", "test/stop.zig" };

/// The roots whose tests start no thread, in the test or in the bay it starts, but for those that
/// hold one of `thread_words`, and but the one every bay hears a stop on, which is in the check by
/// test/stop.zig: the thread check leaves them out. Every other root's run in it whole,
/// a new root's among them.
const quiet_roots = [_][]const u8{ "test/resolution.zig", "test/tools.zig", "test/vendor.zig", "test/upgrade.zig", "test/fix.zig", "test/print.zig", "test/workspace.zig", "test/install.zig" };

/// What a test holds that has a thread: one it starts itself, a server bay downloads from, or a
/// bay that starts threads of its own, for a workspace's members or a release's gates.
const thread_words = [_][]const u8{ "FakeGitHub", ".concurrent(", ".async(", "Thread.spawn(", "--workspace", "\"release\"" };

/// The tests of trains that meet the system bay runs on: the lock a train holds, a tree changed
/// under it, a push cut short, and a train stopped and run again. They run with the releases, so on
/// macOS too.
const train_stops = [_][]const u8{
    "a train's dry run is refused while a train runs in the workspace, whose copies it would build in",
    "what a person changes in a member's tree while a train runs stays there, whether the train refuses the member for it or puts it back",
    "a train's member whose version commit the remote took keeps it where the remote cannot be read back, and the next train takes it up",
    "a train run again builds only the release commits whose inputs changed since its plan built them, and forgets them once it releases everything",
};

/// The tests of trains that take the longest, a program of their own beside the other trains':
/// one after another they outlast a hosted Windows job, where a train's test takes seven to nine
/// times what it does on Linux (nightly 52038459851). Dealt by the time each takes there, so
/// that both programs end together. A new test runs with the others.
const train_long = [_][]const u8{
    "a member of a held train changed since is checked again and the members after it re-pinned onto it; one cut again stops the train before anything is out, until the batch is held again",
    "a train releases each member on the green runs of the head it is cut from; one whose runs are not green is refused with nothing of it made, and a member not depending on it is released still",
    "a train held with --no-push puts nothing on a remote, each member pinned at the one held before it, and the next train lands and tags them and checks none again",
};

/// The tests of what a train builds: each member on the pins it writes, and nothing a build before
/// it made. A step of their own (`test-train-builds`), which Windows runs in the job of the installs:
/// with the other trains they are past a job there.
const train_builds = [_][]const u8{
    "a train builds a member pinned below a released member at the pins it writes, before anything moves",
    "a train builds a member's tool from its pin, a member released before it as well, and moves the pin of none",
    "a train builds each member on the pins it moved it to, and one that does not build goes no further",
    "a train lands each release commit built where its plan built it, so its landing compiles nothing its plan compiled",
    "a train run again with another value of a variable its build reads builds its release commits again",
    "a train run again from another shell, its TERM another, builds no release commit its plan built",
};

/// The tests in `text`, a test root's source, that hold one of `words`, or every one where `words` is null.
fn testsHolding(b: *std.Build, text: []const u8, words: ?[]const []const u8) []const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var name: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "test \"") and std.mem.endsWith(u8, line, "\" {")) name = line["test \"".len .. line.len - "\" {".len];
        if (std.mem.eql(u8, line, "}")) name = null;
        const open = name orelse continue;
        const holds = if (words) |list| for (list) |word| {
            if (std.mem.find(u8, line, word) != null) break true;
        } else false else true;
        if (!holds) continue;
        names.append(b.allocator, open) catch @panic("OOM");
        name = null;
    }
    return names.items;
}

/// The programs the tests of trains are dealt to.
const TrainPart = enum {
    stops,
    long,
    builds,
    others,

    /// The one `name` is in: that of the list that has it, or the others.
    fn of(name: []const u8) TrainPart {
        return if (lists(&train_stops, name)) .stops else if (lists(&train_long, name)) .long else if (lists(&train_builds, name)) .builds else .others;
    }
};

/// The tests in `text` of one program of trains: those `train_stops`, `train_long` or
/// `train_builds` names, or the others.
fn trainTests(b: *std.Build, text: []const u8, part: TrainPart) []const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (testsHolding(b, text, null)) |name| if (TrainPart.of(name) == part) names.append(b.allocator, name) catch @panic("OOM");
    return names.items;
}

/// The programs the thread check runs `names` of `root` in. A program's tests run one after
/// another, and Zig's build runner may start one on the thread that hands out the others, which
/// then wait for its end: so the roots that take longest are dealt to several, the trains' as
/// `release_parts` deals them, and the releases' by turns. test/threads.zig holds that each test is in one.
fn threadPrograms(b: *std.Build, root: []const u8, names: []const []const u8) []const []const []const u8 {
    const is_release = std.mem.eql(u8, root, "test/release.zig");
    const is_train = std.mem.eql(u8, root, "test/train.zig");
    var dealt: [@typeInfo(TrainPart).@"enum".field_names.len]std.ArrayList([]const u8) = @splat(.empty);
    for (names, 0..) |name, i| {
        const program_index = if (is_release) i % 2 else if (is_train) @backingInt(TrainPart.of(name)) else 0;
        dealt[program_index].append(b.allocator, name) catch @panic("OOM");
    }
    var programs: std.ArrayList([]const []const u8) = .empty;
    for (dealt) |its| if (its.items.len != 0) programs.append(b.allocator, its.items) catch @panic("OOM");
    return programs.items;
}

fn lists(names: []const []const u8, name: []const u8) bool {
    for (names) |one| if (std.mem.eql(u8, one, name)) return true;
    return false;
}

/// Whether this build is ThreadSanitizer's (`-Dci-tsan`), an option preflight declares after the
/// steps it reads are made.
fn sanitizesThreads(b: *std.Build) bool {
    const given = b.user_input_options.get("ci-tsan") orelse return false;
    return switch (given) {
        .flag => true,
        .scalar => |text| std.mem.eql(u8, text, "true"),
        else => false,
    };
}

/// bay's development: its tests, on shakedown, under preflight's gate.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const package = b.dependency("bay", .{ .target = target, .optimize = optimize }).builder;
    const step = b.step("test", "Run the tests: test-ci's and test-release's");
    // What the hosted test jobs run (`ci-test`), in every tier, and the heavy leg the nightly
    // tier runs in jobs of its own (ci/workflow.json): a train's tests build each member's
    // tree with Zig at every pin it moves, a build runner each at std's floor, which one
    // hosted ci job could not hold beside the rest (land/bay-tiers' ci run 46183799418).
    const ci_tests = b.step("test-ci", "Run the tests the hosted test jobs run: the units, resolution, tools, vendoring and upgrades end to end, and one release");
    const release_tests = b.step("test-release", "Run the nightly tier's heavy leg: bay release end to end (one package's release, a train's run and its plan), workspaces, installs and prebuilts");
    // Its parts, which the nightly tier runs as jobs. macOS runs the first two, which meet the
    // system: files and links, programs replaced as they run, processes and their streams, locks.
    // bay's own code asks for Windows and never for macOS, so the order a train builds and pushes in
    // is Linux's there; Linux and Windows run all five.
    const release_parts: ReleaseParts = .{
        .installs = b.step("test-installs", "Run test-release's installs, prebuilts and workspaces"),
        .releases = b.step("test-releases", "Run test-release's releases of one package, and the trains that are stopped or met by another"),
        .trains = b.step("test-trains", "Run test-release's other trains"),
        .train_builds = b.step("test-train-builds", "Run test-release's trains that hold what a train builds, and what it does not build again"),
        .plans = b.step("test-plans", "Run test-release's plans of a train"),
    };
    for ([_]*std.Build.Step{ release_parts.installs, release_parts.releases, release_parts.trains, release_parts.train_builds, release_parts.plans }) |part| release_tests.dependOn(part);
    // The thread check (`-Dci-tsan`, hardened-tsan's) takes `test-threads` for `test`: what it leaves
    // out has one thread in every process (`quiet_roots`), so ThreadSanitizer had nothing to compare
    // there, and with it the run took up to 2,035 s of tests and outgrew its job (nightly
    // 51834668710). Every other run's `test` holds test-release too, whose hosted jobs take
    // preflight's runner through it.
    const thread_tests = b.step("test-threads", "Run the tests that start threads, or a bay that does: what the thread check runs");
    if (sanitizesThreads(b)) {
        step.dependOn(thread_tests);
    } else {
        step.dependOn(ci_tests);
        step.dependOn(release_tests);
    }
    const check = b.step("check", "Compile the program and the tests without running them");
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize }).module("shakedown");
    const test_filter = b.option([]const u8, "test-filter", "Run only the tests whose names hold this");
    const filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};
    tests(b, package, target, optimize, shakedown, filters, ci_tests, release_parts, thread_tests, check);
    // The release tier fuzzes the properties and runs the suite under ThreadSanitizer: a
    // workspace runs its members on threads of its own. The fuzz runs take `test-unit`, the one
    // binary that holds the properties: with the whole `test` each end-to-end binary was built for
    // the fuzzer too, and the hosted job's time went before an input ran (nightly 49523416582). The
    // ThreadSanitizer run takes `test`, which holds `test-threads` alone there.
    tools.preflight.addCi(b, package, .{ .tests = ci_tests, .test_timeout = .{ .bound = .{ .limit = .fromSeconds(600), .reason = "an end-to-end test builds its fixtures' packages with Zig from cold, a build runner each; a train builds every member's release commit before it moves and again as it lands, which a hosted Windows or macOS runner takes past four minutes" } }, .hardened = .{ .fuzz_step = "test-unit", .tsan_step = "test" } });
}

/// bay's root module from `package`'s sources, built in `b`, with aegis, airlock, ensign, hold
/// and warp, which read the archives it unpacks, strand, which reads and writes its JSON and ZON, almanac, its dates,
/// conduit, which starts and stops what it runs, and reactor, which hears a stop sent to it.
fn program(b: *std.Build, package: *std.Build, target: std.Build.ResolvedTarget, optimize: ?std.lang.Optimize) *std.Build.Module {
    const aegis = package.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
    const airlock = package.dependency("airlock", .{ .target = target, .optimize = optimize }).module("airlock");
    const ensign = package.dependency("ensign", .{ .target = target, .optimize = optimize }).module("ensign");
    const hold = package.dependency("hold", .{ .target = target, .optimize = optimize }).module("hold");
    const warp = package.dependency("warp", .{ .target = target, .optimize = optimize }).module("warp");
    const strand = package.dependency("strand", .{ .target = target, .optimize = optimize }).module("strand");
    const almanac = package.dependency("almanac", .{ .target = target, .optimize = optimize }).module("almanac");
    const conduit = package.dependency("conduit", .{ .target = target, .optimize = optimize });
    const reactor = package.dependency("reactor", .{ .target = target, .optimize = optimize }).module("reactor");
    const own = b.addOptions();
    own.addOption([]const u8, "version", zon.version);
    own.addOption([]const u8, "date", released(zon.version));
    return b.createModule(.{ .root_source_file = package.path("src/main.zig"), .target = target, .optimize = optimize, .imports = &.{
        .{ .name = "aegis", .module = aegis },
        .{ .name = "airlock", .module = airlock },
        .{ .name = "ensign", .module = ensign },
        .{ .name = "hold", .module = hold },
        .{ .name = "warp", .module = warp },
        .{ .name = "strand", .module = strand },
        .{ .name = "almanac", .module = almanac },
        .{ .name = "conduit", .module = conduit.module("conduit") },
        .{ .name = "conduit.tty", .module = conduit.module("conduit.tty") },
        .{ .name = "reactor", .module = reactor },
        .{ .name = "own", .module = own.createModule() },
    } });
}

/// The day `version` was released, as its CHANGELOG heading gives it (`## [0.2.2] - 2026-10-27`);
/// empty for a version not yet released. The manual pages carry it.
fn released(comptime version: []const u8) []const u8 {
    const heading = "\n## [" ++ version ++ "] - ";
    const changelog = @embedFile("CHANGELOG.md");
    const at = std.mem.find(u8, changelog, heading) orelse return "";
    const rest = changelog[at + heading.len ..];
    return rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len];
}

/// `test-release`'s parts, a step each.
const ReleaseParts = struct { installs: *std.Build.Step, releases: *std.Build.Step, trains: *std.Build.Step, train_builds: *std.Build.Step, plans: *std.Build.Step };

/// The unit tests, their properties on `shakedown`, and bay end to end over real packages,
/// run with the Zig that builds it, those named by `filters` alone when there are any. `step` runs
/// them, `threads` those that start threads or a bay that does; `check` only compiles them, and the program.
fn tests(b: *std.Build, package: *std.Build, target: std.Build.ResolvedTarget, optimize: ?std.lang.Optimize, shakedown: *std.Build.Module, filters: []const []const u8, step: *std.Build.Step, release_parts: ReleaseParts, threads: *std.Build.Step, check: *std.Build.Step) void {
    // The tests' one way of linking a folder, tested on its own.
    const link = b.createModule(.{ .root_source_file = package.path("test/link.zig"), .target = target, .optimize = optimize });
    const link_test = b.addTest(.{ .root_module = link, .filters = filters });
    step.dependOn(&b.addRunArtifact(link_test).step);
    check.dependOn(&link_test.step);
    // bay's readers of GitHub's answers, on answers GitHub gave (test/github/).
    const strand = package.dependency("strand", .{ .target = target, .optimize = optimize }).module("strand");
    const github = b.createModule(.{ .root_source_file = package.path("src/github.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "strand", .module = strand }} });
    const answers = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = package.path("test/github.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "github", .module = github }},
    }), .filters = filters });
    step.dependOn(&b.addRunArtifact(answers).step);
    check.dependOn(&answers.step);
    // The `zig_store` module as a package depending on bay takes it.
    const store_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = package.path("test/zig_store.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zig_store", .module = package.modules.get("zig_store").? }}, // safe: `build` adds it
        }),
        .filters = filters,
    });
    step.dependOn(&b.addRunArtifact(store_test).step);
    check.dependOn(&store_test.step);
    const unit_module = program(b, package, target, optimize);
    unit_module.addImport("shakedown", shakedown);
    unit_module.addImport("airlock.testing", airlock_build.testing(package.dependency("airlock", .{ .target = target, .optimize = optimize }), shakedown));
    unit_module.addImport("link", link);
    const unit = b.addTest(.{ .root_module = unit_module, .filters = filters });
    const run_unit = b.addRunArtifact(unit);
    step.dependOn(&run_unit.step);
    threads.dependOn(&run_unit.step);
    b.step("test-unit", "Run the unit tests alone, the properties the fuzz steps fuzz among them").dependOn(&run_unit.step);
    check.dependOn(&unit.step);
    const exe = b.addExecutable(.{ .name = "bay", .root_module = program(b, package, target, optimize) });
    // The thread check reads the bay the tests start as well, whole: preflight builds
    // ThreadSanitizer into the tests' modules, the dependencies bay shares with them, and not into
    // bay's own source, whose threads run a workspace's members, a release's gates and a download.
    if (sanitizesThreads(b)) {
        exe.use_llvm = true;
        for (exe.root_module.getGraph().modules) |module| {
            module.sanitize_thread = true;
            module.link_libc = true;
        }
    }
    check.dependOn(&exe.step);
    const options = b.addOptions();
    options.addOptionPath("bay", exe.getEmittedBin());
    options.addOption([]const u8, "zig", b.graph.zig_exe);
    // The build's own global cache, whose compiled directories the tests' Zig takes.
    options.addOptionPathUntracked("global_cache", b.graph.path(.global_cache, "."));
    options.addOption([]const u8, "version", zon.version);
    // The release tests push over git's SSH transport through this stand-in for ssh.
    const ssh = b.addExecutable(.{ .name = "ssh", .root_module = b.createModule(.{ .root_source_file = package.path("test/ssh.zig"), .target = target, .optimize = optimize }) });
    check.dependOn(&ssh.step);
    options.addOptionPath("ssh", ssh.getEmittedBin());
    // A Zig killed before it exits, which bay must name where nothing else says a word.
    const killed = b.addExecutable(.{ .name = "killed", .root_module = b.createModule(.{ .root_source_file = package.path("test/killed.zig"), .target = target, .optimize = optimize }) });
    check.dependOn(&killed.step);
    options.addOptionPath("killed", killed.getEmittedBin());
    const host = b.graph.host.result;
    // Each a binary of its own, which a job runs beside the others: the tests build packages
    // with Zig, a build runner each, and run one after another inside their binary (the
    // release tests were twelve minutes of one on a Mac, the resolution tests six). The
    // heavy leg's run in `release_parts`, each binary compiled with the tests its part takes, and
    // one test of a package's release in `step` as well, the hosted test jobs' smoke of it. A run
    // filtered by hand (`-Dtest-filter`) runs each binary's matches in the first part.
    const Run = struct { root: []const u8, into: *std.Build.Step, filters: []const []const u8 };
    var runs: std.ArrayList(Run) = .empty;
    for (ci_roots) |root| runs.append(b.allocator, .{ .root = root, .into = step, .filters = filters }) catch @panic("OOM");
    if (filters.len != 0) {
        for (release_roots) |root| runs.append(b.allocator, .{ .root = root, .into = release_parts.installs, .filters = filters }) catch @panic("OOM");
    } else {
        const train = @embedFile("test/train.zig");
        const plan = @embedFile("test/train_plan.zig");
        const stops = [_][]const []const u8{ trainTests(b, train, .stops), trainTests(b, plan, .stops) };
        const long = trainTests(b, train, .long);
        const builds = trainTests(b, train, .builds);
        if (stops[0].len + stops[1].len != train_stops.len) @panic("train_stops names a test that neither test/train.zig nor test/train_plan.zig has");
        if (long.len != train_long.len) @panic("train_long names a test that test/train.zig has not");
        if (builds.len != train_builds.len) @panic("train_builds names a test that test/train.zig has not");
        for ([_]Run{
            .{ .root = "test/install.zig", .into = release_parts.installs, .filters = &.{} },
            .{ .root = "test/prebuilt.zig", .into = release_parts.installs, .filters = &.{} },
            .{ .root = "test/stop.zig", .into = release_parts.installs, .filters = &.{} },
            .{ .root = "test/workspace.zig", .into = release_parts.installs, .filters = &.{} },
            .{ .root = "test/release.zig", .into = release_parts.releases, .filters = &.{} },
            .{ .root = "test/train.zig", .into = release_parts.releases, .filters = stops[0] },
            .{ .root = "test/train_plan.zig", .into = release_parts.releases, .filters = stops[1] },
            .{ .root = "test/train.zig", .into = release_parts.trains, .filters = long },
            .{ .root = "test/train.zig", .into = release_parts.trains, .filters = trainTests(b, train, .others) },
            .{ .root = "test/train.zig", .into = release_parts.train_builds, .filters = builds },
            .{ .root = "test/train_plan.zig", .into = release_parts.plans, .filters = trainTests(b, plan, .others) },
        }) |one| runs.append(b.allocator, one) catch @panic("OOM");
        runs.append(b.allocator, .{ .root = "test/release.zig", .into = step, .filters = &.{"a release cuts the section, gates that commit, and pushes the branch and its tag at once"} }) catch @panic("OOM");
    }
    // Each test of a root the thread check runs whole, by its root, as often as a program names it.
    var thread_names: std.ArrayList([]const u8) = .empty;
    inline for (ci_roots ++ release_roots) |root| {
        const quiet = for (quiet_roots) |one| {
            if (std.mem.eql(u8, one, root)) break true;
        } else false;
        var named: std.ArrayList([]const u8) = .empty;
        for (testsHolding(b, @embedFile(root), if (quiet) &thread_words else null)) |name| {
            for (filters) |filter| {
                if (std.mem.find(u8, name, filter) == null) break;
            } else named.append(b.allocator, name) catch @panic("OOM");
        }
        for (threadPrograms(b, root, named.items)) |names| runs.append(b.allocator, .{ .root = root, .into = threads, .filters = names }) catch @panic("OOM");
        // Whatever tests are asked for by hand, the list holds them all.
        if (!quiet) for (threadPrograms(b, root, testsHolding(b, @embedFile(root), null))) |names| {
            for (names) |name| thread_names.append(b.allocator, b.fmt("{s}: {s}", .{ root, name })) catch @panic("OOM");
        };
    }
    for (runs.items) |run| {
        const compiled = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = package.path(run.root),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "options", .module = options.createModule() },
                    .{ .name = "link", .module = link },
                    .{ .name = "zig_store", .module = package.modules.get("zig_store").? }, // safe: `build` adds it
                },
            }),
            .filters = run.filters,
        });
        // The threads' binaries hold tests `check` compiles in the others.
        if (run.into != threads) check.dependOn(&compiled.step);
        // End to end, bay runs the Zig that builds it, which runs on this host alone: a
        // build for another machine (the riscv64 kernel's leg) runs the unit tests there.
        if (target.result.cpu.arch != host.cpu.arch or target.result.os.tag != host.os.tag) continue;
        // The tests run bay, Zig and git on packages they write, none of which is an input
        // Zig tracks: a run is never taken from the cache.
        const run_end_to_end = b.addRunArtifact(compiled);
        run_end_to_end.has_side_effects = true;
        run.into.dependOn(&run_end_to_end.step);
    }
    // What the thread check leaves out has no thread (test/threads.zig).
    const threads_options = b.addOptions();
    threads_options.addOption([]const []const u8, "quiet_roots", &quiet_roots);
    threads_options.addOption([]const []const u8, "thread_words", &thread_words);
    threads_options.addOption([]const []const u8, "roots", &(ci_roots ++ release_roots));
    threads_options.addOption([]const []const u8, "thread_names", thread_names.items);
    threads_options.addOptionPathUntracked("sources", package.path("src"));
    const threads_test = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = package.path("test/threads.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "options", .module = threads_options.createModule() }} }), .filters = filters });
    check.dependOn(&threads_test.step);
    // It reads bay's sources, no input Zig tracks, on the machine that has them.
    if (target.result.cpu.arch == host.cpu.arch and target.result.os.tag == host.os.tag) {
        const run_threads = b.addRunArtifact(threads_test);
        run_threads.has_side_effects = true;
        step.dependOn(&run_threads.step);
    }
}
