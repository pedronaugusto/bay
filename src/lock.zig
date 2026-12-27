//! One train per workspace and one gate per directory on a machine: each holds a lock that a
//! second refuses by name, never runs beside. Two trains once gated one checkout at once, and
//! the second's build failed on a file the first was writing. One batch of runs bay dispatches
//! on GitHub at a time on a machine (a train's warm-up runs): the release queue, which a second
//! train waits for rather than refuses, as the runners are the account's and a batch paces its
//! runs to them. An install waits too, for each place in bay's data directory it shares with
//! the other installs, so a workspace's members install side by side. The locks are files in
//! bay's data directory, named for what they hold and its path, and the system lets them go
//! when the process ends, however it ends. What holds a lock says so in a file beside it, which
//! no lock covers: Windows locks the whole of a locked file, so the one refused could not read
//! it there.
const std = @import("std");
const aegis = @import("aegis");
const almanac = @import("almanac");
const intake = @import("intake.zig");
const Io = std.Io;
const dirs = @import("dirs.zig");
const say = @import("say.zig");

/// What a lock holds a directory for; `release_queue` holds bay's data directory, for the
/// batch of runs on GitHub every train on the machine dispatches in turn. `install` holds the
/// directory a package of one name is built in, `install_fetch` the one a package to install is
/// fetched into, and `install_records` the file that says what is installed.
pub const Kind = enum {
    train,
    gate,
    release_queue,
    install,
    install_fetch,
    install_records,

    /// What holds it, as one that waits for it says.
    fn holder(kind: Kind) []const u8 {
        return switch (kind) {
            .train, .gate, .release_queue => "another release holds the",
            .install, .install_fetch, .install_records => "another bay install holds the",
        };
    }

    /// What it holds, as a sentence names it.
    fn noun(kind: Kind) []const u8 {
        return switch (kind) {
            .train => "train",
            .gate => "gate",
            .release_queue => "release queue",
            .install => "build of a package of this name",
            .install_fetch => "fetch of a package to install",
            .install_records => "list of what is installed",
        };
    }
};

/// A held lock, let go by `release` or by the process ending.
pub const Held = struct {
    file: aegis.own.OwnedIo(Io.File, closeFile),

    pub fn release(held: *Held, io: Io) void {
        held.file.deinit(io);
    }
};

fn closeFile(file: *Io.File, io: Io) void {
    file.close(io);
}

/// The lock of `kind` on `path`, as an absolute path names it, or a refusal naming what holds it.
pub fn hold(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, kind: Kind, relative: []const u8) !Held {
    return switch (try take(io, a, environ, kind, relative)) {
        .held => |held| held,
        .busy => |busy| try say.fail(io, "a {s} holds {s} already{s}: one runs there at a time, so wait for it to end", .{ kind.noun(), busy.path, if (busy.holder.len == 0) "" else try a.print(" ({s})", .{busy.holder}) }),
    };
}

/// The lock of `kind` on `path`, once whatever holds it lets it go: asked again every `poll`,
/// what holds it said once while it waits.
pub fn wait(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, kind: Kind, relative: []const u8, poll: Io.Duration) !Held {
    var told = false;
    while (true) {
        switch (try take(io, a, environ, kind, relative)) {
            .held => |held| return held,
            .busy => |busy| if (!told) {
                told = true;
                try say.note(io, "waiting: {s} {s}{s}", .{ kind.holder(), kind.noun(), if (busy.holder.len == 0) "" else try a.print(" ({s})", .{busy.holder}) });
            },
        }
        try io.sleep(poll, .awake);
    }
}

/// A lock taken, or the path another holds and what it says of itself.
const Taken = union(enum) {
    held: Held,
    busy: struct { path: []const u8, holder: []const u8 },
};

fn take(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, kind: Kind, relative: []const u8) !Taken {
    const path = try std.Io.Dir.path.resolveAlloc(a, &.{ try Io.Dir.cwd().realPathFileAlloc(io, ".", a), relative });
    const locks = try std.Io.Dir.path.join(a, &.{ try dirs.data(io, a, environ), "locks" });
    try Io.Dir.cwd().createDirPath(io, locks);
    const file_path = try std.Io.Dir.path.join(a, &.{ locks, try name(a, kind, path) });
    const holder_path = try std.mem.concat(a, u8, &.{ file_path, ".holder" });
    const file = Io.Dir.cwd().createFile(io, file_path, .{ .lock = .exclusive, .lock_nonblocking = true, .truncate = false, .read = true }) catch |err| switch (err) {
        error.WouldBlock => return .{
            .busy = .{
                .path = path,
                .holder = if (intake.readFile(io, Io.Dir.cwd(), holder_path, a, .fromRaw(4096))) |taken| taken.readForParse() else |read| switch (read) {
                    error.Canceled, error.OutOfMemory => |e| return e,
                    // Its holder has not written what it is yet; the refusal stands without it.
                    else => "",
                },
            },
        },
        else => |e| return e,
    };
    errdefer file.close(io);
    // What holds it, for the one refused.
    const time = (try almanac.instant.toDateTime(almanac.now(io), .utc)).time;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = holder_path, .data = try a.print("since {d:0>2}:{d:0>2} UTC", .{ time.hour.raw(), time.minute.raw() }) });
    // Owned from here: its owner binds it where the caller keeps it.
    return .{ .held = .{ .file = .init(file) } };
}

/// The lock file's name: its kind and a digest of the path, so any path makes one name.
fn name(a: std.mem.Allocator, kind: Kind, path: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &digest, .{});
    return a.print("{t}-{x}.lock", .{ kind, digest[0..12] });
}

test "a refusal that lacks the memory to read its holder says so, and does not stand as one without a holder" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var environ: std.process.Environ.Map = .init(a);
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    try environ.put("XDG_DATA_HOME", home);
    try environ.put("HOME", home);
    try environ.put("LOCALAPPDATA", home);
    var first = (try take(io, a, &environ, .train, "/w/ring")).held;
    defer first.release(io);
    // Each allocation of the refusal fails in its turn, until none is left to fail.
    var refused: usize = 0;
    while (true) : (refused += 1) {
        var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = refused });
        const taken = take(io, failing.allocator(), &environ, .train, "/w/ring");
        if (failing.has_induced_failure) {
            try std.testing.expectError(error.OutOfMemory, taken);
        } else {
            try std.testing.expect(std.mem.startsWith(u8, (try taken).busy.holder, "since "));
            break;
        }
    }
    try std.testing.expect(refused > 0);
}

test "a second hold on one path is refused while the first holds it, and taken once it is let go" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var environ: std.process.Environ.Map = .init(a);
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    try environ.put("XDG_DATA_HOME", home);
    try environ.put("HOME", home);
    try environ.put("LOCALAPPDATA", home);
    var first = (try take(io, a, &environ, .train, "/w/ring")).held;
    // Another path, or another kind on this one, is its own lock.
    var other = (try take(io, a, &environ, .train, "/w/other")).held;
    other.release(io);
    var gate = (try take(io, a, &environ, .gate, "/w/ring")).held;
    gate.release(io);
    const busy = (try take(io, a, &environ, .train, "/w/ring")).busy;
    try std.testing.expectEqualStrings("ring", std.Io.Dir.path.basename(busy.path));
    try std.testing.expect(std.mem.startsWith(u8, busy.holder, "since ") and std.mem.endsWith(u8, busy.holder, " UTC"));
    first.release(io);
    var again = (try take(io, a, &environ, .train, "/w/ring")).held;
    again.release(io);
}
