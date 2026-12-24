const std = @import("std");
/// airlock's build, for its test seam.
const airlock_build = @import("airlock");
const zon = @import("build.zig.zon");

/// The bay program: std, aegis, airlock, almanac, ensign, hold, strand and warp; the `changelog`
/// module, std and aegis; and `zig_store`, aegis and airlock. Its tests are its development
/// build's (`bay test`).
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

/// The nightly tier's heavy leg in three fixed parts, on macOS and on Windows, where the whole leg
/// is past a job's 20 minutes (ci/workflow.json): three jobs on Windows, and on macOS, whose
/// runners are few, two and a step in the ReleaseSafe suite's job, so the third part is the
/// smallest. Linux runs it whole, in about 6, so the nightly tier fits its jobs: bay release end
/// to end, whose train tests build every member's tree at each pin they move, and the workspaces,
/// installs and prebuilts, which the hosted test jobs left no room for (bay main's push run
/// 46189216143, macOS Debug's watchdog at 7m28s). Two halves took a hosted Windows job 9 and 11
/// minutes one day and 16 and past its 17 the next (nightlies 51243142637 and 51609981692), so the
/// parts leave room for a machine half as fast. They were balanced once from each test's time in
/// those runs and are written here, not measured again: a test added to release.zig, train.zig,
/// train_plan.zig, workspace.zig, install.zig or prebuilt.zig joins a part here, which
/// test/release_parts.zig holds every one of them to.
const release_parts_list = [3][]const Share{
    &.{
        .{ .root = "test/release.zig", .tests = &.{
            "bay pin moves a package onto a dependency's release: pushed with no tag alone, released with the entries before it",
            "a dry run builds the version commit of a package that holds a link",
            "a release cuts the section, gates that commit, and pushes the branch and its tag at once",
            "bay pin moves a tool onto its release, which the CHANGELOG names as what the package is developed with",
            "a release stopped after its commit or its push is finished, and never tags a commit no gate passed",
            "a release on GitHub is proved by every job of its release tier green on the head it is cut from, in any run, refused before anything is made naming each job no green run holds, and refused unlanded where it is not that head cut",
            "the machine that releases runs the jobs any machine runs, whatever its environment says",
            "a red gate tags nothing, pushes nothing, and puts the branch back",
            "a release's gate builds with the Zig the manifest names, never the shell's ZIG",
            "bay audit releases names once the tags cut from a head that holds no ci/plan.json, whose jobs it does not read, and holds them to the rest",
        } },
        .{ .root = "test/train.zig", .tests = &.{
            "a train builds a member pinned below a released member at the pins it writes, before anything moves",
            "a train run again builds only the release commits whose inputs changed since its plan built them, and forgets them once it releases everything",
            "a train run again from another shell, its TERM another, builds no release commit its plan built",
            "a train builds each member on the pins it moved it to, and one that does not build goes no further",
            "a train refuses a development pin on a member it builds at the pin, at a commit the member's origin does not hold",
            "a train lands each release commit built where its plan built it, so its landing compiles nothing its plan compiled",
            "a train builds a member's tool from its pin, a member released before it as well, and moves the pin of none",
        } },
        .{ .root = "test/train_plan.zig", .tests = &.{
            "a train's plan pins a member with nothing to release at its release, in every member's tree, as the run does",
            "a train's plan resolves each member as its run on GitHub does: a released tool's pin its batch's version commit does not contain is refused",
        } },
        .{ .root = "test/install.zig", .tests = &.{
            "commit pins of one package are ordered by its history: a fix's commit and a release diverge, a commit containing both is selected",
            "an update of an install replaces no file bay did not install",
            "an install puts a library's versioned names, links to it, beside it, and an uninstall removes them",
            "an install from a repository's URL builds its newest release, as add pins it",
            "two commits that say one version are no longer two contents: the newer one is selected",
            "a development build that fetches lazy packages while it configures builds the package under development where bay forked it",
            "an install made at a release is updated to the newest release on its line",
        } },
        .{ .root = "test/prebuilt.zig", .tests = &.{
            "bay add pins a prebuilt as it is served once its publisher vouches for it, and writes nothing when it does not",
            "a package's step, named first and alone, has every prebuilt its build takes, one asked for after another too",
        } },
        .{ .root = "test/workspace.zig", .tests = &.{
            "a workspace is one graph: its tidy settles in one pass, development pins included",
            "with no Zig named and none on the PATH, a new package is made by the Zig bay was built with",
            "bays run at once in one package each build, the forks made once between them",
            "a diamond on a package whose nested package keeps its version builds the selected one's",
            "a package that is a directory in one place and pinned in another is refused, and an override makes it one",
            "a dependency added where the graph is refused leaves the manifest as it was",
        } },
    },
    &.{
        .{ .root = "test/release.zig", .tests = &.{
            "a package on GitHub with a workflow of its own and no ci/plan.json is gated here, and said to be",
            "a release on GitHub carries a release-<file> its proving run lists past the first page of its artifacts",
            "bay pin pushes a re-pin of a package GitHub's runs prove with no tag, its entries released once that head's runs are green",
            "a release on GitHub is published with its section as notes and the dist step's programs; one left without a token is finished at its tag",
            "each refusal names its cause and leaves the branch, the tags and the remote as they were",
            "two branches adding lines under one group rebase with no conflict, and release as one group",
            "a release whose version commit cannot be made leaves the tree as it was, and what it wrote in a git tree it names",
            "a release whose git fails to reach its remote twice, as a network briefly not there, is released at the third try",
            "a package whose releases are tagged with no v goes on from the last one, which is not taken for a release under way",
        } },
        .{ .root = "test/train.zig", .tests = &.{
            "a train run again with another value of a variable its build reads builds its release commits again",
            "a train releases a member's maintenance line from its line's branch, and pins its dependents at that patch",
            "what a person changes in a member's tree while a train runs stays there, whether the train refuses the member for it or puts it back",
            "a train releases each member on the green runs of the head it is cut from; one whose runs are not green is refused with nothing of it made, and a member not depending on it is released still",
            "a train's member whose version commit the remote took keeps it where the remote cannot be read back, and the next train takes it up",
        } },
        .{ .root = "test/train_plan.zig", .tests = &.{
            "a train's plan moves a member it releases in every tree it reaches, as the run does",
            "a train's plan is what its run tags: a first release the manifest's version, a later one its change's",
            "a train's dry run is refused while a train runs in the workspace, whose copies it would build in",
            "a train's plan takes up a release under way as its run does: its version, and the members after it moved onto it",
            "a train names a release under way's re-pins in its own section, in its plan and its run, and tags it",
        } },
        .{ .root = "test/install.zig", .tests = &.{
            "an install replaces a program that is running, and names what still runs from the install before",
            "an install that stops part way is recorded with every file it was to put in place, and --force takes another's file",
            "a workspace's members installed at once are each recorded, and each uninstalled",
            "a package a workspace does not list builds with its own pins, though the workspace's file is above it",
            "an install builds what the package ships, whatever its development pins",
            "bay writes its manual: a command's page, or every page into a directory as man finds them",
            "an install of a directory builds with the packages its paths name, as they are now, and with its overrides",
            "an install of a name recorded under another prefix is refused, naming that install, unless --force moves it",
        } },
        .{ .root = "test/prebuilt.zig", .tests = &.{
            "a development build brings the prebuilts its tools are built from, a lazy one only when a tool's configuration asks for it, and the package's build none of them",
            "bay update moves a prebuilt to another URL as bay add checks it; bay outdated and bay licenses say what they read of it",
        } },
        .{ .root = "test/workspace.zig", .tests = &.{
            "a workspace's train: a dependent landed from a scratch checkout pins its dependency's new release",
            "a member a build reaches by path is built from that path, with no fork Zig would refuse",
            "a member reached by its directory and pinned by hash in one build is refused",
            "a member whose pins are behind builds from a copy with them rewritten, and only its own tidy writes it",
            "a workspace's members may each name packages whose lines coexist, and a package naming itself is refused",
            "a path dependency with pins behind the selection is refused, as Zig would build them as written",
            "a member reached by its directory with pins behind the selection is refused, and builds once tidied",
            "a package naming a Zig older than bay builds with is refused in a sentence",
        } },
    },
    &.{
        .{ .root = "test/release.zig", .tests = &.{
            "a dry run's tidy resolves the package itself in its copy, with tidy's pins: a member pinned at an older release builds once",
            "a maintenance line releases its patches from its own branch, made from its last tag, and never a new line or onto main",
            "a release goes only to the remote's default branch, which a branch with no upstream takes as its upstream",
            "a dry run makes the release commit in a copy at its version and builds it, refusing one that does not build there",
            "a machine gates the release beside this one, and its red stops it",
            "the version is the section's largest change, and a dry run changes nothing",
            "a release's GitHub Release is finished at its tag wherever the default branch stands, the latest only where no later version is tagged",
            "a fake GitHub's route answers its own path, its queries and an open name at its end, never a path below it nor a longer name",
            "a release on GitHub carries each release-<file> its proving runs offer, as <file>, fetched from where GitHub sends it without the token; an expired one or another artifact is not offered",
            "a package whose tool is pinned at no version tag, or by a hash its tag does not hold, is not released, and one whose tool is at its release is",
            "bay audit releases names each tag since the first proved release that bay release did not make, and the ones before it once",
            "bay audit releases in a shallow clone that lacks the head a release is cut from says so, and passes once its history is there",
        } },
        .{ .root = "test/train.zig", .tests = &.{
            "a workspace's train releases its members in order, each pinned at the release before it, whatever each says of its own gate",
            "a train's member moves its pin of a batch member from the head that member was cut from onto its version commit, and is released on its own base's runs; a pin of another commit of it is refused, the member put back",
        } },
        .{ .root = "test/train_plan.zig", .tests = &.{
            "a train's plan refuses the pins its run refuses: a package no member, pinned at a commit",
            "a train's dry run refuses a member not on its remote's default branch, as its run does",
            "a train's plan refuses a release under way where its run does: entries waiting in its [Unreleased] section",
            "a train's dry run runs each closing re-pin's generate against the trees being released, and refuses with what it says",
            "a release's graph holds each package at a version under one hash, in the plan and the run",
        } },
        .{ .root = "test/install.zig", .tests = &.{
            "a development build runs what it builds in the package's directory, wherever bay is run from",
            "bay names its version, the one its manifest gives",
            "a Zig killed before it exits is named with its signal, so no build fails without a sentence",
        } },
        .{ .root = "test/prebuilt.zig", .tests = &.{
            "a build brings the prebuilts it takes: one not lazy before it runs, a lazy one only when its configuration asks for it",
            "a prebuilt whose publisher signs with OpenPGP is pinned by the key file its package ships, and brought again by it",
            "a prebuilt pin is brought by bay fetch, checked by its digest and its publisher's signature, and built from",
            "a package that pins a prebuilt is released once its URL is read again and gives the pinned archive, and refused where it gives none",
        } },
        .{ .root = "test/workspace.zig", .tests = &.{
            "a tool that is a member of the workspace is built from its tree, on the members' trees, and one that is no member as it was released",
            "a member checked out a second time is that member, and tidy there keeps its own pins",
            "a diamond on a package with a package nested by path builds one of each",
            "a coexisting line that needs its pins rewritten is refused",
        } },
    },
};

/// A test root and the names of its tests a part runs, as Zig filters them.
const Share = struct { root: []const u8, tests: []const []const u8 };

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
    // In the three fixed parts the nightly tier runs as jobs of their own (test/release_parts.zig).
    const release_parts = [3]*std.Build.Step{ b.step("test-release-1", "Run the first part of test-release, a nightly job"), b.step("test-release-2", "Run the second part of test-release, a nightly job"), b.step("test-release-3", "Run the third part of test-release, a nightly job") };
    for (release_parts) |part| release_tests.dependOn(part);
    step.dependOn(ci_tests);
    step.dependOn(release_tests);
    const check = b.step("check", "Compile the program and the tests without running them");
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize }).module("shakedown");
    const test_filter = b.option([]const u8, "test-filter", "Run only the tests whose names hold this");
    const filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};
    tests(b, package, target, optimize, shakedown, filters, ci_tests, release_parts, check);
    // The release tier fuzzes the properties and runs the suite under ThreadSanitizer: a
    // workspace runs its members on threads of its own. The fuzz runs take `test-unit`, the one
    // binary that holds the properties: with the whole `test` each end-to-end binary was built for
    // the fuzzer too, and the hosted job's time went before an input ran (nightly 49523416582). The
    // ThreadSanitizer run takes `test`, which gives test-release's runs preflight's runner too.
    tools.preflight.addCi(b, package, .{ .tests = ci_tests, .test_timeout = .{ .bound = .{ .limit = .fromSeconds(600), .reason = "an end-to-end test builds its fixtures' packages with Zig from cold, a build runner each; a train builds every member's release commit before it moves and again as it lands, which a hosted Windows or macOS runner takes past four minutes" } }, .hardened = .{ .fuzz_step = "test-unit", .tsan_step = "test" } });
}

/// bay's root module from `package`'s sources, built in `b`, with aegis, airlock, ensign, hold
/// and warp, which read the archives it unpacks, strand, which reads and writes its JSON and ZON, and almanac, its dates.
fn program(b: *std.Build, package: *std.Build, target: std.Build.ResolvedTarget, optimize: ?std.lang.Optimize) *std.Build.Module {
    const aegis = package.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
    const airlock = package.dependency("airlock", .{ .target = target, .optimize = optimize }).module("airlock");
    const ensign = package.dependency("ensign", .{ .target = target, .optimize = optimize }).module("ensign");
    const hold = package.dependency("hold", .{ .target = target, .optimize = optimize }).module("hold");
    const warp = package.dependency("warp", .{ .target = target, .optimize = optimize }).module("warp");
    const strand = package.dependency("strand", .{ .target = target, .optimize = optimize }).module("strand");
    const almanac = package.dependency("almanac", .{ .target = target, .optimize = optimize }).module("almanac");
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

/// The unit tests, their properties on `shakedown`, and bay end to end over real packages,
/// run with the Zig that builds it, those named by `filters` alone when there are any. `step` runs
/// them; `check` only compiles them, and the program.
fn tests(b: *std.Build, package: *std.Build, target: std.Build.ResolvedTarget, optimize: ?std.lang.Optimize, shakedown: *std.Build.Module, filters: []const []const u8, step: *std.Build.Step, release_parts: [3]*std.Build.Step, check: *std.Build.Step) void {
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
    b.step("test-unit", "Run the unit tests alone, the properties the fuzz steps fuzz among them").dependOn(&run_unit.step);
    check.dependOn(&unit.step);
    const exe = b.addExecutable(.{ .name = "bay", .root_module = program(b, package, target, optimize) });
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
    // heavy leg's (bay release's, the workspaces', the installs', the prebuilts') run in the three parts of
    // `release_parts`, each binary compiled with the names its part takes, and one test of a
    // package's release in `step` as well, the hosted test jobs' smoke of it. A run filtered
    // by hand (`-Dtest-filter`) runs each binary's matches in the first part.
    const Run = struct { root: []const u8, into: *std.Build.Step, filters: []const []const u8 };
    var runs: std.ArrayList(Run) = .empty;
    for ([_][]const u8{ "test/resolution.zig", "test/tools.zig", "test/vendor.zig", "test/upgrade.zig", "test/fix.zig", "test/pin_tags.zig" }) |root| runs.append(b.allocator, .{ .root = root, .into = step, .filters = filters }) catch @panic("OOM");
    if (filters.len != 0) {
        for ([_][]const u8{ "test/release.zig", "test/train.zig", "test/train_plan.zig", "test/workspace.zig", "test/install.zig", "test/prebuilt.zig" }) |root| runs.append(b.allocator, .{ .root = root, .into = release_parts[0], .filters = filters }) catch @panic("OOM");
    } else {
        for (release_parts_list, release_parts) |part, into| for (part) |share| runs.append(b.allocator, .{ .root = share.root, .into = into, .filters = share.tests }) catch @panic("OOM");
        runs.append(b.allocator, .{ .root = "test/release.zig", .into = step, .filters = &.{"a release cuts the section, gates that commit, and pushes the branch and its tag at once"} }) catch @panic("OOM");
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
        check.dependOn(&compiled.step);
        // End to end, bay runs the Zig that builds it, which runs on this host alone: a
        // build for another machine (the riscv64 kernel's leg) runs the unit tests there.
        if (target.result.cpu.arch != host.cpu.arch or target.result.os.tag != host.os.tag) continue;
        // The tests run bay, Zig and git on packages they write, none of which is an input
        // Zig tracks: a run is never taken from the cache.
        const run_end_to_end = b.addRunArtifact(compiled);
        run_end_to_end.has_side_effects = true;
        run.into.dependOn(&run_end_to_end.step);
    }
    // The parts hold every test of the six binaries, once (test/release_parts.zig).
    const listed = b.addOptions();
    var entries: std.ArrayList([]const u8) = .empty;
    for (release_parts_list, 1..) |part, number| for (part) |share| for (share.tests) |name| entries.append(b.allocator, b.fmt("{d}\t{s}\t{s}", .{ number, share.root, name })) catch @panic("OOM");
    listed.addOption([]const []const u8, "tests", entries.items);
    const parts_test = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = package.path("test/release_parts.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "parts", .module = listed.createModule() }} }), .filters = filters });
    check.dependOn(&parts_test.step);
    step.dependOn(&b.addRunArtifact(parts_test).step);
}
