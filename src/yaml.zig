//! The part of YAML that ATS's storage.yaml is written in: block mappings
//! and sequences, plain and quoted single-line scalars, comments. What
//! yaml-cpp (ATS's parser) would read otherwise — flow collections other
//! than `[]` and `{}`, block scalars, anchors, aliases, tags, multi-line
//! plain scalars — is refused with an error naming the line, never read
//! differently.

const std = @import("std");

pub const Node = union(enum) {
    null,
    scalar: Scalar,
    seq: []const Node,
    map: []const Pair,

    /// The value of `key` in a mapping (the first, if repeated), or null
    /// if there is none or this is not a mapping. A key whose value is
    /// empty gives `.null`.
    pub fn get(n: Node, key: []const u8) ?Node {
        if (n != .map) return null;
        for (n.map) |p| if (std.mem.eql(u8, p.key, key)) return p.value;
        return null;
    }

    /// The line a node starts on, 1-based; 0 for `.null`.
    pub fn line(n: Node) u32 {
        return switch (n) {
            .null => 0,
            .scalar => |s| s.line,
            .seq => |s| if (s.len > 0) s[0].line() else 0,
            .map => |m| if (m.len > 0) m[0].line else 0,
        };
    }
};

pub const Scalar = struct {
    text: []const u8,
    line: u32,
};

pub const Pair = struct {
    key: []const u8,
    value: Node,
    line: u32,
};

pub const Error = error{Syntax} || std.mem.Allocator.Error;

/// Where a syntax error was found, and why.
pub const Diag = struct {
    line: u32 = 0,
    msg: []const u8 = "",
};

const Line = struct {
    /// 1-based, in the text.
    number: u32,
    indent: usize,
    /// The line from its indentation, comment and trailing blanks cut.
    content: []const u8,
};

/// Parses `text` (one document). Strings point into `text` unless they
/// had escapes; everything is allocated from `arena`.
pub fn parse(arena: std.mem.Allocator, text: []const u8, diag: *Diag) Error!Node {
    var lines: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var number: u32 = 0;
    var started = false;
    while (it.next()) |raw_line| {
        number += 1;
        const raw = std.mem.trimEnd(u8, raw_line, "\r");
        var indent: usize = 0;
        while (indent < raw.len and raw[indent] == ' ') indent += 1;
        const rest = raw[indent..];
        if (rest.len > 0 and rest[0] == '\t') return fail(diag, number, "a tab in the indentation");
        const content = std.mem.trimEnd(u8, cutComment(rest), " \t");
        if (content.len == 0) continue;
        if (indent == 0 and (std.mem.eql(u8, content, "---") or std.mem.startsWith(u8, content, "--- "))) {
            if (started) return fail(diag, number, "a second document");
            started = true;
            if (content.len > 3) return fail(diag, number, "content after ---");
            continue;
        }
        if (indent == 0 and std.mem.eql(u8, content, "...")) break;
        if (indent == 0 and content[0] == '%') return fail(diag, number, "directives are not supported");
        started = true;
        try lines.append(arena, .{ .number = number, .indent = indent, .content = content });
    }
    var p: Parser = .{ .arena = arena, .lines = lines.items, .diag = diag };
    if (p.lines.len == 0) return .null;
    const root = try p.block(p.lines[0].indent);
    if (p.pos < p.lines.len) return fail(diag, p.lines[p.pos].number, "unexpected indentation");
    return root;
}

fn fail(diag: *Diag, line: u32, msg: []const u8) error{Syntax} {
    diag.* = .{ .line = line, .msg = msg };
    return error.Syntax;
}

/// The line without a comment: `#` at its start or after a blank, outside
/// quotes.
fn cutComment(s: []const u8) []const u8 {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (quote == '"') {
            if (c == '\\') {
                i += 1;
            } else if (c == '"') quote = 0;
        } else if (quote == '\'') {
            if (c == '\'') quote = 0;
        } else if (c == '#' and (i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t')) {
            return s[0..i];
        } else if ((c == '"' or c == '\'') and (i == 0 or isStart(s, i))) {
            quote = c;
        }
    }
    return s;
}

/// Whether a quote at `i` opens a quoted scalar: at the start of a value
/// (after `- `, `: ` or `? `), not inside a plain one.
fn isStart(s: []const u8, i: usize) bool {
    var j = i;
    while (j > 0 and s[j - 1] == ' ') j -= 1;
    if (j == 0) return true;
    return s[j - 1] == ':' or s[j - 1] == '-' or s[j - 1] == '?';
}

const Parser = struct {
    arena: std.mem.Allocator,
    lines: []Line,
    diag: *Diag,
    pos: usize = 0,

    /// The node whose first line is the current one, at `indent`.
    fn block(p: *Parser, indent: usize) Error!Node {
        const l = p.lines[p.pos];
        if (isSeqItem(l.content)) return p.seq(indent);
        if (try p.splitKey(l) != null) return p.map(indent);
        // A lone scalar: a document that is one, or a value on its own line.
        p.pos += 1;
        if (p.pos < p.lines.len and p.lines[p.pos].indent > indent)
            return fail(p.diag, p.lines[p.pos].number, "a scalar on more than one line is not supported");
        return p.value(l.content, l.number);
    }

    fn seq(p: *Parser, indent: usize) Error!Node {
        var items: std.ArrayList(Node) = .empty;
        while (p.pos < p.lines.len) {
            const l = &p.lines[p.pos];
            if (l.indent < indent) break;
            if (l.indent > indent) return fail(p.diag, l.number, "unexpected indentation");
            if (!isSeqItem(l.content)) break;
            var off: usize = 1;
            while (off < l.content.len and l.content[off] == ' ') off += 1;
            if (off == l.content.len) {
                // "-" alone: the item is on the lines after, or empty.
                p.pos += 1;
                if (p.pos < p.lines.len and p.lines[p.pos].indent > indent) {
                    try items.append(p.arena, try p.block(p.lines[p.pos].indent));
                } else try items.append(p.arena, .null);
                continue;
            }
            // "- rest": the rest read as if it began a line at its column.
            l.indent += off;
            l.content = l.content[off..];
            try items.append(p.arena, try p.block(l.indent));
        }
        return .{ .seq = items.items };
    }

    fn map(p: *Parser, indent: usize) Error!Node {
        var pairs: std.ArrayList(Pair) = .empty;
        while (p.pos < p.lines.len) {
            const l = p.lines[p.pos];
            if (l.indent < indent) break;
            if (l.indent > indent) return fail(p.diag, l.number, "unexpected indentation");
            if (isSeqItem(l.content)) break;
            const kv = try p.splitKey(l) orelse return fail(p.diag, l.number, "expected 'key: value'");
            p.pos += 1;
            var v: Node = .null;
            if (kv.rest.len > 0) {
                if (p.pos < p.lines.len and p.lines[p.pos].indent > indent)
                    return fail(p.diag, p.lines[p.pos].number, "a scalar on more than one line is not supported");
                v = try p.value(kv.rest, l.number);
            } else if (p.pos < p.lines.len) {
                const n = p.lines[p.pos];
                if (n.indent > indent) {
                    v = try p.block(n.indent);
                } else if (n.indent == indent and isSeqItem(n.content)) {
                    // A sequence as a key's value may sit at the key's column.
                    v = try p.seq(indent);
                }
            }
            try pairs.append(p.arena, .{ .key = kv.key, .value = v, .line = l.number });
        }
        return .{ .map = pairs.items };
    }

    const KeyValue = struct { key: []const u8, rest: []const u8 };

    /// `key: rest` or `key:`, the key plain or quoted; null if the line is
    /// not a mapping entry.
    fn splitKey(p: *Parser, l: Line) Error!?KeyValue {
        const s = l.content;
        if (s[0] == '?') return fail(p.diag, l.number, "complex keys are not supported");
        if (s[0] == '"' or s[0] == '\'') {
            const end = quotedEnd(s) orelse return fail(p.diag, l.number, "an unclosed quote");
            const after = s[end..];
            if (after.len == 0 or after[0] != ':' or (after.len > 1 and after[1] != ' ')) return null;
            const key = try p.quoted(s[0..end], l.number);
            return .{ .key = key, .rest = std.mem.trim(u8, after[1..], " ") };
        }
        if (s[0] == '[' or s[0] == '{') return null;
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] == ':' and (i + 1 == s.len or s[i + 1] == ' ')) {
                return .{ .key = std.mem.trimEnd(u8, s[0..i], " "), .rest = std.mem.trim(u8, s[i + 1 ..], " ") };
            }
        }
        return null;
    }

    /// A value written on the line of its key or item.
    fn value(p: *Parser, s: []const u8, number: u32) Error!Node {
        switch (s[0]) {
            '"', '\'' => {
                const end = quotedEnd(s) orelse return fail(p.diag, number, "an unclosed quote, or a quoted scalar on more than one line");
                if (end != s.len) return fail(p.diag, number, "text after a quoted scalar");
                return .{ .scalar = .{ .text = try p.quoted(s, number), .line = number } };
            },
            '[' => {
                if (std.mem.eql(u8, std.mem.trimEnd(u8, s[1..], " "), "]")) return .{ .seq = &.{} };
                return fail(p.diag, number, "flow sequences are not supported, but []");
            },
            '{' => {
                if (std.mem.eql(u8, std.mem.trimEnd(u8, s[1..], " "), "}")) return .{ .map = &.{} };
                return fail(p.diag, number, "flow mappings are not supported, but {}");
            },
            '|', '>' => return fail(p.diag, number, "block scalars are not supported"),
            '&', '*' => return fail(p.diag, number, "anchors and aliases are not supported"),
            '!' => return fail(p.diag, number, "tags are not supported"),
            '@', '`' => return fail(p.diag, number, "a plain scalar cannot start with @ or `"),
            else => {},
        }
        if (std.mem.eql(u8, s, "~") or std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "Null") or std.mem.eql(u8, s, "NULL"))
            return .null;
        if (std.mem.indexOf(u8, s, ": ") != null) return fail(p.diag, number, "a mapping inside a value");
        return .{ .scalar = .{ .text = s, .line = number } };
    }

    fn quoted(p: *Parser, s: []const u8, number: u32) Error![]const u8 {
        const body = s[1 .. s.len - 1];
        if (s[0] == '\'') {
            if (std.mem.indexOf(u8, body, "''") == null) return body;
            return std.mem.replaceOwned(u8, p.arena, body, "''", "'");
        }
        if (std.mem.indexOfScalar(u8, body, '\\') == null) return body;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < body.len) : (i += 1) {
            const c = body[i];
            if (c != '\\') {
                try out.append(p.arena, c);
                continue;
            }
            i += 1;
            if (i == body.len) return fail(p.diag, number, "a bad escape");
            switch (body[i]) {
                '\\' => try out.append(p.arena, '\\'),
                '"' => try out.append(p.arena, '"'),
                '/' => try out.append(p.arena, '/'),
                ' ' => try out.append(p.arena, ' '),
                '0' => try out.append(p.arena, 0),
                'a' => try out.append(p.arena, 7),
                'b' => try out.append(p.arena, 8),
                't', '\t' => try out.append(p.arena, '\t'),
                'n' => try out.append(p.arena, '\n'),
                'v' => try out.append(p.arena, 11),
                'f' => try out.append(p.arena, 12),
                'r' => try out.append(p.arena, '\r'),
                'e' => try out.append(p.arena, 27),
                'x', 'u', 'U' => {
                    const n: usize = switch (body[i]) {
                        'x' => 2,
                        'u' => 4,
                        else => 8,
                    };
                    if (i + 1 + n > body.len) return fail(p.diag, number, "a bad escape");
                    const cp = std.fmt.parseInt(u21, body[i + 1 ..][0..n], 16) catch return fail(p.diag, number, "a bad escape");
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &buf) catch return fail(p.diag, number, "a bad escape");
                    try out.appendSlice(p.arena, buf[0..len]);
                    i += n;
                },
                else => return fail(p.diag, number, "a bad escape"),
            }
        }
        return out.items;
    }
};

fn isSeqItem(s: []const u8) bool {
    return s[0] == '-' and (s.len == 1 or s[1] == ' ');
}

/// The index after the closing quote of the quoted scalar `s` starts with.
fn quotedEnd(s: []const u8) ?usize {
    const q = s[0];
    var i: usize = 1;
    while (i < s.len) : (i += 1) {
        if (q == '"' and s[i] == '\\') {
            i += 1;
        } else if (s[i] == q) {
            if (q == '\'' and i + 1 < s.len and s[i + 1] == '\'') {
                i += 1;
                continue;
            }
            return i + 1;
        }
    }
    return null;
}

test "block mappings and sequences, an item's mapping, a sequence at its key's column" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diag = .{};
    const root = try parse(arena,
        \\# storage.yaml
        \\cache:
        \\  spans:
        \\    - name: span-1   # first
        \\      path: "/var/cache/a #1"
        \\    -
        \\      name: 'it''s'
        \\      path: /b
        \\  volumes:
        \\  - id: 1
        \\    spans: []
        \\
    , &diag);
    const cache = root.get("cache").?;
    const spans = cache.get("spans").?.seq;
    try std.testing.expectEqual(2, spans.len);
    try std.testing.expectEqualStrings("span-1", spans[0].get("name").?.scalar.text);
    try std.testing.expectEqualStrings("/var/cache/a #1", spans[0].get("path").?.scalar.text);
    try std.testing.expectEqualStrings("it's", spans[1].get("name").?.scalar.text);
    const vols = cache.get("volumes").?.seq;
    try std.testing.expectEqual(1, vols.len);
    try std.testing.expectEqualStrings("1", vols[0].get("id").?.scalar.text);
    try std.testing.expectEqual(0, vols[0].get("spans").?.seq.len);
    try std.testing.expectEqual(10, vols[0].get("id").?.scalar.line);
}

test "what is not read is refused, with its line" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diag = .{};
    // ATS's own test of invalid YAML.
    try std.testing.expectError(error.Syntax, parse(arena, "cache: [not: valid: yaml", &diag));
    try std.testing.expectEqual(1, diag.line);
    try std.testing.expectError(error.Syntax, parse(arena, "a:\n  b: 1\n   c: 2\n", &diag));
    try std.testing.expectEqual(3, diag.line);
    try std.testing.expectError(error.Syntax, parse(arena, "a: |\n  text\n", &diag));
    try std.testing.expectError(error.Syntax, parse(arena, "a: &x 1\n", &diag));
    try std.testing.expectError(error.Syntax, parse(arena, "a: one\n  two\n", &diag));
    try std.testing.expectError(error.Syntax, parse(arena, "a:\n\t- 1\n", &diag));
    try std.testing.expect(try parse(arena, "# nothing\n\n", &diag) == .null);
}
