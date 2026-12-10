//! Saved HTTP responses as the alternates ATS would store for them: what
//! `cyc-insert` and cyclone-d's store take.

const std = @import("std");
const http = @import("format/http.zig");
const url = @import("url.zig");

pub const Built = struct {
    alt: http.Alternate,
    body: []const u8,
    /// The response's Content-Length, if it has one.
    content_length: ?u64 = null,
};

/// The alternate for a GET of `url_text` answered with `raw`, a whole
/// HTTP/1.x response (status line, fields, empty line, body), and the
/// response's body. `extra` are request fields after Host; `now` is both
/// request and response time.
pub fn alternateFor(arena: std.mem.Allocator, url_text: []const u8, raw: []const u8, extra: []const http.Field, now: i64) !Built {
    return build(arena, url_text, try parseResponse(arena, raw, false), extra, now);
}

/// As `alternateFor`, for `raw` a response head alone (status line, fields,
/// empty line): the new headers of a header-only update, whose
/// Content-Length describes the body cached already. Anything after the
/// head is refused (`error.BodyGiven`).
pub fn alternateForHead(arena: std.mem.Allocator, url_text: []const u8, raw: []const u8, extra: []const http.Field, now: i64) !Built {
    return build(arena, url_text, try parseResponse(arena, raw, true), extra, now);
}

/// The stored request's header fields for a GET of `url_text`: a Host
/// field from the URL, then `extra`. What chooses among the cached
/// alternates for such a request.
pub fn requestFields(arena: std.mem.Allocator, url_text: []const u8, extra: []const http.Field) ![]const http.Field {
    const u = url.Url.parse(url_text) catch return error.BadUrl;
    return hostAnd(arena, try requestUrl(arena, url_text, u), extra);
}

fn hostAnd(arena: std.mem.Allocator, hu: http.Url, extra: []const http.Field) ![]http.Field {
    var fields: std.ArrayList(http.Field) = .empty;
    const host = if (hu.port.len != 0) try std.fmt.allocPrint(arena, "{s}:{s}", .{ hu.host, hu.port }) else hu.host;
    try fields.append(arena, .{ .name = "Host", .value = host });
    try fields.appendSlice(arena, extra);
    return fields.items;
}

fn build(arena: std.mem.Allocator, url_text: []const u8, resp: Response, extra: []const http.Field, now: i64) !Built {
    const u = url.Url.parse(url_text) catch return error.BadUrl;
    if (u.hasPathParams()) return error.PathParams;
    const hu = try requestUrl(arena, url_text, u);
    const fields = try hostAnd(arena, hu, extra);

    return .{
        .alt = .{
            .magic = 0,
            .id = -1,
            .rid = -1,
            .object_key = .{ .hash_type = .md5 },
            .object_size = 0,
            .request_sent_time = now,
            .response_received_time = now,
            .frag_offsets = &.{},
            .request = .{
                .polarity = .request,
                .version_major = 1,
                .version_minor = 1,
                .method = "GET",
                .url = hu,
                .fields = fields,
            },
            .response = resp.header,
            .wks_identity = null,
            .marshal_len = 0,
        },
        .body = resp.body,
        .content_length = resp.content_length,
    };
}

/// Where a response head given line by line ends: `line` (with its LF) is
/// the empty line that closes it. `parseResponse` then finds the same end
/// in the head, or refuses it (`error.NoHeaderEnd`) as it would the whole
/// response.
pub fn endsHead(line: []const u8) bool {
    return std.mem.eql(u8, line, "\n") or std.mem.eql(u8, line, "\r\n");
}

/// The URL as ATS's parser keeps it in a request (`url_parse_http`): the
/// port as written, and whether `?`, `#` and a path were there at all.
fn requestUrl(arena: std.mem.Allocator, text: []const u8, u: url.Url) !http.Url {
    const after_scheme = if (std.mem.indexOf(u8, text, "://")) |i| i + 3 else 0;
    const auth_end = std.mem.indexOfAnyPos(u8, text, after_scheme, "/?#") orelse text.len;
    const port_text: []const u8 = if (u.port != 0) try std.fmt.allocPrint(arena, "{d}", .{u.port}) else "";
    const hash_at = std.mem.indexOfScalarPos(u8, text, auth_end, '#');
    const before_hash = text[0 .. hash_at orelse text.len];
    return .{
        .scheme = u.scheme,
        .user = u.user,
        .password = u.password,
        .host = u.host,
        .port = port_text,
        .path = u.path,
        .query = u.query,
        .fragment = u.fragment,
        .has_query = std.mem.indexOfScalarPos(u8, before_hash, auth_end, '?') != null,
        .has_fragment = hash_at != null,
        .path_is_empty = auth_end < text.len and text[auth_end] != '/',
    };
}

const Response = struct { header: http.Header, body: []const u8, content_length: ?u64 };

/// A raw HTTP/1.x response: status line, fields, empty line, body.
fn parseResponse(arena: std.mem.Allocator, raw: []const u8, head_only: bool) !Response {
    const crlf = std.mem.indexOf(u8, raw, "\r\n\r\n");
    const lf = std.mem.indexOf(u8, raw, "\n\n");
    const head_end, const body_at = if (crlf != null and (lf == null or crlf.? < lf.?))
        .{ crlf.?, crlf.? + 4 }
    else if (lf) |i| .{ i, i + 2 } else return error.NoHeaderEnd;
    var lines = std.mem.splitScalar(u8, raw[0..head_end], '\n');
    const status_line = std.mem.trimEnd(u8, lines.first(), "\r");

    // HTTP/M.m SSS[ REASON]
    if (!std.mem.startsWith(u8, status_line, "HTTP/") or status_line.len < 12 or status_line[6] != '.' or status_line[8] != ' ')
        return error.BadStatusLine;
    const major = std.fmt.charToDigit(status_line[5], 10) catch return error.BadStatusLine;
    const minor = std.fmt.charToDigit(status_line[7], 10) catch return error.BadStatusLine;
    const status = std.fmt.parseInt(i16, status_line[9..12], 10) catch return error.BadStatusLine;
    const has_reason = status_line.len > 12;
    if (has_reason and status_line[12] != ' ') return error.BadStatusLine;
    const reason = if (has_reason) status_line[13..] else "";

    var fields: std.ArrayList(http.Field) = .empty;
    var content_length: ?u64 = null;
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return error.BadField;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadField;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) return error.Chunked;
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) content_length = std.fmt.parseInt(u64, value, 10) catch return error.LengthMismatch;
        try fields.append(arena, .{ .name = name, .value = value });
    }
    const body = raw[body_at..];
    if (head_only) {
        if (body.len != 0) return error.BodyGiven;
    } else if (content_length) |n| if (n != body.len) return error.LengthMismatch;
    return .{
        .header = .{
            .polarity = .response,
            .version_major = @intCast(major),
            .version_minor = @intCast(minor),
            .status = status,
            .reason = reason,
            .has_reason = has_reason,
            .fields = fields.items,
        },
        .body = body,
        .content_length = content_length,
    };
}
