//! The text form of alternates used by `tools/ats-httpinfo/marshalq.cc`
//! and `src/testdata/marshal_golden.txt`: each case gives an alternate's
//! headers as ATS stored them (the encoder's input), then ATS's dump of
//! what it read back.
//!
//!   case NAME
//!   skip REASON                     ATS's parser rejected the case
//!   alt ID RID KEY_HEX OBJECT_SIZE SENT RECEIVED [FRAG_OFFSET...]
//!   targeted "NAME"...
//!   req "METHOD" MAJOR MINOR
//!   url SCHEME USER PASSWORD HOST PORT PATH PARAMS QUERY FRAGMENT PATH_IS_EMPTY
//!   resp STATUS REASON MAJOR MINOR
//!   f "NAME" "VALUE"                a field of the header above
//!   = ...                           ATS's dump
//!   end
//!
//! Strings are quoted with C escapes (\\, \", \xHH); `-` is a null pointer.

const std = @import("std");
const http = @import("format/http.zig");
const CacheKey = @import("key.zig").CacheKey;

pub const Case = struct {
    name: []const u8,
    /// Why ATS did not produce the case, if it did not.
    skip: ?[]const u8 = null,
    alt: http.Alternate,
    targeted: []const []const u8 = &.{},
    /// The `= ` lines, without the prefix.
    dump: []const []const u8 = &.{},
};

pub const ParseError = error{ BadSpec, OutOfMemory };

/// Parses every case in `text`. Strings are allocated; pass an arena.
pub fn parse(arena: std.mem.Allocator, text: []const u8) ParseError![]Case {
    var cases: std.ArrayList(Case) = .empty;
    var dump: std.ArrayList([]const u8) = .empty;
    var targeted: std.ArrayList([]const u8) = .empty;
    var fields: [2]std.ArrayList(http.Field) = .{ .empty, .empty };
    var hdrs: [2]?http.Header = .{ null, null };
    var which: usize = 0;
    var cur: ?Case = null;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var r: Reader = .{ .s = line };
        const word = r.word();
        if (std.mem.eql(u8, word, "case")) {
            cur = .{ .name = r.rest(), .alt = emptyAlt() };
            dump = .empty;
            targeted = .empty;
            fields = .{ .empty, .empty };
            hdrs = .{ null, null };
            continue;
        }
        const c = if (cur) |*p| p else return error.BadSpec;
        if (std.mem.eql(u8, word, "skip")) {
            c.skip = r.rest();
        } else if (std.mem.eql(u8, word, "alt")) {
            c.alt.id = try r.int(i32);
            c.alt.rid = try r.int(i32);
            const key = r.word();
            c.alt.object_key = CacheKey.parseHex(.md5, key) catch return error.BadSpec;
            c.alt.object_size = try r.int(i64);
            c.alt.request_sent_time = try r.int(i64);
            c.alt.response_received_time = try r.int(i64);
            var frags: std.ArrayList(u64) = .empty;
            while (!r.done()) try frags.append(arena, try r.int(u64));
            c.alt.frag_offsets = frags.items;
        } else if (std.mem.eql(u8, word, "targeted")) {
            while (!r.done()) try targeted.append(arena, (try r.str(arena)) orelse return error.BadSpec);
        } else if (std.mem.eql(u8, word, "req")) {
            which = 0;
            hdrs[0] = .{
                .polarity = .request,
                .method = (try r.str(arena)) orelse "",
                .version_major = try r.int(u8),
                .version_minor = try r.int(u8),
                .fields = &.{},
            };
        } else if (std.mem.eql(u8, word, "resp")) {
            which = 1;
            const status = try r.int(i16);
            const reason = try r.str(arena);
            hdrs[1] = .{
                .polarity = .response,
                .status = status,
                .reason = reason orelse "",
                .has_reason = reason != null,
                .version_major = try r.int(u8),
                .version_minor = try r.int(u8),
                .fields = &.{},
            };
        } else if (std.mem.eql(u8, word, "url")) {
            var u: http.Url = .{};
            inline for (.{ "scheme", "user", "password", "host", "port", "path", "params", "query", "fragment" }) |p| {
                const s = try r.str(arena);
                @field(u, p) = s orelse "";
                if (comptime std.mem.eql(u8, p, "query")) u.has_query = s != null;
                if (comptime std.mem.eql(u8, p, "fragment")) u.has_fragment = s != null;
            }
            u.path_is_empty = try r.int(u1) != 0;
            if (hdrs[which]) |*h| h.url = u else return error.BadSpec;
        } else if (std.mem.eql(u8, word, "f")) {
            const name = (try r.str(arena)) orelse return error.BadSpec;
            const value = (try r.str(arena)) orelse "";
            try fields[which].append(arena, .{ .name = name, .value = value });
        } else if (std.mem.eql(u8, word, "=")) {
            try dump.append(arena, r.rest());
        } else if (std.mem.eql(u8, word, "end")) {
            for (&hdrs, &fields) |*h, f| {
                if (h.*) |*hh| hh.fields = f.items;
            }
            c.alt.request = hdrs[0];
            c.alt.response = hdrs[1];
            c.targeted = targeted.items;
            c.dump = dump.items;
            try cases.append(arena, c.*);
            cur = null;
        } else return error.BadSpec;
    }
    return cases.items;
}

fn emptyAlt() http.Alternate {
    return .{
        .magic = 0,
        .id = -1,
        .rid = -1,
        .object_key = .{ .hash_type = .md5 },
        .object_size = 0,
        .request_sent_time = 0,
        .response_received_time = 0,
        .frag_offsets = &.{},
        .request = null,
        .response = null,
        .wks_identity = null,
        .marshal_len = 0,
    };
}

const Reader = struct {
    s: []const u8,
    at: usize = 0,

    fn skipSpace(r: *Reader) void {
        while (r.at < r.s.len and r.s[r.at] == ' ') r.at += 1;
    }

    fn done(r: *Reader) bool {
        r.skipSpace();
        return r.at >= r.s.len;
    }

    fn word(r: *Reader) []const u8 {
        r.skipSpace();
        const start = r.at;
        while (r.at < r.s.len and r.s[r.at] != ' ') r.at += 1;
        return r.s[start..r.at];
    }

    fn rest(r: *Reader) []const u8 {
        r.skipSpace();
        return r.s[r.at..];
    }

    fn int(r: *Reader, comptime T: type) ParseError!T {
        return std.fmt.parseInt(T, r.word(), 10) catch error.BadSpec;
    }

    /// A quoted string, or null for `-`.
    fn str(r: *Reader, arena: std.mem.Allocator) ParseError!?[]const u8 {
        r.skipSpace();
        if (r.at < r.s.len and r.s[r.at] == '-') {
            r.at += 1;
            return null;
        }
        if (r.at >= r.s.len or r.s[r.at] != '"') return error.BadSpec;
        r.at += 1;
        var out: std.ArrayList(u8) = .empty;
        while (r.at < r.s.len and r.s[r.at] != '"') : (r.at += 1) {
            var ch = r.s[r.at];
            if (ch == '\\') {
                r.at += 1;
                if (r.at >= r.s.len) return error.BadSpec;
                ch = switch (r.s[r.at]) {
                    'r' => '\r',
                    'n' => '\n',
                    't' => '\t',
                    'x' => blk: {
                        if (r.at + 2 >= r.s.len) return error.BadSpec;
                        const v = std.fmt.parseInt(u8, r.s[r.at + 1 ..][0..2], 16) catch return error.BadSpec;
                        r.at += 2;
                        break :blk v;
                    },
                    else => |e| e,
                };
            }
            try out.append(arena, ch);
        }
        if (r.at >= r.s.len) return error.BadSpec;
        r.at += 1;
        return out.items;
    }
};

/// Writes `s` quoted as marshalq.cc does, or `-` for null.
pub fn writeQuoted(w: *std.Io.Writer, s: ?[]const u8) std.Io.Writer.Error!void {
    const v = s orelse return w.writeByte('-');
    try w.writeByte('"');
    for (v) |ch| switch (ch) {
        '"', '\\' => try w.print("\\{c}", .{ch}),
        0...0x1f, 0x7f...0xff => try w.print("\\x{x:0>2}", .{ch}),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}
