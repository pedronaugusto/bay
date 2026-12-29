//! SPDX licence expressions, as Annex D of the SPDX specification 2.3 writes them: identifiers
//! joined by `WITH`, `AND` and `OR`, in that order of binding, and by parentheses.
const std = @import("std");

/// How deep parentheses may lie in one another; an expression of more is refused.
const deepest = 32;

/// Whether `licenses`, each one licence as `isLicense` says, allow what `expression` states: one
/// side of an `OR`, both of an `AND`. A licence with an exception is allowed as written with it,
/// and by nothing else. Identifiers are compared without their case, as SPDX has them.
pub fn allows(licenses: []const []const u8, expression: []const u8) error{InvalidExpression}!bool {
    var reading: Reading = .{ .licenses = licenses, .rest = expression };
    const allowed = try reading.either(0);
    if (reading.next() != null) return error.InvalidExpression;
    return allowed;
}

/// Whether `text` is an expression at all.
pub fn isExpression(text: []const u8) bool {
    return if (allows(&.{}, text)) |_| true else |err| switch (err) {
        error.InvalidExpression => false,
    };
}

/// Whether `text` is one licence, `MIT` or `Apache-2.0 WITH LLVM-exception`, its parts one space apart.
pub fn isLicense(text: []const u8) bool {
    var words = std.mem.splitScalar(u8, text, ' ');
    if (!isIdentifier(words.first(), .license)) return false;
    const with = words.next() orelse return true;
    const exception = words.next() orelse return false;
    return std.mem.eql(u8, with, "WITH") and isIdentifier(exception, .exception) and words.next() == null;
}

const Reading = struct {
    licenses: []const []const u8,
    rest: []const u8,

    fn either(reading: *Reading, depth: usize) error{InvalidExpression}!bool {
        var allowed = try reading.both(depth);
        // Each side is read, so what follows one that is allowed is an expression too.
        while (reading.take("OR")) if (try reading.both(depth)) {
            allowed = true;
        };
        return allowed;
    }

    fn both(reading: *Reading, depth: usize) error{InvalidExpression}!bool {
        var allowed = try reading.one(depth);
        while (reading.take("AND")) if (!try reading.one(depth)) {
            allowed = false;
        };
        return allowed;
    }

    fn one(reading: *Reading, depth: usize) error{InvalidExpression}!bool {
        if (reading.take("(")) {
            if (depth == deepest) return error.InvalidExpression;
            const allowed = try reading.either(depth + 1);
            return if (reading.take(")")) allowed else error.InvalidExpression;
        }
        const license = reading.next() orelse return error.InvalidExpression;
        if (!isIdentifier(license, .license)) return error.InvalidExpression;
        var exception: ?[]const u8 = null;
        if (reading.take("WITH")) {
            const given = reading.next() orelse return error.InvalidExpression;
            if (!isIdentifier(given, .exception)) return error.InvalidExpression;
            exception = given;
        }
        for (reading.licenses) |allowed| if (same(allowed, license, exception)) return true;
        return false;
    }

    fn same(allowed: []const u8, license: []const u8, exception: ?[]const u8) bool {
        const joint = " WITH ";
        const at = std.mem.find(u8, allowed, joint) orelse return exception == null and std.ascii.eqlIgnoreCase(allowed, license);
        const given = exception orelse return false;
        return std.ascii.eqlIgnoreCase(allowed[0..at], license) and std.ascii.eqlIgnoreCase(allowed[at + joint.len ..], given);
    }

    /// The next word, taken: a parenthesis, or what stands between spaces and parentheses.
    fn next(reading: *Reading) ?[]const u8 {
        const word = reading.peek() orelse return null;
        reading.rest = std.mem.trimStart(u8, reading.rest, blank)[word.len..];
        return word;
    }

    fn peek(reading: *const Reading) ?[]const u8 {
        const text = std.mem.trimStart(u8, reading.rest, blank);
        if (text.len == 0) return null;
        const end = std.mem.findAny(u8, text, blank ++ "()") orelse text.len;
        return text[0..@max(end, 1)];
    }

    const blank = " \t";

    /// Whether the next word is `word`, taken if so.
    fn take(reading: *Reading, word: []const u8) bool {
        const found = reading.peek() orelse return false;
        if (!std.mem.eql(u8, found, word)) return false;
        _ = reading.next();
        return true;
    }
};

/// Whether `text` is an identifier: letters, digits, `-` and `.`, a licence's with a `+` after it
/// for its later versions, or one a document defines (`DocumentRef-x:LicenseRef-y`); an operator
/// is none.
fn isIdentifier(text: []const u8, what: enum { license, exception }) bool {
    for ([_][]const u8{ "AND", "OR", "WITH" }) |operator| if (std.mem.eql(u8, text, operator)) return false;
    var name = text;
    if (what == .license) {
        if (std.mem.cutPrefix(u8, name, "DocumentRef-")) |rest| {
            const colon = std.mem.findScalar(u8, rest, ':') orelse return false;
            if (!isName(rest[0..colon]) or !std.mem.startsWith(u8, rest[colon + 1 ..], "LicenseRef-")) return false;
            name = rest[colon + 1 ..];
        } else name = std.mem.cutSuffix(u8, name, "+") orelse name;
    }
    return isName(name);
}

fn isName(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '.') return false;
    return text.len != 0;
}

test "an expression is allowed by one side of an OR and by both of an AND, AND binding closer" {
    const some = [_][]const u8{ "MIT", "Apache-2.0", "Apache-2.0 WITH LLVM-exception" };
    for ([_][]const u8{
        "MIT",
        "mit",
        "(MIT)",
        "MIT OR GPL-3.0-only",
        "GPL-3.0-only OR MIT",
        "MIT AND Apache-2.0",
        "GPL-3.0-only AND ISC OR MIT",
        "MIT AND (GPL-3.0-only OR Apache-2.0)",
        "MIT OR ISC AND GPL-3.0-only",
        "(MIT)AND(Apache-2.0)",
        "Apache-2.0 WITH LLVM-exception",
        "GPL-2.0-only OR Apache-2.0  WITH\tllvm-exception",
    }) |expression| try std.testing.expect(try allows(&some, expression));
    for ([_][]const u8{
        "ISC",
        "MIT AND ISC",
        "(MIT OR ISC) AND ISC",
        "MIT WITH LLVM-exception",
        "Apache-2.0 WITH other-exception",
        "Apache-2.0+",
        "LicenseRef-MIT",
        "DocumentRef-a:LicenseRef-MIT",
    }) |expression| try std.testing.expect(!try allows(&some, expression));
    try std.testing.expect(!try allows(some[2..], "Apache-2.0"));
    try std.testing.expect(!try allows(&.{}, "MIT"));
}

test "what is no expression is refused, however much of it could be allowed" {
    const long: [100]u8 = @splat('(');
    for ([_][]const u8{ "", " ", "MIT OR", "OR MIT", "MIT ISC", "MIT or ISC", "(MIT", "MIT)", "()", "MIT AND AND ISC", "MIT WITH", "MIT WITH (x)", "(MIT) WITH x", "MIT/ISC", "MIT -->", "DocumentRef-a:MIT", "DocumentRef-a", "+", &long }) |text| {
        try std.testing.expectError(error.InvalidExpression, allows(&.{"MIT"}, text));
        try std.testing.expect(!isExpression(text));
    }
    for ([_][]const u8{ "MIT", "GPL-2.0+", "Apache-2.0 WITH LLVM-exception", "LicenseRef-ours" }) |text| try std.testing.expect(isLicense(text));
    for ([_][]const u8{ "", "MIT OR ISC", "(MIT)", "MIT WITH", "MIT WITH x y", "MIT  WITH x", "AND", " MIT" }) |text| try std.testing.expect(!isLicense(text));
}

test "any words are an expression or refused, and what nothing named allows is not allowed" {
    const words = [_][]const u8{ "", "MIT", "AND", "OR", "WITH", "(", ")" };
    var picked: [6]usize = @splat(0);
    while (true) {
        var buffer: [picked.len * "WITH ".len]u8 = undefined;
        var length: usize = 0;
        for (picked) |index| {
            @memcpy(buffer[length..][0..words[index].len], words[index]);
            length += words[index].len;
            buffer[length] = ' ';
            length += 1;
        }
        if (allows(&.{}, buffer[0..length])) |allowed| {
            try std.testing.expect(!allowed);
            // Every identifier in it is MIT, so without an exception MIT allows it.
            if (std.mem.find(u8, buffer[0..length], "WITH") == null) try std.testing.expect(try allows(&.{"MIT"}, buffer[0..length]));
        } else |err| switch (err) {
            error.InvalidExpression => try std.testing.expectError(error.InvalidExpression, allows(&.{"MIT"}, buffer[0..length])),
        }
        // The next six of the words.
        for (&picked) |*index| {
            index.* += 1;
            if (index.* < words.len) break;
            index.* = 0;
        } else return;
    }
}
