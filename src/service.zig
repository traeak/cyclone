//! The service's operations, independent of the transport: a `Request`
//! names an operation and its inputs, and `Service.handle` answers with a
//! `Response` whose body is either bytes (JSON) or a `Source` the transport
//! pulls from as fast as it can send: an object's body (`BodyReader`), or a
//! directory scan as JSON lines. HTTP/1.1 is the first
//! transport (`http_server.zig`); HTTP/2 would map the same pulls onto its
//! flow-control window.
//!
//! Nothing else may write the spans while the service runs. Read-only, the
//! cache is read as it is on disk; with a `Store` (cyclone-d --writable),
//! the service also stores objects, and reads see the directories the
//! store keeps in memory.

const std = @import("std");
const Io = std.Io;
const Cache = @import("cache.zig").Cache;
const cache_mod = @import("cache.zig");
const CacheKey = @import("key.zig").CacheKey;
const url_mod = @import("url.zig");
const http = @import("format/http.zig");
const Field = http.Field;
const object = @import("object.zig");
const report = @import("report.zig");
const select = @import("select.zig");
const dir = @import("dir.zig");
const Stripe = @import("stripe.zig").Stripe;
const hash = @import("hash.zig");
const conditional = @import("conditional.zig");
const store_mod = @import("store.zig");
const follow = @import("follow.zig");

pub const Op = enum {
    /// The cache key of a cache-key URL.
    key,
    /// Where a key is in the directory, each tag match checked against its
    /// Doc (as `cyc-lookup --json`).
    lookup,
    /// An object's head, alternates, the chosen alternate's fragments and
    /// any problem (as `cyc-doc object --json`).
    object,
    /// The chosen alternate's body, with its stored response header.
    body,
    /// Each stripe's headers, geometry and copy in use (as `cyc-doc stripe
    /// --json`), with directory statistics if asked for.
    stripes,
    /// The directory entries in use, one JSON line each (as `cyc-doc dir
    /// --entries --json`), streamed.
    dir,
};

pub const Request = struct {
    op: Op,
    /// A key in hex, or (unless `key_only`) a cache-key URL.
    target: []const u8,
    /// `target` must be a key in hex.
    key_only: bool = false,
    /// The alternate to read; null chooses one as ATS would for a GET with
    /// `fields`.
    alt: ?usize = null,
    /// The caller's request header fields: they choose the alternate, and
    /// for `body` carry Range and If-Range.
    fields: []const Field = &.{},
    /// `object`: a range to report on, as in an HTTP Range header.
    range: ?[]const u8 = null,
    /// `stripes`, `dir`: only this stripe (span index, block index).
    stripe: ?[2]usize = null,
    /// `stripes`: walk each directory for statistics.
    stats: bool = false,
    /// `dir`: only this segment of each stripe.
    segment: ?u64 = null,
    /// `dir`: read each entry's Doc (one read per entry).
    docs: bool = false,
    /// `dir`: only head entries.
    heads_only: bool = false,
    /// `dir`: only entries ATS would trust.
    valid_only: bool = false,
    /// `body`: a HEAD, whose answer reads no body: with a store, a later
    /// fragment missing does not fail the read (no `openReadReadDone`).
    head_method: bool = false,
};

/// A body the transport pulls from.
pub const Source = struct {
    ptr: *anyopaque,
    readFn: *const fn (ptr: *anyopaque, dest: []u8) anyerror!usize,
    /// The total length, or null when it is not known up front.
    len: ?u64,
    /// Set for a body the transport may send from the span without
    /// reading it (`sendfile`): where its next bytes are, as
    /// `BodyReader.next`. Only without a store: nothing checks bytes sent
    /// that way after they are read.
    extentFn: ?*const fn (ptr: *anyopaque, max: u64) anyerror!?object.BodyReader.Extent = null,
    /// Ends the body, whether or not it was read (`close_read`): the
    /// transport calls it once, last, on every path.
    closeFn: ?*const fn (ptr: *anyopaque) void = null,

    /// Fills up to `dest.len` bytes; 0 at the end.
    pub fn read(s: Source, dest: []u8) !usize {
        return s.readFn(s.ptr, dest);
    }

    /// Where the next bytes are, up to `max`, past them; null at the end.
    /// Only when `extentFn` is set; not mixed with `read`.
    pub fn next(s: Source, max: u64) !?object.BodyReader.Extent {
        return s.extentFn.?(s.ptr, max);
    }

    pub fn close(s: Source) void {
        if (s.closeFn) |f| f(s.ptr);
    }

    fn ofBody(r: *object.BodyReader, extents: bool) Source {
        const body_fns = struct {
            fn read(ptr: *anyopaque, dest: []u8) anyerror!usize {
                const br: *object.BodyReader = @ptrCast(@alignCast(ptr));
                return br.read(dest);
            }
            fn next(ptr: *anyopaque, max: u64) anyerror!?object.BodyReader.Extent {
                const br: *object.BodyReader = @ptrCast(@alignCast(ptr));
                return br.next(max);
            }
            fn close(ptr: *anyopaque) void {
                const br: *object.BodyReader = @ptrCast(@alignCast(ptr));
                br.close();
            }
        };
        return .{ .ptr = r, .readFn = body_fns.read, .len = r.remaining(), .extentFn = if (extents) body_fns.next else null, .closeFn = body_fns.close };
    }

    fn ofFollow(r: *follow.Reader) Source {
        const fns = struct {
            fn read(ptr: *anyopaque, dest: []u8) anyerror!usize {
                const fr: *follow.Reader = @ptrCast(@alignCast(ptr));
                return fr.read(dest);
            }
            fn close(ptr: *anyopaque) void {
                const fr: *follow.Reader = @ptrCast(@alignCast(ptr));
                fr.close();
            }
        };
        return .{ .ptr = r, .readFn = fns.read, .len = r.range.len(), .closeFn = fns.close };
    }
};

pub const Response = struct {
    status: u16,
    reason: ?[]const u8 = null,
    /// Header fields besides the length.
    fields: []const Field = &.{},
    body: Body = .empty,

    pub const Body = union(enum) {
        empty,
        bytes: []const u8,
        stream: Source,
    };

    /// The body length, if known up front.
    /// Ends a streamed body (`Source.close`); nothing for the others.
    pub fn close(r: *const Response) void {
        switch (r.body) {
            .stream => |st| st.close(),
            else => {},
        }
    }

    pub fn length(r: *const Response) ?u64 {
        return switch (r.body) {
            .empty => 0,
            .bytes => |b| b.len,
            .stream => |s| s.len,
        };
    }
};

pub const Service = struct {
    cache: *Cache,
    select_config: select.Config = .{},
    /// Set when the service may store objects.
    store: ?*store_mod.Store = null,

    /// Stores `raw`, a whole HTTP/1.x response, as the cached response to
    /// a GET of `url_text` (in memory; `putStream` reads it as it is
    /// written). Answers 201 with where it went, 400 for a response or URL
    /// it cannot store, 409 for one refused without any change, 503 once
    /// the stripe has failed, 405 when read-only. With `headers_only`,
    /// `raw` is a response head alone: new headers for the cached
    /// alternate the request selects (`Store.put`); 200, or 404 when the
    /// URL is not cached or no alternate is selected.
    pub fn put(svc: *Service, arena: std.mem.Allocator, url_text: []const u8, raw: []const u8, request: []const Field, now: i64, headers_only: bool) !Response {
        const st = svc.store orelse return jsonError(arena, 405, "read-only: start cyclone-d with --writable to store objects", .{});
        const r = st.put(arena, url_text, raw, request, svc.select_config, now, headers_only) catch |err| return storeError(arena, url_text, err);
        return storedJson(arena, r, if (headers_only) 200 else 201);
    }

    /// As `put`, the response given as its `head` and a body of `body_len`
    /// bytes to be read from `source` as it is written (`Store.putStream`).
    /// A source that fails or ends early is 400; the store is dropped and
    /// the stripe goes on.
    pub fn putStream(svc: *Service, arena: std.mem.Allocator, url_text: []const u8, head: []const u8, source: *std.Io.Reader, body_len: u64, request: []const Field, now: i64) !Response {
        const st = svc.store orelse return jsonError(arena, 405, "read-only: start cyclone-d with --writable to store objects", .{});
        const r = st.putStream(arena, url_text, head, source, body_len, request, svc.select_config, now) catch |err| return storeError(arena, url_text, err);
        return storedJson(arena, r, 201);
    }

    fn storeError(arena: std.mem.Allocator, url_text: []const u8, err: anyerror) !Response {
        return switch (err) {
            error.BodyIncomplete => jsonError(arena, 400, "the body ended before its length, or was not read in time; nothing stored", .{}),
            error.Busy => jsonError(arena, 409, "busy: the URL is being stored already (ATS refuses a second writer, ECACHE_DOC_BUSY)", .{}),
            error.Removed => jsonError(arena, 409, "deleted while it was stored: written, but its head not filed (ATS's dont_update_directory)", .{}),
            error.Overwritten => jsonError(arena, 409, "other stores overwrote its first fragment before it was done; nothing stored", .{}),
            error.NotCached => jsonError(arena, 404, "not cached: new headers need the cached object (ATS fails such an update)", .{}),
            error.NoAlternate => jsonError(arena, 404, "the request selects none of the cached alternates", .{}),
            error.EmptyObject => jsonError(arena, 409, "refused: new headers saying the body is empty (Content-Length 0, or 204) for an alternate that has one; ATS would empty it, which is not checked against ATS, so not done", .{}),
            error.BodyGiven => jsonError(arena, 400, "a PATCH takes a response head alone: bytes after it", .{}),
            error.BadVector => jsonError(arena, 409, "refused: the cached object's head Doc has no alternates that decode (ATS fails such a write)", .{}),
            error.BadUrl => jsonError(arena, 400, "not a URL that parses", .{}),
            error.NoHeaderEnd => jsonError(arena, 400, "no empty line after the response's header fields", .{}),
            error.BadStatusLine => jsonError(arena, 400, "not an HTTP/1.x status line", .{}),
            error.BadField => jsonError(arena, 400, "a header field without a colon, or folded", .{}),
            error.Chunked => jsonError(arena, 400, "chunked bodies are not supported; give the body as is", .{}),
            error.LengthMismatch => jsonError(arena, 400, "Content-Length does not match the body", .{}),
            error.PathParams => jsonError(arena, 400, "URLs with path parameters (;) are not supported", .{}),
            error.PinnedInRange => jsonError(arena, 409, "refused: a pinned object is in the space this would overwrite; start cyclone-d with --permit-pinning as ATS's proxy.config.cache.permit.pinning (1: evacuate it; 0: write over it)", .{}),
            error.FragmentTooLarge => jsonError(arena, 409, "refused: a Doc would not fit an aggregation write (4 MB)", .{}),
            error.RunTooLong => jsonError(arena, 409, "refused: larger than the stripe holds less 20 MB", .{}),
            error.StripeFailed => jsonError(arena, 503, "an earlier write to this stripe failed; it takes no more until a restart recovers it", .{}),
            error.CorruptChain => jsonError(arena, 409, "refused: a bucket chain the write needs loops (ATS would repair it; this does not)", .{}),
            else => {
                std.debug.print("cyclone-d: storing {s}: {s}; the stripe takes no more writes\n", .{ url_text, @errorName(err) });
                return jsonError(arena, 503, "storing failed: {s}; the stripe takes no more writes until a restart recovers it", .{@errorName(err)});
            },
        };
    }

    fn storedJson(arena: std.mem.Allocator, r: store_mod.Stored, status: u16) !Response {
        var key_buf: [64]u8 = undefined;
        const key_hex = try std.fmt.bufPrint(&key_buf, "{f}", .{r.key});
        return json(arena, status, .{
            .key = key_hex,
            .stripe = try std.fmt.allocPrint(arena, "{d}:{d}", .{ r.span_index, r.block_index }),
            .docs = r.docs,
            .bytes = r.bytes,
            .alternate = r.alternate,
            .alternates = r.alternates,
            .replaced = r.replaced,
            .evicted = r.evicted,
            .resident = r.resident,
            .synced_first = r.synced_first,
        });
    }

    /// Removes the object at `target` (a key in hex, or unless `key_only` a
    /// cache-key URL), as ATS's `Cache::remove` does (`Store.delete`).
    /// Answers 200 with the entries removed, 404 when nothing was cached,
    /// 400 for a target that is not a key or URL, 409 for a bucket chain
    /// that loops, 503 once the stripe has failed, 405 when read-only.
    pub fn delete(svc: *Service, arena: std.mem.Allocator, target: []const u8, key_only: bool) !Response {
        const st = svc.store orelse return jsonError(arena, 405, "read-only: start cyclone-d with --writable to delete objects", .{});
        const hash_type = svc.cache.config.hash_type;
        const key = parseKey(hash_type, target, key_only) orelse return if (key_only)
            jsonError(arena, 400, "'{s}' is not a cache key ({d} hex digits)", .{ target, hash_type.keyLen() * 2 })
        else
            jsonError(arena, 400, "'{s}' is not a key, and not a cache-key URL that parses", .{target});
        const r = st.delete(arena, key) catch |err| return switch (err) {
            error.CorruptChain => jsonError(arena, 409, "refused: the key's bucket chain loops (ATS would repair it; this does not)", .{}),
            error.StripeFailed => jsonError(arena, 503, "an earlier write to this stripe failed; it takes no more until a restart recovers it", .{}),
            else => err,
        };
        const offsets = try arena.alloc(u64, r.removed.len);
        for (r.removed, offsets) |x, *o| o.* = x.offset;
        return json(arena, if (r.removed.len == 0) 404 else 200, .{
            .key = try std.fmt.allocPrint(arena, "{f}", .{r.key}),
            .stripe = try std.fmt.allocPrint(arena, "{d}:{d}", .{ r.span_index, r.block_index }),
            .removed = r.removed.len,
            .offsets = offsets,
            .stale = r.stale,
        });
    }

    /// Deletes the alternate of `url_text` that a GET with `request`
    /// selects (`Store.deleteAlternate`). Answers 200 with what is left,
    /// 404 when the URL is not cached or no alternate is selected, 409
    /// while the URL is being stored, 503 once the stripe has failed, 405
    /// when read-only.
    pub fn deleteAlternate(svc: *Service, arena: std.mem.Allocator, url_text: []const u8, request: []const Field) !Response {
        const st = svc.store orelse return jsonError(arena, 405, "read-only: start cyclone-d with --writable to delete alternates", .{});
        const now = Io.Clock.real.now(st.io).toSeconds();
        const r = st.deleteAlternate(arena, url_text, request, svc.select_config, now) catch |err| return switch (err) {
            error.NotCached => jsonError(arena, 404, "not cached", .{}),
            else => storeError(arena, url_text, err),
        };
        return json(arena, 200, .{
            .key = try std.fmt.allocPrint(arena, "{f}", .{r.key}),
            .stripe = try std.fmt.allocPrint(arena, "{d}:{d}", .{ r.span_index, r.block_index }),
            .alternate = r.alternate,
            .left = r.left,
            .head_removed = r.head_removed,
            .evicted = r.evicted,
            .resident = r.resident,
            .bytes = r.bytes,
            .synced_first = r.synced_first,
        });
    }

    /// Answers `req`. Everything the response points to, including a body
    /// stream, is allocated with `arena`, which must outlive the response.
    pub fn handle(svc: *Service, arena: std.mem.Allocator, req: Request) !Response {
        switch (req.op) {
            .stripes => return svc.stripes(arena, req),
            .dir => return svc.dirScan(arena, req),
            else => {},
        }
        const hash_type = svc.cache.config.hash_type;
        const key = parseKey(hash_type, req.target, req.key_only) orelse return if (req.key_only)
            jsonError(arena, 400, "'{s}' is not a cache key ({d} hex digits)", .{ req.target, hash_type.keyLen() * 2 })
        else
            jsonError(arena, 400, "'{s}' is not a key, and not a cache-key URL that parses", .{req.target});
        return switch (req.op) {
            .key => json(arena, 200, .{ .input = req.target, .key = try std.fmt.allocPrint(arena, "{f}", .{key}) }),
            .lookup => json(arena, 200, try report.lookup(arena, svc.cache, &key, req.target, null)),
            .object => svc.objectInfo(arena, req, &key),
            .body => svc.body(arena, req, &key),
            .stripes, .dir => unreachable,
        };
    }

    /// The stripes `req` names: all of them, or `req.stripe`. Null when
    /// that stripe does not exist.
    fn targets(svc: *Service, arena: std.mem.Allocator, req: Request) !?[]const [2]usize {
        var list: std.ArrayList([2]usize) = .empty;
        for (svc.cache.spans, 0..) |span, si| {
            for (span.blocks, 0..) |b, bi| {
                if (b.free) continue;
                if (req.stripe) |want| if (want[0] != si or want[1] != bi) continue;
                try list.append(arena, .{ si, bi });
            }
        }
        if (req.stripe != null and list.items.len == 0) return null;
        return list.items;
    }

    fn stripes(svc: *Service, arena: std.mem.Allocator, req: Request) !Response {
        const cache = svc.cache;
        const list = try svc.targets(arena, req) orelse return noSuchStripe(arena, req.stripe.?);
        const reports = try arena.alloc(report.StripeReport, list.len);
        var buf: []u8 = &.{};
        for (list, reports) |t, *r| {
            const s = try cache.stripe(t[0], t[1]);
            r.* = try report.stripeReport(cache.gpa, cache.io, arena, t[0], s);
            if (req.stats and s.chosen != null) {
                if (dir.Segment.needsBuffer(s) and buf.len < dir.Segment.byteLen(s)) buf = try arena.alloc(u8, dir.Segment.byteLen(s));
                r.dir_stats = try report.dirStats(cache.gpa, cache.io, s, buf);
            }
        }
        if (req.stripe != null) return json(arena, 200, reports[0]);
        return json(arena, 200, reports);
    }

    fn dirScan(svc: *Service, arena: std.mem.Allocator, req: Request) !Response {
        const cache = svc.cache;
        const list = try svc.targets(arena, req) orelse return noSuchStripe(arena, req.stripe.?);
        var buf_len: usize = 0;
        for (list) |t| {
            const s = try cache.stripe(t[0], t[1]);
            if (req.stripe != null and s.chosen == null)
                return jsonError(arena, 404, "stripe {d}:{d} has no usable directory", .{ t[0], t[1] });
            if (req.segment) |seg| if (req.stripe != null and seg >= s.geometry.segments)
                return jsonError(arena, 404, "no segment {d}; stripe {d}:{d} has {d}", .{ seg, t[0], t[1], s.geometry.segments });
            if (s.chosen != null and dir.Segment.needsBuffer(s)) buf_len = @max(buf_len, dir.Segment.byteLen(s));
        }
        const scan = try arena.create(DirScan);
        scan.* = .{
            .cache = cache,
            .hash_type = cache.config.hash_type,
            .targets = list,
            .segment_only = req.segment,
            .docs = req.docs,
            .heads_only = req.heads_only,
            .valid_only = req.valid_only,
            .seg_buf = try arena.alloc(u8, buf_len),
        };
        const fields = try arena.alloc(Field, 1);
        fields[0] = .{ .name = "Content-Type", .value = "application/x-ndjson" };
        return .{ .status = 200, .fields = fields, .body = .{ .stream = .{ .ptr = scan, .readFn = DirScan.read, .len = null } } };
    }

    fn query(svc: *Service, req: Request, range: ?object.RangeSpec) report.ObjectQuery {
        return .{
            .alt = req.alt orelse 0,
            .select = req.alt == null,
            .request = req.fields,
            .select_config = svc.select_config,
            .now = Io.Clock.real.now(svc.cache.io).toSeconds(),
            .range = range,
        };
    }

    fn objectInfo(svc: *Service, arena: std.mem.Allocator, req: Request, key: *const CacheKey) !Response {
        var range: ?object.RangeSpec = null;
        if (req.range) |text| range = object.RangeSpec.parse(text) catch
            return jsonError(arena, 400, "bad range '{s}': want FIRST-LAST, FIRST- or -SUFFIX (one range)", .{text});
        const res = try report.readObject(arena, svc.cache, key, req.target, svc.query(req, range));
        return json(arena, 200, res.report);
    }

    fn body(svc: *Service, arena: std.mem.Allocator, req: Request, key: *const CacheKey) !Response {
        // A Range this cannot serve (several ranges, bad syntax) is ignored,
        // as RFC 9110 allows: the whole body is sent.
        var range: ?object.RangeSpec = null;
        if (first(req.fields, "Range")) |text| range = object.RangeSpec.parse(text) catch null;

        // A store of the URL under way (`openReadFromWriter`).
        if (svc.store) |st| if (req.alt == null) {
            const q = svc.query(req, range);
            switch (try st.readFromWriter(arena, key.*, req.fields, q.select_config, q.now)) {
                .none => {},
                .busy => {
                    const fields = try arena.alloc(Field, 2);
                    fields[0] = json_type[0];
                    fields[1] = .{ .name = "X-Cyclone-Cache", .value = "busy" };
                    return .{ .status = 404, .fields = fields, .body = .{ .bytes = try stringify(arena, .{ .@"error" = "the object is being stored and has no fragment written yet (ATS's ECACHE_DOC_BUSY)" }) } };
                },
                .follow => |f| return svc.fromWriter(arena, req, key, range, f),
            }
        };

        const res = try arena.create(report.ObjectResult);
        res.* = try report.readObject(arena, svc.cache, key, req.target, svc.query(req, range));
        // As `rewriteVector`: a failure here is logged, and the read goes on.
        svc.removeCorrupt(arena, req, key, range, res) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.debug.print("cyclone-d: {s}: removing a corrupt Doc's entry failed: {s}\n", .{ req.target, @errorName(err) }),
        };
        const dropped = try svc.rewriteVector(arena, req, key, range, res);
        const resp = try svc.bodyRead(arena, req, key, range, res);
        errdefer resp.close();
        if (dropped.len == 0) return resp;
        // The alternates dropped, as ATS's read drops them.
        var list: std.ArrayList(u8) = .empty;
        for (dropped, 0..) |d, i| try list.print(arena, "{s}{d}", .{ if (i == 0) "" else ",", d });
        const fields = try arena.alloc(Field, resp.fields.len + 1);
        @memcpy(fields[0..resp.fields.len], resp.fields);
        fields[resp.fields.len] = .{ .name = "X-Cyclone-Dropped", .value = list.items };
        var out = resp;
        out.fields = fields;
        return out;
    }

    /// With a store, for a read that selects (no `alt`): while the
    /// alternate selected has lost its earliest fragment, what ATS's read
    /// does (`Store.readRewrite`): the alternate dropped from the vector,
    /// then the read from the start, which selects again. Returns the
    /// alternates dropped, by the index each had then.
    fn rewriteVector(svc: *Service, arena: std.mem.Allocator, req: Request, key: *const CacheKey, range: ?object.RangeSpec, res: *report.ObjectResult) ![]const usize {
        const st = svc.store orelse return &.{};
        if (req.alt != null) return &.{};
        var dropped: std.ArrayList(usize) = .empty;
        while (dropped.items.len < 64) {
            // ATS opens the read, the earliest fragment's included, before
            // it looks at a range, so an unsatisfiable one drops it too.
            const missing = switch (res.outcome) {
                .read => earliestMissing(res.chain.?),
                .unsatisfiable => try svc.earliestMissingUnranged(arena, req, key, res),
                else => false,
            };
            if (!missing) break;
            const q = svc.query(req, range);
            const done = st.readRewrite(arena, key.*, req.fields, q.select_config, q.now, res.report.selected orelse break) catch |err| {
                std.debug.print("cyclone-d: {s}: the vector rewrite failed: {s}\n", .{ req.target, @errorName(err) });
                break;
            } orelse break;
            try dropped.append(arena, done.dropped);
            res.* = try report.readObject(arena, svc.cache, key, req.target, q);
        }
        return dropped.items;
    }

    /// For an unsatisfiable range: whether the alternate chosen has lost
    /// its earliest fragment, from a read of it without the range.
    fn earliestMissingUnranged(svc: *Service, arena: std.mem.Allocator, req: Request, key: *const CacheKey, res: *const report.ObjectResult) !bool {
        var q = svc.query(req, null);
        q.alt = res.report.selected orelse return false;
        q.select = false;
        const r = try report.readObject(arena, svc.cache, key, req.target, q);
        return r.outcome == .read and earliestMissing(r.chain.?);
    }

    /// With a store, for a read that selects (no `alt`): the entries ATS's
    /// read removes on its way to the head and to the earliest fragment of
    /// the alternate it chose, whose Docs are corrupt (`Probe.corruptAhead`:
    /// `openReadStartHead`, `openReadStartEarliest`), then the object read
    /// again. What is served does not change: ATS probes on to the entry
    /// cyclone's read finds.
    fn removeCorrupt(svc: *Service, arena: std.mem.Allocator, req: Request, key: *const CacheKey, range: ?object.RangeSpec, res: *report.ObjectResult) !void {
        const st = svc.store orelse return;
        if (req.alt != null) return;
        const s = try svc.cache.homeStripe(key);
        const p = try svc.cache.probe(arena, s, key);
        const heads = try p.corruptAhead(arena, key, .head);
        if (heads.len != 0 and try st.removeForRead(s, key.*, heads, .head) != 0)
            res.* = try report.readObject(arena, svc.cache, key, req.target, svc.query(req, range));
        if (res.outcome != .read and res.outcome != .unsatisfiable) return;
        const h = &(res.head orelse return);
        const a = res.report.selected orelse return;
        if (h.alternates.len == 0) return;
        const k = h.alternates[a].object_key;
        // A body in the head has no earliest fragment to read.
        if (k.eql(&h.doc.key)) return;
        const pe = try svc.cache.probe(arena, h.stripe, &k);
        const bad = try pe.corruptAhead(arena, &k, .earliest);
        if (bad.len != 0 and try st.removeForRead(h.stripe, k, bad, .earliest) != 0)
            res.* = try report.readObject(arena, svc.cache, key, req.target, svc.query(req, range));
    }

    /// The probe for the alternate's earliest fragment found nothing
    /// (ATS's `openReadStartEarliest`), as opposed to a later fragment.
    fn earliestMissing(c: object.Chain) bool {
        if (c.fragments.len == 0) return false;
        const f = c.fragments[0];
        return f.index == 0 and f.offset == null and !f.in_head;
    }

    fn bodyRead(svc: *Service, arena: std.mem.Allocator, req: Request, key: *const CacheKey, range: ?object.RangeSpec, res: *report.ObjectResult) !Response {
        switch (res.outcome) {
            .read, .unsatisfiable => {},
            .miss => return jsonErrorCache(arena, 404, "miss", &res.report),
            .no_match => return jsonErrorCache(arena, 404, "no-match", &res.report),
            .no_such_alternate => return jsonErrorCache(arena, 404, "no-such-alternate", &res.report),
            .bad_head, .bad_chain => return jsonErrorCache(arena, 500, "error", &res.report),
        }

        // As ATS answers from the cache (`build_response_from_cache`): the
        // conditionals first, then a range, only on a stored 200 that
        // If-Range lets through.
        const stored = storedResponse(&res.head.?, res.report.selected);
        const code = conditional.evaluate(req.fields, stored.fields, stored.status, stored.received);
        const ranged = range != null and code == 200 and conditional.ifRangeValid(req.fields, stored.fields);
        if (range != null and !ranged) {
            try svc.reread(arena, req, key, res);
            if (res.outcome != .read) return jsonErrorCache(arena, 500, "error", &res.report);
        }
        if (res.outcome == .unsatisfiable) {
            // ATS opened the read (head and earliest fragment) before
            // `do_range_setup_if_necessary` found the range
            // `NOT_SATISFIABLE`; `build_response_from_cache` answers 416
            // with `INTERNAL_CACHE_NOOP`, the read closed unread.
            try svc.touchUnranged(arena, req, key, res);
            const size = report.objectSize(&res.head.?, res.report.selected orelse 0);
            const fields = try arena.alloc(Field, 3);
            fields[0] = .{ .name = "Content-Range", .value = try std.fmt.allocPrint(arena, "bytes */{d}", .{size}) };
            fields[1] = json_type[0];
            fields[2] = .{ .name = "X-Cyclone-Cache", .value = "hit" };
            return .{ .status = 416, .fields = fields, .body = .{ .bytes = try stringify(arena, .{ .@"error" = res.report.error_message.? }) } };
        }
        // What ATS could not open, it would not answer from the cache. A
        // later fragment missing or corrupt it finds only when its body
        // read reaches it: the answer is a hit, cut short there
        // (`Chain.cutAt`), and with a store the reader then removes the
        // earliest fragment's entry, as ATS's does (`openReadReadDone`).
        // A HEAD, a 304 or a 412 reads no body, and removes nothing.
        if (!res.chain.?.complete and res.chain.?.cutAt() == null)
            return jsonErrorCache(arena, 404, "incomplete", &res.report);
        // ATS answers these from a cache read too, opened (the earliest
        // fragment read) and closed: with hit evacuation, the object counts.
        if (code == 304 or code == 412) svc.touch(res);
        switch (code) {
            304 => return notModified(arena, svc.cache.io, res.report.key, res.report.selected, stored.fields),
            412 => return preconditionFailed(arena, svc.cache.io),
            else => return bodyResponse(arena, svc.cache, res, ranged, svc.store == null, if (svc.store != null and req.alt == null and !req.head_method)
                .{ .ctx = svc, .call = truncated }
            else
                null),
        }
    }

    /// An answer from a store under way, as ATS answers from a read from a
    /// writer: its alternate's response, the conditionals and a range
    /// evaluated on it, the body read as the store writes it.
    fn fromWriter(svc: *Service, arena: std.mem.Allocator, req: Request, key: *const CacheKey, range: ?object.RangeSpec, f: store_mod.Follow) !Response {
        const key_text = try std.fmt.allocPrint(arena, "{f}", .{key.*});
        const status: u16 = @intCast(@max(0, f.status));
        const code = conditional.evaluate(req.fields, f.fields, status, f.received);
        const ranged = range != null and code == 200 and conditional.ifRangeValid(req.fields, f.fields);
        // ATS answers these from its read from the writer too, opened
        // (`openReadFromWriter` waits for the writer's first fragment,
        // then `openReadStartEarliest` reads the earliest Doc before
        // `CACHE_EVENT_OPEN_READ`) and closed: with hit evacuation, in
        // phase 0, the earliest fragment is forced (`Reader.close`).
        if (code == 304 or code == 412) svc.touchWriter(key, f);
        switch (code) {
            304 => return notModified(arena, svc.cache.io, key_text, null, f.fields),
            412 => return preconditionFailed(arena, svc.cache.io),
            else => {},
        }
        var br: object.ByteRange = .{ .start = 0, .end = f.body_len };
        if (ranged) br = range.?.resolve(f.body_len) orelse {
            // A 416 the same way (`do_range_setup_if_necessary`, then
            // `build_response_from_cache`'s `NOT_SATISFIABLE` branch:
            // `INTERNAL_CACHE_NOOP`, the read closed unread).
            svc.touchWriter(key, f);
            const fields = try arena.alloc(Field, 3);
            fields[0] = .{ .name = "Content-Range", .value = try std.fmt.allocPrint(arena, "bytes */{d}", .{f.body_len}) };
            fields[1] = json_type[0];
            fields[2] = .{ .name = "X-Cyclone-Cache", .value = "hit" };
            return .{ .status = 416, .fields = fields, .body = .{ .bytes = try stringify(arena, .{ .@"error" = "the range is past the end of the body" }) } };
        };
        var fields: std.ArrayList(Field) = .empty;
        var out_status = status;
        var reason: ?[]const u8 = f.reason;
        for (f.fields) |x| {
            const skip = for (not_copied) |n| {
                if (std.ascii.eqlIgnoreCase(x.name, n)) break true;
            } else false;
            if (!skip) try fields.append(arena, x);
        }
        if (ranged) {
            out_status = 206;
            reason = "Partial Content";
            try fields.append(arena, .{ .name = "Content-Range", .value = try std.fmt.allocPrint(arena, "bytes {d}-{d}/{d}", .{ br.start, br.end - 1, f.body_len }) });
        }
        try fields.append(arena, .{ .name = "X-Cyclone-Cache", .value = "hit" });
        try fields.append(arena, .{ .name = "X-Cyclone-Key", .value = key_text });
        try fields.append(arena, .{ .name = "X-Cyclone-Writer", .value = "following" });
        const reader = try arena.create(follow.Reader);
        reader.* = .init(svc.cache, f.stripe, f.hook, key.*, f.owner, f.earliest, f.body_len, br);
        reader.open() catch |err| {
            reader.close();
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    std.debug.print("cyclone-d: {s}: the read from the store under way failed: {s}\n", .{ req.target, @errorName(err) });
                    const ef = try arena.alloc(Field, 2);
                    ef[0] = json_type[0];
                    ef[1] = .{ .name = "X-Cyclone-Cache", .value = "miss" };
                    return .{ .status = 404, .fields = ef, .body = .{ .bytes = try stringify(arena, .{ .@"error" = "the store being read ended without its first fragment" }) } };
                },
            }
        };
        return .{ .status = out_status, .reason = reason, .fields = fields.items, .body = .{ .stream = .ofFollow(reader) } };
    }

    /// With a store and hit evacuation, a read opened and closed: what ATS's
    /// cache read does for an answer that sends no body.
    fn touch(svc: *Service, res: *report.ObjectResult) void {
        const st = svc.store orelse return;
        if (st.opts.hit_evacuate_percent == 0) return;
        var reader: object.BodyReader = .init(svc.cache, &res.head.?, res.chain.?);
        reader.open() catch {};
        reader.close();
    }

    /// `touch` for an unsatisfiable range: the alternate chosen read
    /// again without the range, for its chain.
    fn touchUnranged(svc: *Service, arena: std.mem.Allocator, req: Request, key: *const CacheKey, res: *const report.ObjectResult) !void {
        const st = svc.store orelse return;
        if (st.opts.hit_evacuate_percent == 0) return;
        var q = svc.query(req, null);
        q.alt = res.report.selected orelse return;
        q.select = false;
        var r = try report.readObject(arena, svc.cache, key, req.target, q);
        if (r.outcome == .read) svc.touch(&r);
    }

    /// With a store and hit evacuation, a read from a store under way
    /// opened and closed, sending nothing: `touch` for `fromWriter`.
    fn touchWriter(svc: *Service, key: *const CacheKey, f: store_mod.Follow) void {
        const st = svc.store orelse return;
        if (st.opts.hit_evacuate_percent == 0) return;
        var reader: follow.Reader = .init(svc.cache, f.stripe, f.hook, key.*, f.owner, f.earliest, f.body_len, .{ .start = 0, .end = 0 });
        reader.open() catch {};
        reader.close();
    }

    /// Reads the alternate already chosen again, without the range.
    fn reread(svc: *Service, arena: std.mem.Allocator, req: Request, key: *const CacheKey, res: *report.ObjectResult) !void {
        var q = svc.query(req, null);
        q.alt = res.report.selected orelse 0;
        q.select = false;
        res.* = try report.readObject(arena, svc.cache, key, req.target, q);
    }
};

/// Streams directory entries as JSON lines, one stripe, segment and bucket
/// after another. Allocates nothing per entry: each line is written into
/// `line`, and segments come from memory or are read into `seg_buf`.
const DirScan = struct {
    cache: *Cache,
    hash_type: hash.HashType,
    targets: []const [2]usize,
    segment_only: ?u64,
    docs: bool,
    heads_only: bool,
    valid_only: bool,
    seg_buf: []u8,

    /// Index into `targets` of the stripe being scanned.
    t: usize = 0,
    /// Segments of that stripe handed out so far.
    segs_done: u64 = 0,
    stripe: ?*Stripe = null,
    seg: ?dir.Segment = null,
    /// The next bucket of `seg` to walk.
    bucket: u64 = 0,
    chain: ?dir.ChainIterator = null,
    chain_bucket: u64 = 0,
    line: [2048]u8 = undefined,
    line_len: usize = 0,
    line_pos: usize = 0,

    fn read(ptr: *anyopaque, dest: []u8) anyerror!usize {
        const self: *DirScan = @ptrCast(@alignCast(ptr));
        while (self.line_pos == self.line_len) {
            if (!try self.nextLine()) return 0;
        }
        const n = @min(dest.len, self.line_len - self.line_pos);
        @memcpy(dest[0..n], self.line[self.line_pos..][0..n]);
        self.line_pos += n;
        return n;
    }

    /// Writes the next entry into `line`; false at the end.
    fn nextLine(self: *DirScan) !bool {
        while (true) {
            if (self.chain) |*it| {
                if (it.next()) |link| {
                    const s = self.stripe.?;
                    if (link.dir.isEmpty()) continue;
                    if (self.heads_only and !link.dir.head()) continue;
                    if (self.valid_only and !dir.entryValid(s, link.dir)) continue;
                    const e = try report.dirEntry(self.cache.io, s, self.hash_type, self.targets[self.t][0], self.seg.?.index, self.chain_bucket, link, self.docs);
                    var w: Io.Writer = .fixed(&self.line);
                    try std.json.Stringify.value(e, .{}, &w);
                    try w.writeByte('\n');
                    self.line_len = w.end;
                    self.line_pos = 0;
                    return true;
                }
                self.chain = null;
            }
            if (self.seg) |*seg| {
                if (self.bucket < seg.buckets) {
                    self.chain = seg.chain(self.bucket);
                    self.chain_bucket = self.bucket;
                    self.bucket += 1;
                    continue;
                }
                self.seg = null;
            }
            if (!try self.nextSegment()) return false;
        }
    }

    fn nextSegment(self: *DirScan) !bool {
        while (self.t < self.targets.len) {
            const t = self.targets[self.t];
            const s = try self.cache.stripe(t[0], t[1]);
            const segments = s.geometry.segments;
            var index: ?u64 = null;
            if (s.chosen != null) {
                if (self.segment_only) |only| {
                    if (self.segs_done == 0 and only < segments) index = only;
                } else if (self.segs_done < segments) {
                    index = self.segs_done;
                }
            }
            if (index) |i| {
                self.segs_done += 1;
                self.stripe = s;
                self.seg = try dir.Segment.get(self.cache.io, s, i, self.seg_buf);
                self.bucket = 0;
                return true;
            }
            self.t += 1;
            self.segs_done = 0;
        }
        return false;
    }
};

fn noSuchStripe(arena: std.mem.Allocator, which: [2]usize) !Response {
    return jsonError(arena, 404, "no stripe {d}:{d} (see /v1/stripes)", .{ which[0], which[1] });
}

const Stored = struct {
    fields: []const Field,
    status: u16,
    /// When ATS received the response (seconds).
    received: i64,
};

/// The stored response of alternate `alt` (a non-HTTP object: none, 200).
fn storedResponse(head: *const object.Head, alt: ?usize) Stored {
    const i = alt orelse return .{ .fields = &.{}, .status = 200, .received = 0 };
    const a = head.alternates[i];
    const resp = a.response orelse return .{ .fields = &.{}, .status = 200, .received = a.response_received_time };
    return .{ .fields = resp.fields, .status = @intCast(@max(0, resp.status)), .received = a.response_received_time };
}

/// A 304 as ATS builds it: a new Date, and the stored ETag,
/// Content-Location, Expires, Cache-Control and Vary (duplicates joined).
/// A 412 as ATS answers one from the cache (`build_response_from_cache`,
/// `build_response`): `build_base_response`, a status, reason and Date
/// only, and no body.
fn preconditionFailed(arena: std.mem.Allocator, io: Io) !Response {
    const fields = try arena.alloc(Field, 2);
    const date = try arena.create([29]u8);
    fields[0] = .{ .name = "Date", .value = conditional.formatDate(date, Io.Clock.real.now(io).toSeconds()) };
    fields[1] = .{ .name = "X-Cyclone-Cache", .value = "hit" };
    return .{ .status = 412, .reason = "Precondition Failed", .fields = fields, .body = .empty };
}

fn notModified(arena: std.mem.Allocator, io: Io, key: []const u8, alt: ?usize, stored: []const Field) !Response {
    var fields: std.ArrayList(Field) = .empty;
    const date = try arena.create([29]u8);
    try fields.append(arena, .{ .name = "Date", .value = conditional.formatDate(date, Io.Clock.real.now(io).toSeconds()) });
    for (conditional.not_modified_fields) |name| {
        var value: std.ArrayList(u8) = .empty;
        var found = false;
        for (stored) |f| if (std.ascii.eqlIgnoreCase(f.name, name)) {
            if (found) try value.appendSlice(arena, ", ");
            try value.appendSlice(arena, f.value);
            found = true;
        };
        if (found) try fields.append(arena, .{ .name = name, .value = value.items });
    }
    try fields.append(arena, .{ .name = "X-Cyclone-Cache", .value = "hit" });
    try fields.append(arena, .{ .name = "X-Cyclone-Key", .value = key });
    if (alt) |i| try fields.append(arena, .{ .name = "X-Cyclone-Alternate", .value = try std.fmt.allocPrint(arena, "{d}", .{i}) });
    return .{ .status = 304, .reason = "Not Modified", .fields = fields.items };
}

/// Hop-by-hop fields and those the transport sets: not copied from the
/// stored response.
const not_copied = [_][]const u8{
    "Connection",     "Keep-Alive",    "Proxy-Connection", "Transfer-Encoding", "TE", "Trailer", "Upgrade",
    "Content-Length", "Content-Range",
};

/// `extents`: the body may be sent from the span unread (no store).
/// `BodyReader.on_truncated` with a store: the earliest fragment's entry
/// removed (`Store.removeForRead`, `.truncated`).
fn truncated(ctx: *anyopaque, stripe: *Stripe, e: object.Fragment) void {
    const svc: *Service = @ptrCast(@alignCast(ctx));
    const st = svc.store orelse return;
    const entry: cache_mod.Candidate = .{ .index = 0, .dir = e.dir.?, .offset = e.offset.?, .valid = true, .mark = e.mark, .agg_valid = true };
    _ = st.removeForRead(stripe, e.key, &.{entry}, .truncated) catch |err|
        std.debug.print("cyclone-d: removing the earliest fragment's entry failed: {s}\n", .{@errorName(err)});
}

fn bodyResponse(arena: std.mem.Allocator, cache: *Cache, res: *report.ObjectResult, ranged: bool, extents: bool, on_truncated: ?object.BodyReader.Truncated) !Response {
    const r = &res.report;
    const head = &res.head.?;
    const c = res.chain.?;
    const cut = c.cutAt();
    if (!c.complete and cut == null) return jsonErrorCache(arena, 404, "incomplete", r);

    var fields: std.ArrayList(Field) = .empty;
    var status: u16 = 200;
    var reason: ?[]const u8 = null;
    if (c.alternate) |i| if (head.alternates[i].response) |resp| {
        status = @intCast(@max(0, resp.status));
        reason = resp.reason;
        for (resp.fields) |f| {
            const skip = for (not_copied) |n| {
                if (std.ascii.eqlIgnoreCase(f.name, n)) break true;
            } else false;
            if (!skip) try fields.append(arena, f);
        }
    };
    if (ranged) {
        status = 206;
        reason = "Partial Content";
        try fields.append(arena, .{
            .name = "Content-Range",
            .value = try std.fmt.allocPrint(arena, "bytes {d}-{d}/{d}", .{ c.range.start, c.range.end - 1, c.object_size }),
        });
    }
    try fields.append(arena, .{ .name = "X-Cyclone-Cache", .value = "hit" });
    try fields.append(arena, .{ .name = "X-Cyclone-Key", .value = r.key });
    if (c.alternate) |i| try fields.append(arena, .{ .name = "X-Cyclone-Alternate", .value = try std.fmt.allocPrint(arena, "{d}", .{i}) });
    if (!c.complete) if (cut) |at| try fields.append(arena, .{ .name = "X-Cyclone-Cut", .value = try std.fmt.allocPrint(arena, "{d}", .{at}) });

    const reader = try arena.create(object.BodyReader);
    reader.* = .init(cache, head, c);
    reader.on_truncated = on_truncated;
    // With a writer, the earliest fragment read and held now, as ATS's
    // open read does before it answers: if the writer reached it
    // meanwhile, a miss.
    reader.open() catch |err| {
        reader.close();
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return jsonErrorCache(arena, 404, "miss", r),
        }
    };
    return .{ .status = status, .reason = reason, .fields = fields.items, .body = .{ .stream = .ofBody(reader, extents) } };
}

fn parseKey(hash_type: @import("hash.zig").HashType, text: []const u8, key_only: bool) ?CacheKey {
    if (text.len == hash_type.keyLen() * 2) {
        if (CacheKey.parseHex(hash_type, text)) |k| return k else |_| {}
    }
    if (key_only) return null;
    return url_mod.cacheKey(text, hash_type, .{}) catch null;
}

fn first(fields: []const Field, name: []const u8) ?[]const u8 {
    for (fields) |f| if (std.ascii.eqlIgnoreCase(f.name, name)) return f.value;
    return null;
}

fn stringify(arena: std.mem.Allocator, value: anytype) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    return out.written();
}

const json_type = [_]Field{.{ .name = "Content-Type", .value = "application/json" }};

fn json(arena: std.mem.Allocator, status: u16, value: anytype) !Response {
    return .{ .status = status, .fields = &json_type, .body = .{ .bytes = try stringify(arena, value) } };
}

fn jsonError(arena: std.mem.Allocator, status: u16, comptime fmt: []const u8, args: anytype) !Response {
    return json(arena, status, .{ .@"error" = try std.fmt.allocPrint(arena, fmt, args) });
}

/// A body request that cannot be served from the cache: the object report
/// says why, and X-Cyclone-Cache names the reason.
fn jsonErrorCache(arena: std.mem.Allocator, status: u16, why: []const u8, r: *const report.ObjectReport) !Response {
    const fields = try arena.alloc(Field, 2);
    fields[0] = json_type[0];
    fields[1] = .{ .name = "X-Cyclone-Cache", .value = why };
    return .{ .status = status, .fields = fields, .body = .{ .bytes = try stringify(arena, r.*) } };
}
