//! `bay licenses [--dev]`: every package a build of this one contains, and with `--dev` those
//! its development build and its tools contain, with the license its files state, for whoever
//! ships the build. Zig manifests have no license field, so it is read from the package's
//! license files: an `SPDX-License-Identifier` line when one is there, else the license's text.
const std = @import("std");
const intake = @import("intake.zig");
const Io = std.Io;
const manifest = @import("manifest.zig");
const select = @import("select.zig");
const resolve = @import("resolve.zig");
const store = @import("store.zig");
const say = @import("say.zig");
const tool_graph = @import("tool_graph.zig");
const upstream = @import("upstream.zig");
const document = @import("document.zig");
const policy = @import("policy.zig");
const spdx = @import("spdx.zig");

/// A package listed: under what name, and the store that finds its files.
const Listed = struct { named: upstream.Named, revision: select.Revision, prebuilt: ?manifest.Prebuilt, packages: *store.Store };

/// What a package's licence files state, as SPDX names it, and what of them bay could not read.
const Stated = struct { license: ?[]const u8 = null, unread: ?[]const u8 = null };

/// Lists the packages the package's builds contain, its dependencies' dependencies
/// included; `dev` adds what only its development uses, `tools` and the packages of each one's
/// graph among it (none without `dev`); each on a line, or all as one document. A prebuilt is listed by the name
/// its pin gives, with what its pin's licence file says, or that bay does not read it; a
/// package with no manifest by its pin's key and the tag its URL names. Whether the package's
/// policy allows each; one it does not is named, with why.
pub fn list(r: resolve.Resolution, tools: []const tool_graph.Tool, dev: bool, how: document.How) !bool {
    const packages = try read(r, tools, dev);
    const a = r.input.a;
    const io = r.input.io;
    const refused = try judge(io, packages, r.store.policy);
    if (how == .json) {
        try document.write(io, a, document.Licenses{ .package = r.input.parsed.name, .packages = packages });
        return refused == 0;
    }
    var unknown: usize = 0;
    for (packages) |package| {
        if (package.license == null and !package.prebuilt and package.reason == null) unknown += 1;
        try say.out(io, "{s}{s}{s}  {s}\n", .{ package.name, if (package.prebuilt) " (prebuilt)" else if (package.version != null or package.tag != null) " " else "", package.version orelse package.tag orelse "", try worded(a, package) });
    }
    if (packages.len == 0) try say.note(io, "the package has no dependencies", .{});
    if (unknown != 0) try say.note(io, "{d} {s} no license bay can read: look at {s} before shipping", .{ unknown, if (unknown == 1) "package states" else "packages state", if (unknown == 1) "it" else "them" });
    if (refused != 0) try say.note(io, "{d} {s} not allowed by .policy's .licenses", .{ refused, if (refused == 1) "package is" else "packages are" });
    return refused == 0;
}

/// Marks each of `packages` as `allowed` has it, where that names licences, and says why one is
/// refused; how many are. What bay read must be allowed, and what it could not read, or found
/// none of, must have a reason of the package's own.
fn judge(io: Io, packages: []document.Licenses.Package, allowed: policy.Policy) !usize {
    const licenses = allowed.licenses orelse return 0;
    var refused: usize = 0;
    for (packages) |*package| {
        // Null where what it states is no expression, which bay cannot read either.
        const stated: ?bool = if (package.license) |license| spdx.allows(licenses, license) catch |err| switch (err) {
            error.InvalidExpression => null,
        } else null;
        const whole = stated != null and package.unread == null;
        package.reason = if (whole) null else allowed.unlicensedReason(package.name);
        const takes = (stated orelse true) and (whole or package.reason != null);
        package.allowed = takes;
        if (takes) continue;
        refused += 1;
        const license = package.license orelse "none";
        if (stated == false) {
            try say.note(io, "{s} is not allowed: {s} is not among .policy's .licenses", .{ package.name, license });
            continue;
        }
        const why = package.unread orelse if (package.license == null) "no license found" else "what it states is no SPDX expression";
        try say.note(io, "{s} is not allowed: {s}; once you know its license, .policy's .unlicensed takes it by name with the reason", .{ package.name, why });
    }
    return refused;
}

test "a package is allowed by the licence it states, and one bay cannot read by its name and a reason" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    const Package = document.Licenses.Package;
    const allowed: policy.Policy = .{ .licenses = &.{ "MIT", "ISC" }, .unlicensed = &.{ .{ .package = "table", .reason = "public domain, says its README" }, .{ .package = "copyleft", .reason = "r" } } };
    const cases = [_]struct { Package, bool }{
        .{ .{ .name = "a", .prebuilt = false, .license = "MIT OR GPL-3.0" }, true },
        .{ .{ .name = "a", .prebuilt = false, .license = "MIT AND GPL-3.0" }, false },
        .{ .{ .name = "a", .prebuilt = false }, false },
        .{ .{ .name = "table", .prebuilt = false }, true },
        .{ .{ .name = "table", .prebuilt = true, .unread = "terms in EULA.txt that bay does not read: look before shipping" }, true },
        .{ .{ .name = "a", .prebuilt = false, .license = "MIT", .unread = "1 license file bay cannot read" }, false },
        // A reason stands for what bay could not read, never for what it did.
        .{ .{ .name = "copyleft", .prebuilt = false, .license = "GPL-3.0", .unread = "1 license file bay cannot read" }, false },
        .{ .{ .name = "copyleft", .prebuilt = false, .license = "GPL-3.0" }, false },
        .{ .{ .name = "a", .prebuilt = false, .license = "see the file" }, false },
        .{ .{ .name = "table", .prebuilt = false, .license = "see the file" }, true },
    };
    for (cases) |case| {
        var one = [_]Package{case[0]};
        try std.testing.expectEqual(@intFromBool(!case[1]), try judge(io, &one, allowed));
        try std.testing.expectEqual(case[1], one[0].allowed.?);
        try std.testing.expectEqual(0, try judge(io, &one, .{}));
    }
}

/// The licences of several files, each holding as well as the others; one that is a choice keeps
/// its sides together.
fn joined(a: std.mem.Allocator, stated: []const []const u8) ![]const u8 {
    if (stated.len == 1) return stated[0];
    const parts = try a.alloc([]const u8, stated.len);
    for (parts, stated) |*part, one| part.* = if (std.mem.find(u8, one, " OR ") == null) one else try a.print("({s})", .{one});
    return std.mem.join(a, " AND ", parts);
}

/// What a package states, and what of it bay could not read, in a line's words.
fn worded(a: std.mem.Allocator, package: document.Licenses.Package) ![]const u8 {
    const license = package.license orelse return if (package.prebuilt) package.unread orelse "no license found" else "no license found";
    const unread = package.unread orelse return license;
    return a.print("{s} (and {s})", .{ license, unread });
}

/// The packages `list` lists, each with what its files state.
pub fn read(r: resolve.Resolution, tools: []const tool_graph.Tool, dev: bool) ![]document.Licenses.Package {
    const a = r.input.a;
    const io = r.input.io;
    // By place: lines of one package that coexist are each in the build, with a license of its own.
    var seen: std.array_hash_map.String(Listed) = .empty;
    try contained(r, try store.pins(a, r.input.root, r.input.parsed.normal), &seen);
    if (dev) try contained(r, try store.pins(a, r.input.root, r.input.parsed.dev), &seen);
    for (tools) |tool| {
        const revision = tool.revision();
        try put(tool.resolution, .{ .key = tool.entry.name, .place = tool.place }, revision, &seen);
        try contained(tool.resolution, revision.pins, &seen);
    }
    const Order = struct {
        listed: []const Listed,
        keys: []const []const u8,
        /// By the name listed, then by version, then by place: two
        /// packages may be listed under one name.
        pub fn lessThan(order: @This(), x: usize, y: usize) bool {
            const named = std.mem.order(u8, order.listed[x].named.name, order.listed[y].named.name);
            if (named != .eq) return named == .lt;
            const versioned = order.listed[x].revision.version.order(order.listed[y].revision.version);
            if (versioned != .eq) return versioned == .lt;
            return std.mem.order(u8, order.keys[x], order.keys[y]) == .lt;
        }
    };
    seen.sortUnstable(Order{ .listed = seen.values(), .keys = seen.keys() });
    const packages = try a.alloc(document.Licenses.Package, seen.count());
    for (packages, seen.values()) |*package, listed| {
        const directory = switch (listed.revision.place) {
            .remote => |remote| try listed.packages.directoryOf(remote),
            .directory => |directory| directory,
        };
        const stated = if (listed.prebuilt) |fields| try prebuiltLicense(io, a, directory, fields.license) else try licenseOf(io, a, directory);
        const named = listed.named;
        package.* = .{ .name = named.name, .version = named.version, .tag = named.tag, .prebuilt = named.prebuilt, .license = stated.license, .unread = stated.unread, .sha256 = if (listed.prebuilt) |fields| try a.print("{x}", .{&fields.sha256}) else null, .url = named.url, .hash = named.hash, .path = named.path };
    }
    return packages;
}

/// Puts in `seen` every package a build with `pins` contains, as `r` selects them: a package
/// another graph listed is listed once, and what it pins is followed here, where it may be
/// another revision.
fn contained(r: resolve.Resolution, pins: []const select.Pin, seen: *std.array_hash_map.String(Listed)) !void {
    const a = r.input.a;
    var followed: std.array_hash_map.String(void) = .empty;
    var pending: std.ArrayList(select.Pin) = .empty;
    try pending.appendSlice(a, pins);
    while (pending.pop()) |pin| {
        // What a dependency is only developed with (a workspace's member names its tools) no build
        // of this package contains.
        if (pin.dev) continue;
        const revision = r.graph.resolve(pin.place) orelse continue;
        if ((try followed.getOrPut(a, revision.place.key())).found_existing) continue;
        try put(r, pin, revision, seen);
        try pending.appendSlice(a, revision.pins);
    }
}

/// Puts `revision`, which `pin` takes, in `seen`, unless its place is there.
fn put(r: resolve.Resolution, pin: select.Pin, revision: select.Revision, seen: *std.array_hash_map.String(Listed)) !void {
    const a = r.input.a;
    const entry = try seen.getOrPut(a, revision.place.key());
    if (entry.found_existing) return;
    const remote: ?select.Place.Remote = if (pin.place == .remote) pin.place.remote else null;
    const prebuilt = if (remote) |place| place.prebuilt else null;
    entry.value_ptr.* = .{ .named = try upstream.named(a, pin, revision), .revision = revision, .prebuilt = prebuilt, .packages = r.store };
}

/// What a prebuilt's licence file, `file` in its tree at `directory`, states: its SPDX line
/// or wording, read as a package's is, else that bay does not read it.
fn prebuiltLicense(io: Io, a: std.mem.Allocator, directory: []const u8, file: []const u8) !Stated {
    const text = if (intake.readFile(io, Io.Dir.cwd(), try std.Io.Dir.path.join(a, &.{ directory, file }), a, .fromRaw(1 << 20))) |taken| taken.readForParse() else |err| switch (err) {
        error.FileNotFound => return .{ .unread = try a.print("no {s} in its tree, which its pin names: look before shipping", .{file}) },
        else => |e| return e,
    };
    const stated = try identify(a, text);
    if (stated.len != 0) return .{ .license = try joined(a, stated) };
    return .{ .unread = try a.print("terms in {s} that bay does not read: look before shipping", .{file}) };
}

/// The license a package's files state, as SPDX names it: each license file's,
/// joined with `AND` when there are several, in one file or more (`LICENSE-MIT` and
/// `LICENSE-APACHE` together are usually a choice, which the files themselves say).
fn licenseOf(io: Io, a: std.mem.Allocator, directory: []const u8) !Stated {
    var dir = Io.Dir.cwd().openDir(io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return err,
        // No directory to read is no license stated.
        else => return .{},
    };
    defer dir.close(io);
    var found: std.ArrayList([]const u8) = .empty;
    var unread: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !isLicenseFile(entry.name)) continue;
        const text = (try intake.readFile(io, dir, entry.name, a, .fromRaw(1 << 20))).readForParse();
        const stated = try identify(a, text);
        if (stated.len == 0) unread += 1;
        for (stated) |id| {
            for (found.items) |known| {
                if (std.mem.eql(u8, known, id)) break;
            } else try found.append(a, id);
        }
    }
    const unknown: ?[]const u8 = if (unread == 0) null else try a.print("{d} license file{s} bay cannot read", .{ unread, if (unread == 1) "" else "s" });
    if (found.items.len == 0) return .{ .unread = unknown };
    std.mem.sortUnstable([]const u8, found.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lessThan);
    return .{ .license = try joined(a, found.items), .unread = unknown };
}

fn isLicenseFile(name: []const u8) bool {
    for ([_][]const u8{ "LICENSE", "LICENCE", "COPYING", "UNLICENSE" }) |stem| {
        if (std.ascii.startsWithIgnoreCase(name, stem)) return true;
    }
    return false;
}

/// What a license file's text states, as SPDX names it: the identifier line it carries,
/// else each license whose wording it holds. None for text bay does not know.
pub fn identify(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    if (std.mem.find(u8, text, "SPDX-License-Identifier:")) |at| {
        const rest = std.mem.trimStart(u8, text[at + "SPDX-License-Identifier:".len ..], " \t");
        const end = std.mem.findAny(u8, rest, "\r\n*/") orelse rest.len;
        const id = std.mem.trimEnd(u8, rest[0..end], " \t");
        if (id.len != 0) return a.dupe([]const u8, &.{id});
    }
    // A license is stated by every phrase of `all`, and by none of `none`: what another license
    // adds to the same wording.
    const Known = struct { id: []const u8, all: []const []const u8, none: []const []const u8 = &.{} };
    const bsd = "Redistribution and use in source and binary forms";
    const endorsing = "endorse or promote products";
    const advertising = "All advertising materials mentioning features";
    const llvm = "LLVM Exceptions to the Apache 2.0 License";
    const permitted = "Permission to use, copy, modify, and/or distribute this software for any";
    const kept = "provided that the above copyright notice";
    const known = [_]Known{
        .{ .id = "AGPL-3.0", .all = &.{"GNU AFFERO GENERAL PUBLIC LICENSE"} },
        .{ .id = "LGPL-3.0", .all = &.{"GNU LESSER GENERAL PUBLIC LICENSE Version 3"} },
        .{ .id = "LGPL-2.1", .all = &.{"GNU LESSER GENERAL PUBLIC LICENSE Version 2.1"} },
        .{ .id = "GPL-3.0", .all = &.{"GNU GENERAL PUBLIC LICENSE Version 3"} },
        .{ .id = "GPL-2.0", .all = &.{"GNU GENERAL PUBLIC LICENSE Version 2"} },
        .{ .id = "MPL-2.0", .all = &.{"Mozilla Public License Version 2.0"} },
        .{ .id = "Apache-2.0 WITH LLVM-exception", .all = &.{ "Apache License", "Version 2.0", llvm } },
        .{ .id = "Apache-2.0", .all = &.{ "Apache License", "Version 2.0" }, .none = &.{llvm} },
        .{ .id = "Unlicense", .all = &.{"This is free and unencumbered software released into the public domain"} },
        .{ .id = "BSL-1.0", .all = &.{"Boost Software License - Version 1.0"} },
        .{ .id = "BSD-4-Clause", .all = &.{ bsd, endorsing, advertising } },
        .{ .id = "BSD-3-Clause", .all = &.{ bsd, endorsing }, .none = &.{advertising} },
        .{ .id = "BSD-2-Clause", .all = &.{bsd}, .none = &.{ endorsing, advertising } },
        .{ .id = "NCSA", .all = &.{"University of Illinois/NCSA Open Source License"} },
        // NCSA's grant opens as this one does, "to deal with the Software".
        .{ .id = "MIT", .all = &.{ "Permission is hereby granted, free of charge, to any person obtaining a copy", "to deal in the" } },
        .{ .id = "ISC", .all = &.{ permitted, kept } },
        .{ .id = "0BSD", .all = &.{permitted}, .none = &.{kept} },
        .{ .id = "Zlib", .all = &.{ "This software is provided 'as-is'", "Altered source versions must be plainly marked" } },
    };
    const flat = try flatten(a, text);
    var stated: std.ArrayList([]const u8) = .empty;
    each: for (known) |license| {
        for (license.all) |phrase| if (std.mem.find(u8, flat, phrase) == null) continue :each;
        for (license.none) |phrase| if (std.mem.find(u8, flat, phrase) != null) continue :each;
        try stated.append(a, license.id);
    }
    return stated.toOwnedSlice(a);
}

/// Text with every run of whitespace one space, so wrapping does not change wording.
fn flatten(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var flat: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| {
        if (flat.items.len != 0) try flat.append(a, ' ');
        try flat.appendSlice(a, word);
    }
    return flat.toOwnedSlice(a);
}

test "a license is known by its identifier line or its wording, however it is wrapped" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mit = "MIT License\n\nPermission is hereby granted, free of charge, to any\nperson obtaining a copy of this software and associated documentation files (the \"Software\"), to deal in the\nSoftware without restriction";
    const apache = "                                 Apache License\n                           Version 2.0, January 2004";
    const bsd = "Redistribution and use in source and binary forms, with or without\nmodification";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "MIT", mit },
        .{ "MIT OR Apache-2.0", "// SPDX-License-Identifier: MIT OR Apache-2.0\n" },
        .{ "Apache-2.0", apache },
        // Two licenses in one file are both stated.
        .{ "Apache-2.0 AND MIT", apache ++ "\n\n" ++ mit },
        // LLVM's, as libc++ ships it: Apache's text with LLVM's exceptions after it.
        .{ "Apache-2.0 WITH LLVM-exception", "The LLVM Project is under the Apache License v2.0 with LLVM Exceptions:\n\n                                 Apache License\n                           Version 2.0, January 2004\n...\n---- LLVM Exceptions to the Apache 2.0 License ----\n\nAs an exception, if, as a result of your compiling your source code" },
        // LLVM's older license opens as MIT does.
        .{ "NCSA", "University of Illinois/NCSA\nOpen Source License\n\nPermission is hereby granted, free of charge, to any person obtaining a copy of\nthis software and associated documentation files (the \"Software\"), to deal with\nthe Software without restriction" },
        .{ "BSD-3-Clause", bsd ++ "... 3. Neither the name of the copyright holder nor the names of its contributors may be used to endorse or\npromote products derived from this software" },
        // The third clause as older files word it.
        .{ "BSD-3-Clause", bsd ++ "... 3. The name of the author may not be used to endorse or promote products\nderived from this software" },
        .{ "BSD-4-Clause", bsd ++ "... 3. All advertising materials mentioning features or use of this software must... 4. Neither the name of the copyright holder nor the names of its contributors may be used to endorse or promote products" },
        .{ "BSD-2-Clause", bsd },
        .{ "ISC", "Permission to use, copy, modify, and/or distribute this software for any\npurpose with or without fee is hereby granted, provided that the above\ncopyright notice" },
        .{ "0BSD", "Permission to use, copy, modify, and/or distribute this software for any\npurpose with or without fee is hereby granted." },
        .{ "LGPL-2.1", "GNU LESSER GENERAL PUBLIC LICENSE\n Version 2.1, February 1999" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[0], try std.mem.join(a, " AND ", try identify(a, case[1])));
    try std.testing.expectEqual(0, (try identify(a, "All rights reserved.")).len);
    try std.testing.expectEqualStrings("(MIT OR Apache-2.0) AND ISC", try joined(a, &.{ "MIT OR Apache-2.0", "ISC" }));
    try std.testing.expectEqualStrings("MIT OR Apache-2.0", try joined(a, &.{"MIT OR Apache-2.0"}));
}
