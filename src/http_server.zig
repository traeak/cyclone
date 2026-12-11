//! HTTP/1.1 transport for `service.zig`, on `std.http.Server`: keep-alive,
//! HEAD, and bodies pulled from the service's `BodyReader` straight into
//! the connection's output buffer.
//!
//! Routes (GET or HEAD; KEY is a cache key in hex, U a cache-key URL,
//! percent-encoded):
//!
//!   /v1/key?url=U                   {"input", "key"}
//!   /v1/lookup/KEY, ?url=U          the directory probe (cyc-lookup --json)
//!   /v1/object/KEY, ?url=U          the object report (cyc-doc object --json);
//!                                   &alt=N, &range=SPEC
//!   /v1/body/KEY, ?url=U            the body, with the stored response header;
//!                                   &alt=N; honours Range and If-Range
//!   /v1/stripes, /v1/stripes/S:B    stripe headers and geometry (cyc-doc stripe
//!                                   --json); &stats=1 adds directory statistics
//!   /v1/dir, /v1/dir/S:B            directory entries in use, one JSON line each,
//!                                   streamed; &segment=N &docs=1 &heads=1 &valid=1
//!
//! Without `alt`, the alternate is chosen as ATS would for this request's
//! own header fields.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = Io.net;
const service = @import("service.zig");
const response = @import("response.zig");
const Field = @import("format/http.zig").Field;

pub const Options = struct {
    /// Log one line per request to stderr.
    access_log: bool = false,
    /// Set when the server is shutting down: responses then close the
    /// connection instead of keeping it alive.
    stopping: ?*const std.atomic.Value(bool) = null,
    /// The largest PUT body taken; a longer one gets 413. 0: no limit but
    /// the stripe's (a store over a lap less 20 MB is refused, 409). The
    /// body is streamed, not held in memory.
    max_put: u64 = 0,
    /// How long a PUT body read may wait for the client, in seconds; the
    /// store is dropped after. 0: no limit.
    body_timeout: u32 = 30,
};

/// The longest PATCH body (a response head alone) and the longest response
/// head in a PUT body.
const max_head = 64 * 1024;

const read_buffer_len = 16 * 1024;
const write_buffer_len = 64 * 1024;
const body_buffer_len = 32 * 1024;

/// Serves one connection until the client closes it, an error ends it, or
/// the server stops. The caller closes `stream`.
pub fn serveConnection(svc: *service.Service, io: Io, stream: net.Stream, options: Options) void {
    const gpa = svc.cache.gpa;
    const buffers = gpa.alloc(u8, read_buffer_len + write_buffer_len + body_buffer_len) catch return;
    defer gpa.free(buffers);
    var in = stream.reader(io, buffers[0..read_buffer_len]);
    var out = stream.writer(io, buffers[read_buffer_len..][0..write_buffer_len]);
    const body_buffer = buffers[read_buffer_len + write_buffer_len ..];
    var server: std.http.Server = .init(&in.interface, &out.interface);
    noDelay(stream.socket.handle);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    while (true) {
        _ = arena_state.reset(.retain_capacity);
        var request = server.receiveHead() catch |err| {
            const status: ?[]const u8 = switch (err) {
                error.HttpHeadersOversize => "431 Request Header Fields Too Large",
                error.HttpHeadersInvalid => "400 Bad Request",
                else => null, // closed, or a read error: nothing to answer
            };
            if (status) |s| {
                out.interface.print("HTTP/1.1 {s}\r\nconnection: close\r\ncontent-length: 0\r\n\r\n", .{s}) catch {};
                out.interface.flush() catch {};
            }
            return;
        };
        const keep_alive = handle(svc, io, arena_state.allocator(), &request, body_buffer, stream.socket.handle, options) catch |err| {
            std.debug.print("cyclone-d: connection closed: {s}\n", .{@errorName(err)});
            return;
        };
        if (!keep_alive) return;
    }
}

/// Answers one request. Returns whether the connection may be reused.
fn handle(svc: *service.Service, io: Io, arena: std.mem.Allocator, request: *std.http.Server.Request, body_buffer: []u8, socket: net.Socket.Handle, options: Options) !bool {
    const start = Io.Clock.awake.now(io);
    const method = request.head.method;
    const target = try arena.dupe(u8, request.head.target);
    const stopping = if (options.stopping) |st| st.load(.acquire) else false;
    const keep_alive = request.head.keep_alive and !stopping;

    var resp: service.Response = undefined;
    var reuse = keep_alive;
    if (method == .PUT or method == .PATCH) {
        resp = try put(svc, io, arena, target, request, body_buffer, socket, options, method == .PATCH, &reuse);
    } else if (method == .DELETE) {
        // A body, if any, is not read.
        if (request.head.content_length orelse 0 != 0 or request.head.transfer_encoding != .none) reuse = false;
        resp = try delete(svc, arena, target);
    } else if (method != .GET and method != .HEAD) {
        resp = try plain(arena, 405, "only GET, HEAD, PUT, PATCH and DELETE\n");
        resp.fields = &.{.{ .name = "Allow", .value = "GET, HEAD, PUT, PATCH, DELETE" }};
        // The body, if any, is not read.
        reuse = false;
    } else switch (try route(arena, target, request)) {
        .request => |req| {
            var r = req;
            r.head_method = method == .HEAD;
            resp = try svc.handle(arena, r);
        },
        .not_found => resp = try plain(arena, 404, help),
        .bad => |why| resp = try plain(arena, 400, why),
    }

    const len = resp.length() orelse 0;
    defer resp.close();
    try send(arena, request, resp, body_buffer, socket, reuse);
    if (options.access_log) {
        const us = start.durationTo(Io.Clock.awake.now(io)).toMicroseconds();
        std.debug.print("{s} {s} {d} {d} {d}us\n", .{ @tagName(method), target, resp.status, len, us });
    }
    return reuse;
}

/// DELETE /v1/object/KEY or ?url=U: the object; with `alternate=1`, the
/// alternate of U that the `req-header` fields select. Its parameters are
/// checked strictly: one misspelt must not turn an alternate delete into
/// the whole object's.
fn delete(svc: *service.Service, arena: std.mem.Allocator, target: []const u8) !service.Response {
    const q = std.mem.indexOfScalar(u8, target, '?');
    const path = target[0 .. q orelse target.len];
    const query = if (q) |i| target[i + 1 ..] else "";
    var url: ?[]const u8 = null;
    var key: ?[]const u8 = null;
    var alternate = false;
    var fields: std.ArrayList(Field) = .empty;
    if (std.mem.startsWith(u8, path, "/v1/object/") and path.len > "/v1/object/".len) {
        key = try percentDecode(arena, path["/v1/object/".len..]);
    } else if (!std.mem.eql(u8, path, "/v1/object")) {
        return plain(arena, 404, help);
    }
    var params = std.mem.splitScalar(u8, query, '&');
    while (params.next()) |p| {
        if (p.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse p.len;
        const name = p[0..eq];
        const value = try percentDecode(arena, if (eq < p.len) p[eq + 1 ..] else "");
        if (std.mem.eql(u8, name, "url")) {
            url = value;
        } else if (std.mem.eql(u8, name, "alternate")) {
            alternate = parseFlag(value) orelse
                return plain(arena, 400, try std.fmt.allocPrint(arena, "bad alternate '{s}': want 1 or 0\n", .{value}));
        } else if (std.mem.eql(u8, name, "req-header")) {
            const colon = std.mem.indexOfScalar(u8, value, ':') orelse return plain(arena, 400, "req-header: expected NAME:VALUE\n");
            try fields.append(arena, .{ .name = std.mem.trim(u8, value[0..colon], " \t"), .value = std.mem.trim(u8, value[colon + 1 ..], " \t") });
        } else {
            return plain(arena, 400, try std.fmt.allocPrint(arena, "unknown parameter '{s}' for DELETE\n", .{name}));
        }
    }
    if ((key == null) == (url == null)) return plain(arena, 400, "DELETE takes /v1/object/KEY or /v1/object?url=U\n");
    if (alternate) {
        const u = url orelse return plain(arena, 400, "alternate=1 needs ?url=U: the request that selects the alternate is a GET of it\n");
        return svc.deleteAlternate(arena, u, fields.items);
    }
    if (fields.items.len != 0) return plain(arena, 400, "req-header is for alternate=1\n");
    return if (key) |k| svc.delete(arena, k, true) else svc.delete(arena, url.?, false);
}

/// PUT /v1/object?url=U[&req-header=NAME:VALUE...] with a whole HTTP/1.x
/// response as the body; PATCH (`headers_only`) the same with a response
/// head alone, new headers for a cached alternate. `reuse` is cleared when
/// the body is left unread.
fn put(svc: *service.Service, io: Io, arena: std.mem.Allocator, target: []const u8, request: *std.http.Server.Request, body_buffer: []u8, socket: net.Socket.Handle, options: Options, headers_only: bool, reuse: *bool) !service.Response {
    const q = std.mem.indexOfScalar(u8, target, '?');
    const path = target[0 .. q orelse target.len];
    const query = if (q) |i| target[i + 1 ..] else "";
    var url: ?[]const u8 = null;
    var fields: std.ArrayList(Field) = .empty;
    var params = std.mem.splitScalar(u8, query, '&');
    while (params.next()) |p| {
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse p.len;
        if (std.mem.eql(u8, p[0..eq], "url") and eq < p.len) url = try percentDecode(arena, p[eq + 1 ..]);
        if (std.mem.eql(u8, p[0..eq], "req-header") and eq < p.len) {
            const text = try percentDecode(arena, p[eq + 1 ..]);
            const colon = std.mem.indexOfScalar(u8, text, ':') orelse {
                reuse.* = false;
                return plain(arena, 400, "req-header: expected NAME:VALUE\n");
            };
            try fields.append(arena, .{ .name = std.mem.trim(u8, text[0..colon], " \t"), .value = std.mem.trim(u8, text[colon + 1 ..], " \t") });
        }
    }
    if (!std.mem.eql(u8, path, "/v1/object") or url == null) {
        reuse.* = false;
        return plain(arena, 404, help);
    }
    if (svc.store == null) {
        reuse.* = false;
        return svc.put(arena, url.?, "", fields.items, 0, headers_only);
    }
    const n = request.head.content_length orelse {
        reuse.* = false;
        return plain(arena, 411, "a PUT or PATCH needs a Content-Length\n");
    };
    if (headers_only and n > max_head) {
        reuse.* = false;
        return plain(arena, 413, try std.fmt.allocPrint(arena, "a PATCH takes a response head alone, at most {d} bytes\n", .{max_head}));
    }
    if (options.max_put != 0 and n > options.max_put) {
        reuse.* = false;
        return plain(arena, 413, try std.fmt.allocPrint(arena, "longer than --max-put ({d} bytes)\n", .{options.max_put}));
    }
    const reader = request.readerExpectContinue(body_buffer) catch return error.WriteFailed;
    const now = Io.Clock.real.now(io).toSeconds();
    if (headers_only) {
        const raw = try reader.readAlloc(arena, @intCast(n));
        return svc.put(arena, url.?, raw, fields.items, now, true);
    }

    // The response's head, line by line; its body is read as it is written.
    recvTimeout(socket, options.body_timeout);
    defer recvTimeout(socket, 0);
    var head: std.ArrayList(u8) = .empty;
    while (true) {
        const line = reader.takeDelimiterInclusive('\n') catch |err| {
            reuse.* = false;
            return switch (err) {
                error.StreamTooLong => plain(arena, 400, try std.fmt.allocPrint(arena, "a header line of the response longer than {d} bytes\n", .{body_buffer.len})),
                error.EndOfStream => plain(arena, 400, "no empty line after the response's header fields\n"),
                error.ReadFailed => plain(arena, 400, "the body ended early, or was not sent in time\n"),
            };
        };
        if (head.items.len + line.len > max_head) {
            reuse.* = false;
            return plain(arena, 400, try std.fmt.allocPrint(arena, "a response head over {d} bytes\n", .{max_head}));
        }
        try head.appendSlice(arena, line);
        if (response.endsHead(line)) break;
    }
    const resp = try svc.putStream(arena, url.?, head.items, reader, n - head.items.len, fields.items, now);
    // Refused before the body was read, or cut short.
    if (resp.status != 201) reuse.* = false;
    return resp;
}

/// SO_RCVTIMEO: a read waiting longer than `seconds` fails (0: never).
fn recvTimeout(socket: net.Socket.Handle, seconds: u32) void {
    if (builtin.os.tag != .linux) return;
    const tv: std.os.linux.timeval = .{ .sec = seconds, .usec = 0 };
    _ = std.os.linux.setsockopt(socket, std.os.linux.SOL.SOCKET, std.os.linux.SO.RCVTIMEO, @ptrCast(&tv), @sizeOf(std.os.linux.timeval));
}

const help =
    \\cyclone-d: access to an ATS cache
    \\
    \\  GET /v1/key?url=U
    \\  GET /v1/lookup/KEY        or ?url=U
    \\  GET /v1/object/KEY        or ?url=U    [&alt=N] [&range=SPEC]
    \\  GET /v1/body/KEY          or ?url=U    [&alt=N]    (Range, If-Range)
    \\  GET /v1/stripes[/S:B]     [?stats=1]
    \\  GET /v1/dir[/S:B]         [?segment=N] [&docs=1] [&heads=1] [&valid=1]   (JSON lines)
    \\  PUT /v1/object?url=U      [&req-header=NAME:VALUE]...    (--writable)
    \\                            body: a whole HTTP/1.x response; a URL cached
    \\                            already gets it as an alternate, as ATS adds one
    \\  PATCH /v1/object?url=U    [&req-header=NAME:VALUE]...    (--writable)
    \\                            body: a response head alone: new headers for the
    \\                            cached alternate the request selects, as ATS
    \\                            writes them after a 304 (the merge is the caller's)
    \\  DELETE /v1/object/KEY     or ?url=U    (--writable)
    \\                            removes the object, as ATS's remove does
    \\  DELETE /v1/object?url=U&alternate=1    [&req-header=NAME:VALUE]...
    \\                            deletes the alternate the request selects, as
    \\                            ATS does after a revalidation it may not cache
    \\
    \\KEY is a cache key in hex; U a cache-key URL, percent-encoded. Without alt,
    \\the alternate is chosen as ATS would for this request's header fields.
    \\
;

const Routed = union(enum) {
    request: service.Request,
    not_found,
    /// A bad query parameter.
    bad: []const u8,
};

/// Maps a request target to a service request.
fn route(arena: std.mem.Allocator, target: []const u8, request: *std.http.Server.Request) !Routed {
    const q = std.mem.indexOfScalar(u8, target, '?');
    const path = target[0 .. q orelse target.len];
    const query = if (q) |i| target[i + 1 ..] else "";

    const scans = [_]struct { []const u8, service.Op }{ .{ "/v1/stripes", .stripes }, .{ "/v1/dir", .dir } };
    for (scans) |o| {
        if (!std.mem.startsWith(u8, path, o[0])) continue;
        const rest = path[o[0].len..];
        var req: service.Request = .{ .op = o[1], .target = "" };
        if (rest.len > 1 and rest[0] == '/') {
            req.stripe = parseStripe(rest[1..]) orelse
                return .{ .bad = try std.fmt.allocPrint(arena, "bad stripe '{s}': want SPAN:BLOCK, as /v1/stripes lists them\n", .{rest[1..]}) };
        } else if (rest.len != 0) {
            continue;
        }
        var params = std.mem.splitScalar(u8, query, '&');
        while (params.next()) |p| {
            if (p.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, p, '=') orelse p.len;
            const name = p[0..eq];
            const value = if (eq < p.len) p[eq + 1 ..] else "";
            if (std.mem.eql(u8, name, "segment")) {
                req.segment = std.fmt.parseInt(u64, value, 10) catch
                    return .{ .bad = try std.fmt.allocPrint(arena, "bad segment '{s}'\n", .{value}) };
                continue;
            }
            const flag = if (std.mem.eql(u8, name, "stats"))
                &req.stats
            else if (std.mem.eql(u8, name, "docs"))
                &req.docs
            else if (std.mem.eql(u8, name, "heads"))
                &req.heads_only
            else if (std.mem.eql(u8, name, "valid"))
                &req.valid_only
            else
                return .{ .bad = try std.fmt.allocPrint(arena, "unknown parameter '{s}'\n", .{name}) };
            flag.* = parseFlag(value) orelse
                return .{ .bad = try std.fmt.allocPrint(arena, "bad {s} '{s}': want 1 or 0\n", .{ name, value }) };
        }
        return .{ .request = req };
    }

    const ops = [_]struct { []const u8, service.Op }{
        .{ "/v1/key", .key },       .{ "/v1/lookup", .lookup },
        .{ "/v1/object", .object }, .{ "/v1/body", .body },
    };
    for (ops) |o| {
        const prefix = o[0];
        if (!std.mem.startsWith(u8, path, prefix)) continue;
        const rest = path[prefix.len..];
        var req: service.Request = .{ .op = o[1], .target = "" };
        if (rest.len > 1 and rest[0] == '/' and o[1] != .key) {
            req.target = try percentDecode(arena, rest[1..]);
            req.key_only = true;
        } else if (rest.len != 0) {
            continue;
        }
        var params = std.mem.splitScalar(u8, query, '&');
        while (params.next()) |p| {
            const eq = std.mem.indexOfScalar(u8, p, '=') orelse p.len;
            const name = p[0..eq];
            const value = try percentDecode(arena, if (eq < p.len) p[eq + 1 ..] else "");
            if (std.mem.eql(u8, name, "url")) {
                req.target = value;
                req.key_only = false;
            } else if (std.mem.eql(u8, name, "alt")) {
                req.alt = std.fmt.parseInt(usize, value, 10) catch
                    return .{ .bad = try std.fmt.allocPrint(arena, "bad alt '{s}': want an alternate index\n", .{value}) };
            } else if (std.mem.eql(u8, name, "range")) {
                req.range = value;
            }
        }
        var fields: std.ArrayList(Field) = .empty;
        var it = request.iterateHeaders();
        while (it.next()) |h| try fields.append(arena, .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) });
        req.fields = fields.items;
        if (req.target.len == 0) return .{ .bad = "no KEY in the path and no url parameter\n" };
        return .{ .request = req };
    }
    return .not_found;
}

/// SPAN:BLOCK, both 0-based.
fn parseStripe(text: []const u8) ?[2]usize {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
    return .{
        std.fmt.parseInt(usize, text[0..colon], 10) catch return null,
        std.fmt.parseInt(usize, text[colon + 1 ..], 10) catch return null,
    };
}

/// A flag parameter: present without a value, 1 or true; or 0 or false.
fn parseFlag(value: []const u8) ?bool {
    if (value.len == 0 or std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "false")) return false;
    return null;
}

/// Decodes `%XX`; leaves `+` alone, since cache-key URLs may contain it.
fn percentDecode(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '%') == null) return s;
    var out = try arena.alloc(u8, s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                out[n] = b;
                n += 1;
                i += 2;
                continue;
            } else |_| {}
        }
        out[n] = s[i];
        n += 1;
    }
    return out[0..n];
}

fn plain(arena: std.mem.Allocator, status: u16, text: []const u8) !service.Response {
    _ = arena;
    return .{ .status = status, .body = .{ .bytes = text } };
}

fn send(arena: std.mem.Allocator, request: *std.http.Server.Request, resp: service.Response, body_buffer: []u8, socket: net.Socket.Handle, keep_alive: bool) !void {
    const status: std.http.Status = @fromBackingInt(@intCast(resp.status));
    const headers = try arena.alloc(std.http.Header, resp.fields.len);
    for (resp.fields, headers) |f, *h| h.* = .{ .name = f.name, .value = f.value };
    const respond_options: std.http.Server.Request.RespondOptions = .{
        .status = status,
        .reason = resp.reason,
        .keep_alive = keep_alive,
        .extra_headers = headers,
    };
    switch (resp.body) {
        .empty => if (resp.status == 304 or resp.status == 204)
            try respondWithoutBody(request, resp.status, resp.reason, headers, keep_alive)
        else
            try request.respond("", respond_options),
        .bytes => |b| try request.respond(b, respond_options),
        .stream => |body| {
            // An unknown length goes chunked.
            var bw = try request.respondStreaming(body_buffer, .{
                .content_length = body.len,
                .respond_options = respond_options,
            });
            if (bw.isEliding()) {
                // HEAD: the writer counts a known length off without
                // sending, and nothing is read.
                if (body.len) |len| try bw.writer.splatByteAll(0, @intCast(len));
            } else if (have_sendfile and body.extentFn != null and body.len != null) {
                try sendExtents(&bw, body, socket);
            } else {
                // Pull straight into the body writer's buffer.
                var sent: u64 = 0;
                while (true) {
                    const dest = try bw.writer.writableSliceGreedy(1);
                    const n = body.read(dest) catch |err| {
                        sendBuffered(&bw);
                        return err;
                    };
                    if (n == 0) break;
                    bw.writer.advance(n);
                    sent += n;
                }
                if (body.len) |len| if (sent != len) return error.Truncated;
            }
            try bw.end();
        },
    }
}

const have_sendfile = builtin.os.tag == .linux;

/// A body whose read failed (a fragment gone, `Chain.cutAt`): the bytes
/// read before are sent, as ATS sends what it read before its cache read
/// failed, and the caller then closes the connection.
fn sendBuffered(bw: *std.http.BodyWriter) void {
    bw.writer.flush() catch return;
    bw.http_protocol_output.flush() catch {};
}

/// Sends a body by where its bytes are: those in memory through the body
/// writer, those on a span by `sendfile`, page cache to socket, never
/// copied into this process.
fn sendExtents(bw: *std.http.BodyWriter, body: service.Source, socket: net.Socket.Handle) !void {
    const linux = std.os.linux;
    var sent: u64 = 0;
    while (body.next(std.math.maxInt(u64)) catch |err| {
        sendBuffered(bw);
        return err;
    }) |e| switch (e) {
        .memory => |b| {
            try bw.writer.writeAll(b);
            sent += b.len;
        },
        .span => |x| {
            // The response head and the bytes buffered go first.
            try bw.writer.flush();
            try bw.http_protocol_output.flush();
            var off: linux.off_t = @intCast(x.offset);
            var left = x.len;
            while (left > 0) {
                const rc = linux.sendfile(socket, x.file.handle, &off, @intCast(@min(left, 0x7ffff000)));
                switch (linux.errno(rc)) {
                    .SUCCESS => {},
                    .INTR => continue,
                    else => return error.WriteFailed,
                }
                if (rc == 0) return error.Truncated;
                left -= rc;
            }
            // Bytes the body writer did not see: it counts the length down
            // itself, and `end` asserts it reached 0.
            bw.state.content_length -= x.len;
            sent += x.len;
        },
    };
    if (sent != body.len.?) return error.Truncated;
}

/// TCP_NODELAY, as ATS sets it on client connections
/// (`proxy.config.net.sock_option_flag_in`): a response head and its body
/// written separately must not wait for the client's delayed ACK. Fails
/// harmlessly on a unix socket.
fn noDelay(socket: net.Socket.Handle) void {
    if (builtin.os.tag != .linux) return;
    const one: c_int = 1;
    _ = std.os.linux.setsockopt(socket, std.os.linux.IPPROTO.TCP, std.os.linux.TCP.NODELAY, @ptrCast(&one), @sizeOf(c_int));
}

/// A 304 or 204: no Content-Length at all. `respond` would send
/// `content-length: 0`, which for a 304 would claim the representation is
/// empty. Only GET and HEAD get here, so there is no request body to skip.
fn respondWithoutBody(request: *std.http.Server.Request, status: u16, reason: ?[]const u8, headers: []const std.http.Header, keep_alive: bool) !void {
    std.debug.assert(!request.head.method.requestHasBody());
    const ka = keep_alive and request.head.keep_alive;
    if (ka) request.server.reader.state = .ready;
    const out = request.server.out;
    const st: std.http.Status = @fromBackingInt(@intCast(status));
    try out.print("HTTP/1.1 {d} {s}\r\n", .{ status, reason orelse st.phrase() orelse "" });
    switch (request.head.version) {
        .@"HTTP/1.0" => if (ka) try out.writeAll("connection: keep-alive\r\n"),
        .@"HTTP/1.1" => if (!ka) try out.writeAll("connection: close\r\n"),
    }
    for (headers) |h| {
        var vecs: [4][]const u8 = .{ h.name, ": ", h.value, "\r\n" };
        try out.writeVecAll(&vecs);
    }
    try out.writeAll("\r\n");
    try out.flush();
}

test "percent decoding" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("http://h/p?a=1&b=2", try percentDecode(a, "http%3A%2F%2Fh%2Fp%3Fa%3D1%26b%3D2"));
    try std.testing.expectEqualStrings("a+b%zz%4", try percentDecode(a, "a+b%zz%4"));
}
