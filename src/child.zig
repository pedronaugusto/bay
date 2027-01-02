//! The programs bay starts, and the stop it passes on to them. A stop sent to bay alone (by a
//! supervisor, a script, an editor) goes to every program bay has started and to what those
//! started in turn; bay waits for them to end and then ends as they did. Every program bay runs
//! is started here (conduit's CD001 refuses any other way), so none is left out.
//!
//! On Windows a Ctrl-C and a Ctrl-Break reach what runs in the console by themselves, and each
//! program is in a job of bay's, which the system ends with bay however bay ends.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const conduit = @import("conduit");
const tty = @import("conduit.tty");
const reactor = @import("reactor");
const say = @import("say.zig");
const system = @import("system.zig");
const Io = std.Io;
const posix = std.posix;

const is_windows = builtin.target.os.tag == .windows;

/// How a program ended.
pub const Term = conduit.Child.Term;
const Signal = reactor.Signals.Signal;

/// What bay has started and not seen end yet, and the stop sent to bay, if one was.
const Running = struct {
    programs: std.DoublyLinkedList = .{},
    /// Whether a stop is heard (`Stops`).
    listening: bool = false,
    stop: ?Signal = null,
};

var running: aegis.BlockingGuarded(Running) = .init(.{});
/// Told once `Running.stop` is set.
var stopping: aegis.Condition = .init();

/// What `Program.start` starts.
pub const Options = struct {
    argv: []const []const u8,
    /// The directory it runs in; bay's own when null.
    cwd: ?[]const u8 = null,
    /// Its environment; bay's own when null.
    environ_map: ?*const std.process.Environ.Map = null,
    /// Its streams, bay's own where nothing else is asked.
    streams: conduit.Child.Streams = .{},
    synchronous_reads: conduit.Child.SynchronousReads = .{},
};

pub const StartError = conduit.Child.SpawnError;
pub const WaitError = conduit.Child.WaitError;
pub const OutputError = conduit.Child.OutputError;

/// A program bay has started, which a stop sent to bay reaches until it has ended. It is not moved
/// between `start` and `end`.
pub const Program = struct {
    child: conduit.Child,
    node: std.DoublyLinkedList.Node = .{},
    /// What it was started as, for what is said of it.
    name: []const u8,
    /// Whether it writes where bay does, so that its exit code is bay's.
    speaks: bool,
    ended: bool = false,

    /// Starts it; past a stop nothing is started and this does not return.
    pub fn start(program: *Program, gpa: std.mem.Allocator, io: Io, options: Options) StartError!void {
        {
            // Held while it starts, so a stop comes before it, or finds it.
            var held = running.acquireUncancelable(io);
            defer held.deinit(io);
            const state = held.value();
            if (state.stop == null) {
                program.* = .{
                    .child = try conduit.Child.spawn(gpa, io, .{
                        .argv = options.argv,
                        .cwd = options.cwd,
                        .environ = options.environ_map,
                        .stdio = .{ .streams = options.streams },
                        .synchronous_reads = options.synchronous_reads,
                    }),
                    .name = options.argv[0],
                    .speaks = options.streams.stdout == .inherit,
                };
                state.programs.append(&program.node);
                return;
            }
        }
        rest(io);
    }

    /// Waits for it to end. Past a stop this does not return: bay ends once the last of its programs has.
    pub fn wait(program: *Program, io: Io) WaitError!Term {
        const term = try program.child.wait(io);
        program.leave(io, term);
        return term;
    }

    /// Waits for it to end, as `wait`, collecting what it prints.
    pub fn output(program: *Program, gpa: std.mem.Allocator, io: Io, options: conduit.Child.OutputOptions) OutputError!conduit.Child.Output {
        const collected = try program.child.output(gpa, io, options);
        program.leave(io, collected.term());
        return collected;
    }

    /// Ends it where it still runs, with what it started. What reads its streams then finds their end.
    pub fn stop(program: *Program, io: Io) void {
        if (program.ended) return;
        // It is reaped even where the task is canceled.
        const before = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(before);
        const term: ?Term = program.child.killWait(io, .zero) catch |err| unreaped: {
            complain(io, "could not stop {s}: {t}", .{ program.name, err });
            break :unreaped null;
        };
        program.leave(io, term);
    }

    /// Ends it where it still runs, and lets go of it.
    pub fn end(program: *Program, io: Io) void {
        program.stop(io);
        program.child.deinit(io);
        program.* = undefined;
    }

    /// It has ended: no stop is for it any more. Past a stop the last program to end ends bay.
    fn leave(program: *Program, io: Io, term: ?Term) void {
        const last, const signal = gone: {
            var held = running.acquireUncancelable(io);
            defer held.deinit(io);
            // What ends a whole group at once (a terminal's Ctrl-C) ends the program before bay has
            // heard of it: its end is bay's stop, and not a kill of the program alone.
            if (held.value().listening) if (term) |how| if (stops(how)) {
                const until = (Io.Timeout{ .duration = .{ .raw = hears_within.toIoDuration(), .clock = .awake } }).toDeadline(io);
                while (held.value().stop == null) {
                    const told = if (held.waitUncancelable(&stopping, io, until)) |_| true else |err| switch (err) {
                        error.Timeout, error.WaiterLimit => false,
                    };
                    // It was ended by itself, which its caller says.
                    if (!told) break;
                }
            };
            const state = held.value();
            state.programs.remove(&program.node);
            program.ended = true;
            break :gone .{ state.programs.first == null, state.stop orelse return };
        };
        if (last) finish(signal, if (program.speaks) term else null);
        rest(io);
    }
};

/// How long after a program a stop has ended bay may hear of that stop.
const hears_within: aegis.units.Duration(.millisecond, u32) = .literal("200ms");

/// Whether `term` is how a stop ends a program that does nothing about one.
fn stops(term: Term) bool {
    return switch (term) {
        .exited => |code| is_windows and code == control_exit,
        .signal => |signal| !is_windows and for (heard) |one| {
            if (number(one) == signal) break true;
        } else false,
        .stopped, .unknown => false,
    };
}

/// The signals bay passes on. A Ctrl-Break is Windows's `quit`; what closes the console ends bay at
/// once, as it does without bay listening, and bay's jobs with it.
const heard: []const Signal = if (is_windows) &.{ .interrupt, .quit } else &.{ .interrupt, .terminate, .hangup };

/// What a program ended by a Ctrl-C exits with on Windows.
const control_exit: u32 = 0xC000013A;

fn number(signal: Signal) posix.SIG {
    return switch (signal) {
        .interrupt => .INT,
        .terminate => .TERM,
        .hangup => .HUP,
        else => unreachable, // unreachable: bay listens to those in `heard` alone
    };
}

/// Hears a stop sent to bay, from `listen` until `deinit`. `main` has the one there is.
pub const Stops = struct {
    task: ?Io.Future(void) = null,

    /// A signal bay was started to ignore (`nohup`, a job of a script's) stays ignored, by what it
    /// starts as well. Where the system has no place for a listener, a stop ends bay alone.
    pub fn listen(io: Io) Stops {
        var wanted: [heard.len]Signal = undefined;
        var count: usize = 0;
        for (heard) |signal| {
            if (ignored(signal)) continue;
            wanted[count] = signal;
            count += 1;
        }
        if (count == 0) return .{};
        var signals = reactor.Signals.start(io, wanted[0..count]) catch return .{};
        const task = io.concurrent(hear, .{ signals, io }) catch {
            signals.stop(io);
            return .{};
        };
        return .{ .task = task };
    }

    /// From here on a stop does to bay what it did before `listen`.
    pub fn deinit(listener: *Stops, io: Io) void {
        if (listener.task) |*task| task.cancel(io);
        listener.* = undefined;
    }
};

fn ignored(signal: Signal) bool {
    if (is_windows) return false;
    var action: posix.Sigaction = undefined;
    posix.sigaction(number(signal), null, &action);
    return action.handler.handler == posix.SIG.IGN;
}

/// Passes on each stop that comes.
fn hear(given: reactor.Signals, io: Io) void {
    var signals = given;
    defer signals.stop(io);
    listening(io, true);
    defer listening(io, false);
    while (true) pass(io, signals.next(io, .none) catch |err| switch (err) {
        error.Canceled => return,
        // Without a listener a stop ends bay again, and bay alone.
        error.Unexpected => {
            complain(io, "a stop sent to bay no longer reaches what it runs: {t}", .{err});
            return;
        },
        error.Timeout => unreachable, // unreachable: the wait has none
    });
}

fn listening(io: Io, yes: bool) void {
    var held = running.acquireUncancelable(io);
    defer held.deinit(io);
    held.value().listening = yes;
}

/// Sends `signal` to every program running and what each started, which bay then waits for; where
/// none runs, it ends bay. One sent again is passed on again.
fn pass(io: Io, signal: Signal) void {
    var held = running.acquireUncancelable(io);
    defer held.deinit(io);
    const state = held.value();
    state.stop = signal;
    stopping.broadcast(io);
    if (state.programs.first == null) finish(signal, null);
    // What a terminal or a console sends, it sends to them as well: an interrupt passed on would be a
    // second one, which many a program takes as an order to end without tidying up.
    if (is_windows or (signal == .interrupt and foreground(io))) return;
    var node = state.programs.first;
    while (node) |one| : (node = one.next) {
        const program: *Program = @fieldParentPtr("node", one);
        program.child.kill(io, switch (signal) {
            .interrupt => .interrupt,
            .terminate => .terminate,
            .hangup => .hangup,
            else => unreachable, // unreachable: bay listens to those in `heard` alone
        }) catch |err| complain(io, "could not pass the stop on to {s}: {t}", .{ program.name, err });
    }
}

/// Says what went wrong where no caller can be told, in the log where standard error takes nothing.
fn complain(io: Io, comptime format: []const u8, args: anytype) void {
    say.note(io, format, args) catch |unsaid| {
        std.log.warn(format, args);
        std.log.warn("nor could bay say so: {t}", .{unsaid});
    };
}

/// Whether bay is among what its terminal sends a Ctrl-C to.
fn foreground(io: Io) bool {
    var terminal = tty.openControlling(io) catch return false;
    defer terminal.close(io);
    const group = tty.foregroundGroup(io, terminal.output().handle) catch return false;
    return group == system.processGroup();
}

/// Waits for the program that ends bay: past a stop bay starts nothing more and answers nothing.
fn rest(io: Io) noreturn {
    const never: aegis.Signal(void) = .init();
    _ = never.waitUncancelable(io);
    unreachable; // unreachable: nothing sets it
}

/// Ends bay as the program it ran for ended, by its exit code; else as `signal` ends one.
fn finish(signal: Signal, term: ?Term) noreturn {
    if (term) |how| switch (how) {
        .exited => |code| system.exit(code),
        .signal, .stopped, .unknown => {},
    };
    if (is_windows) system.exit(control_exit);
    const last = number(signal);
    posix.sigaction(last, &.{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    posix.raise(last) catch |err| std.log.warn("could not end as {t} ends a program: {t}", .{ last, err });
    // What a shell gives for a program a signal ended.
    system.exit(128 + @as(u32, @intCast(@backingInt(last))));
}
