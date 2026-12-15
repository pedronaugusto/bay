//! The `zig_store` module as a package depending on bay takes it: compiled with the imports
//! bay's `build` gives it, none of them a dependency of bay's development alone.
const std = @import("std");
const zig_store = @import("zig_store");

test "a package depending on bay hashes a tree, keeps it in Zig's store and checks it by its name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "top/tree/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "top/tree/a.txt", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "top/tree/sub/b.txt", .data = "two" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const top = try std.Io.Dir.path.join(a, &.{ base, "top" });
    const only = try zig_store.onlyDirectory(io, a, top) orelse return error.TestExpectedDirectory;
    try std.testing.expectEqualStrings("tree", only);
    const tree = try std.Io.Dir.path.join(a, &.{ top, only });
    const named = try zig_store.hashTree(io, a, tree);
    try zig_store.place(io, a, try std.Io.Dir.path.join(a, &.{ base, "cache" }), tree, named.hash);
    try tmp.dir.access(io, try std.Io.Dir.path.join(a, &.{ "cache", "p", try a.print("{s}.tar.gz", .{named.hash}) }), .{});
    try std.testing.expect(try zig_store.holds(io, a, tree, named.hash));
    try tmp.dir.writeFile(io, .{ .sub_path = "top/tree/a.txt", .data = "changed" });
    try std.testing.expect(!try zig_store.holds(io, a, tree, named.hash));
}
