//! bay: dependencies for Zig packages, the ones a package ships and the ones
//! only its development uses, on Zig's own package manager.
const std = @import("std");
const Io = std.Io;
const manifest = @import("manifest.zig");
const root = @import("root.zig");
const fetch = @import("fetch.zig");
const install = @import("install.zig");
const resolve = @import("resolve.zig");
const workspace = @import("workspace.zig");
const toolchain = @import("toolchain.zig");
const remotes = @import("remote.zig");
const graph = @import("graph.zig");
const git = @import("git.zig");
const published = @import("published.zig");
const each = @import("each.zig");
const store = @import("store.zig");
const nuget_signature = @import("nuget_signature.zig");
const prebuilt = @import("prebuilt.zig");
const licenses = @import("licenses.zig");
const audit = @import("audit.zig");
const say = @import("say.zig");
const steps = @import("steps.zig");
const tool_graph = @import("tool_graph.zig");
const own = @import("own");
const release = @import("release.zig");
const tidying = @import("tidy.zig");
const upstream = @import("upstream.zig");
const machines = @import("machines.zig");
const airlock = @import("airlock");
const aegis = @import("aegis");
const child = @import("child.zig");
const intake = @import("intake.zig");
const network = @import("network.zig");
const takes = @import("takes.zig");
const document = @import("document.zig");
const clean = @import("clean.zig");
const policy = @import("policy.zig");
const sbom = @import("sbom.zig");
const exec = @import("exec.zig");
const ensign = @import("ensign");

/// bay's command line: what each command takes, its help and completions,
/// all read from this declaration by ensign.
pub const Cli = struct {
    locked: bool = false,
    offline: ?bool = null,
    json: bool = false,
    workspace: bool = false,
    package: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},
    jobs: ?each.Jobs = null,
    command: ?union(enum) {
        build: Pass,
        dev: Pass,
        add: Add,
        remove: Remove,
        update: Update,
        upgrade: Names,
        tidy: Tidy,
        tree: Tree,
        outdated,
        licenses: Developed,
        sbom: Developed,
        audit: Audit,
        vendor: Vendor,
        list,
        locate: Developed,
        fetch,
        clean: Clean,
        new: New,
        init,
        install: install.Args,
        uninstall: install.Uninstall,
        exec: exec.Args,
        release: Release,
        pin: Pin,
        version,
        completions: Completions,
        man: Man,
        fix: Pass,
        step: ensign.External,
    } = null,

    pub const spec: ensign.Spec(@This()) = .{
        .name = "bay",
        .version = own.version,
        .about = "Dependencies for Zig packages, on Zig's own package manager",
        .description = "Each package builds with the exact Zig it names, which bay installs; ZIG names another by hand.",
        .conflicts = &.{ &.{ .workspace, .package }, &.{ .package, .exclude } },
        .requires = &.{.{ .option = .exclude, .needs = &.{.workspace} }},
        .options = .{
            .locked = .{ .global = true, .help = "Refuse to change a manifest, as CI should" },
            .offline = .{ .global = true, .help = "Reach no network: what is not on this machine is refused by name. BAY_OFFLINE, 1 or 0, sets it too" },
            .json = .{ .global = true, .help = "Write the result as one JSON document on a line of standard output, for list, tree, outdated, licenses and audit; notes stay on standard error" },
            .workspace = .{ .help = "Run the command in every member of the workspace, each after the members it ships with and is developed with" },
            .package = .{ .short = 'p', .value_name = "NAME", .help = "Run the command in this member of the workspace, by its manifest's name, whatever directory this is; again for each more, in the workspace's order" },
            .exclude = .{ .value_name = "NAME", .help = "With --workspace, leave this member out; again for each more" },
            .jobs = .{ .short = 'j', .help = "With --workspace or --package, run at most this many members at once; a train (release) builds its plan's members at once within this many jobs, each with its share. BAY_JOBS, else one per CPU, by default" },
        },
        .commands = .{
            .build = .{ .help = "Run zig build, the package's install step, with the arguments given" },
            .dev = .{ .help = "Run zig build in the development build, with the arguments given" },
            .update = .{ .help = "Pin what each recorded ref names now: a branch at its head, a release tag at the newest release on its line" },
            .upgrade = .{ .help = "Pin each at the newest release tag of its repository, across lines, whether it was pinned at a tag or a commit" },
            .licenses = .{ .help = "Each package a build contains, with the license it states" },
            .sbom = .{ .help = "What a build contains as a software bill of materials: CycloneDX 1.6, in JSON" },
            .locate = .{ .help = "The package's directory, or with --dev its development build's root, which a configured development build's paths are relative to" },
            .tidy = .{ .help = "Pin each package at the version selection picks: the highest any manifest in the graph asks for (Go's MVS); in a workspace, each member at its release" },
            .outdated = .{ .help = "Packages the builds use, and tools, with a newer release, or at a version their newest release retracts" },
            .vendor = .{ .help = "Every package the graph and each tool's read and the builds take on this host, into zig-pkg, for building offline; with --all-hosts, every package any host's build may ask for" },
            .list = .{ .help = "Every list, with its pins" },
            .fetch = .{ .help = "Fetch what both builds take on this host: their dependencies, the lazy ones their configuration asks for, and the packages the tools are built from" },
            .clean = .{ .help = "Remove what bay can make or fetch again, and say how much it was: here, the package's .zig-cache/bay" },
            .init = .{ .help = "Make the package here one bay develops, adding only what is missing; zig init first where there is no package" },
            .version = .{ .help = "The version of bay" },
            .fix = .{ .help = "Rewrite the sources as the build's `fix` step does (preflight's: glint's fixes, the Zig release's deprecations among them), again until a pass changes nothing; the arguments go to zig build" },
            .step = .{ .help = "The step from the package's build, or else from its development build, which has the dev dependencies and the tools; the arguments go to zig build" },
        },
        .examples = &.{
            .{ .command = "bay add https://github.com/pedronaugusto/aegis", .help = "Pin a dependency at its newest release" },
            .{ .command = "bay test -Dtest-filter=parse", .help = "Run a step, with arguments for zig build" },
            .{ .command = "bay release --dry-run", .help = "The version the CHANGELOG's [Unreleased] section makes, and what releasing it does" },
            .{ .command = "bay --workspace release", .help = "Release every member of a workspace that changed as one batch: version commits landed in order, each pinned at the version commits before it, then proved on GitHub and tagged" },
        },
    };
};

/// The arguments a command passes on to zig build, as given.
const Pass = struct {
    args: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{ .options = .{ .args = .{ .positional = true, .raw = true, .help = "Passed to zig build as given" } } };
};

const Add = struct {
    dev: bool = false,
    tool: bool = false,
    lazy: bool = false,
    tidy: bool = true,
    name: ?[]const u8 = null,
    minisign: ?[]const u8 = null,
    openpgp: ?[]const u8 = null,
    nuget: bool = false,
    nuget_root: ?[]const u8 = null,
    nuget_root_sha256: ?[]const u8 = null,
    no_publisher: bool = false,
    license: ?[]const u8 = null,
    sources: []const []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Fetch and pin dependencies, then tidy once",
        .conflicts = &.{&.{ .dev, .tool }},
        .options = .{
            .dev = .{ .help = "A new dependency goes in .dev_dependencies; a name already pinned stays in its list" },
            .tool = .{ .help = "The dependency goes in .tools: a program or build helper the development build runs, resolved in a graph of its own; a name in .dev_dependencies moves there" },
            .lazy = .{ .help = "Fetched only when a build uses it" },
            .tidy = .{ .help = "Tidy after writing; --no-tidy leaves it to a later bay tidy, as --workspace does until every member is written" },
            .name = .{ .help = "The name to pin the one source given under" },
            .minisign = .{ .value_name = "KEY", .help = "A prebuilt (bay+https://): its publisher's minisign key; the signature is at the URL plus .minisig" },
            .openpgp = .{ .value_name = "FILE", .hint = .file, .help = "A prebuilt: its publisher's OpenPGP key, a file in the package; the signature is at the URL plus .sig" },
            .nuget = .{ .help = "A prebuilt: a NuGet package, its SHA-512 read from nuget.org's catalog" },
            .nuget_root = .{ .value_name = "URL", .help = "With --nuget: the root certificate the package's author signature must chain to, checked by cloak" },
            .nuget_root_sha256 = .{ .value_name = "HEX", .help = "With --nuget-root: the root certificate's SHA-256" },
            .no_publisher = .{ .help = "A prebuilt whose publisher signs nothing: its digest alone holds it" },
            .license = .{ .value_name = "PATH", .help = "A prebuilt: the file in its tree that states its licence, when it holds no one licence file" },
            .sources = .{ .positional = true, .value_name = "URL-OR-DIRECTORY", .hint = .directory, .help = "A repository's URL (pinned at its newest release), a git URL with a ref, an archive URL, or a directory" },
        },
    };
};

/// `bay tidy`'s options.
const Tidy = struct {
    dry_run: bool = false,
    pub const spec: ensign.Spec(@This()) = .{
        .options = .{
            .dry_run = .{ .help = "Print what tidy would pin, and run the generate step that would follow in a copy of the package with those pins; change nothing in the package" },
        },
    };
};

const Release = struct {
    dry_run: bool = false,
    no_push: bool = false,
    gate_bundle: ?[]const u8 = null,
    plan_member: ?[]const u8 = null,
    package: []const u8 = ".",
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Release the package: the version its CHANGELOG's [Unreleased] section makes, committed as its version commit. Where its ci/plan.json (preflight's) has a release tier and it is on GitHub, it is proved by every job of its release tier green, in any run, on the default branch's head it is cut from, and must be that head with only its .version, its CHANGELOG's cut and, in a train, the batch's pins moved; it is configured and built here (bay fetch, bay check), landed on the default branch and tagged with an annotated tag naming those runs; otherwise it is gated here and on the machines in bay's machines.zon, then landed and tagged. Pushes go over SSH; on GitHub, its release is published with the section as its notes and, where the build has a dist step, the programs it makes and their SHA256SUMS. At a detached HEAD the remote's tag of its version names, it finishes that release's GitHub Release, wherever the remote's branches stand. GITHUB_TOKEN, else gh's login, authorizes GitHub",
        .options = .{
            .dry_run = .{ .help = "Print the version, the section as it will be written and the plan, and configure the version commit in a copy of the package; change nothing in it" },
            .no_push = .{ .help = "Commit and check (or gate), and push nothing: the commit is held here for a later bay release to land without checking it again. With --workspace, every version commit of the batch, each pinned at those before it" },
            .gate_bundle = .{ .hidden = true, .value_name = "DIRECTORY", .help = "A machine's side of a release: the commit on stdin, gated in a repository at DIRECTORY" },
            .plan_member = .{ .hidden = true, .value_name = "SPEC", .help = "A train's plan's build of one member, as the plan wrote it at SPEC" },
            .package = .{ .hidden = true, .help = "With --gate-bundle, the package's directory in the repository" },
        },
    };
};

const Pin = struct {
    dry_run: bool = false,
    name: []const u8,
    version: []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Move the package onto a release of one of its dependencies or tools, as a workspace's train moves a member: pinned at the tag and tidied, the re-pin named under ### Changed in the CHANGELOG and committed, then gated and pushed. Released when its [Unreleased] section already held entries; a re-pin alone is pushed with no tag, its entry waiting for the next release",
        .options = .{
            .dry_run = .{ .help = "Say what would be done; change nothing" },
            .name = .{ .positional = true, .value_name = "DEPENDENCY", .help = "The dependency or tool to move" },
            .version = .{ .positional = true, .value_name = "VERSION", .help = "The release to pin it at, 1.2.0 or v1.2.0" },
        },
    };
};

const Audit = struct {
    command: ?union(enum) { releases } = null,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Each package the builds select, their tools' own graphs included, checked against its repository's published security advisories and its own retractions, and each pin that names a version tag beside its commit against its repository's tags; fails on any finding. GITHUB_TOKEN, when set, is sent to GitHub",
        .commands = .{
            .releases = .{ .help = "Each release tag of the package's repository on GitHub checked as bay release makes it: an annotated tag whose Proved-by lines name green runs of one commit that ran every job of its release tier between them, that commit the tagged one or in its history, and the GitHub Release that names those runs; fails on any tag that falls short. The tags before the first such release are named once, as history" },
        },
    };
};

/// What `--workspace` hands a member with a name to move or drop: another member may be the one
/// that pins it.
const if_pinned_help = "A name this package does not pin has nothing to do here, as one member of a workspace's";

const Remove = struct {
    dev: bool = false,
    tool: bool = false,
    tidy: bool = true,
    if_pinned: bool = false,
    name: []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Drop a dependency",
        .conflicts = &.{&.{ .dev, .tool }},
        .options = .{
            .dev = .{ .help = "From .dev_dependencies, where the name is in .dependencies too" },
            .tool = .{ .help = "From .tools, and from no other list" },
            .tidy = .{ .help = "Tidy after writing; --no-tidy leaves it to a later bay tidy, as --workspace does until every member is written" },
            .if_pinned = .{ .hidden = true, .help = if_pinned_help },
            .name = .{ .positional = true },
        },
    };
};

const Names = struct {
    tidy: bool = true,
    if_pinned: bool = false,
    names: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{ .options = .{
        .tidy = .{ .help = "Tidy after writing; --no-tidy leaves it to a later bay tidy, as --workspace does until every member is written" },
        .if_pinned = .{ .hidden = true, .help = if_pinned_help },
        .names = .{ .positional = true, .value_name = "NAME", .help = "The dependencies to move; every one when none is named" },
    } };
};

/// `bay update`'s: `Names`, a prebuilt's name followed by the URL it moves to.
const Update = struct {
    tidy: bool = true,
    if_pinned: bool = false,
    names: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{ .options = .{
        .tidy = .{ .help = "Tidy after writing; --no-tidy leaves it to a later bay tidy, as --workspace does until every member is written" },
        .if_pinned = .{ .hidden = true, .help = if_pinned_help },
        .names = .{ .positional = true, .value_name = "NAME", .help = "The dependencies to move, every one when none is named; a prebuilt's name followed by the bay+https:// URL it moves to" },
    } };
};

const Tree = struct {
    why: ?[]const u8 = null,
    duplicates: bool = false,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The resolved graph, then each tool's own",
        .options = .{
            .why = .{ .value_name = "NAME", .help = "The paths to one package, in each graph" },
            .duplicates = .{ .help = "The packages pinned at more than one revision in one graph, and who pins each" },
        },
    };
};

/// `bay vendor`: for this host's builds, or for every host's.
const Vendor = struct {
    all_hosts: bool = false,
    pub const spec: ensign.Spec(@This()) = .{ .options = .{ .all_hosts = .{ .help = "Every package any host's build may ask for, lazy ones included, so every host builds from the bundle" } } };
};

const Clean = struct {
    global: bool = false,
    zig: bool = false,
    dry_run: bool = false,
    pub const spec: ensign.Spec(@This()) = .{ .options = .{
        .global = .{ .help = "Not the package's, but the caches bay keeps for every package: histories, prebuilts, what installs are built in" },
        .zig = .{ .help = "The Zigs bay installed that neither this package, its workspace nor bay itself names; one another package names is installed again when it builds" },
        .dry_run = .{ .help = "Say what would be removed; remove nothing" },
    } };
};

/// A command that can look at the development build too.
const Developed = struct {
    dev: bool = false,
    pub const spec: ensign.Spec(@This()) = .{ .options = .{ .dev = .{ .help = "The development build too" } } };
};

const Completions = struct {
    shell: ensign.Shell,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The completion script for a shell, to write where the shell loads completions from",
        .options = .{ .shell = .{ .positional = true } },
    };
};

const Man = struct {
    command: []const []const u8 = &.{},
    directory: ?[]const u8 = null,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "A manual page, bay's own or a command's (bay man add), for man -l -; with --directory, every page, written there as bay.1, bay-add.1 and the rest",
        .options = .{
            .command = .{ .positional = true, .value_name = "COMMAND", .help = "The command's names, as typed after bay" },
            .directory = .{ .value_name = "DIR", .hint = .directory, .help = "Write every page here, for a man path (share/man/man1)" },
        },
    };
};

const New = struct {
    name: []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "A new package in a new directory: zig init, then the empty dev list, a `dev` function and a `.gitignore`",
        .options = .{ .name = .{ .positional = true, .hint = .directory } },
    };
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const cli = ensign.parseOrExit(Cli, init);
    const command = cli.command orelse {
        var buffer: [4096]u8 = undefined;
        var w = Io.File.stdout().writerStreaming(io, &buffer);
        try ensign.writeHelp(Cli, &w.interface, .{ .name = "bay", .style = try ensign.terminalStyle(io, .stdout(), init.environ_map) });
        return w.interface.flush();
    };
    // Under --json each goes on to the refusal every command without a document gets.
    if (!cli.json) switch (command) {
        .version => return Io.File.stdout().writeStreamingAll(io, "bay " ++ own.version ++ "\n"),
        .completions => |c| {
            var buffer: [4096]u8 = undefined;
            var w = Io.File.stdout().writerStreaming(io, &buffer);
            try ensign.writeCompletion(Cli, c.shell, &w.interface, "bay");
            return w.interface.flush();
        },
        else => {},
    };
    // Everything bay runs can run bay again, as the same program: a tool that builds
    // another checkout of the package (a benchmark comparison) needs its development build.
    try init.environ_map.put("BAY", try std.process.executablePathAlloc(io, a));
    // What bay runs reaches a network, or none, as this run does.
    if (cli.offline) |offline| try init.environ_map.put(network.offline_variable, if (offline) "1" else "0");
    // The Zig named by hand is run in the package, in copies of it and by each member's own bay.
    if (init.environ_map.get("ZIG")) |given| {
        const zig = try toolchain.fromHere(io, a, given);
        if (zig.ptr != given.ptr) try init.environ_map.put("ZIG", zig);
    }
    // From here a stop sent to bay alone reaches what it runs.
    var stops: child.Stops = .listen(io);
    defer stops.deinit(io);
    // A reported failure has said what went wrong; it ends the run without a trace.
    const code = dispatch(io, a, init.environ_map, cli) catch |err| switch (err) {
        error.Reported => 1,
        // A manifest read where no caller names it: the package's own, most often.
        error.AbsolutePath, error.NamedTwice => |refused| unread: {
            try say.note(io, "build.zig.zon: {s}", .{manifest.why(refused)});
            break :unread 1;
        },
        else => return err,
    };
    std.process.exit(code);
}

/// `cli`, whose command writes pins, as each member of a workspace runs it: tidying left to the
/// caller, and a name the member does not pin nothing to do there. Whether the command is one.
fn writesPins(cli: *Cli) bool {
    switch (cli.command.?) { // safe: dispatch runs only with a command
        .add => |*args| args.tidy = false,
        .remove => |*args| {
            args.tidy = false;
            args.if_pinned = true;
        },
        inline .update, .upgrade => |*args| {
            args.tidy = false;
            args.if_pinned = args.names.len != 0;
        },
        else => return false,
    }
    return true;
}

/// `cli` as a member of the workspace it is run in is given it: the same, for that package alone.
fn asMember(cli: Cli) Cli {
    var member = cli;
    member.workspace = false;
    member.package = &.{};
    member.exclude = &.{};
    member.jobs = null;
    return member;
}

/// Refuses a name `command` moves or drops in a workspace that none of the members it runs in
/// pins, before any does: each of them passes over a name of another's.
fn pinnedBySome(io: Io, a: std.mem.Allocator, choice: each.Choice, command: std.meta.Child(@FieldType(Cli, "command"))) !void {
    const names: []const []const u8 = switch (command) {
        .remove => |args| try a.dupe([]const u8, &.{args.name}),
        inline .update, .upgrade => |args| args.names,
        else => return,
    };
    if (names.len == 0) return;
    // Outside a workspace, and for a manifest bay cannot read, the run says why itself.
    const members = try workspace.all(io, a, try Io.Dir.cwd().realPathFileAlloc(io, ".", a)) orelse return;
    const manifests = try a.alloc(manifest.Manifest, members.len);
    for (manifests, members) |*parsed, member| {
        const text = (try intake.readFile(io, Io.Dir.cwd(), try std.Io.Dir.path.join(a, &.{ member, "build.zig.zon" }), a, .fromRaw(1 << 20))).readForParse();
        parsed.* = manifest.parse(a, try a.dupeSentinel(u8, text, 0)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return,
        };
    }
    for (names) |name| {
        if (prebuilt.handles(name)) continue; // the URL the prebuilt named before it moves to
        var any = false;
        for (manifests) |parsed| {
            if (!choice.takes(parsed.name)) continue;
            any = true;
            if (pins(parsed, name)) break;
        } else if (any) try say.fail(io, "{s} is a dependency of no member{s}", .{ name, if (choice.only.len + choice.without.len == 0) "" else " chosen" });
    }
}

/// The name of `command` where making or committing a manifest is what it is for, so `--locked`
/// refuses it whole; null for any other, whose write is refused where it would change one
/// (`writeManifestAt`), and for a dry run or the hidden half of a release, which write none here.
fn writesWhole(command: std.meta.Child(@FieldType(Cli, "command"))) ?[]const u8 {
    return switch (command) {
        .init => "init",
        .new => "new",
        .pin => |args| if (args.dry_run) null else "pin",
        .release => |args| if (args.dry_run or args.gate_bundle != null or args.plan_member != null) null else "release",
        else => null,
    };
}

/// The name of `command` where what it does is asked of a network whatever is on this machine, so
/// `--offline` refuses it whole; null for any other, whose request is refused where it makes one.
fn asksNetwork(command: std.meta.Child(@FieldType(Cli, "command"))) ?[]const u8 {
    return switch (command) {
        .audit => "audit",
        .pin => "pin",
        .release => "release",
        else => null,
    };
}

/// The name of `command` where its result has no document (`document.zig`), so `--json` refuses it
/// whole; null for one that has.
fn undocumented(command: std.meta.Child(@FieldType(Cli, "command"))) ?[]const u8 {
    return switch (command) {
        // A bill of materials is JSON already.
        .list, .outdated, .licenses, .sbom => null,
        .tree => |args| if (args.why != null) "tree --why" else if (args.duplicates) "tree --duplicates" else null,
        .audit => |args| if (args.command == null) null else "audit releases",
        .step => |args| args.name,
        else => @tagName(command),
    };
}

fn dispatch(io: Io, a: std.mem.Allocator, environ: *std.process.Environ.Map, cli: Cli) !u8 {
    const command = cli.command.?; // safe: main answered a command line without one
    // Asked here, so a setting bay cannot use is refused by whatever command is run.
    if ((try network.Settings.read(io, environ)).offline) if (asksNetwork(command)) |name|
        try say.fail(io, "bay {s} asks a network for what it does, and this run reaches none (--offline, or {s})", .{ name, network.offline_variable });
    const choice: each.Choice = .{ .only = cli.package, .without = cli.exclude };
    const members = cli.workspace or cli.package.len != 0;
    if (cli.jobs != null and !members) try say.fail(io, "--jobs is for --workspace and --package", .{});
    if (command == .release and choice.only.len + choice.without.len != 0) try say.fail(io, "a release takes no choice of members: bay --workspace release releases each that changed since its last, and bay release the one here", .{});
    if (cli.json) if (undocumented(command)) |name| try say.fail(io, "bay {s} has no result to write as JSON: list, tree, outdated, licenses and audit have", .{name});
    if (cli.locked) if (writesWhole(command)) |name| try say.fail(io, "--locked: bay {s} writes a manifest", .{name});
    var using: clean.Using = .{};
    defer using.end(io);
    if (command == .release) {
        // A release finds its tree as the commit has it, so nothing is made there for this.
        try using.begin(io, a, environ, try packageHere(io, a), .found);
        return releaseCommand(io, a, environ, cli, command.release);
    }
    if (command == .pin) {
        try using.begin(io, a, environ, try packageHere(io, a), .found);
        if (members) try say.fail(io, "bay pin moves one package: a workspace's members move onto each other's releases with bay --workspace release", .{});
        // Gated with the Zig the manifest names, as a release is.
        _ = environ.swapRemove("ZIG");
        const args = command.pin;
        _ = try release.pinAtRelease(.{ .io = io, .a = a, .environ = environ, .package = try findPackage(io, a) }, args.name, args.version, .{ .dry_run = args.dry_run });
        return 0;
    }
    // Each member runs this bay with the same command, --locked kept.
    if (members) {
        var member = asMember(cli);
        const jobs = try each.jobsAtOnce(io, environ, cli.jobs);
        // A command that writes pins writes every member before any tidies: a member
        // tidied first would resolve against members not yet moved, and refuse them.
        const writes = writesPins(&member);
        if (writes) try pinnedBySome(io, a, choice, command);
        const code = try each.run(io, a, environ, jobs, choice, try ensign.render(Cli, a, member));
        if (writes and code != 0) try say.note(io, "the members written before this stopped are not tidied: run it again once it is mended, or bay tidy in them", .{});
        if (!writes or code != 0) return code;
        member.command = .{ .tidy = .{} };
        return each.run(io, a, environ, jobs, choice, try ensign.render(Cli, a, member));
    }
    // Held by each member's own bay, and by none that only starts them.
    switch (command) {
        .clean, .man => {},
        // In no package, or what is read of one is its manifest alone.
        .init, .new, .install, .uninstall, .exec, .list, .locate => try using.begin(io, a, environ, null, .found),
        else => try using.begin(io, a, environ, try packageHere(io, a), .made),
    }
    switch (command) {
        // Before a package exists, a Zig that names no version makes it (`toolchain.unpinned`).
        .init => return initCommand(io, a, try toolchain.unpinned(io, a, environ)),
        .new => |n| return newCommand(io, a, try toolchain.unpinned(io, a, environ), n.name),
        .man => |args| return manual(io, a, args),
        .clean => |args| return clean.command(io, a, environ, try packageHere(io, a), .{ .global = args.global, .zig = args.zig, .dry_run = args.dry_run }),
        // Global: anywhere, as cargo install is.
        .install, .uninstall, .exec => {
            const here = try packageHere(io, a);
            const zig = if (here) |package| try toolchain.forPackage(io, a, environ, package) else try toolchain.unpinned(io, a, environ);
            const context: install.Context = .{ .io = io, .a = a, .zig = zig, .environ = environ, .package = here };
            return switch (command) {
                .install => |args| install.command(context, args),
                .uninstall => |args| install.uninstall(context, args.name),
                .exec => |args| exec.command(context, args),
                else => unreachable, // unreachable: the outer arm took only these
            };
        },
        // Read from git and GitHub alone: no Zig is installed for it.
        .audit => |args| if (args.command != null) {
            const ok = try release.audit(.{ .io = io, .a = a, .environ = environ, .package = try findPackage(io, a) });
            return if (ok) 0 else 1;
        },
        else => {},
    }
    const package = try findPackage(io, a);
    const env: Env = .{ .io = io, .a = a, .zig = try toolchain.forPackage(io, a, environ, package), .environ = environ, .package = package, .locked = cli.locked, .how = if (cli.json) .json else .text };
    return switch (command) {
        .add, .remove, .update, .upgrade => edit(env, command),
        .list => list(env),
        .tidy => |args| if (args.dry_run) planTidy(env) else tidy(env),
        .locate => |args| locate(env, args.dev),
        .tree => |args| treeCommand(env, args),
        .outdated => outdatedCommand(env),
        .licenses => |args| licensesCommand(env, args.dev),
        .sbom => |args| sbomCommand(env, args.dev),
        .vendor => |args| vendorCommand(env, args.all_hosts),
        .audit => auditCommand(env), // `bay audit releases` was answered above
        .fetch => fetchAll(env),
        .build => |args| zigBuild(env, .package, &.{}, args.args),
        .dev => |args| zigBuild(env, .development, &.{}, args.args),
        .fix => |args| fix(env, args.args),
        .step => |args| step(env, args.name, args.args),
        .init, .new, .install, .uninstall, .exec, .man, .clean, .version, .completions, .release, .pin => unreachable, // unreachable: answered above
    };
}

/// bay's manual: the page of the command `args` names, written out, or every page into
/// `args.directory`, one file each named as man finds it (`bay-add.1`).
fn manual(io: Io, a: std.mem.Allocator, args: Man) !u8 {
    const options: ensign.ManOptions = .{ .source = "bay " ++ own.version, .manual = "User Commands", .date = own.date };
    var buffer: [4096]u8 = undefined;
    const directory = args.directory orelse {
        var w = Io.File.stdout().writerStreaming(io, &buffer);
        var page = options;
        page.command = args.command;
        ensign.writeManPage(Cli, &w.interface, page) catch |err| switch (err) {
            error.UnknownCommand => try say.fail(io, "bay has no command `{s}`; bay man takes a command as it is typed, as bay man add", .{try std.mem.join(a, " ", args.command)}),
            error.WriteFailed => return w.err orelse err,
        };
        try w.interface.flush();
        return 0;
    };
    if (args.command.len != 0) try say.fail(io, "bay man --directory writes every page, and takes no command", .{});
    var out = try Io.Dir.cwd().createDirPathOpen(io, directory, .{});
    defer out.close(io);
    for (ensign.commands(Cli)) |names| {
        var file_name: std.ArrayList(u8) = .empty;
        try file_name.appendSlice(a, "bay");
        for (names) |name| try file_name.print(a, "-{s}", .{name});
        try file_name.appendSlice(a, ".1");
        const file = try out.createFile(io, file_name.items, .{});
        defer file.close(io);
        var w = file.writer(io, &buffer);
        var page = options;
        page.command = names;
        ensign.writeManPage(Cli, &w.interface, page) catch |err| switch (err) {
            error.UnknownCommand => unreachable, // unreachable: `commands` lists the declaration's own
            error.WriteFailed => return w.err orelse err,
        };
        try w.interface.flush();
    }
    return 0;
}

/// `bay release`, its train with `--workspace`, and a machine's side of either.
fn releaseCommand(io: Io, a: std.mem.Allocator, environ: *std.process.Environ.Map, cli: Cli, args: Release) !u8 {
    // A release builds with the Zig each package's manifest names, as its CI does, on every
    // machine that gates it: never one the shell set (a stand-in that passes every build would
    // call the gate green).
    _ = environ.swapRemove("ZIG");
    if (args.gate_bundle) |directory| return machines.receive(io, a, environ, directory, args.package);
    if (args.plan_member) |spec| {
        try release.planMember(.{ .io = io, .a = a, .environ = environ, .package = try Io.Dir.cwd().realPathFileAlloc(io, ".", a) }, spec);
        return 0;
    }
    if (cli.workspace) {
        const here = try Io.Dir.cwd().realPathFileAlloc(io, ".", a);
        return release.train(.{ .io = io, .a = a, .environ = environ, .package = here }, .{ .dry_run = args.dry_run, .no_push = args.no_push, .jobs = try each.jobsAtOnce(io, environ, cli.jobs) });
    }
    _ = try release.run(.{ .io = io, .a = a, .environ = environ, .package = try findPackage(io, a) }, .{ .dry_run = args.dry_run, .no_push = args.no_push });
    return 0;
}

/// An open directory, which its one owner closes.
const OpenDir = aegis.own.OwnedIo(Io.Dir, closeDir);

fn closeDir(dir: *Io.Dir, io: Io) void {
    dir.close(io);
}

/// An open file, which its one owner closes.
const OpenFile = aegis.own.OwnedIo(Io.File, closeFile);

fn closeFile(file: *Io.File, io: Io) void {
    file.close(io);
}

const Env = struct {
    io: Io,
    a: std.mem.Allocator,
    zig: []const u8,
    environ: *const std.process.Environ.Map,
    /// The package's directory: the nearest one up from here with a build.zig.zon.
    package: []const u8,
    /// `--locked`: no manifest may change, as in CI.
    locked: bool = false,
    /// `--json`: the result as its document.
    how: document.How = .text,

    /// The package's directory, open; its owner closes it.
    fn dir(env: Env) !OpenDir {
        return .init(try Io.Dir.cwd().openDir(env.io, env.package, .{}));
    }

    fn input(env: Env) tidying.Input {
        return .{ .io = env.io, .a = env.a, .environ = env.environ, .zig = env.zig, .package = env.package };
    }

    /// The project's own cloak, for a NuGet pin's check (`nuget_signature.chosen`).
    fn cloak(env: Env) !?nuget_signature.Cloak {
        return nuget_signature.chosen(env.a, try manifest.parse(env.a, try env.readManifest()), env.package);
    }

    fn readManifest(env: Env) ![:0]const u8 {
        var package_dir = try env.dir();
        defer package_dir.deinit(env.io);
        const text = (try intake.readFile(env.io, package_dir.borrow().*, "build.zig.zon", env.a, .fromRaw(1 << 20))).readForParse();
        return env.a.dupeSentinel(u8, text, 0);
    }
};

fn findPackage(io: Io, a: std.mem.Allocator) ![]const u8 {
    return try packageHere(io, a) orelse try say.fail(io, "no build.zig.zon here or in any directory above", .{});
}

/// The nearest directory up from here with a build.zig.zon, or null outside a package.
fn packageHere(io: Io, a: std.mem.Allocator) !?[]const u8 {
    var path: []const u8 = try Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    while (true) {
        const candidate = try std.Io.Dir.path.join(a, &.{ path, "build.zig.zon" });
        // Absent or unreadable, the search goes on up; a cancel ends it.
        if (Io.Dir.cwd().access(io, candidate, .{})) |_| return path else |err| switch (err) {
            error.Canceled => return err,
            else => {},
        }
        path = std.Io.Dir.path.dirname(path) orelse return null;
    }
}

const Where = enum { package, development };

/// Runs zig build in the package, or in its development root, and returns its exit code.
fn zigBuild(env: Env, where: Where, before: []const []const u8, after: []const []const u8) !u8 {
    const parsed = try manifest.parse(env.a, try env.readManifest());
    var builds = try buildable(env, parsed);
    return built(env, parsed, &builds, where, before, after);
}

/// What the package's builds are made of: its own graph, and for the development build the
/// graph of each of its tools.
const Builds = struct {
    own: resolve.Resolution,
    /// Its tools, once something asked for them.
    known: ?[]const tool_graph.Tool = null,

    /// The tools a build of `where` runs: the package's own build has none and resolves none,
    /// so nothing about a tool can stop it.
    fn tools(builds: *Builds, where: Where) ![]const tool_graph.Tool {
        if (where == .package) return &.{};
        if (builds.known) |resolved| return resolved;
        const resolved = try tool_graph.resolveAll(builds.own.input, builds.own.store);
        builds.known = resolved;
        return resolved;
    }
};

/// The package's graph resolved, and every package in it fetched, for a build;
/// a build never writes the manifest, so one that disagrees with the selection
/// is refused.
fn buildable(env: Env, parsed: manifest.Manifest) !Builds {
    const resolution = try resolveHere(env, parsed);
    if (resolution.raises.len != 0) {
        for (resolution.raises) |raise| try say.note(env.io, "{s} is pinned below the selection: {s}", .{ raise.from.name, try tidying.describe(resolution, raise.to) });
        try say.fail(env.io, "build.zig.zon disagrees with the selection; bay tidy writes it", .{});
    }
    return .{ .own = resolution };
}

/// Runs zig build over a resolved graph.
fn built(env: Env, parsed: manifest.Manifest, builds: *Builds, where: Where, before: []const []const u8, after: []const []const u8) !u8 {
    // The lazy packages the build asks for are known only once it is listed with the same arguments.
    if ((try bringTaken(builds, where)).count() != 0) _ = try listingOf(env, parsed, builds, where, before, after);
    const argv = try buildArgv(env, parsed, builds, where, before, after);
    var program: child.Program = undefined;
    program.start(env.a, env.io, .{ .argv = argv, .cwd = env.package, .environ_map = try network.withoutTokens(env.a, env.environ) }) catch |err|
        try say.fail(env.io, "could not run {s}: {t}", .{ env.zig, err });
    defer program.end(env.io);
    return say.exited(env.io, env.zig, try program.wait(env.io));
}

/// What a build of `where` always takes and Zig is not to fetch, its tools' among it, brought into
/// Zig's cache before it configures (takes.zig); the lazy ones not there yet are returned, for
/// `listingOf` to bring as the build asks for them.
fn bringTaken(builds: *Builds, where: Where) !takes.Lazy {
    var lazy: takes.Lazy = .empty;
    try takes.bring(builds.own, where == .development, &lazy);
    // A tool is built as it ships.
    for (try builds.tools(where)) |tool| try takes.bring(tool.resolution, false, &lazy);
    return lazy;
}

/// Zig's listing of the steps of the package's build (`.package`) or its development
/// build: `configured` false when the build does not configure, its error in `stderr`.
const Listing = struct { configured: bool, term: child.Term, stdout: []const u8, stderr: []const u8 };

fn stepsOf(env: Env, parsed: manifest.Manifest, builds: *Builds, where: Where) !Listing {
    return listingOf(env, parsed, builds, where, &.{}, &.{});
}

/// The listing of a build run with `before` and `after` (`buildArgv`), what it takes and Zig is
/// not to fetch brought first, and the lazy ones as it asks for them (`takes.configure`).
fn listingOf(env: Env, parsed: manifest.Manifest, builds: *Builds, where: Where, before: []const []const u8, after: []const []const u8) !Listing {
    var lazy = try bringTaken(builds, where);
    return listingHere(env, parsed, builds, where, &lazy, before, after);
}

/// `listingOf`, where all but `lazy` is here already.
fn listingHere(env: Env, parsed: manifest.Manifest, builds: *Builds, where: Where, lazy: *takes.Lazy, before: []const []const u8, after: []const []const u8) !Listing {
    const argv = try buildArgv(env, parsed, builds, where, try std.mem.concat(env.a, []const u8, &.{ before, &.{"-l"} }), after);
    const listed = try takes.configure(env.io, env.a, env.environ, argv, env.package, lazy);
    return .{ .configured = listed.term == .exited and listed.term.exited == 0, .term = listed.term, .stdout = listed.stdout.readForParse(), .stderr = listed.stderr.readForParse() };
}

/// Why a build did not configure, said: what Zig wrote, and how it ended where it was ended
/// without exiting or exited having written nothing, so the run never fails without a sentence.
fn unconfigured(env: Env, listed: Listing) !u8 {
    try say.relay(env.io, listed.stderr);
    const code = try say.exited(env.io, env.zig, listed.term);
    if (std.mem.trim(u8, listed.stderr, " \t\r\n").len == 0) try say.fail(env.io, "{s} build -l exited with code {d} and wrote nothing: the build did not configure", .{ env.zig, code });
    return 1;
}

/// The zig build command line over a resolved graph: `before` ahead of the
/// development build's own arguments, `after` behind them.
fn buildArgv(env: Env, parsed: manifest.Manifest, builds: *Builds, where: Where, before: []const []const u8, after: []const []const u8) ![]const []const u8 {
    // Zig runs in the package's directory, as Cargo runs a crate's tests in its own:
    // what a build runs (a test, a tool) reads the package's files by their path in
    // it, as under plain `zig build`, whichever root builds it. The development root
    // is the build's root through `--build-file`.
    const build_root = if (where == .development) try std.Io.Dir.path.join(env.a, &.{ env.package, root.directory }) else env.package;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(env.a, &.{ env.zig, "build" });
    try argv.appendSlice(env.a, try builds.own.forks(if (where == .development) .development else .package));
    try argv.appendSlice(env.a, before);
    if (where == .development) {
        const tools = try tool_graph.reached(env.a, try builds.tools(where));
        var dir = try env.dir();
        defer dir.deinit(env.io);
        // Let go once written: what a build runs may run bay here.
        const writing = try resolve.lockCopies(builds.own.input);
        defer writing.close(env.io);
        root.write(env.io, env.a, dir.borrow().*, parsed, builds.own.packagePin(), tools) catch |err| switch (err) {
            error.NamedAsPackage => try say.fail(env.io, "a dev dependency or a tool is named {s}, the package's own name", .{parsed.name}),
            error.PinnedTwiceDifferently => try say.fail(env.io, "a name is pinned differently in .dependencies and .dev_dependencies: one name is one dependency", .{}),
            else => |e| return e,
        };
        // The development build shares the package's cache, the one Zig picks for the
        // package build (ZIG_LOCAL_CACHE_DIR when set), and installs where the package does.
        if (env.environ.get("ZIG_LOCAL_CACHE_DIR") == null)
            try argv.appendSlice(env.a, &.{ "--cache-dir", try std.Io.Dir.path.join(env.a, &.{ env.package, ".zig-cache" }) });
        try argv.appendSlice(env.a, &.{
            "--build-file", try std.Io.Dir.path.join(env.a, &.{ build_root, "build.zig" }),
            "--prefix",     try std.Io.Dir.path.join(env.a, &.{ env.package, "zig-out" }),
            // One package directory for both builds: what the package build or `bay vendor` put there.
            // Relative to the package, where Zig runs: under an absolute one, Zig 0.17 refuses
            // the path dependencies of the packages it unpacks there.
            "--pkg-dir",    "zig-pkg",
        });
    }
    try argv.appendSlice(env.a, after);
    return argv.items;
}

/// `bay locate [--dev]`: the package's directory, or its development root, on
/// stdout, as `cargo locate-project` names a project to a script. A configured
/// build's paths are relative to its root, so a tool reading one resolves them there.
fn locate(env: Env, dev: bool) !u8 {
    const directory = if (dev) try std.Io.Dir.path.join(env.a, &.{ env.package, root.directory }) else env.package;
    try say.out(env.io, "{s}\n", .{directory});
    return 0;
}

/// `bay tree [--why <name>] [--duplicates]`.
fn treeCommand(env: Env, args: Tree) !u8 {
    const options: graph.TreeOptions = .{ .why = args.why, .duplicates = args.duplicates };
    var builds = try graphsHere(env, try manifest.parse(env.a, try env.readManifest()));
    const tools = try builds.tools(.development);
    switch (env.how) {
        .text => try graph.tree(builds.own, tools, options),
        .json => try document.write(env.io, env.a, try graph.treeDocument(builds.own, tools)),
    }
    return 0;
}

/// `bay licenses [--dev]`: 1 where the package's policy allows not all of them.
fn licensesCommand(env: Env, dev: bool) !u8 {
    var builds = try graphsHere(env, try manifest.parse(env.a, try env.readManifest()));
    return if (try licenses.list(builds.own, try builds.tools(if (dev) .development else .package), dev, env.how)) 0 else 1;
}

/// `bay sbom [--dev]`.
fn sbomCommand(env: Env, dev: bool) !u8 {
    var builds = try graphsHere(env, try manifest.parse(env.a, try env.readManifest()));
    try sbom.write(builds.own, try builds.tools(if (dev) .development else .package), dev);
    return 0;
}

/// The turn of the one command at a time that writes a package's pins, held from before it reads
/// the manifest until it has written it: two at once would each write what it read with its own
/// change, and the first one's would be gone. What the build makes from the pins is made after
/// it is given up, since that runs the package's own steps, which may run bay.
const Turn = struct {
    lock: ?OpenFile,

    /// Under `--locked` none is taken: nothing is written.
    fn take(env: Env) !Turn {
        if (env.locked) return .{ .lock = null };
        const beside = try std.Io.Dir.path.join(env.a, &.{ env.package, root.directory });
        try Io.Dir.cwd().createDirPath(env.io, beside);
        const path = try std.Io.Dir.path.join(env.a, &.{ beside, "manifest.lock" });
        const lock = Io.Dir.cwd().createFile(env.io, path, .{ .lock = .exclusive, .lock_nonblocking = true, .truncate = false }) catch |err| switch (err) {
            error.WouldBlock => waited: {
                try say.note(env.io, "waiting: another bay is writing the pins of {s}", .{env.package});
                break :waited try Io.Dir.cwd().createFile(env.io, path, .{ .lock = .exclusive, .truncate = false });
            },
            else => |e| return e,
        };
        return .{ .lock = .init(lock) };
    }

    fn giveUp(turn: *Turn, io: Io) void {
        if (turn.lock) |*lock| lock.deinit(io);
        turn.lock = null;
    }
};

/// A command that writes pins: the manifest it makes (none: it failed, having said why), tidied
/// unless it is told not to, then written once, and what the build makes from the pins
/// with it. A graph the edit cannot resolve is refused before anything is written;
/// untidied, the pins wait for a `bay tidy`, which makes what follows from them.
fn edit(env: Env, command: std.meta.Child(@FieldType(Cli, "command"))) !u8 {
    var turn: Turn = try .take(env);
    defer turn.giveUp(env.io);
    const tidy_after, const made: ?[:0]const u8 = switch (command) {
        .add => |args| .{ args.tidy, try add(env, args) },
        .remove => |args| .{ args.tidy, try removeCommand(env, args) },
        .update => |args| .{ args.tidy, try update(env, args.names, args.if_pinned) },
        .upgrade => |args| .{ args.tidy, try upgrade(env, args.names, args.if_pinned) },
        else => unreachable, // unreachable: dispatch gives it these alone
    };
    const text = made orelse return 1;
    if (tidy_after) return writeTidied(env, &turn, text, .when_written);
    _ = try writeChanged(env, text);
    return 0;
}

/// `bay audit`: 1 when an advisory or a retraction holds a selected version, or a pin names a
/// tag that is not at its commit.
fn auditCommand(env: Env) !u8 {
    const parsed = try manifest.parse(env.a, try env.readManifest());
    var report: audit.Report = .{ .io = env.io, .a = env.a, .how = env.how };
    try audit.pinnedTags(&report, env.environ, parsed);
    var builds = try graphsHere(env, parsed);
    const token = if (env.environ.get("GITHUB_TOKEN")) |t| if (t.len != 0) t else null else null;
    try audit.audit(&report, builds.own, try builds.tools(.development), token);
    try report.finish(parsed.name);
    return if (report.clear) 0 else 1;
}

/// `bay outdated`, over the resolved graph.
fn outdatedCommand(env: Env) !u8 {
    try graph.outdated(try resolveHere(env, try manifest.parse(env.a, try env.readManifest())), env.how);
    return 0;
}

/// `bay vendor`: what selection reads, then what the builds take on this host
/// besides; with `--all-hosts`, every package below each revision, lazy ones included.
fn vendorCommand(env: Env, all_hosts: bool) !u8 {
    const parsed = try manifest.parse(env.a, try env.readManifest());
    var builds = try graphsHere(env, parsed);
    try graph.vendor(builds.own, try builds.tools(.development), if (all_hosts) .all_hosts else .this_host);
    return configured(env, parsed, &builds);
}

/// Writes the package's manifest; `--locked` refuses, since it would change.
fn writeManifest(env: Env, text: []const u8) !void {
    try writeManifestAt(env, "build.zig.zon", text);
}

/// Writes the manifest at `path` under the package; `--locked` refuses, since it would change.
fn writeManifestAt(env: Env, path: []const u8, text: []const u8) !void {
    if (env.locked) try say.fail(env.io, "--locked: {f} would change", .{manifest.portable(path)});
    var dir = try env.dir();
    defer dir.deinit(env.io);
    const package = dir.borrow().*;
    // Through airlock: a member resolving at the same moment reads the old manifest or the new
    // one, never half of one, and the new one is on disk once bay says it is written.
    _ = try airlock.writeFile(env.io, package, path, text, .{});
}

/// `bay tidy`: the package's manifest pins each workspace member at its release
/// and each package at its one hash, as Go writes go.mod, and each other manifest
/// under the package pins what the package pins as it does; what moves is named,
/// and nothing to write says nothing. Only this package's manifests are written:
/// every member's are its own (`bay --workspace tidy` tidies them all). What the build
/// makes from the pins is made again even when nothing moves here: the pins may
/// have been written by a command told not to tidy, or by hand.
fn tidy(env: Env) !u8 {
    var turn: Turn = try .take(env);
    defer turn.giveUp(env.io);
    return writeTidied(env, &turn, try env.readManifest(), .always);
}

/// `text`, the package's manifest, tidied in memory and written when that
/// changes what is on disk: nothing is written unless the graph resolves, and each tool's.
/// Then, `turn` given up, what the build makes from the pins, `always` or `when_written`.
fn writeTidied(env: Env, turn: *Turn, text: [:0]const u8, generate: enum { always, when_written }) !u8 {
    const tidied = try tidying.tidied(env.input(), text);
    const parsed = try manifest.parse(env.a, tidied.text);
    if (!env.locked and parsed.tools.len != 0 and !std.mem.eql(u8, tidied.text, try env.readManifest())) {
        const input = try tidying.resolving(env.input(), parsed);
        _ = try tool_graph.resolveAll(input, try resolve.storeOf(input));
    }
    for (tidied.moves) |move| try say.note(env.io, "{s} {s}{s} {s}", .{ move.name, if (env.locked) "would be " else "", switch (move.how) {
        .released => "pinned at its release",
        .raised => "raised to",
    }, move.to });
    for (tidied.nested) |file| for (file.moves) |move|
        try say.note(env.io, "{f}: {s} {s}pinned as build.zig.zon pins it, {s}", .{ manifest.portable(file.path), move.name, if (env.locked) "would be " else "", move.to });
    const written = try writeChanged(env, tidied.text);
    for (tidied.nested) |file| try writeManifestAt(env, file.path, file.text);
    turn.giveUp(env.io);
    if (written or tidied.nested.len != 0 or generate == .always) try regenerate(env);
    return 0;
}

/// Writes `text` as the package's manifest unless it is what is there; whether it wrote.
fn writeChanged(env: Env, text: []const u8) !bool {
    if (std.mem.eql(u8, text, try env.readManifest())) return false;
    try writeManifest(env, text);
    return true;
}

/// What the package's build makes from its pins, made again once they are written:
/// its `generate` step, the package's or its development build's (preflight's writes
/// the CI caller, which names the preflight pinned), so the pins and what follows
/// from them are never committed apart. A package with no such step makes nothing;
/// `--locked` writes nothing. A build that does not configure with the pins written
/// (a dependency removed that build.zig still names) is said to, and left to the
/// `bay tidy` after it is fixed.
fn regenerate(env: Env) !void {
    if (env.locked) return;
    const parsed = try manifest.parse(env.a, try env.readManifest());
    var builds = try buildable(env, parsed);
    switch (try generator(env, parsed, &builds)) {
        .none => {},
        .unconfigured => |failed| {
            try say.relay(env.io, failed.listed.stderr);
            try say.note(env.io, "the {t} build does not configure with these pins, so what it makes from them (its `generate` step) is not made again: bay tidy makes it once it configures", .{failed.build});
        },
        .step => |where| if (try built(env, parsed, &builds, where, &.{"generate"}, &.{}) != 0)
            try say.fail(env.io, "the pins are written, but `generate` failed: what the build makes from them is not", .{}),
    }
}

/// The build whose `generate` step makes what follows from the pins: the package's own, else
/// its development build's; none when neither has one, and the first that does not configure
/// when one does not.
const Generator = union(enum) { none, unconfigured: Unconfigured, step: Where };

/// A build that did not configure, and Zig's listing of it: what it wrote and how it ended.
const Unconfigured = struct { build: Where, listed: Listing };

fn generator(env: Env, parsed: manifest.Manifest, builds: *Builds) !Generator {
    const roots: []const Where = if (parsed.developed()) &.{ .package, .development } else &.{.package};
    for (roots) |build| {
        const listed = try stepsOf(env, parsed, builds, build);
        if (!listed.configured) return .{ .unconfigured = .{ .build = build, .listed = listed } };
        if (steps.listed(listed.stdout, "generate")) return .{ .step = build };
    }
    return .none;
}

/// `bay tidy --dry-run`: what tidy would pin, and the `generate` step it would then run, run
/// with the pins it would write in a copy of the package; nothing in the package is written.
/// A train's dry run runs it in each member, and again for each closing re-pin, so a step that
/// refuses what follows from the pins (a config key a new preflight no longer knows) shows
/// before the first car moves.
fn planTidy(env: Env) !u8 {
    const tidied = try tidying.tidied(env.input(), try env.readManifest());
    for (tidied.moves) |move| try say.note(env.io, "{s} would be {s} {s}", .{ move.name, switch (move.how) {
        .released => "pinned at its release",
        .raised => "raised to",
    }, move.to });
    for (tidied.nested) |file| for (file.moves) |move|
        try say.note(env.io, "{f}: {s} would be pinned as build.zig.zon pins it, {s}", .{ manifest.portable(file.path), move.name, move.to });
    if (tidied.moves.len == 0 and tidied.nested.len == 0) try say.note(env.io, "no pin would move", .{});
    // The builds as they would configure with the pins tidy would write, in a copy of the
    // package with tidy's manifests: a build reads the manifest at its root, and the
    // `generate` step run there writes into the copy, never the package.
    // Resolved in the copy, as the package once tidy writes it: where the build reaches the
    // package itself (its development build's `b.dependency` on it), that is the copy, with
    // tidy's pins, never the package's tree with its pins as they stand, which would hold a
    // member it pins at two versions, both its tree.
    const parsed = try manifest.parse(env.a, tidied.text);
    var planned = env;
    const copy = try tidiedCopy(env, tidied);
    planned.package = copy.package;
    var builds = try buildable(planned, parsed);
    const generates = try generator(planned, parsed, &builds);
    // Run as tidy would run it once the pins are written: the step reads what follows from
    // them, the config its tool reads among it.
    const generated: u8 = switch (generates) {
        .step => |where| try built(planned, parsed, &builds, where, &.{"generate"}, &.{}),
        else => 0,
    };
    // The copy goes once used; one a failure leaves is replaced by the next dry run's.
    try Io.Dir.cwd().deleteTree(env.io, copy.top);
    switch (generates) {
        .none => try say.note(env.io, "no build has a `generate` step: nothing would be made again", .{}),
        // Every pin it configures with is there: a workspace member's is its tree, and the
        // others tidy pins as they are. So a build that does not configure is the package's,
        // and the run stops at it.
        .unconfigured => |failed| {
            try say.relay(env.io, failed.listed.stderr);
            _ = try say.exited(env.io, env.zig, failed.listed.term);
            try say.fail(env.io, "the {t} build does not configure with the pins tidy would write, all of them there (a workspace member's its tree), so what follows from them would not be made and the build would stop there: fix what Zig says above", .{failed.build});
        },
        .step => |where| if (generated != 0)
            try say.fail(env.io, "the {t} build's `generate` step fails with the pins tidy would write, all of them there (a workspace member's its tree), so tidy would stop there: fix what it says above", .{where})
        else
            try say.note(env.io, "then the {t} build's `generate` step would run, and runs clean with those pins", .{where}),
    }
    return 0;
}

/// A copy of the package under its cache with the manifests tidy would write in place of its
/// own, where its builds configure as they will once tidy writes them: a dry run writes nothing
/// in the package, and the package's own manifest, with forks made for the pins tidy would
/// write, does not configure (a member's tree is the root of the module pinned and of the module
/// tidy pins). The copy is `release.checkout`'s, a clone of the package's repository
/// with its files laid over it, so a `generate` that asks git where it stands reads the copy.
/// Its `top` is returned, to delete once used, beside the package's directory in it.
fn tidiedCopy(env: Env, tidied: tidying.Tidied) !struct { top: []const u8, package: []const u8 } {
    const copy = try release.checkout(.{ .io = env.io, .a = env.a, .environ = env.environ, .package = env.package }, "tidied");
    var dir = try Io.Dir.cwd().openDir(env.io, copy.package, .{});
    defer dir.close(env.io);
    try dir.writeFile(env.io, .{ .sub_path = "build.zig.zon", .data = tidied.text });
    for (tidied.nested) |file| {
        // One git ignores is not in the copy, nor may its folder be.
        if (std.Io.Dir.path.dirname(file.path)) |folder| try dir.createDirPath(env.io, folder);
        try dir.writeFile(env.io, .{ .sub_path = file.path, .data = file.text });
    }
    return .{ .top = copy.top, .package = copy.package };
}

/// The package's graph, resolved: a workspace's members are main modules beside it.
fn resolveHere(env: Env, parsed: manifest.Manifest) !resolve.Resolution {
    return tidying.resolved(env.input(), parsed);
}

/// Every graph of the package's builds: its own as it stands, whether or not a build would take
/// its pins, and its tools' once asked for.
fn graphsHere(env: Env, parsed: manifest.Manifest) !Builds {
    return .{ .own = try resolveHere(env, parsed) };
}

/// `bay <step>`: the package's own steps are what ships and come first; a step
/// the package does not have is the development build's.
fn step(env: Env, name: []const u8, args: []const []const u8) !u8 {
    // Resolved first: the listing configures the build, and Zig must find every
    // package there, a fork's and a git-fetched one's too, as the build will.
    const parsed = try manifest.parse(env.a, try env.readManifest());
    var builds = try buildable(env, parsed);
    const listed = try stepsOf(env, parsed, &builds, .package);
    if (!listed.configured) return unconfigured(env, listed);
    if (steps.listed(listed.stdout, name)) return built(env, parsed, &builds, .package, &.{name}, args);
    if (!parsed.developed()) try say.fail(env.io, no_step, .{ name, "", steps.Names.init(listed.stdout) });
    const code = try built(env, parsed, &builds, .development, &.{name}, args);
    // Asked only once the build has failed, so that a step that is there waits for no listing.
    if (code != 0) {
        var lazy: takes.Lazy = .empty;
        const developed = try listingHere(env, parsed, &builds, .development, &lazy, &.{}, &.{});
        if (developed.configured and !steps.listed(developed.stdout, name)) try say.note(env.io, no_step, .{ name, " in development", steps.Names.init(developed.stdout) });
    }
    return code;
}

/// What is said of a word that is neither a command nor a step.
const no_step = "there is no step '{s}', nor is it a command (bay --help names those); the package's steps{s} are {f}";

/// How many passes `bay fix` makes before it calls the fixes unsettled: a fix that exposes
/// another settles in a few, and two that undo each other never do.
const fix_passes = 10;

/// `bay fix`, as `cargo fix` and `go fix`: the `fix` step, run again while a pass changes the
/// package's sources, as each pass's build reads what the one before wrote: a form a Zig release
/// dropped, once rewritten, lets the rules read its file, and the compiled roots glint types
/// with are built from the fixed code. The first pass that changes nothing ends it, with its
/// status.
fn fix(env: Env, args: []const []const u8) !u8 {
    var before = try sourcesDigest(env);
    for (0..fix_passes) |_| {
        const status = try step(env, "fix", args);
        const after = try sourcesDigest(env);
        if (std.mem.eql(u8, &before, &after)) return status;
        before = after;
    }
    try say.fail(env.io, "the fixes did not settle: each of {d} passes of the `fix` step changed the sources again, so two fixes undo each other, which the last pass's report names", .{fix_passes});
}

const Digest = struct { bytes: [std.crypto.hash.sha2.Sha256.digest_length]u8 };

/// The package's Zig sources, each `.zig` and `.zon` file under its directory by path and
/// content, as one digest: Zig's cache and outputs, the packages it fetched and git's
/// directory are none of them.
fn sourcesDigest(env: Env) ![std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var package_dir = try Io.Dir.cwd().openDir(env.io, env.package, .{ .iterate = true });
    defer package_dir.close(env.io);
    var walker = try package_dir.walkSelectively(env.a);
    defer walker.deinit();
    const File = struct { path: []const u8, digest: Digest };
    var files: std.ArrayList(File) = .empty;
    while (try walker.next(env.io)) |entry| switch (entry.kind) {
        .directory => {
            const generated = for ([_][]const u8{ ".zig-cache", "zig-out", "zig-pkg", ".git" }) |name| {
                if (std.mem.eql(u8, entry.basename, name)) break true;
            } else false;
            if (!generated) try walker.enter(env.io, entry);
        },
        .file => if (std.mem.endsWith(u8, entry.basename, ".zig") or std.mem.endsWith(u8, entry.basename, ".zon")) {
            const read = try intake.readFile(env.io, package_dir, entry.path, env.a, .fromRaw(1 << 30));
            try files.append(env.a, .{ .path = try env.a.dupe(u8, entry.path), .digest = try read.parse({}, contentDigest) });
        },
        else => {},
    };
    std.mem.sortUnstable(File, files.items, {}, struct {
        fn before(_: void, x: File, y: File) bool {
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.before);
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (files.items) |file| {
        hash.update(file.path);
        hash.update(&.{0});
        hash.update(&file.digest.bytes);
    }
    return hash.finalResult();
}

fn contentDigest(_: void, bytes: []const u8) error{}!Digest {
    var digest: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest.bytes, .{});
    return digest;
}

/// `bay fetch`: every prebuilt of the graph brought into Zig's cache, lazy or not, as
/// Zig fetches none, and what each tool is built from into `zig-pkg`, its prebuilts too; then
/// both builds configured, so Zig fetches what each takes on this host.
fn fetchAll(env: Env) !u8 {
    const parsed = try manifest.parse(env.a, try env.readManifest());
    var builds = try buildable(env, parsed);
    for (builds.own.graph.read.values()) |revision| switch (revision.place) {
        .remote => |remote| if (remote.prebuilt != null) {
            _ = try builds.own.store.directoryOf(remote);
        },
        .directory => {},
    };
    try graph.fetchTools(try builds.tools(.development));
    return configured(env, parsed, &builds);
}

/// Configures the package's build and its development build, so Zig fetches into
/// `zig-pkg` what each takes on this host: its dependencies, and the lazy ones its
/// configuration asks for. A lazy package only another host's build or another
/// option asks for is not fetched (`zig build --fetch=all` fetched it, and a riscv64
/// machine's root file system has links Windows makes only with a privilege).
fn configured(env: Env, parsed: manifest.Manifest, builds: *Builds) !u8 {
    for ([_]Where{ .package, .development }) |where| {
        if (where == .development and !parsed.developed()) continue;
        const listed = try stepsOf(env, parsed, builds, where);
        if (!listed.configured) return unconfigured(env, listed);
    }
    return 0;
}

/// `bay add`: Zig fetches into a scratch manifest with `zig fetch --save`, so
/// the URL and hash are exactly what Zig records; bay puts the entry in the
/// package's list of that kind. Every pin is written first and the package is
/// tidied once, so pins that must move together (two packages that pin each
/// other) are not checked one at a time against the old other.
fn add(env: Env, args: Add) !?[:0]const u8 {
    if (args.name != null and args.sources.len > 1) try say.fail(env.io, "--name names one dependency; add takes one source with it", .{});
    var text = try env.readManifest();
    const kind: manifest.Kind = if (args.tool) .tool else if (args.dev) .dev else .normal;
    const publisher = try publisherOf(env, args);
    for (args.sources) |where| {
        if (prebuilt.handles(where)) {
            text = try pinInto(env, text, try prebuiltPin(env, where, args, publisher orelse
                try say.fail(env.io, "{s} is a prebuilt: name its publisher, --minisign <key>, --openpgp <file>, --nuget, or --no-publisher", .{where})), kind, args.lazy);
            continue;
        }
        if (publisher != null or args.license != null) try say.fail(env.io, "{s} is not a prebuilt (bay+https://): a publisher and --license are a prebuilt's", .{where});
        var dependency = if (try isDirectory(env, where)) try local(env, where, args.name) else try fetched(env, try addable(env, where), args.name) orelse return null;
        switch (dependency.source) {
            .remote => |*remote| remote.url = try published.recorded(env.a, where, remote.url),
            else => {},
        }
        text = try pinInto(env, text, dependency, kind, args.lazy);
    }
    return text;
}

/// The publisher `bay add` names: at most one of its four, or none.
fn publisherOf(env: Env, args: Add) !?manifest.Publisher {
    var named: ?manifest.Publisher = null;
    var count: usize = 0;
    if (args.minisign) |key| {
        named = .{ .minisign = key };
        count += 1;
    }
    if (args.openpgp) |file| {
        named = .{ .openpgp = file };
        count += 1;
    }
    if ((args.nuget_root == null) != (args.nuget_root_sha256 == null)) try say.fail(env.io, "--nuget-root and --nuget-root-sha256 name a root together", .{});
    if (args.nuget_root != null and !args.nuget) try say.fail(env.io, "--nuget-root is for a --nuget package", .{});
    if (args.nuget) {
        named = .{ .nuget = if (args.nuget_root) |url| root: {
            const hex = args.nuget_root_sha256.?;
            var sha256: [32]u8 = undefined;
            if (hex.len != 64) try say.fail(env.io, "--nuget-root-sha256 is 64 hexadecimal digits", .{});
            _ = std.fmt.hexToBytes(&sha256, hex) catch try say.fail(env.io, "--nuget-root-sha256 is 64 hexadecimal digits", .{});
            if (!std.mem.startsWith(u8, url, "https://")) try say.fail(env.io, "--nuget-root is fetched over https", .{});
            break :root .{ .url = url, .sha256 = sha256 };
        } else null };
        count += 1;
    }
    if (args.no_publisher) {
        named = .none;
        count += 1;
    }
    if (count > 1) try say.fail(env.io, "a prebuilt has one publisher: name one of --minisign, --openpgp, --nuget and --no-publisher", .{});
    return named;
}

/// The pin of the prebuilt at `url`: downloaded, checked against `publisher`, unpacked and
/// hashed by Zig; written only once every check holds. Its name is given, as it has no manifest.
fn prebuiltPin(env: Env, url: []const u8, args: Add, publisher: manifest.Publisher) !manifest.Dependency {
    const name = args.name orelse try say.fail(env.io, "{s} is a prebuilt, with no manifest to name it: give --name", .{url});
    if (args.sources.len > 1) try say.fail(env.io, "a prebuilt is added alone, with its --name and publisher", .{});
    // An OpenPGP key file is the package's, by its path from the package's directory.
    const key_publisher: manifest.Publisher = switch (publisher) {
        .openpgp => |file| .{ .openpgp = blk: {
            const here = try Io.Dir.cwd().realPathFileAlloc(env.io, ".", env.a);
            break :blk try std.Io.Dir.path.relativeAlloc(env.a, here, env.environ, env.package, try std.Io.Dir.path.resolveAlloc(env.a, &.{ here, file }));
        } },
        .minisign, .nuget, .none => publisher,
    };
    try (try policy.Policy.read(env.io, env.a, env.package)).from(env.io, env.a, url);
    const pinned = try prebuilt.pin(.{ .io = env.io, .a = env.a, .environ = env.environ, .zig = env.zig, .cloak = try env.cloak() }, url, key_publisher, env.package, if (args.license) |path| .{ .given = path } else .found);
    return .{ .name = name, .source = .{ .remote = .{ .url = url, .hash = pinned.hash } }, .prebuilt = pinned.prebuilt };
}

/// What `bay add` fetches for `where` (`published.fetchable`), its scratch beside the package.
fn addable(env: Env, where: []const u8) ![]const u8 {
    const packages = try store.Store.init(env.io, env.a, env.environ, env.zig, env.package, try env.cloak());
    return published.fetchable(env.io, env.a, env.zig, packages, try std.Io.Dir.path.join(env.a, &.{ env.package, root.directory, "add" }), where);
}

/// `dependency` put into each list that pins its name already, keeping whether it
/// is lazy (`lazy` makes it so); into `fresh` when none does. Each list is its
/// own, as Cargo's are: a package may ship a dependency and develop with it too. A tool is
/// in no other list, so one asked for as a tool leaves `.dev_dependencies`, and one the
/// package ships with is refused.
fn pinInto(env: Env, text: [:0]const u8, dependency: manifest.Dependency, fresh: manifest.Kind, lazy: bool) ![:0]const u8 {
    const pinned = try manifest.parse(env.a, text);
    var edited = text;
    var found = false;
    if (fresh == .tool) {
        if (among(pinned.normal, dependency.name)) try say.fail(env.io, "{s} is in .dependencies: the package ships with it, and a tool is in no graph of the package's. bay add without --tool moves its pin; bay remove {s} takes it out first", .{ dependency.name, dependency.name });
        for (pinned.dev) |existing| {
            if (!std.mem.eql(u8, existing.name, dependency.name)) continue;
            var entry = dependency;
            entry.lazy = existing.lazy or lazy;
            edited = try manifest.put(env.a, try manifest.remove(env.a, edited, .dev, entry.name), .tool, entry);
            try say.note(env.io, "{s} moved from .dev_dependencies to .tools, a graph of its own", .{entry.name});
            return edited;
        }
    }
    for (manifest.Kind.all) |kind| {
        for (pinned.list(kind)) |existing| {
            if (!std.mem.eql(u8, existing.name, dependency.name)) continue;
            found = true;
            var entry = dependency;
            entry.lazy = existing.lazy or lazy;
            edited = try putNoted(env, edited, kind, entry);
        }
    }
    if (found) return edited;
    var entry = dependency;
    entry.lazy = lazy;
    return putNoted(env, edited, fresh, entry);
}

fn putNoted(env: Env, text: [:0]const u8, kind: manifest.Kind, entry: manifest.Dependency) ![:0]const u8 {
    try say.note(env.io, "{s} pinned in .{s}", .{ entry.name, kind.field() });
    return manifest.put(env.a, text, kind, entry);
}

fn isDirectory(env: Env, path: []const u8) !bool {
    if (std.mem.find(u8, path, "://") != null) return false;
    var dir = Io.Dir.cwd().openDir(env.io, path, .{}) catch |err| switch (err) {
        error.Canceled => return err,
        // Not a directory here: a URL or a name to fetch.
        else => return false,
    };
    dir.close(env.io);
    return true;
}

/// A directory dependency, named as its own manifest names it, at its path from the package.
fn local(env: Env, path: []const u8, name: ?[]const u8) !manifest.Dependency {
    const absolute = try Io.Dir.cwd().realPathFileAlloc(env.io, path, env.a);
    const relative = try std.Io.Dir.path.relativeAlloc(env.a, env.package, null, env.package, absolute);
    if (name) |given| return .{ .name = given, .source = .{ .path = relative } };
    var dir = try Io.Dir.cwd().openDir(env.io, absolute, .{});
    defer dir.close(env.io);
    const text = if (intake.readFile(env.io, dir, "build.zig.zon", env.a, .fromRaw(1 << 20))) |taken| taken.readForParse() else |_| try say.fail(env.io, "{s} has no build.zig.zon; name it with --name", .{path});
    const parsed = try manifest.parse(env.a, try env.a.dupeSentinel(u8, text, 0));
    return .{ .name = parsed.name, .source = .{ .path = relative } };
}

fn fetched(env: Env, url: []const u8, name: ?[]const u8) !?manifest.Dependency {
    return fetch.fetch(env.io, env.a, env.environ, env.zig, try std.Io.Dir.path.join(env.a, &.{ env.package, root.directory, "add" }), url, name);
}

fn removeCommand(env: Env, args: Remove) !?[:0]const u8 {
    const target = args.name;
    const only: ?manifest.Kind = if (args.dev) .dev else if (args.tool) .tool else null;
    const parsed = try manifest.parse(env.a, try env.readManifest());
    const kind = removedFrom(parsed, target, only) orelse if (args.if_pinned)
        return try env.readManifest()
    else if (only) |named|
        try say.fail(env.io, "no {s} in .{s}", .{ target, named.field() })
    else
        try say.fail(env.io, "{s} is in none of .dependencies, .dev_dependencies and .tools", .{target});
    const edited = try manifest.remove(env.a, try env.readManifest(), kind, target);
    try say.note(env.io, "{s} removed from .{s}", .{ target, kind.field() });
    if (kind == .normal and among(parsed.dev, target)) try say.note(env.io, "its development pin stays; bay remove --dev {s} removes it", .{target});
    return edited;
}

/// The list `bay remove` takes a name from: `only`, the one `--dev` or `--tool`
/// names; without either, the first that has it, `.dependencies` before
/// `.dev_dependencies` before `.tools`. A package may ship a dependency and develop
/// with it, so a name in both of those leaves its development pin unless `--dev` names it.
fn removedFrom(parsed: manifest.Manifest, name: []const u8, only: ?manifest.Kind) ?manifest.Kind {
    for (manifest.Kind.all) |kind| {
        if (only != null and only.? != kind) continue;
        if (among(parsed.list(kind), name)) return kind;
    }
    return null;
}

/// `bay update`: each remote pin of any list (or those named) fetched again
/// at the ref its URL records, and pinned to what that ref names now: a branch
/// at its head, a release tag at the newest release on its line, as `cargo update`
/// and `go get -u` move within what is compatible. A pin to an exact commit, or a
/// directory, has nothing to follow and stays; a new line is `bay add` at its tag.
/// A prebuilt follows no ref either: its name followed by a `bay+` URL moves it there,
/// downloaded and checked as `bay add` checks it, by the publisher its pin names. A tool's own
/// pin moves so; what is inside the tool, its next release moves.
fn update(env: Env, names: []const []const u8, if_pinned: bool) !?[:0]const u8 {
    const parsed = try manifest.parse(env.a, try env.readManifest());
    // Each name given must be a dependency, in some list, or with `if_pinned` may be another
    // member's; a URL, the prebuilt named before it.
    for (names, 0..) |name, i| {
        if (prebuilt.handles(name)) {
            if (i == 0 or prebuilt.handles(names[i - 1])) try say.fail(env.io, "{s}: a URL follows the name of the prebuilt it moves", .{name});
            continue;
        }
        if (!if_pinned and !pins(parsed, name)) try say.fail(env.io, "{s} is not a dependency", .{name});
    }
    var text = try env.readManifest();
    for (manifest.Kind.all) |kind| {
        const dependencies = parsed.list(kind);
        for (dependencies) |dependency| {
            if (names.len != 0 and !contains(names, dependency.name)) continue;
            const remote = switch (dependency.source) {
                .remote => |remote| remote,
                .path => continue,
            };
            const to = movedTo(names, dependency.name);
            const fields = dependency.prebuilt orelse {
                if (to) |url| try say.fail(env.io, "{s} is not a prebuilt, so it moves by its ref, not to {s}: bay add a source to pin another", .{ dependency.name, url });
                const url = try manifest.following(env.a, remote.url) orelse {
                    try say.note(env.io, "{s} is pinned to an exact commit; bay add it with a branch or tag to follow one", .{dependency.name});
                    continue;
                };
                var next = try fetched(env, try releaseOnLine(env, url), dependency.name) orelse return null;
                next.lazy = dependency.lazy;
                if (std.mem.eql(u8, next.source.remote.hash, remote.hash)) continue;
                text = try manifest.put(env.a, text, kind, next);
                try say.note(env.io, "{s} {s} -> {s}", .{ dependency.name, remote.hash, next.source.remote.hash });
                continue;
            };
            const url = to orelse {
                try say.note(env.io, "{s} is a prebuilt, which follows no ref; bay update {s} <bay+https://…> moves it", .{ dependency.name, dependency.name });
                continue;
            };
            try (try policy.Policy.read(env.io, env.a, env.package)).from(env.io, env.a, url);
            const pinned = try prebuilt.pin(.{ .io = env.io, .a = env.a, .environ = env.environ, .zig = env.zig, .cloak = try env.cloak() }, url, fields.publisher, env.package, .{ .before = fields.license });
            if (std.mem.eql(u8, pinned.hash, remote.hash) and std.mem.eql(u8, url, remote.url)) continue;
            text = try manifest.put(env.a, text, kind, .{ .name = dependency.name, .source = .{ .remote = .{ .url = url, .hash = pinned.hash } }, .lazy = dependency.lazy, .prebuilt = pinned.prebuilt });
            try say.note(env.io, "{s} {s} -> {s}", .{ dependency.name, remote.hash, pinned.hash });
        }
    }
    return text;
}

/// The URL `names` moves the prebuilt `name` to: the `bay+` URL right after it.
fn movedTo(names: []const []const u8, name: []const u8) ?[]const u8 {
    for (names, 1..) |given, next| {
        if (next < names.len and std.mem.eql(u8, given, name) and prebuilt.handles(names[next])) return names[next];
    }
    return null;
}

/// The tag `upgrade` pins `name`, at `remote` now, at; null, with why, where it stays. An upstream
/// with no manifest pinned at a tag goes to the newest one named alike, as `outdated` compares it
/// (`v1.15` to `v1.16`, never to an older `v1.1.1`); a package goes to its newest release. One
/// pinned at a newer version than that, or at a commit that contains it, is past it and stays.
fn newestFor(env: Env, packages: *store.Store, scratch: []const u8, name: []const u8, remote: @FieldType(manifest.Source, "remote")) !?[]const u8 {
    const tags = try published.offered(env.io, env.a, packages, remote.url);
    const at = git.parts(remote.url);
    const commit = if (git.commitOf(remote.url)) |pinned| pinned.id else null;
    if (store.unnamed(remote.hash)) {
        const tagged = for (tags.all) |tag| {
            const named = if (at.ref) |ref| std.mem.eql(u8, tag.name, git.tagIn(ref)) else if (commit) |id| std.mem.eql(u8, tag.commit, id) else false;
            if (named and upstream.numbered(tag.name) != null) break tag;
        } else null;
        if (tagged) |pinned| {
            if (upstream.newer(pinned.name, tags.aged)) |newer| return newer;
            // At its newest already: left as it is written, unless it names no tag or the tag has moved.
            const there = at.ref != null and if (commit) |id| std.mem.eql(u8, id, pinned.commit) else false;
            return if (there) null else pinned.name;
        }
    }
    // What the newest release retracts is left out, as `update` leaves it.
    const retracted: []const []const u8 = switch (try published.newest(env.io, env.a, env.zig, packages, scratch, remote.url, .offered)) {
        .release => |latest| latest.retracted,
        .none, .young, .unread => &.{},
    };
    const newest = remotes.newestKept(tags.aged, retracted) orelse {
        try say.note(env.io, "{s} has no release tag{s}; it stays as it is", .{ name, if (packages.policy.release_age == null) "" else " as old as .policy's .release_age asks" });
        return null;
    };
    if (at.ref) |ref| if (remotes.versionOf(.{ .name = git.tagIn(ref), .commit = "" })) |pinned| {
        // At a release: ordered by its version, one retracted moved back to the newest kept.
        if (newest.version.order(pinned) != .lt or remotes.isRetracted(retracted, pinned)) return newest.tag.name;
        try say.note(env.io, "{s} is at {s}, past its newest release, {s}; it stays as it is", .{ name, ref, newest.tag.name });
        return null;
    };
    const pinned = commit orelse return newest.tag.name;
    if (std.mem.eql(u8, pinned, newest.tag.commit)) return newest.tag.name;
    const identity = (try packages.load(.{ .remote = .{ .url = remote.url, .hash = remote.hash } })).identity;
    const heads = try packages.heads(identity, &.{ .{ .repository = at.repository, .id = pinned }, .{ .repository = at.repository, .id = newest.tag.commit } });
    if (heads.len != 1 or !std.mem.eql(u8, heads[0], pinned)) return newest.tag.name;
    try say.note(env.io, "{s} is at {s}, which holds its newest release, {s}; it stays as it is", .{ name, pinned[0..12], newest.tag.name });
    return null;
}

/// `bay upgrade`: each dependency named, or every one with a git URL when none
/// is, pinned at the newest release tag of its repository, as `cargo upgrade`
/// moves a requirement: across lines, whether it was pinned at a tag or at a
/// bare commit, in the list or lists it is in, leaving out what its newest
/// release retracts. None is moved back (`newestFor`). All are written, then the
/// package is tidied once. A repository without a release tag stays as it is.
fn upgrade(env: Env, names: []const []const u8, if_pinned: bool) !?[:0]const u8 {
    const parsed = try manifest.parse(env.a, try env.readManifest());
    for (names) |name| {
        if (!if_pinned and !pins(parsed, name)) try say.fail(env.io, "{s} is not a dependency", .{name});
    }
    var text = try env.readManifest();
    const packages = try store.Store.init(env.io, env.a, env.environ, env.zig, env.package, try env.cloak());
    const scratch = try std.Io.Dir.path.join(env.a, &.{ env.package, root.directory, "add" });
    for (manifest.Kind.all) |kind| {
        for (parsed.list(kind)) |dependency| {
            if (names.len != 0 and !contains(names, dependency.name)) continue;
            const remote = switch (dependency.source) {
                .remote => |remote| remote,
                .path => continue,
            };
            if (!std.mem.startsWith(u8, remote.url, "git+")) continue;
            const repository = remotes.repository(remote.url) orelse continue;
            try packages.policy.from(env.io, env.a, remote.url);
            const newest = try newestFor(env, packages, scratch, dependency.name, remote) orelse continue;
            const to = try env.a.print("git+{s}#{s}", .{ repository, newest });
            var next = try fetched(env, to, dependency.name) orelse return null;
            next.lazy = dependency.lazy;
            if (std.mem.eql(u8, next.source.remote.url, remote.url)) continue;
            text = try manifest.put(env.a, text, kind, next);
            try say.note(env.io, "{s} {s} -> {s}", .{ dependency.name, remote.hash, next.source.remote.hash });
        }
    }
    return text;
}

/// Whether the package pins `name`, in any list.
fn pins(parsed: manifest.Manifest, name: []const u8) bool {
    for (parsed.lists(&manifest.Kind.all)) |dependencies| if (among(dependencies, name)) return true;
    return false;
}

fn among(dependencies: []const manifest.Dependency, name: []const u8) bool {
    for (dependencies) |dependency| if (std.mem.eql(u8, dependency.name, name)) return true;
    return false;
}

/// What `bay update` fetches for `url`, a pin's repository at the ref it follows
/// (`published.releaseOnLine`), its scratch beside the package.
fn releaseOnLine(env: Env, url: []const u8) ![]const u8 {
    const packages = try store.Store.init(env.io, env.a, env.environ, env.zig, env.package, try env.cloak());
    return published.releaseOnLine(env.io, env.a, env.zig, packages, try std.Io.Dir.path.join(env.a, &.{ env.package, root.directory, "add" }), url);
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

/// `bay list`: the manifest's lists as it has them, nothing resolved.
fn list(env: Env) !u8 {
    const parsed = try manifest.parse(env.a, try env.readManifest());
    if (env.how == .json) {
        var listed: std.ArrayList(document.List.Dependency) = .empty;
        for (manifest.Kind.all) |kind| for (parsed.list(kind)) |dependency| try listed.append(env.a, switch (dependency.source) {
            .remote => |remote| .{ .name = dependency.name, .list = kind.field(), .lazy = dependency.lazy, .prebuilt = dependency.prebuilt != null, .url = remote.url, .hash = remote.hash },
            .path => |path| .{ .name = dependency.name, .list = kind.field(), .lazy = dependency.lazy, .prebuilt = false, .path = path },
        });
        try document.write(env.io, env.a, document.List{ .package = parsed.name, .dependencies = listed.items });
        return 0;
    }
    for (manifest.Kind.all) |kind| {
        const dependencies = parsed.list(kind);
        try say.out(env.io, ".{s}{s}\n", .{ kind.field(), if (dependencies.len == 0) ": none" else "" });
        for (dependencies) |dependency| switch (dependency.source) {
            .remote => |remote| try say.out(env.io, "  {s}{s}  {s}\n    {s}\n", .{ dependency.name, if (dependency.lazy) " (lazy)" else "", remote.url, remote.hash }),
            .path => |path| try say.out(env.io, "  {s}{s}  {s}\n", .{ dependency.name, if (dependency.lazy) " (lazy)" else "", path }),
        };
    }
    return 0;
}

const dev_function =
    \\
    \\/// The development build: `bay <step>` runs the steps added here, with the
    \\/// dev dependencies and the tools of build.zig.zon as `tools` (`tools.<name>` is
    \\/// that package's build.zig). A package that depends on this one never runs it.
    \\pub fn dev(b: *std.Build, tools: type) void {
    \\    _ = b;
    \\    _ = tools;
    \\}
    \\
;

/// What git passes over in a package: what Zig and bay write there.
const ignored = ".zig-cache/\nzig-out/\nzig-pkg/\n";

/// `bay init`: the package here becomes a bay package. Where there is none yet,
/// Zig's own template makes one; then the empty dev list, a `dev` function and a
/// `.gitignore`, each only when it is missing. Inside a package but not at its root,
/// nothing.
fn initCommand(io: Io, a: std.mem.Allocator, zig: []const u8) !u8 {
    const here = try Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    if (Io.Dir.cwd().access(io, "build.zig.zon", .{})) |_| {} else |err| switch (err) {
        error.FileNotFound => if (try enclosing(io, a, here)) |package| try say.fail(io, "this is inside the package at {s}: run bay init there, or bay new <name> for a package of its own", .{package}),
        else => return err,
    }
    return prepare(io, a, zig, here);
}

/// `bay new <name>`: a new package in a new directory `name` here.
fn newCommand(io: Io, a: std.mem.Allocator, zig: []const u8, name: []const u8) !u8 {
    Io.Dir.cwd().createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => try say.fail(io, "{s} exists; bay init inside it makes it a package", .{name}),
        else => return err,
    };
    return prepare(io, a, zig, try Io.Dir.cwd().realPathFileAlloc(io, name, a));
}

/// The nearest directory above `path` with a build.zig.zon.
fn enclosing(io: Io, a: std.mem.Allocator, path: []const u8) !?[]const u8 {
    var dir = std.Io.Dir.path.dirname(path);
    while (dir) |candidate| : (dir = std.Io.Dir.path.dirname(candidate)) {
        const zon = try std.Io.Dir.path.join(a, &.{ candidate, "build.zig.zon" });
        // Absent or unreadable, the search goes on up; a cancel ends it.
        if (Io.Dir.cwd().access(io, zon, .{})) |_| return candidate else |err| switch (err) {
            error.Canceled => return err,
            else => {},
        }
    }
    return null;
}

fn prepare(io: Io, a: std.mem.Allocator, zig: []const u8, path: []const u8) !u8 {
    var dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    if (dir.access(io, "build.zig.zon", .{})) |_| {} else |missing| {
        if (missing != error.FileNotFound) return missing;
        var program: child.Program = undefined;
        program.start(a, io, .{ .argv = &.{ zig, "init" }, .cwd = path }) catch |err| try say.fail(io, "could not run {s}: {t}", .{ zig, err });
        defer program.end(io);
        const code = try say.exited(io, zig, try program.wait(io));
        if (code != 0) return code;
    }
    const text = (try intake.readFile(io, dir, "build.zig.zon", a, .fromRaw(1 << 20))).readForParse();
    if (try manifest.ensureList(a, try a.dupeSentinel(u8, text, 0), .dev)) |edited| _ = try airlock.writeFile(io, dir, "build.zig.zon", edited, .{});
    const build = if (intake.readFile(io, dir, "build.zig", a, .fromRaw(1 << 20))) |taken| taken.readForParse() else |err| switch (err) {
        error.FileNotFound => try say.fail(io, "build.zig.zon has no build.zig beside it", .{}),
        else => return err,
    };
    if (std.mem.find(u8, build, "pub fn dev(") == null) {
        _ = try airlock.writeFile(io, dir, "build.zig", try std.mem.concat(a, u8, &.{ build, dev_function }), .{});
    }
    // A `.gitignore` that is a link is the package's own too, wherever it leads.
    if (dir.access(io, ".gitignore", .{ .follow_symlinks = false })) |_| {} else |missing| {
        if (missing != error.FileNotFound) return missing;
        _ = try airlock.writeFile(io, dir, ".gitignore", ignored, .{});
    }
    try say.note(io, "{s} is ready; bay add --dev <url> pins a library its tests compile against, bay add --tool <url> a program or build helper its development runs, bay <step> runs its steps", .{path});
    return 0;
}

test "a cancel ends the search for the package, never taken for a directory without one" {
    const shakedown = @import("shakedown");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fault = try shakedown.FaultIo.init(std.testing.allocator, std.testing.io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirAccess, .n = 1 } }, .fault = .{ .fail = error.Canceled } }} });
    defer fault.deinit();
    try std.testing.expectError(error.Canceled, packageHere(fault.io(), arena.allocator()));
}

test "update follows a recorded ref and leaves a commit pin" {
    const a = std.testing.allocator;
    const branch = (try manifest.following(a, "git+https://example.org/x?ref=main#5d2a92141f0298d76dc5fd602526d55a62b4e11a")).?;
    defer a.free(branch);
    try std.testing.expectEqualStrings("git+https://example.org/x#main", branch);
    try std.testing.expectEqual(null, try manifest.following(a, "git+https://example.org/x#5d2a92141f0298d76dc5fd602526d55a62b4e11a"));
    try std.testing.expectEqualStrings("https://example.org/x.tar.gz", (try manifest.following(a, "https://example.org/x.tar.gz")).?);
}

test "bay's command lines read as they did by hand, and --workspace hands each member the same command" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { given: []const []const u8, member: []const []const u8 };
    const cases = [_]Case{
        .{ .given = &.{ "build", "-Doptimize=ReleaseSafe" }, .member = &.{ "build", "--", "-Doptimize=ReleaseSafe" } },
        .{ .given = &.{ "test", "-Dtest-filter=x", "--summary", "all" }, .member = &.{ "test", "-Dtest-filter=x", "--summary", "all" } },
        .{ .given = &.{ "--workspace", "--jobs", "4", "--locked", "land" }, .member = &.{ "--locked", "land" } },
        .{ .given = &.{ "--workspace", "fetch", "--offline" }, .member = &.{ "--offline", "fetch" } },
        .{ .given = &.{ "--workspace", "tree", "--json" }, .member = &.{ "--json", "tree" } },
        .{ .given = &.{ "-p", "lib", "--package", "app", "-j", "2", "test" }, .member = &.{"test"} },
        .{ .given = &.{ "--workspace", "--exclude=lib", "tidy", "--dry-run" }, .member = &.{ "tidy", "--dry-run" } },
        .{ .given = &.{ "--no-offline", "build" }, .member = &.{ "--no-offline", "build" } },
        .{ .given = &.{ "add", "--dev", "--name", "tool", "../tool" }, .member = &.{ "add", "--dev", "--name=tool", "../tool" } },
        .{ .given = &.{ "add", "--tool", "--lazy", "../gate" }, .member = &.{ "add", "--tool", "--lazy", "../gate" } },
        .{ .given = &.{ "remove", "shakedown" }, .member = &.{ "remove", "shakedown" } },
        .{ .given = &.{ "remove", "--tool", "gate" }, .member = &.{ "remove", "--tool", "gate" } },
        .{ .given = &.{ "install", "--update" }, .member = &.{ "install", "--update" } },
        .{ .given = &.{ "exec", "--program", "x", "../gate", "--flag", "--json" }, .member = &.{ "exec", "--program=x", "../gate", "--", "--flag", "--json" } },
        .{ .given = &.{"audit"}, .member = &.{"audit"} },
        .{ .given = &.{ "--workspace", "audit", "releases" }, .member = &.{ "audit", "releases" } },
        .{ .given = &.{ "pin", "--dry-run", "dep", "1.2.0" }, .member = &.{ "pin", "--dry-run", "dep", "1.2.0" } },
    };
    for (cases) |case| {
        var cli = switch (try ensign.parse(Cli, a, case.given, .{})) {
            .parsed => |v| v,
            else => return error.TestUnexpectedResult,
        };
        cli = asMember(cli);
        const member = try ensign.render(Cli, a, cli);
        try std.testing.expectEqual(case.member.len, member.len);
        for (case.member, member) |expected, got| try std.testing.expectEqualStrings(expected, got);
    }
    // A writing command runs in each member untidied; the workspace tidies them all after.
    var upgrade_all = switch (try ensign.parse(Cli, a, &.{ "--workspace", "upgrade" }, .{})) {
        .parsed => |v| v,
        else => return error.TestUnexpectedResult,
    };
    upgrade_all.workspace = false;
    try std.testing.expect(writesPins(&upgrade_all));
    const written = try ensign.render(Cli, a, upgrade_all);
    try std.testing.expectEqual(2, written.len);
    try std.testing.expectEqualStrings("--no-tidy", written[1]);
    var listing: Cli = .{ .command = .list };
    try std.testing.expect(!writesPins(&listing));
    // One named may be another member's.
    var upgrade_one: Cli = .{ .command = .{ .upgrade = .{ .names = &.{"dep"} } } };
    try std.testing.expect(writesPins(&upgrade_one));
    const named = try ensign.render(Cli, a, upgrade_one);
    try std.testing.expectEqual(4, named.len);
    for ([_][]const u8{ "upgrade", "--no-tidy", "--if-pinned", "dep" }, named) |expected, got| try std.testing.expectEqualStrings(expected, got);
    try std.testing.expectError(error.Conflict, ensign.parse(Cli, a, &.{ "install", "--list", "--update" }, .{}));
    // Members chosen one way: by name, or all less some.
    try std.testing.expectError(error.Conflict, ensign.parse(Cli, a, &.{ "--workspace", "--package", "lib", "test" }, .{}));
    try std.testing.expectError(error.Conflict, ensign.parse(Cli, a, &.{ "--package", "lib", "--exclude", "app", "test" }, .{}));
    try std.testing.expectError(error.MissingOption, ensign.parse(Cli, a, &.{ "--exclude", "app", "test" }, .{}));
    // One list at a time.
    try std.testing.expectError(error.Conflict, ensign.parse(Cli, a, &.{ "add", "--dev", "--tool", "../gate" }, .{}));
    try std.testing.expectError(error.Conflict, ensign.parse(Cli, a, &.{ "remove", "--dev", "--tool", "gate" }, .{}));
    try std.testing.expectError(error.InvalidValue, ensign.parse(Cli, a, &.{ "--workspace", "--jobs", "0", "test" }, .{}));
}

test "--json is for the commands that have a document, the rest refused by the name typed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { []const []const u8, ?[]const u8 };
    for ([_]Case{
        .{ &.{"list"}, null },
        .{ &.{"tree"}, null },
        .{ &.{ "licenses", "--dev" }, null },
        .{ &.{"outdated"}, null },
        .{ &.{"audit"}, null },
        .{ &.{ "audit", "releases" }, "audit releases" },
        .{ &.{ "tree", "--why", "x" }, "tree --why" },
        .{ &.{ "tree", "--duplicates" }, "tree --duplicates" },
        .{ &.{"build"}, "build" },
        .{ &.{"land"}, "land" },
    }) |case| {
        const cli = switch (try ensign.parse(Cli, arena.allocator(), case[0], .{})) {
            .parsed => |v| v,
            else => return error.TestUnexpectedResult,
        };
        const name = undocumented(cli.command.?);
        if (case[1]) |expected| try std.testing.expectEqualStrings(expected, name.?) else try std.testing.expectEqual(null, name);
    }
}

test "remove finds a name in the list that holds it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try manifest.parse(arena.allocator(),
        \\.{
        \\    .name = .sample,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x1,
        \\    .paths = .{""},
        \\    .dependencies = .{ .both = .{ .path = "both" }, .shipped = .{ .path = "shipped" } },
        \\    .dev_dependencies = .{ .both = .{ .path = "both" }, .library = .{ .path = "library" } },
        \\    .tools = .{ .gate = .{ .path = "gate" } },
        \\}
    );
    try std.testing.expectEqual(manifest.Kind.dev, removedFrom(parsed, "library", null).?);
    try std.testing.expectEqual(manifest.Kind.normal, removedFrom(parsed, "shipped", null).?);
    try std.testing.expectEqual(manifest.Kind.normal, removedFrom(parsed, "both", null).?);
    try std.testing.expectEqual(manifest.Kind.dev, removedFrom(parsed, "both", .dev).?);
    try std.testing.expectEqual(null, removedFrom(parsed, "shipped", .dev));
    try std.testing.expectEqual(manifest.Kind.tool, removedFrom(parsed, "gate", null).?);
    try std.testing.expectEqual(manifest.Kind.tool, removedFrom(parsed, "gate", .tool).?);
    try std.testing.expectEqual(null, removedFrom(parsed, "gate", .dev));
    try std.testing.expectEqual(null, removedFrom(parsed, "library", .tool));
    try std.testing.expectEqual(null, removedFrom(parsed, "absent", null));
}

// Every file's tests, each named: one left out would never run.
test {
    _ = @import("archive.zig");
    _ = @import("changelog.zig");
    _ = @import("dirs.zig");
    _ = network;
    _ = takes;
    _ = document;
    _ = clean;
    _ = exec;
    _ = sbom;
    _ = policy;
    _ = @import("prefix.zig");
    _ = @import("spdx.zig");
    _ = @import("download.zig");
    _ = @import("proxy.zig");
    _ = @import("zig_store.zig");
    _ = @import("lock.zig");
    _ = @import("proof.zig");
    _ = each;
    _ = fetch;
    _ = git;
    _ = @import("github.zig");
    _ = graph;
    _ = install;
    _ = @import("page_lines.zig");
    _ = @import("intake.zig");
    _ = licenses;
    _ = audit;
    _ = machines;
    _ = manifest;
    _ = @import("minisign.zig");
    _ = @import("openpgp.zig");
    _ = @import("plan.zig");
    _ = @import("prebuilt.zig");
    _ = @import("nuget_signature.zig");
    _ = published;
    _ = release;
    _ = remotes;
    _ = resolve;
    _ = root;
    _ = @import("runners.zig");
    _ = say;
    _ = @import("select.zig");
    _ = @import("steps.zig");
    _ = store;
    _ = tidying;
    _ = toolchain;
    _ = tool_graph;
    _ = @import("tree.zig");
    _ = upstream;
    _ = workspace;
}
