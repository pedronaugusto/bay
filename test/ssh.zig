//! ssh for bay's release tests: git runs it as `ssh <host> <command>`
//! (`GIT_SSH`, `GIT_SSH_VARIANT=simple`), and it runs the command on this
//! machine, so a release goes through git's own SSH transport to a scratch
//! repository. The command is `git-upload-pack '<path>'` or
//! `git-receive-pack '<path>'`, its path quoted as git quotes it; a relative
//! path is under `SSH_HOME`, as a server's home.
//!
//! With `SSH_UNREACHED` naming a file that holds a count above 0, it counts one down and
//! fails as ssh does when it cannot reach the host, reaching nothing: a network that is
//! briefly not there.
//!
//! With `SSH_DENIED` naming a file that holds `now`, it refuses every connection as ssh does a
//! key the host does not know; with one that holds `after a push`, it serves until it has served a
//! push, and refuses from then on.
const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.Usage;
    if (init.environ_map.get("SSH_UNREACHED")) |counter| {
        const text = try std.Io.Dir.cwd().readFileAlloc(init.io, counter, a, .limited(64));
        const left = try std.fmt.parseUnsigned(u32, std.mem.trim(u8, text, " \r\n"), 10);
        if (left > 0) {
            try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = counter, .data = try std.fmt.allocPrint(a, "{d}\n", .{left - 1}) });
            try std.Io.File.stderr().writeStreamingAll(init.io, try std.fmt.allocPrint(a, "ssh: connect to host {s} port 22: Connection refused\n", .{args[args.len - 2]}));
            return 255;
        }
    }
    const denied = if (init.environ_map.get("SSH_DENIED")) |file| std.mem.trim(u8, try std.Io.Dir.cwd().readFileAlloc(init.io, file, a, .limited(64)), " \r\n") else "";
    if (std.mem.eql(u8, denied, "now")) {
        try std.Io.File.stderr().writeStreamingAll(init.io, try std.fmt.allocPrint(a, "{s}: Permission denied (publickey).\n", .{args[args.len - 2]}));
        return 255;
    }
    const command = args[args.len - 1];
    const space = std.mem.findScalar(u8, command, ' ') orelse return error.Usage;
    const program = command[0..space];
    if (!std.mem.startsWith(u8, program, "git-")) return error.Usage;
    var path: std.ArrayList(u8) = .empty;
    // `'...'` with each `'` inside written `'\''`, as git quotes a path for a shell.
    var rest = std.mem.trim(u8, command[space + 1 ..], " ");
    while (rest.len != 0) {
        if (rest[0] == '\'') {
            const close = std.mem.findScalarPos(u8, rest, 1, '\'') orelse return error.Usage;
            try path.appendSlice(a, rest[1..close]);
            rest = rest[close + 1 ..];
        } else if (rest[0] == '\\' and rest.len > 1) {
            try path.append(a, rest[1]);
            rest = rest[2..];
        } else return error.Usage;
    }
    // ssh://host/C:/x reaches here as /C:/x.
    var directory: []const u8 = path.items;
    if (directory.len > 2 and directory[0] == '/' and directory[2] == ':') directory = directory[1..];
    // A relative path is under the server's home, `SSH_HOME`: `git@github.com:o/r.git` reaches
    // `$SSH_HOME/o/r.git`. github.com reads `/o/r.git` as `o/r.git`, as GitHub does.
    const host = args[args.len - 2];
    const github = std.mem.eql(u8, host[if (std.mem.findScalar(u8, host, '@')) |at| at + 1 else 0..], "github.com");
    if (github and init.environ_map.get("SSH_HOME") != null) directory = std.mem.trimStart(u8, directory, "/");
    if (!std.fs.path.isAbsolute(directory)) if (init.environ_map.get("SSH_HOME")) |home| {
        directory = try std.fs.path.join(a, &.{ home, directory });
    };
    var child = try std.process.spawn(init.io, .{ .argv = &.{ "git", program["git-".len..], directory }, .environ_map = init.environ_map });
    const code = switch (try child.wait(init.io)) {
        .exited => |code| code,
        else => 1,
    };
    if (code == 0 and std.mem.eql(u8, denied, "after a push") and std.mem.eql(u8, program, "git-receive-pack"))
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = init.environ_map.get("SSH_DENIED").?, .data = "now\n" }); // safe: `denied` was read from it
    return code;
}
