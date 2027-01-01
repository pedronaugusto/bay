//! Where pinned packages are, for reading their manifests and copying their
//! files: a project's `zig-pkg`, where Zig 0.17 unpacks a project's packages;
//! bay's own folder beside it, filled from the machine's copy of each (copies.zig) or unpacked from
//! the archive in Zig's global cache (`p/<hash>.tar.gz`);
//! else fetched, by git or by bay itself, and by Zig where neither can, its hash the pin's.
const std = @import("std");
const intake = @import("intake.zig");
const network = @import("network.zig");
const Io = std.Io;
const manifest = @import("manifest.zig");
const select = @import("select.zig");
const nuget_signature = @import("nuget_signature.zig");
const toolchain = @import("toolchain.zig");
const say = @import("say.zig");
const git = @import("git.zig");
const fetch_source = @import("fetch.zig");
const prebuilt = @import("prebuilt.zig");
const copies = @import("copies.zig");
const aegis = @import("aegis");
const dirs = @import("dirs.zig");
const scratchManifest = @import("root.zig").scratchManifest;
const policy = @import("policy.zig");
const refs = @import("remote.zig");

/// Where bay has the packages it reads and a build may not take, under the package: in `zig-pkg`
/// they would be files of a package that commits what it vendors.
pub const unpacked_directory = ".zig-cache/bay/packages";

/// Which of a package's folders bay still fills from the machine's copies, in one run: a folder's
/// filling ends where the disk makes it no clones, and both end at any other failure, which is so
/// said once.
pub const Filling = struct {
    /// Zig's: `zig-pkg`.
    tree: State = .on,
    /// bay's own: `unpacked_directory`.
    reading: State = .on,

    pub const State = enum { on, ended };
};

pub const Store = struct {
    io: Io,
    a: std.mem.Allocator,
    zig: []const u8,
    /// Where bay keeps a prebuilt's archive: its data directory, read from it.
    environ: *const std.process.Environ.Map,
    /// Directories holding unpacked packages by hash, searched in order.
    directories: []const []const u8,
    /// Zig's global cache, whose `p` holds packages as archives.
    global: []const u8,
    /// bay's own folder of packages: the last of `directories`.
    unpacked: []const u8,
    /// The project's own cloak, for a NuGet pin's check; null for bay's.
    cloak: ?nuget_signature.Cloak = null,
    /// Package directories by hash, once found.
    found: std.array_hash_map.String([]const u8) = .empty,
    /// One for every store of the package (`under`).
    filling: *Filling,
    /// How the network is reached (network.zig).
    network: network.Settings,
    /// What the package bay runs in lets in, whichever root is resolved for it.
    policy: policy.Policy = .{},
    /// Each repository's tags as that policy sees them, by URL, once read (`published.offered`).
    offered: std.array_hash_map.String(refs.Offered) = .empty,

    /// The store for a package: its `zig-pkg`, which both its builds use, and bay's unpacked copies.
    /// `cloak` is the project's own (`nuget_signature.chosen` of the manifest the caller read),
    /// null for bay's.
    pub fn init(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, zig: []const u8, package: []const u8, cloak: ?nuget_signature.Cloak) !*Store {
        const store = try a.create(Store);
        const unpacked = try std.Io.Dir.path.join(a, &.{ package, unpacked_directory });
        const filling = try a.create(Filling);
        filling.* = .{};
        store.* = .{ .io = io, .a = a, .filling = filling, .environ = environ, .network = try .read(io, environ), .zig = zig, .global = try toolchain.globalCache(io, a, zig), .unpacked = unpacked, .directories = try a.dupe([]const u8, &.{
            try std.Io.Dir.path.join(a, &.{ package, "zig-pkg" }),
            unpacked,
        }), .cloak = cloak, .policy = try .read(io, a, package) };
        return store;
    }

    /// The store as another root resolved for the package reads it: the same places, a NuGet pin
    /// checked by `cloak`, that root's own (null for bay's).
    pub fn under(store: *const Store, cloak: ?nuget_signature.Cloak) !*Store {
        const other = try store.a.create(Store);
        other.* = store.*;
        other.cloak = cloak;
        other.found = .empty;
        return other;
    }

    /// The revision at a place, for selection: fetched and read.
    pub fn load(store: *Store, place: select.Place) !select.Revision {
        if (place == .remote) try store.policy.from(store.io, store.a, place.remote.url);
        const directory = switch (place) {
            // A package with no manifest pins nothing and is known by its place, so it
            // has nothing to select and is not fetched: Zig fetches it when a build asks.
            .remote => |remote| if (unnamed(remote.hash)) return placed(place) else try store.directoryOf(remote),
            .directory => |directory| directory,
        };
        return revisionAt(store.io, store.a, directory, place);
    }

    /// The ids of `commits`, all of the package `identity`, that no other of them contains:
    /// one when they lie on one line, its newest. Read from the package's history, which bay
    /// keeps in its data directory (`history/<name>-<fingerprint>.git`), each commit fetched
    /// from its own pin's repository the first time it is asked about, its commits alone.
    pub fn heads(store: *Store, identity: select.Identity, commits: []const select.Commit) ![]const []const u8 {
        const directory = try std.Io.Dir.path.join(store.a, &.{ try dirs.data(store.io, store.a, store.environ), "history", try store.a.print("{s}-{x}.git", .{ identity.name, identity.fingerprint }) });
        const history = try git.History.open(store.io, store.a, store.environ, directory);
        const ids = try store.a.alloc([]const u8, commits.len);
        for (commits, ids) |commit, *id| {
            history.hold(commit.repository, commit.id) catch |err| switch (err) {
                else => |e| return e,
                error.FetchFailed => try say.fail(store.io, "could not fetch {s}'s commit {s} from {s}, which bay reads to order the commits {s} is pinned at", .{ identity.name, commit.id, commit.repository, identity.name }),
            };
            id.* = commit.id;
        }
        return history.heads(ids);
    }

    /// The directory of a pinned package: unpacked already, unpacked from Zig's
    /// archive, or fetched first (`fetch`).
    pub fn directoryOf(store: *Store, remote: select.Place.Remote) ![]const u8 {
        try store.policy.from(store.io, store.a, remote.url);
        if (store.found.get(remote.hash)) |directory| return directory;
        // One bay writes a package's store at a time: another in the package (preflight runs a
        // package's option builds side by side, each a bay) waits, then finds what it wrote.
        // Two once fetched into one scratch build and unpacked into one staging directory, and
        // the one that began second deleted them under the other.
        const held = try store.lock();
        defer held.close(store.io);
        // Zig fetches no prebuilt: bay brings it into Zig's cache, checked, and reads it there.
        if (remote.prebuilt) |pin| if (!try store.withZig(remote.hash)) try prebuilt.bring(.{ .io = store.io, .a = store.a, .environ = store.environ, .zig = store.zig, .cloak = store.cloak }, remote.url, remote.hash, pin);
        // Zig never fetches what only git reaches: such a package must be where Zig
        // looks, the project's zig-pkg or Zig's cache, not only in bay's copy.
        if (git.handles(remote.url) and !try store.withZig(remote.hash)) try store.fetch(remote);
        const directory = try store.search(remote.hash) orelse
            try store.unpack(remote.hash) orelse fetched: {
            try store.fetch(remote);
            break :fetched try store.search(remote.hash) orelse try store.unpack(remote.hash) orelse try say.fail(store.io, "{s} fetched, yet Zig has no {s}", .{ remote.url, remote.hash });
        };
        try store.found.put(store.a, remote.hash, directory);
        return directory;
    }

    /// Has each of `remotes` where Zig finds it (`withZig`), fetched where it is not: those bay
    /// fetches itself (`own`) several at once, then the rest one by one.
    pub fn bringToZig(store: *Store, remotes: []const select.Place.Remote) !void {
        for (remotes) |remote| try store.policy.from(store.io, store.a, remote.url);
        if ((try store.lacking(remotes)).len == 0) return;
        const held = try store.lock();
        defer held.close(store.io);
        // Another bay may have brought some meanwhile.
        const missing = try store.lacking(remotes);
        try store.absent(missing);
        var together: std.ArrayList(select.Place.Remote) = .empty;
        for (missing) |remote| if (own(remote)) try together.append(store.a, remote) else try store.fetch(remote);
        if (together.items.len == 0) return;
        const outcomes = try store.a.alloc(anyerror!bool, together.items.len);
        // One another's failure left unasked is not said again.
        @memset(outcomes, true);
        var fan: Fan = .{ .store = store, .remotes = together.items, .outcomes = outcomes };
        var group: Io.Group = .init;
        for (1..@min(together.items.len, at_once)) |worker| {
            const begun = if (group.concurrent(store.io, Fan.work, .{ &fan, worker })) true else |err| switch (err) {
                // What no task of its own takes is this one's to do, below.
                error.ConcurrencyUnavailable => false,
            };
            if (!begun) break;
        }
        fan.work(0);
        try group.await(store.io);
        for (outcomes) |outcome| _ = try outcome;
        for (outcomes, together.items) |outcome, remote| if (!try outcome) try store.fetchWithZig(remote);
    }

    /// Refuses `missing`, packages to be fetched, where they are on a network and this run
    /// reaches none: every one is named, so one run with a network brings them all.
    fn absent(store: *Store, missing: []const select.Place.Remote) !void {
        if (!store.network.offline) return;
        var count: usize = 0;
        for (missing) |remote| {
            if (network.onDisk(remote.url)) continue;
            count += 1;
            try say.note(store.io, "{s} is not here: {s}", .{ remote.hash, try network.shown(store.a, remote.url) });
        }
        if (count != 0) try say.fail(store.io, "{s} not on this machine, and this run reaches no network (--offline, or {s}): bay fetch brings what the builds take", .{ if (count == 1) "a package is" else "packages are", network.offline_variable });
    }

    /// The packages at `places` brought before selection reads each, where more than one is
    /// missing: a graph's fetches wait on the network side by side, not each on the last.
    pub fn ahead(store: *Store, places: []const select.Place) !void {
        var wanted: std.ArrayList(select.Place.Remote) = .empty;
        for (places) |place| switch (place) {
            .directory => {},
            .remote => |remote| if (own(remote) and !unnamed(remote.hash) and try store.search(remote.hash) == null) try wanted.append(store.a, remote),
        };
        if (wanted.items.len > 1) try store.bringToZig(wanted.items);
    }

    /// Those of `remotes` Zig has not, each once.
    fn lacking(store: *Store, remotes: []const select.Place.Remote) ![]const select.Place.Remote {
        var missing: std.array_hash_map.String(select.Place.Remote) = .empty;
        for (remotes) |remote| if (!missing.contains(remote.hash) and !try store.withZig(remote.hash)) try missing.put(store.a, remote.hash, remote);
        return missing.values();
    }

    /// Whether bay fetches `remote` itself, and Zig only where it cannot (`bring`).
    pub fn own(remote: select.Place.Remote) bool {
        if (remote.prebuilt != null) return false;
        const url = if (std.mem.startsWith(u8, remote.url, "git+")) remote.url["git+".len..] else remote.url;
        return std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://");
    }

    /// How many packages are fetched at once: enough to hide the wait of each, and few to one server.
    const at_once = 8;

    /// The packages `bringToZig` fetches at once, each taken by the next task free.
    const Fan = struct {
        store: *Store,
        remotes: []const select.Place.Remote,
        /// Whether each was brought, or is Zig's to fetch: written by the task that took it, read
        /// once all have ended.
        outcomes: []anyerror!bool,
        next: aegis.Atomic(Turn) = .init(.fromRaw(0)),

        const Turn = aegis.units.Count(enum { package }, u32);

        fn work(fan: *Fan, worker: usize) void {
            while (true) {
                const all: Turn = .fromRaw(@intCast(fan.remotes.len));
                const turn = fan.next.fetchAddWrapping(.fromRaw(1), .monotonic);
                if (turn.compare(all) != .lt) return;
                const outcome = fan.store.bring(fan.remotes[turn.raw()], worker);
                fan.outcomes[turn.raw()] = outcome;
                // One that failed ends the command: no other is begun.
                if (std.meta.isError(outcome)) fan.next.store(all, .monotonic);
            }
        }
    };

    fn fetch(store: *Store, remote: select.Place.Remote) !void {
        try store.absent(&.{remote});
        if (own(remote)) return if (!try store.bring(remote, 0)) store.fetchWithZig(remote);
        try say.note(store.io, "{f}", .{Fetching{ .remote = remote }});
        if (!git.handles(remote.url)) return store.fetchWithZig(remote);
        const fetched = try git.fetch(store.io, store.a, store.environ, store.zig, try std.Io.Dir.path.join(store.a, &.{ store.unpacked, "git" }), remote.url);
        if (!std.mem.eql(u8, fetched.hash, remote.hash)) try say.fail(store.io, "{s} is {s} now, but it is pinned as {s}: the pin names other content", .{ remote.url, fetched.hash, remote.hash });
    }

    /// Brings `remote` (`own`) into Zig's cache through a directory of `worker`'s own: a pin at a
    /// commit by git, an archive by bay itself, as each gives up a connection gone silent, which
    /// Zig's fetch waits on for good. False where neither brings it as it is pinned: it is Zig's
    /// to fetch, and to refuse.
    fn bring(store: *Store, remote: select.Place.Remote, worker: usize) !bool {
        // Named as it starts: a fetch is the one wait of a build's resolution that the network
        // sets, and one that takes minutes would leave no line saying what it is.
        try say.note(store.io, "{f}", .{Fetching{ .remote = remote }});
        const beside = std.Io.Dir.path.dirname(store.unpacked).?; // safe: joined under the package
        const scratch = try std.Io.Dir.path.join(store.a, &.{ beside, "fetched", try store.a.print("{d}", .{worker}) });
        const files = if (!std.mem.startsWith(u8, remote.url, "git+"))
            try fetch_source.archived(store.io, store.a, store.environ, store.global, scratch, remote.url, remote.hash) orelse return false
        else switch (try git.bring(store.io, store.a, store.environ, store.global, scratch, remote.url, remote.hash)) {
            .placed => |kept| kept.tree,
            .not_here => return false,
            .declined => |why| {
                try say.note(store.io, "{s}: {s}{s}", .{ remote.url, why, try store.network.next(store.a, remote.url) });
                return false;
            },
        };
        // There to be read already, where no copy of the machine's is: not unpacked again from the
        // archive just written. What has no manifest bay does not read.
        if (!(copies.supported and store.filling.reading == .on) and !unnamed(remote.hash) and try store.search(remote.hash) == null) {
            try Io.Dir.cwd().createDirPath(store.io, store.unpacked);
            try dirs.settle(store.io, files, try std.Io.Dir.path.join(store.a, &.{ store.unpacked, remote.hash }));
        }
        try Io.Dir.cwd().deleteTree(store.io, scratch);
        return true;
    }

    fn fetchWithZig(store: *Store, remote: select.Place.Remote) !void {
        // Zig 0.17's `zig fetch <url>` prints an archive's hash with its one top
        // directory taken away, but keeps that directory in the copy it stores in its
        // cache, so every later build unpacks other content and refuses the pin. A
        // build's own fetch stores the package as it hashes it: the package is fetched
        // as the one dependency of a scratch build, checked against the pin by Zig,
        // and unpacked by Zig where bay reads it. Its lazy dependencies are not: bay
        // reads each manifest resolution needs on its own, and one Zig fetches for a
        // build on another host (a riscv64 machine's root file system, whose links
        // Windows makes only with SeCreateSymbolicLinkPrivilege) is no business of this one.
        try store.network.leave(store.io, store.a, remote.url);
        const scratch = try std.Io.Dir.path.join(store.a, &.{ std.Io.Dir.path.dirname(store.unpacked).?, "fetch" });
        try Io.Dir.cwd().deleteTree(store.io, scratch);
        try Io.Dir.cwd().createDirPath(store.io, scratch);
        var dir = try Io.Dir.cwd().openDir(store.io, scratch, .{});
        defer dir.close(store.io);
        try dir.writeFile(store.io, .{ .sub_path = "build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" });
        const dependency = try store.a.print(".pinned = .{{ .url = \"{f}\", .hash = \"{f}\" }},", .{ std.zig.fmtString(remote.url), std.zig.fmtString(remote.hash) });
        try dir.writeFile(store.io, .{ .sub_path = "build.zig.zon", .data = try scratchManifest(store.a, "bay_fetch", dependency) });
        // Where Zig unpacks, beside the scratch build: relative to it, since Zig 0.17 makes
        // the path dependencies of a package unpacked under an absolute --pkg-dir absolute,
        // then refuses them ("expected path relative to build root").
        const destination = try std.Io.Dir.path.join(store.a, &.{ "..", std.Io.Dir.path.basename(store.unpacked) });
        // Stopped at its deadline and tried again: Zig's fetch has no read timeout, and a
        // connection gone silent would hold the build for good.
        const tries = store.network.tries();
        const result = intake.runTries(store.a, store.io, .{ .argv = &.{ store.zig, "build", "--fetch", "--pkg-dir", destination }, .cwd = .{ .path = scratch }, .environ_map = try store.network.forFetch(store.a, store.environ), .stderr_limit = .limited(1 << 20) }, &tries) catch |err| switch (err) {
            error.Timeout => try say.fail(store.io, "{s} build --fetch of {s} did not finish within {f}, the last of {d} tries", .{ store.zig, remote.url, store.network.timeout, tries.len }),
            else => try say.fail(store.io, "could not run {s} build --fetch: {t}", .{ store.zig, err }),
        };
        if (result.term != .exited or result.term.exited != 0) {
            try say.relay(store.io, result.stderr.readForParse());
            try say.fail(store.io, "could not fetch {s} as it is pinned, {s}", .{ remote.url, remote.hash });
        }
        try Io.Dir.cwd().deleteTree(store.io, scratch);
    }

    /// Whether Zig finds the package `hash` without fetching it: unpacked in the
    /// project's zig-pkg, or kept in Zig's cache as its archive (`p/<hash>.tar.gz`, the one
    /// form Zig 0.17 keeps a package in there).
    pub fn withZig(store: *Store, hash: []const u8) !bool {
        return try store.inTree(hash) or try store.archived(hash);
    }

    fn inTree(store: *Store, hash: []const u8) !bool {
        return copies.present(store.io, try std.Io.Dir.path.join(store.a, &.{ store.directories[0], hash }));
    }

    fn archived(store: *Store, hash: []const u8) !bool {
        return copies.present(store.io, try std.Io.Dir.path.join(store.a, &.{ store.global, "p", try store.a.print("{s}.tar.gz", .{hash}) }));
    }

    /// Fills the project's zig-pkg with those of `remotes` it lacks and Zig keeps archived, from the
    /// machine's one copy of each (copies.zig), before a Zig that would unpack them there runs: it
    /// reads zig-pkg first. What is there already stays as it is. It changes what the disk holds
    /// twice, never what a build takes: where the disk makes no clones, and where this fails, which
    /// is said, the rest of this run's packages are Zig's to unpack.
    pub fn fill(store: *Store, remotes: []const select.Place.Remote) !void {
        if (!copies.supported or store.filling.tree == .ended) return;
        const refused = store.filled(remotes) catch |err| return store.ended(&store.filling.tree, store.directories[0], err);
        // Zig judges it, and is silent of why; what only bay does not unpack, Zig takes.
        for (refused) |refusal| if (refusal.fault == .content) try say.note(store.io, "{s}", .{refusal.why});
    }

    fn filled(store: *Store, remotes: []const select.Place.Remote) ![]const copies.Refusal {
        // Also where nothing is lacking, or a finished project would keep it for good.
        try copies.removeLeftovers(store.io, store.a, store.directories[0]);
        var hashes: std.ArrayList([]const u8) = .empty;
        for (remotes) |remote| if (!try store.inTree(remote.hash) and try store.archived(remote.hash)) try hashes.append(store.a, remote.hash);
        if (hashes.items.len == 0) return &.{};
        const held = try store.lock();
        defer held.close(store.io);
        return store.fromMachine(store.directories[0], hashes.items);
    }

    /// Gives `folder` the packages `hashes` from the machine's copies. The caller holds the store's lock.
    fn fromMachine(store: *Store, folder: []const u8, hashes: []const []const u8) ![]const copies.Refusal {
        // No home, and so nowhere to keep them.
        const data = try dirs.known(store.a, store.environ) orelse return &.{};
        const machine: copies.Copies = .{ .io = store.io, .a = store.a, .global = store.global, .directory = try std.Io.Dir.path.join(store.a, &.{ data, copies.directory_name }) };
        return machine.fill(folder, hashes);
    }

    /// Ends the filling of `folder`, whose `state` is among `filling`, for `err`.
    fn ended(store: *Store, state: *Filling.State, folder: []const u8, err: anyerror) !void {
        switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            error.CloneUnsupported => state.* = .ended,
            else => {
                store.filling.* = .{ .tree = .ended, .reading = .ended };
                try say.note(store.io, "bay could not fill {s} from the machine's copies of packages ({t}): each is unpacked there instead", .{ folder, err });
            },
        }
    }

    /// The package's store lock, held: `packages.lock` beside the unpacked packages. The system
    /// lets it go when the process ends, however it ends.
    fn lock(store: *Store) !Io.File {
        const held = std.Io.Dir.path.dirname(store.unpacked).?; // safe: joined under the package
        try Io.Dir.cwd().createDirPath(store.io, held);
        return Io.Dir.cwd().createFile(store.io, try std.Io.Dir.path.join(store.a, &.{ held, "packages.lock" }), .{ .lock = .exclusive, .truncate = false });
    }

    fn search(store: *Store, hash: []const u8) !?[]const u8 {
        for (store.directories) |root| {
            const candidate = try std.Io.Dir.path.join(store.a, &.{ root, hash });
            if (Io.Dir.cwd().access(store.io, candidate, .{})) |_| return candidate else |err| switch (err) {
                error.FileNotFound => {},
                else => |e| return e,
            }
        }
        return null;
    }

    /// Has the package `hash`, which Zig keeps archived, in bay's own folder: from the machine's copy
    /// (`fill`), or unpacked there as Zig unpacks it. Null when Zig has no archive of it. The caller
    /// holds the store's lock.
    fn unpack(store: *Store, hash: []const u8) !?[]const u8 {
        if (!try store.archived(hash)) return null;
        const destination = try std.Io.Dir.path.join(store.a, &.{ store.unpacked, hash });
        try copies.removeLeftovers(store.io, store.a, store.unpacked);
        if (copies.supported and store.filling.reading == .on) {
            if (store.fromMachine(store.unpacked, &.{hash})) |refused| {
                for (refused) |refusal| try say.fail(store.io, "{s}", .{refusal.why});
                if (try copies.present(store.io, destination)) return destination;
            } else |err| try store.ended(&store.filling.reading, store.unpacked, err);
        }
        const partial = try copies.stagingIn(store.io, store.a, store.unpacked);
        const unpacked = copies.unpack(store.io, store.a, store.global, hash, partial, destination) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => try say.fail(store.io, "could not unpack {s} into {s}: {t}", .{ hash, store.unpacked, err }),
        };
        return switch (unpacked) {
            .none => null,
            .placed => destination,
            .refused => |refusal| try say.fail(store.io, "{s}", .{refusal.why}),
        };
    }
};

/// The revision whose files are in `directory`: its manifest read, its pins
/// with path dependencies made absolute. A package without a manifest pins
/// nothing and is known by its place.
pub fn revisionAt(io: Io, a: std.mem.Allocator, directory: []const u8, place: select.Place) !select.Revision {
    return read(io, a, directory, place, false);
}

/// A package under development in `directory`: its revision with its dev
/// dependencies among its pins, marked so, as Go counts a main module's tests.
pub fn developedAt(io: Io, a: std.mem.Allocator, directory: []const u8) !select.Revision {
    return read(io, a, directory, .{ .directory = directory }, true);
}

fn read(io: Io, a: std.mem.Allocator, directory: []const u8, place: select.Place, developed: bool) !select.Revision {
    const parsed = try manifestAt(io, a, directory) orelse return placed(place);
    return revisionOf(io, a, directory, place, parsed, developed);
}

/// The manifest of the package in `directory`; null for a directory with none.
pub fn manifestAt(io: Io, a: std.mem.Allocator, directory: []const u8) !?manifest.Manifest {
    const path = try std.Io.Dir.path.join(a, &.{ directory, "build.zig.zon" });
    const text = if (intake.readFile(io, Io.Dir.cwd(), path, a, .fromRaw(1 << 20))) |taken| taken.readForParse() else |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    return manifest.parse(a, try a.dupeSentinel(u8, text, 0)) catch |err| switch (err) {
        error.InvalidManifest => try say.fail(io, "{s} is not a manifest bay can read", .{path}),
        error.AbsolutePath, error.NamedTwice => |refused| try say.fail(io, "{s}: {s}", .{ path, manifest.why(refused) }),
        error.OutOfMemory => |e| return e,
    };
}

/// The revision `parsed`, the manifest of the package in `directory` as it
/// stands in memory, makes: what a command about to write it resolves.
pub fn revisionOf(io: Io, a: std.mem.Allocator, directory: []const u8, place: select.Place, parsed: manifest.Manifest, developed: bool) !select.Revision {
    const version = std.SemanticVersion.parse(parsed.version) catch
        try say.fail(io, "{s}/build.zig.zon: .version \"{s}\" is not a semantic version", .{ directory, parsed.version });
    const shipped = try pins(a, directory, parsed.normal);
    const developing = try pins(a, directory, if (developed) parsed.dev else &.{});
    for (developing) |*pin| pin.dev = true;
    var revision: select.Revision = .{
        .identity = .{ .name = parsed.name, .fingerprint = parsed.fingerprint },
        .version = version,
        .place = place,
        .pins = try std.mem.concat(a, select.Pin, &.{ shipped, developing }),
        .retracted = parsed.retracted,
    };
    // A git pin at a commit is a release only when its ref is the tag of the version its
    // manifest says; else its version is what the manifest last took, and its commit orders it.
    if (place == .remote) if (git.commitOf(place.remote.url)) |commit| {
        revision.commit = .{ .repository = commit.repository, .id = commit.id };
        revision.release = if (git.releasePin(place.remote.url)) |tagged| tagged.version.order(version) == .eq else false;
    };
    return revision;
}

/// The revision of a package with no manifest: it pins nothing and is known by its place.
fn placed(place: select.Place) select.Revision {
    return .{ .identity = .{ .name = place.key(), .fingerprint = 0 }, .version = .{ .major = 0, .minor = 0, .patch = 0 }, .place = place, .pins = &.{} };
}

/// Whether `hash` is one Zig gives a package with no manifest: `N-V-`, for no
/// name and no version (Zig 0.17, `Fetch.computedPackageHash`). A name is a Zig
/// identifier and a version a semantic one, so no package with a manifest has it.
pub fn unnamed(hash: []const u8) bool {
    return std.mem.startsWith(u8, hash, "N-V-");
}

test unnamed {
    try std.testing.expect(unnamed("N-V-__8AAIMAbQDh5mA2AUF0Pyrm-UxpzkldsIiukdrGCem4"));
    try std.testing.expect(!unnamed("aegis-0.1.17-rsxouvg5CABaJmNEkRXQIkVJ6JqVOG7NN60ctSBvSzO_"));
    try std.testing.expect(!unnamed("N-0.1.0-rsxouvg5CABaJmNEkRXQIkVJ6JqVOG7NN60ctSBvSzO_"));
    try std.testing.expect(!unnamed("1220aabbccdd"));
}

/// A manifest's dependencies as places, a path one made absolute against `directory`.
pub fn pins(a: std.mem.Allocator, directory: []const u8, dependencies: []const manifest.Dependency) ![]select.Pin {
    const list = try a.alloc(select.Pin, dependencies.len);
    for (list, dependencies) |*pin, dependency| pin.* = .{
        .key = dependency.name,
        .lazy = dependency.lazy,
        .place = switch (dependency.source) {
            .remote => |remote| .{ .remote = .{ .url = remote.url, .hash = remote.hash, .prebuilt = if (dependency.prebuilt) |fields| try placedPrebuilt(a, directory, fields) else null } },
            .path => |relative| .{ .directory = try std.Io.Dir.path.resolveAlloc(a, &.{ directory, relative }) },
        },
    };
    return list;
}

/// A prebuilt's `fields` as the manifest in `directory` holds them, its OpenPGP key file's path made
/// whole: a dependency's pin is checked with the key its package ships.
pub fn placedPrebuilt(a: std.mem.Allocator, directory: []const u8, fields: manifest.Prebuilt) !manifest.Prebuilt {
    var placed_pin = fields;
    switch (fields.publisher) {
        .openpgp => |key_file| placed_pin.publisher = .{ .openpgp = try std.Io.Dir.path.resolveAlloc(a, &.{ directory, key_file }) },
        .minisign, .nuget, .none => {},
    }
    return placed_pin;
}

/// The line a fetch for the store starts with: the pin's URL and the hash it names.
const Fetching = struct {
    remote: select.Place.Remote,
    pub fn format(f: Fetching, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("fetching {s}, pinned as {s}", .{ f.remote.url, f.remote.hash });
    }
};

test "Zig finds a package unpacked in the project's zig-pkg or kept as its archive in its cache, never in a directory there it does not read" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var environ = try std.testing.environ.createMap(a);
    defer environ.deinit();
    const hash = "pkg-0.1.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    var filling: Filling = .{};
    var store: Store = .{
        .io = io,
        .a = a,
        .filling = &filling,
        .zig = "zig",
        .environ = &environ,
        .directories = &.{ try std.Io.Dir.path.join(a, &.{ root, "zig-pkg" }), try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }) },
        .global = try std.Io.Dir.path.join(a, &.{ root, "global" }),
        .unpacked = try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }),
        .network = .{},
    };
    // A directory under the cache's `p` is no package of Zig 0.17's: it keeps them as archives.
    try tmp.dir.createDirPath(io, "global/p/" ++ hash);
    try std.testing.expect(!try store.withZig(hash));
    try tmp.dir.writeFile(io, .{ .sub_path = "global/p/" ++ hash ++ ".tar.gz", .data = "" });
    try std.testing.expect(try store.withZig(hash));
    try tmp.dir.deleteFile(io, "global/p/" ++ hash ++ ".tar.gz");
    try tmp.dir.createDirPath(io, "zig-pkg/" ++ hash);
    try std.testing.expect(try store.withZig(hash));
}

test "a project's zig-pkg is filled with what it lacks and Zig keeps, an edited package left as it is, and a failure stops nothing" {
    if (!copies.supported) return error.SkipZigTest;
    const zig_store = @import("zig_store.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("XDG_DATA_HOME", try std.Io.Dir.path.join(a, &.{ root, "data" }));
    const global = try std.Io.Dir.path.join(a, &.{ root, "global" });
    var remotes: [3]select.Place.Remote = undefined;
    for (remotes[0..2], [_][]const u8{ "one", "two" }) |*remote, text| {
        const from = try std.Io.Dir.path.join(a, &.{ root, "made", text });
        try tmp.dir.createDirPath(io, try a.print("made/{s}", .{text}));
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("made/{s}/said", .{text}), .data = text });
        const named = try zig_store.hashTree(io, a, from);
        try zig_store.place(io, a, global, from, named.hash);
        remote.* = .{ .url = "https://example.invalid/package.tar.gz", .hash = named.hash };
    }
    // One Zig does not have: filling brings nothing from anywhere.
    remotes[2] = .{ .url = "https://example.invalid/package.tar.gz", .hash = "N-V-nowhere" };
    const edited = try a.print("zig-pkg/{s}", .{remotes[1].hash});
    try tmp.dir.createDirPath(io, edited);
    try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/said", .{edited}), .data = "edited" });
    var filling: Filling = .{};
    var store: Store = .{
        .io = io,
        .a = a,
        .filling = &filling,
        .zig = "zig",
        .environ = &environ,
        .directories = &.{ try std.Io.Dir.path.join(a, &.{ root, "zig-pkg" }), try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }) },
        .global = global,
        .unpacked = try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }),
        .network = .{},
    };
    // bay's data is where a file is: said, and what is missing is left for Zig.
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "" });
    const tool = try store.under(null);
    try store.fill(&remotes);
    // Every store of the package has stopped, and so says no more of it.
    try std.testing.expectEqual(Filling{ .tree = .ended, .reading = .ended }, tool.filling.*);
    try std.testing.expect(!try store.inTree(remotes[0].hash));
    try tmp.dir.deleteFile(io, "data");
    filling = .{};
    try store.fill(&remotes);
    // A disk with no clones: Zig unpacks there.
    if (filling.tree == .ended) return error.SkipZigTest;
    try std.testing.expect(try zig_store.holds(io, a, try std.Io.Dir.path.join(a, &.{ store.directories[0], remotes[0].hash }), remotes[0].hash));
    try std.testing.expectEqualStrings("edited", try tmp.dir.readFileAlloc(io, try a.print("{s}/said", .{edited}), a, .limited(64)));
    try std.testing.expect(!try store.inTree(remotes[2].hash));
    // Nothing was made of the package the project had already.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, try a.print("data/bay/packages/{s}", .{remotes[1].hash}), .{}));
}

test "what bay reads of a package is cloned from the machine's copy, and unpacked beside it where that fails" {
    if (!copies.supported) return error.SkipZigTest;
    const zig_store = @import("zig_store.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("XDG_DATA_HOME", try std.Io.Dir.path.join(a, &.{ root, "data" }));
    const global = try std.Io.Dir.path.join(a, &.{ root, "global" });
    var hashes: [2][]const u8 = undefined;
    for (&hashes, [_][]const u8{ "one", "two" }) |*hash, text| {
        try tmp.dir.createDirPath(io, try a.print("made/{s}", .{text}));
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("made/{s}/said", .{text}), .data = text });
        const from = try std.Io.Dir.path.join(a, &.{ root, "made", text });
        hash.* = (try zig_store.hashTree(io, a, from)).hash;
        try zig_store.place(io, a, global, from, hash.*);
    }
    var filling: Filling = .{};
    var store: Store = .{
        .io = io,
        .a = a,
        .filling = &filling,
        .zig = "zig",
        .environ = &environ,
        .directories = &.{ try std.Io.Dir.path.join(a, &.{ root, "zig-pkg" }), try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }) },
        .global = global,
        .unpacked = try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }),
        .network = .{},
    };
    const read_from = try store.directoryOf(.{ .url = "https://example.invalid/package.tar.gz", .hash = hashes[0] });
    try std.testing.expect(try zig_store.holds(io, a, read_from, hashes[0]));
    // A disk with no clones has no copies.
    if (filling.reading == .ended) return error.SkipZigTest;
    try std.testing.expect(try zig_store.holds(io, a, try std.Io.Dir.path.join(a, &.{ root, "data/bay/packages", hashes[0] }), hashes[0]));
    // Nothing of it went where Zig looks.
    try std.testing.expect(!try store.inTree(hashes[0]));
    // bay's data cannot be written: the package is read all the same.
    try tmp.dir.deleteTree(io, "data");
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "" });
    const unpacked = try store.directoryOf(.{ .url = "https://example.invalid/package.tar.gz", .hash = hashes[1] });
    try std.testing.expect(try zig_store.holds(io, a, unpacked, hashes[1]));
    try std.testing.expectEqual(Filling{ .tree = .ended, .reading = .ended }, filling);
    // And it is whole there or not at all, by either way: nothing else is left.
    var held = try tmp.dir.openDir(io, unpacked_directory, .{ .iterate = true });
    defer held.close(io);
    var entries = held.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |_| count += 1;
    try std.testing.expectEqual(2, count);
}

test "what a killed bay left in a project goes once it is a day old, also where no package is lacking" {
    if (!copies.supported) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var environ: std.process.Environ.Map = .init(a);
    const tree = try std.Io.Dir.path.join(a, &.{ root, "zig-pkg" });
    const old = try copies.stagingIn(io, a, tree);
    const young = try copies.stagingIn(io, a, tree);
    for ([_][]const u8{ old, young }) |left| {
        var dir = try Io.Dir.cwd().createDirPathOpen(io, left, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "said", .data = "one" });
    }
    const two_days_ago = Io.Clock.real.now(io).subDuration(.fromSeconds(2 * std.time.s_per_day));
    try Io.Dir.cwd().setTimestamps(io, old, .{ .modify_timestamp = .{ .new = two_days_ago } });
    // A package is as old as its files say: age is asked of nothing else.
    try tmp.dir.createDirPath(io, "zig-pkg/N-V-there");
    try tmp.dir.setTimestamps(io, "zig-pkg/N-V-there", .{ .modify_timestamp = .{ .new = two_days_ago } });
    var filling: Filling = .{};
    var store: Store = .{
        .io = io,
        .a = a,
        .filling = &filling,
        .zig = "zig",
        .environ = &environ,
        .directories = &.{ tree, try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }) },
        .global = try std.Io.Dir.path.join(a, &.{ root, "global" }),
        .unpacked = try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }),
        .network = .{},
    };
    try store.fill(&.{.{ .url = "https://example.invalid/package.tar.gz", .hash = "N-V-there" }});
    try std.testing.expect(!try copies.present(io, old));
    try std.testing.expect(try copies.present(io, young));
    try std.testing.expect(try store.inTree("N-V-there"));
    var left = try Io.Dir.cwd().openDir(io, tree, .{ .iterate = true });
    defer left.close(io);
    var entries = left.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |_| count += 1;
    try std.testing.expectEqual(2, count);
}

test "an old copy that cannot be removed stops neither the removal of the others nor the filling" {
    if (!copies.supported) return error.SkipZigTest;
    const zig_store = @import("zig_store.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("XDG_DATA_HOME", try std.Io.Dir.path.join(a, &.{ root, "data" }));
    const global = try std.Io.Dir.path.join(a, &.{ root, "global" });
    var remotes: [3]select.Place.Remote = undefined;
    for (&remotes, [_][]const u8{ "stuck", "old", "added" }) |*remote, text| {
        const from = try std.Io.Dir.path.join(a, &.{ root, "made", text });
        try tmp.dir.createDirPath(io, try a.print("made/{s}/folder", .{text}));
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("made/{s}/folder/said", .{text}), .data = text });
        const named = try zig_store.hashTree(io, a, from);
        try zig_store.place(io, a, global, from, named.hash);
        remote.* = .{ .url = "https://example.invalid/package.tar.gz", .hash = named.hash };
    }
    var filling: Filling = .{};
    var store: Store = .{
        .io = io,
        .a = a,
        .filling = &filling,
        .zig = "zig",
        .environ = &environ,
        .directories = &.{ try std.Io.Dir.path.join(a, &.{ root, "zig-pkg" }), try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }) },
        .global = global,
        .unpacked = try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }),
        .network = .{},
    };
    try store.fill(remotes[0..2]);
    // A disk with no clones: there are no copies to remove.
    if (filling.tree == .ended) return error.SkipZigTest;
    const long_ago = Io.Clock.real.now(io).subDuration(copies.kept_unused).subDuration(.fromSeconds(60));
    for (remotes[0..2]) |remote| {
        const file = try tmp.dir.openFile(io, try a.print("data/bay/packages/{s}.lock", .{remote.hash}), .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = long_ago } });
    }
    // Nothing in a folder one may not write to can be removed, but by who may do anything.
    const stuck = try a.print("data/bay/packages/{s}", .{remotes[0].hash});
    const shut = try a.print("{s}/folder", .{stuck});
    try tmp.dir.setFilePermissions(io, shut, .fromMode(0o500), .{});
    const removed = tmp.dir.deleteFile(io, try a.print("{s}/said", .{shut}));
    const filled = if (removed) |_| {} else |_| store.fill(remotes[2..]);
    // Open again before anything is judged, so the test's directory can go.
    for ([_][]const u8{ shut, try a.print("{s}.partial/folder", .{stuck}) }) |folder| {
        tmp.dir.setFilePermissions(io, folder, .default_dir, .{}) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
    }
    if (removed) |_| return error.SkipZigTest else |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {},
        else => |e| return e,
    }
    try filled;
    try std.testing.expect(filling.tree == .on);
    try std.testing.expect(try zig_store.holds(io, a, try std.Io.Dir.path.join(a, &.{ store.directories[0], remotes[2].hash }), remotes[2].hash));
    try tmp.dir.access(io, try a.print("{s}.partial/folder/said", .{stuck}), .{});
    for ([_][]const u8{ "", ".partial" }) |ending| {
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, try a.print("data/bay/packages/{s}{s}", .{ remotes[1].hash, ending }), .{}));
    }
}

test "a package Zig fetches for the store is named as its fetch starts, and stopped, named, at its last try's deadline" {
    // A program that sleeps on the system's own shell.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var environ = try std.testing.environ.createMap(a);
    defer environ.deinit();
    // A Zig whose fetch never ends: a connection gone silent, as Zig's fetch waits on one.
    try tmp.dir.writeFile(io, .{ .sub_path = "zig", .data = "#!/bin/sh\nexec sleep 60\n" });
    try tmp.dir.setFilePermissions(io, "zig", .fromMode(0o755), .{});
    var filling: Filling = .{};
    var store: Store = .{
        .io = io,
        .a = a,
        .filling = &filling,
        .zig = try std.Io.Dir.path.join(a, &.{ root, "zig" }),
        .environ = &environ,
        .directories = &.{ try std.Io.Dir.path.join(a, &.{ root, "zig-pkg" }), try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }) },
        .global = try std.Io.Dir.path.join(a, &.{ root, "global" }),
        .unpacked = try std.Io.Dir.path.join(a, &.{ root, unpacked_directory }),
        .network = .{ .timeout = .literal("200ms") },
    };
    // An archive on a disk is Zig's to fetch, and bay asks no network for it first.
    const remote: select.Place.Remote = .{ .url = "file:///nowhere/pkg.tar.gz", .hash = "pkg-0.1.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" };
    const started = Io.Clock.awake.now(io);
    try std.testing.expectError(error.Reported, store.fetch(remote));
    const waited = started.durationTo(Io.Clock.awake.now(io)).nanoseconds;
    // Longer than any two tries, so all three were waited for, and far from the end of what was run.
    try std.testing.expect(waited > 500 * std.time.ns_per_ms);
    try std.testing.expect(waited < 30 * std.time.ns_per_s);
    // It was Zig's fetch that was stopped: the build it was given names the pin. How far its
    // shell had got by then is the machine's affair.
    const given = try tmp.dir.readFileAlloc(io, ".zig-cache/bay/fetch/build.zig.zon", a, .limited(4096));
    try std.testing.expect(std.mem.find(u8, given, remote.url) != null);
    // The line its start prints names the pin.
    try std.testing.expectEqualStrings("fetching file:///nowhere/pkg.tar.gz, pinned as pkg-0.1.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", try a.print("{f}", .{Fetching{ .remote = remote }}));
}
