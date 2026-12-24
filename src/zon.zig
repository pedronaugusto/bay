//! A `build.zig.zon` as its readers walk it.
const std = @import("std");

/// A manifest's syntax tree, on an arena. The manifest is read from Zig's syntax tree, as Zig
/// reads it: a field read here is refused where it is given twice, names and strings are read by
/// `std.zig.string_literal`, text that is not UTF-8 or nests past 128 is refused before the
/// parse, and a field not read here is parsed and no more.
pub const Tree = struct {
    a: std.mem.Allocator,
    ast: Ast,

    const Ast = std.zig.Ast;
    pub const Node = Ast.Node.Index;
    pub const Field = struct { name: []const u8, value: Node };
    pub const Error = error{ InvalidManifest, OutOfMemory };

    /// The deepest a manifest nests.
    const max_nesting = 128;

    pub fn init(a: std.mem.Allocator, text: []const u8) Error!Tree {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidManifest;
        const source = try a.dupeSentinel(u8, text, 0);
        if (tooDeep(source) != null) return error.InvalidManifest;
        const ast = try Ast.parse(a, source, .{ .mode = .zon });
        if (ast.errors.len != 0) return error.InvalidManifest;
        return .{ .a = a, .ast = ast };
    }

    /// The first token of `source` past `max_nesting`, or null. std's parser recurses once for each
    /// open brace and once for each token ZON does not have (a parenthesis, an operator, a keyword,
    /// a number's second minus). They are counted together, and only a brace is given back.
    pub fn tooDeep(source: [:0]const u8) ?usize {
        var tokens: std.zig.Tokenizer = .init(source);
        var depth: usize = 0;
        var negated = false;
        while (true) {
            const token = tokens.next();
            const nests = switch (token.tag) {
                .eof => return null,
                .period, .comma, .equal, .identifier, .number_literal, .char_literal, .string_literal, .multiline_string_literal_line => false,
                .minus => negated,
                .r_brace => closed: {
                    depth -|= 1;
                    break :closed false;
                },
                else => true,
            };
            negated = token.tag == .minus;
            if (!nests) continue;
            if (depth == max_nesting) return token.loc.start;
            depth += 1;
        }
    }

    pub fn root(tree: *const Tree) Node {
        return tree.ast.nodeData(.root).node;
    }

    /// The fields of the struct at `node`, in their order; null where it is no struct.
    pub fn fields(tree: *const Tree, node: Node) Error!?[]const Field {
        var buffer: [2]Node = undefined;
        const literal = tree.ast.fullStructInit(&buffer, node) orelse return null;
        const found = try tree.a.alloc(Field, literal.ast.fields.len);
        // `.name = value`: the name is two tokens before the value.
        for (literal.ast.fields, found) |value, *each| each.* = .{ .name = try tree.identifier(tree.ast.firstToken(value) - 2), .value = value };
        return found;
    }

    /// `fields` of a struct whose every field is read.
    pub fn entries(tree: *const Tree, node: Node) Error!?[]const Field {
        const all = try tree.fields(node) orelse return null;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (all) |each| if ((try seen.getOrPut(tree.a, each.name)).found_existing) return error.InvalidManifest;
        return all;
    }

    /// The value of the field `wanted`, or null.
    pub fn field(all: []const Field, wanted: []const u8) Error!?Node {
        var found: ?Node = null;
        for (all) |each| if (std.mem.eql(u8, each.name, wanted)) {
            if (found != null) return error.InvalidManifest;
            found = each.value;
        };
        return found;
    }

    /// The items of the list at `node`, in their order; null where it is no list.
    pub fn items(tree: *const Tree, node: Node) Error!?[]const Node {
        var buffer: [2]Node = undefined;
        if (tree.ast.fullArrayInit(&buffer, node)) |literal| return try tree.a.dupe(Node, literal.ast.elements);
        // `.{}` is a list as well as a struct.
        const literal = tree.ast.fullStructInit(&buffer, node) orelse return null;
        return if (literal.ast.fields.len == 0) &.{} else null;
    }

    /// The text of the string at `node`; null where it is no string.
    pub fn string(tree: *const Tree, node: Node) Error!?[]const u8 {
        switch (tree.ast.nodeTag(node)) {
            .string_literal, .multiline_string_literal => {},
            else => return null,
        }
        var text: std.Io.Writer.Allocating = .init(tree.a);
        // It reads a literal's text with `std.zig.string_literal`, and lowers nothing.
        const result = std.zig.ZonGen.parseStrLit(&tree.ast, node, &text.writer) catch return error.OutOfMemory;
        if (result != .success) return error.InvalidManifest;
        return text.written();
    }

    /// The name in the enum literal at `node` (`.name`); null where it is none.
    pub fn enumLiteral(tree: *const Tree, node: Node) Error!?[]const u8 {
        if (tree.ast.nodeTag(node) != .enum_literal) return null;
        return try tree.identifier(tree.ast.nodeMainToken(node));
    }

    /// The boolean at `node`; null where it is none.
    pub fn boolean(tree: *const Tree, node: Node) ?bool {
        if (tree.ast.nodeTag(node) != .identifier) return null;
        const written = tree.ast.tokenSlice(tree.ast.nodeMainToken(node));
        if (std.mem.eql(u8, written, "true")) return true;
        return if (std.mem.eql(u8, written, "false")) false else null;
    }

    /// The whole number at `node`; null where it is none or does not fit.
    pub fn unsigned(tree: *const Tree, node: Node) ?u64 {
        if (tree.ast.nodeTag(node) != .number_literal) return null;
        return switch (std.zig.parseNumberLiteral(tree.ast.tokenSlice(tree.ast.nodeMainToken(node)))) {
            .int => |whole| whole,
            .big_int, .float, .failure => null,
        };
    }

    /// The name the identifier at `token` spells, `@"..."` as its text.
    fn identifier(tree: *const Tree, token: Ast.TokenIndex) Error![]const u8 {
        const written = tree.ast.tokenSlice(token);
        if (!std.mem.startsWith(u8, written, "@")) return written;
        const text = std.zig.string_literal.parseAlloc(tree.a, written[1..]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => return error.InvalidManifest,
        };
        if (text.len == 0 or std.mem.findScalar(u8, text, 0) != null) return error.InvalidManifest;
        return text;
    }
};
