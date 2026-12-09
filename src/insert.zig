//! Inserting objects into a cache offline, laid out as ATS's own writer
//! leaves them (PLAN.md, Phase 4 step 2).
//!
//! An object becomes Docs (`plan`): data fragments first, each filed under
//! its own key, then the vector Doc filed under the URL's key; a body that
//! fits one fragment rides in the vector Doc instead. The Docs go into
//! aggregation buffers of at most `agg_size` bytes, written at the stripe's
//! `write_pos` one after another (`Writer`), and each Doc's directory entry
//! is inserted once its buffer is written, as ATS does after its write
//! completes. The directories themselves are written by the caller, as for
//! `cyc-delete` (see `dir_edit.zig`), after the Docs are on the device.
//!
//! Not supported, and refused: a stripe that has wrapped (overwriting the
//! previous lap's data would need ATS's evacuation), and a write that would
//! reach the stripe's end.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const CacheKey = @import("key.zig").CacheKey;
const Cache = @import("cache.zig").Cache;
const Stripe = @import("stripe.zig").Stripe;
const Directory = @import("dir_edit.zig").Directory;
const dir_fmt = @import("format/dir.zig");
const doc_fmt = @import("format/doc.zig");
const stripe_fmt = @import("format/stripe.zig");
const http = @import("format/http.zig");
const marshal = @import("format/marshal.zig");

/// `AGG_SIZE` (AggregateWriteBuffer.h): the largest aggregation write.
pub const agg_size: u64 = 4 * 1024 * 1024;
/// `DEFAULT_TARGET_FRAGMENT_SIZE` (`proxy.config.cache.target_fragment_size`).
pub const default_target_fragment_size: u32 = 1048576;

/// Whether C `char` is signed, which `Doc::calculate_checksum` depends on:
/// unsigned on ARM and PowerPC, signed on x86.
const default_signed_char = switch (builtin.cpu.arch) {
    .arm, .armeb, .aarch64, .aarch64_be, .powerpc, .powerpc64, .powerpc64le => false,
    else => true,
};

pub const Options = struct {
    /// `proxy.config.cache.target_fragment_size`, Doc included.
    target_fragment_size: u32 = default_target_fragment_size,
    /// `proxy.config.cache.enable_checksum`.
    checksum: bool = false,
    signed_char: bool = default_signed_char,
    marshal: marshal.Options = .{},
    /// For the negative controls of tools/fixture/check-insert.sh only.
    fault: Fault = .none,
};

/// Mistakes made on purpose, to show the checks would catch them
/// (`CYCLONE_INSERT_FAULT` in cyc-insert).
pub const Fault = enum {
    none,
    /// Docs written and filed, but `write_pos` not moved past them. Use
    /// with one small object only: a second buffer would land on the first.
    no_advance,
    /// Docs with a `write_serial` above the header's.
    write_serial,
    /// Docs written and synced, then no directory: an insert cut short.
    /// The cache must be as before, but for what the Docs overwrote.
    no_directory,
    /// A wrap that keeps phase and cycle.
    wrap_keeping_phase,
    /// A full segment purges the heads after those ATS purges.
    purge_shifted,
    /// `no_directory` after a run the run-length limit would refuse: a
    /// crash after most of a lap written without a sync, for which ATS's
    /// recovery clears the stripe or more than the run.
    long_run_no_directory,
    /// cyclone-d: the process ends in its first directory sync, after the
    /// header and entries are written and before the footer, as a crash
    /// there would leave the copy (`store.zig`).
    crash_in_sync,
    /// cyclone-d: `agg_pos` not moved before a buffer is written, so a
    /// reader overlapping the write passes its check (check 19's control).
    no_write_limit,
    /// cyclone-d: a periodic sync writes the directory as it is when the
    /// write starts, not the copy it took (check 18's control).
    sync_live_directory,
};

/// `EVACUATION_SIZE` (PreservationTable.h): what ATS evacuates ahead of a
/// write, and what its recovery clears past the last Doc it accepts.
pub const evacuation_size: u64 = 2 * agg_size;

/// How far short of a whole lap a run must stop. ATS's recovery clears
/// entries up to `EVACUATION_SIZE` past the last Doc of an interrupted run,
/// and clears the whole stripe when that end lands within another
/// `EVACUATION_SIZE` behind the `write_pos` on disk
/// (`handle_recover_from_data`, `Ldone`); one more buffer for the last
/// write.
pub const run_margin: u64 = 2 * evacuation_size + agg_size;

/// One Doc to write and the entry it is filed under.
pub const Piece = struct {
    /// The whole Doc, `len` bytes. `sync_serial`, `write_serial` and the
    /// checksum are filled in when it is copied to a buffer.
    bytes: []u8,
    dir_key: CacheKey,
    head: bool,
};

pub const Plan = struct {
    pieces: []Piece,
    /// The alternate as written in the vector.
    alternate: http.Alternate,
};

/// Data bytes per fragment: `target_fragment_size` in CacheWrite.cc.
pub fn fragmentSize(opts: Options) u64 {
    return opts.target_fragment_size - doc_fmt.headerLen(.md5);
}

/// `MAX_FRAG_SIZE` (StripeSM.h): the most data one Doc can carry.
pub const max_frag_size: u64 = agg_size - 72;

/// Splits a body of `n` bytes into data fragments. ATS's own split depends
/// on how the body arrived (`CacheVC::openWriteMain` writes a fragment
/// when enough is buffered, `openWriteClose` the rest); this fixed rule
/// reproduces the fixture's four multi-fragment objects: a full fragment
/// while more than a fragment and a quarter is still to come, then the rest
/// in one (in pieces of `MAX_FRAG_SIZE`, as `openWriteClose` writes them).
/// No fragments means the body rides in the vector Doc: ATS writes the rest
/// with the vector when no fragment was written before close and the rest
/// is not over `MAX_FRAG_SIZE`.
pub fn split(arena: std.mem.Allocator, n: u64, opts: Options) ![]u64 {
    const f = fragmentSize(opts);
    var out: std.ArrayList(u64) = .empty;
    var rest = n;
    while (rest > f + f / 4) : (rest -= f) try out.append(arena, f);
    if (out.items.len == 0 and rest <= max_frag_size) return out.items;
    while (rest > max_frag_size) : (rest -= max_frag_size) try out.append(arena, max_frag_size);
    try out.append(arena, rest);
    return out.items;
}

/// The Docs of one object: `alt` (request, response and times) with body
/// `body`, filed under `first_key`, its data keyed from `earliest_key`.
pub fn plan(arena: std.mem.Allocator, first_key: CacheKey, earliest_key: CacheKey, alt: http.Alternate, body: []const u8, opts: Options) !Plan {
    if (body.len == 0) return error.EmptyBody;
    const frags = try split(arena, body.len, opts);
    const offsets = try arena.alloc(u64, if (frags.len == 0) 0 else frags.len - 1);
    var pos: u64 = 0;
    for (frags[0..offsets.len], offsets) |f, *o| {
        pos += f;
        o.* = pos;
    }

    var a = alt;
    a.id = -1;
    a.rid = -1;
    a.object_key = earliest_key;
    a.object_size = @intCast(body.len);
    a.frag_offsets = offsets;
    const vector = try marshal.encodeVector(arena, &.{a}, opts.marshal);

    const dl = doc_fmt.headerLen(.md5);
    var pieces: std.ArrayList(Piece) = .empty;
    var key = earliest_key;
    var at: u64 = 0;
    for (frags, 0..) |f, i| {
        const bytes = try arena.alloc(u8, dl + f);
        // ATS writes the bytes received so far as a data fragment's
        // total_len; here, the body through this fragment.
        docHeader(first_key, key, 0, at + f).encode(bytes);
        @memcpy(bytes[dl..], body[at..][0..f]);
        try pieces.append(arena, .{ .bytes = bytes, .dir_key = key, .head = i == 0 });
        at += f;
        key = key.next();
    }

    // The vector Doc: alone, keyed just before the earliest key; or with
    // the whole body, keyed with it (`update_document_key`).
    const single = frags.len == 0;
    const data: u64 = if (single) body.len else 0;
    const bytes = try arena.alloc(u8, dl + vector.len + data);
    docHeader(first_key, if (single) earliest_key else earliest_key.prev(), @intCast(vector.len), body.len).encode(bytes);
    @memcpy(bytes[dl..][0..vector.len], vector);
    if (single) @memcpy(bytes[dl + vector.len ..], body);
    try pieces.append(arena, .{ .bytes = bytes, .dir_key = first_key, .head = true });
    return .{ .pieces = pieces.items, .alternate = a };
}

/// `init_document`: everything but the serials, which the aggregator sets.
fn docHeader(first_key: CacheKey, key: CacheKey, hlen: u32, total_len: u64) doc_fmt.Doc {
    return .{
        .magic = doc_fmt.magic,
        .len = 0,
        .total_len = total_len,
        .first_key = first_key,
        .key = key,
        .hlen = hlen,
        .doc_type = .http,
        .v_major = stripe_fmt.db_version.major,
        .v_minor = stripe_fmt.db_version.minor,
        .unused = 0,
        .sync_serial = 0,
        .write_serial = 0,
        .pinned = 0,
        .checksum = doc_fmt.no_checksum,
    };
}

/// `rand_CacheKey`, redrawn while its tag equals `first_key`'s, as
/// `Cache::open_write` does: a vector Doc filed under `first_key` must not
/// be mistaken for the earliest fragment.
pub fn randomEarliestKey(io: Io, first_key: CacheKey) CacheKey {
    var k: CacheKey = .{ .hash_type = first_key.hash_type };
    const tag_mask: u32 = (1 << dir_fmt.tag_bits) - 1;
    while (true) {
        io.random(k.bytes[0..16]);
        if (k.slice32(2) & tag_mask != first_key.slice32(2) & tag_mask) return k;
    }
}

/// One stripe's aggregation buffer and the entries waiting for it.
const Pending = struct {
    /// Where the Doc starts in the buffer.
    at: u64,
    approx: u64,
    dir_key: CacheKey,
    head: bool,
};

/// Where the next Doc would go if everything reserved so far were written:
/// the stripe's `write_pos`, the bytes in its current buffer, how far the
/// run has come from where it began (the gap left at the stripe's end by a
/// wrap included), and the wraps.
const Cursor = struct { write_pos: u64, pos: u64, covered: u64 = 0, wraps: u32 = 0 };

/// Test hook for `cyclone-d` (`CYCLONE_WRITE_PAUSE`, check 19): each
/// buffer, once written and before `write_pos` moves past it and its
/// entries are filed, waits while this file exists.
pub var write_pause: ?[]const u8 = null;

/// Waits while `path` exists (at most a minute), logging it.
pub fn pauseWhile(io: Io, path: []const u8, what: []const u8) void {
    Io.Dir.cwd().access(io, path, .{}) catch return;
    std.debug.print("cyclone-d: {s} paused while {s} exists\n", .{ what, path });
    for (0..600) |_| {
        Io.Dir.cwd().access(io, path, .{}) catch break;
        io.sleep(.fromMilliseconds(100), .awake) catch break;
    }
    std.debug.print("cyclone-d: {s} resumed\n", .{what});
}

pub const StripeWrite = struct {
    stripe: *Stripe,
    dir: *Directory,
    file: Io.File,
    buf: []u8,
    pos: u64 = 0,
    pending: std.ArrayList(Pending) = .empty,
    /// `write_pos` before this run, and the bytes written since.
    first_write_pos: u64,
    written: u64 = 0,
    docs: u64 = 0,
    flushes: u64 = 0,
    wraps: u32 = 0,
};

pub const Writer = struct {
    gpa: std.mem.Allocator,
    io: Io,
    opts: Options,
    /// Whether `reserve` checks the next sync's copy. cyclone-d's store
    /// checks that as it syncs, where a sync may be under way.
    check_sync_target: bool = true,
    /// Each allocated on its own, so pointers to it stay valid.
    stripes: std.AutoArrayHashMapUnmanaged(*Stripe, *StripeWrite) = .empty,
    /// What `reserve` has accepted so far, by stripe.
    cursors: std.AutoHashMapUnmanaged(*Stripe, Cursor) = .empty,

    pub fn deinit(self: *Writer) void {
        for (self.stripes.values()) |w| {
            w.file.close(self.io);
            self.gpa.free(w.buf);
            w.pending.deinit(self.gpa);
            self.gpa.destroy(w);
        }
        self.stripes.deinit(self.gpa);
        self.cursors.deinit(self.gpa);
        self.* = undefined;
    }

    /// Checks, before anything is changed, that all of `pieces` can be
    /// written to `s` after everything reserved before them, packed and
    /// wrapped as `add` does: the stripe's next sync would not overwrite the
    /// directory copy in use, every Doc fits an aggregation buffer, the run
    /// stays `run_margin` short of a whole lap, and no valid pinned entry
    /// lies in what it overwrites or the `EVACUATION_SIZE` after (ATS would
    /// evacuate those; this does not). Records them only when all hold.
    pub fn reserve(self: *Writer, s: *Stripe, dir: *const Directory, pieces: []const Piece) !void {
        const h = dir.header();
        if (self.check_sync_target) _ = try dir.syncTarget();
        const g = s.geometry;
        const end = g.skip + g.len;
        const lap = end - g.start;
        const from: u64 = @intCast(h.write_pos);
        var c = self.cursors.get(s) orelse Cursor{ .write_pos = from, .pos = 0 };
        for (pieces) |p| {
            const approx = dir_fmt.roundToApproxSize(p.bytes.len, h.sector_size);
            if (approx > agg_size) return error.FragmentTooLarge;
            if (c.pos + approx > agg_size) {
                c.write_pos += c.pos;
                c.covered += c.pos;
                c.pos = 0;
            }
            if (c.write_pos + c.pos + approx > end) {
                c.covered += end - c.write_pos;
                c.write_pos = g.start;
                c.pos = 0;
                c.wraps += 1;
            }
            c.pos += approx;
            if (self.opts.fault != .long_run_no_directory and c.covered + c.pos + run_margin > lap) return error.RunTooLong;
        }
        // What the run overwrites, and the evacuation window after it.
        const overwrites = c.covered + c.pos + evacuation_size;
        const first_end = @min(end, from + overwrites);
        if (dir.pinnedIn(from, first_end) != null) return error.PinnedInRange;
        if (from + overwrites > end and dir.pinnedIn(g.start, g.start + (from + overwrites - end)) != null) return error.PinnedInRange;
        try self.cursors.put(self.gpa, s, c);
    }

    /// How far the pieces reserved for `s` reach past the stripe's
    /// `write_pos` when the reservation began, any gap left by a wrap
    /// included; 0 when nothing is reserved.
    pub fn reach(self: *const Writer, s: *Stripe) u64 {
        const c = self.cursors.get(s) orelse return 0;
        return c.covered + c.pos;
    }

    /// Forgets what was reserved for `s`, so the next `reserve` starts from
    /// its header as it is then. For a writer that keeps going after a
    /// flush (cyclone-d), where `write_pos` has moved since.
    pub fn forget(self: *Writer, s: *Stripe) void {
        _ = self.cursors.remove(s);
    }

    /// Opens `dir`'s stripe for writing. Call `reserve` first.
    pub fn begin(self: *Writer, s: *Stripe, dir: *Directory) !*StripeWrite {
        if (self.stripes.get(s)) |w| return w;
        const h = dir.header();
        const file = try Io.Dir.cwd().openFile(self.io, s.span.path, .{ .mode = .read_write });
        errdefer file.close(self.io);
        const buf = try self.gpa.alloc(u8, agg_size);
        errdefer self.gpa.free(buf);
        @memset(buf, 0);
        const w = try self.gpa.create(StripeWrite);
        errdefer self.gpa.destroy(w);
        w.* = .{ .stripe = s, .dir = dir, .file = file, .buf = buf, .first_write_pos = @intCast(h.write_pos) };
        try self.stripes.put(self.gpa, s, w);
        return w;
    }

    /// Copies a Doc into the stripe's buffer (`_copy_writer_to_aggregation`).
    /// As `aggregate_pending_writes` and `aggWrite` do, the buffer is written
    /// first if the Doc would not fit it, or would not fit before the
    /// stripe's end; in that case writing then starts over at the stripe's
    /// start (`agg_wrap`).
    pub fn add(self: *Writer, w: *StripeWrite, piece: Piece) !void {
        var h = w.dir.header();
        const len = piece.bytes.len;
        const approx = dir_fmt.roundToApproxSize(len, h.sector_size);
        if (approx > agg_size) return error.FragmentTooLarge;
        const g = w.stripe.geometry;
        if (w.pos + approx > agg_size) {
            try self.flush(w);
            h = w.dir.header();
        }
        if (@as(u64, @intCast(h.write_pos)) + w.pos + approx > g.skip + g.len) {
            try self.flush(w);
            lockLive(w);
            defer unlockLive(w);
            try w.dir.wrap(self.opts.fault == .wrap_keeping_phase);
            w.wraps += 1;
            h = w.dir.header();
        }

        const out = w.buf[@intCast(w.pos)..][0..len];
        @memcpy(out, piece.bytes);
        var d = doc_fmt.Doc.decode(.md5, out);
        d.len = @intCast(len);
        d.sync_serial = h.sync_serial;
        d.write_serial = h.write_serial +% @as(u32, if (self.opts.fault == .write_serial) 2 else 0);
        d.encode(out);
        if (self.opts.checksum) {
            d.checksum = doc_fmt.checksum(.md5, out, self.opts.signed_char);
            d.encode(out);
        }
        try w.pending.append(self.gpa, .{ .at = w.pos, .approx = approx, .dir_key = piece.dir_key, .head = piece.head });
        w.pos += approx;
        w.docs += 1;
    }

    /// Writes the buffer at `write_pos` (`flush_aggregate_write_buffer`),
    /// advances the header, and inserts the entries of the Docs in it.
    /// On a stripe cyclone-d serves, readers see `agg_pos` moved past the
    /// buffer before it is written (`setWriteLimit`), and the entries once
    /// it is; the write itself is outside the stripe's lock.
    pub fn flush(self: *Writer, w: *StripeWrite) !void {
        if (w.pos == 0) return;
        const h = w.dir.header();
        const at: u64 = @intCast(h.write_pos);
        if (self.opts.fault != .no_advance and self.opts.fault != .no_write_limit) {
            lockLive(w);
            defer unlockLive(w);
            w.dir.setWriteLimit(w.pos);
        }
        try w.file.writePositionalAll(self.io, w.buf[0..@intCast(w.pos)], at);
        if (write_pause) |p| pauseWhile(self.io, p, "write");
        lockLive(w);
        defer unlockLive(w);
        if (self.opts.fault != .no_advance) w.dir.advance(w.pos);
        const g = w.stripe.geometry;
        const purged = w.dir.purged;
        defer if (w.dir.purged != purged) {
            // ATS's warning, from `freelist_clean`.
            std.debug.print("cyclone: cache directory overflow on '{s}', purging: {d} heads purged\n", .{ w.stripe.span.path, w.dir.purged - purged });
        };
        for (w.pending.items) |p| {
            var e: dir_fmt.Dir = .empty;
            // `offset_to_vol_offset`: 512-byte blocks from the content
            // start, plus one.
            e.setOffset((at + p.at - g.start) / dir_fmt.cache_block_size + 1);
            e.setApproxSize(p.approx);
            e.setPhase(@intCast(h.phase & 1));
            e.setHead(p.head);
            e.setPinned(false);
            w.dir.purge_shifted = self.opts.fault == .purge_shifted;
            try w.dir.insert(dir_fmt.Slot.of(&p.dir_key, g.segments, g.buckets), e);
        }
        w.pending.clearRetainingCapacity();
        w.written += w.pos;
        w.flushes += 1;
        @memset(w.buf[0..@intCast(w.pos)], 0);
        w.pos = 0;
    }

    /// The stripe's reader lock when cyclone-d serves it: readers take
    /// the header and walk buckets under it. The writer alone changes the
    /// directory, so it reads it without the lock.
    fn lockLive(w: *StripeWrite) void {
        if (w.stripe.live) |l| l.lock.lockUncancelable(l.io);
    }

    fn unlockLive(w: *StripeWrite) void {
        if (w.stripe.live) |l| l.lock.unlock(l.io);
    }

    /// Writes every buffer and syncs the spans written, so the Docs are on
    /// the device before any directory points at them.
    pub fn finish(self: *Writer) !void {
        for (self.stripes.values()) |w| try self.flush(w);
        for (self.stripes.values()) |w| try w.file.sync(self.io);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "fragments split as the fixture's objects are" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualSlices(u64, &.{ 1048504, 1048504, 1052819 }, try split(a, 3149827, .{}));
    try testing.expectEqualSlices(u64, &.{ 1048504, 1048504, 1061017 }, try split(a, 3158025, .{}));
    const huge = try split(a, 9441283, .{});
    try testing.expectEqual(9, huge.len);
    try testing.expectEqual(1053251, huge[8]);
    // Up to a fragment and a quarter rides in the vector Doc.
    try testing.expectEqual(0, (try split(a, 1374, .{})).len);
    try testing.expectEqual(0, (try split(a, 1048504 + 262126, .{})).len);
    try testing.expectEqualSlices(u64, &.{ 1048504, 262127 }, try split(a, 1048504 + 262127, .{}));
}

fn testAlternate() http.Alternate {
    return .{
        .magic = 0,
        .id = 0,
        .rid = 0,
        .object_key = .{ .hash_type = .md5 },
        .object_size = 0,
        .request_sent_time = 1700000000,
        .response_received_time = 1700000001,
        .frag_offsets = &.{},
        .request = .{
            .polarity = .request,
            .version_major = 1,
            .version_minor = 1,
            .method = "GET",
            .url = .{ .scheme = "http", .host = "example.com", .path = "a" },
            .fields = &.{.{ .name = "Host", .value = "example.com" }},
        },
        .response = .{
            .polarity = .response,
            .version_major = 1,
            .version_minor = 1,
            .status = 200,
            .reason = "OK",
            .has_reason = true,
            .fields = &.{.{ .name = "Cache-Control", .value = "max-age=60" }},
        },
        .wks_identity = null,
        .marshal_len = 0,
    };
}

test "a small body rides in the vector Doc, keyed with the earliest key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try CacheKey.parseHex(.md5, "82a0ff8bdca282d3df6360b2b143c908");
    const earliest = try CacheKey.parseHex(.md5, "56802d3541088ab8d10ee0cf50a755f4");
    const p = try plan(a, first, earliest, testAlternate(), "hello", .{});
    try testing.expectEqual(1, p.pieces.len);
    const d = doc_fmt.Doc.decode(.md5, p.pieces[0].bytes);
    try testing.expect(d.key.eql(&earliest));
    try testing.expect(d.first_key.eql(&first));
    try testing.expectEqual(5, d.total_len);
    try testing.expectEqual(5, p.pieces[0].bytes.len - 72 - d.hlen);
    try testing.expect(p.pieces[0].dir_key.eql(&first));
    try testing.expect(p.pieces[0].head);
    // The vector decodes to the alternate, with its object key and size.
    const alts = try http.decodeVector(a, p.pieces[0].bytes[72..][0..d.hlen], .md5, true);
    try testing.expectEqual(1, alts.len);
    try testing.expect(alts[0].object_key.eql(&earliest));
    try testing.expectEqual(5, alts[0].object_size);
    try testing.expectEqual(-1, alts[0].id);
    try testing.expectEqualStrings("hello", p.pieces[0].bytes[72 + d.hlen ..]);
}

test "a large body: data fragments keyed in a chain, then the vector alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try CacheKey.parseHex(.md5, "6117b096ce440d4367364eb2c033047a");
    const earliest = try CacheKey.parseHex(.md5, "41ee2d64af0fd23db183b2a4cc84226d");
    const body = try a.alloc(u8, 3149827);
    for (body, 0..) |*b, i| b.* = @truncate(i);
    const p = try plan(a, first, earliest, testAlternate(), body, .{});
    try testing.expectEqual(4, p.pieces.len);
    // The keys ATS gave /large/1's fragments and vector Doc.
    const want = [_][]const u8{ "41ee2d64af0fd23db183b2a4cc84226d", "ed2257164da0125773611870a8539163", "95e8e54b0507ac338adacafcfa5dd547", "2f98889600e3ae5400250bdf295c5798" };
    for (p.pieces, want, 0..) |piece, hex, i| {
        const k = try CacheKey.parseHex(.md5, hex);
        const d = doc_fmt.Doc.decode(.md5, piece.bytes);
        try testing.expect(d.key.eql(&k));
        try testing.expect(d.first_key.eql(&first));
        try testing.expectEqual(i == 0 or i == 3, piece.head);
        try testing.expect(piece.dir_key.eql(if (i == 3) &first else &k));
    }
    try testing.expectEqualSlices(u64, &.{ 1048504, 2097008 }, p.alternate.frag_offsets);
    const v = doc_fmt.Doc.decode(.md5, p.pieces[3].bytes);
    try testing.expectEqual(0, p.pieces[3].bytes.len - 72 - v.hlen);
    try testing.expectEqual(3149827, v.total_len);
    try testing.expectEqualSlices(u8, body[1048504..][0..100], p.pieces[1].bytes[72..][0..100]);
}

test "a fragment over MAX_FRAG_SIZE is written in pieces" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // With 3.5 MB fragments, a fragment and a quarter exceeds MAX_FRAG_SIZE.
    const opts: Options = .{ .target_fragment_size = 3584 * 1024 };
    const f = fragmentSize(opts);
    try testing.expect(f + f / 4 > max_frag_size);
    try testing.expectEqualSlices(u64, &.{ max_frag_size, f + f / 4 - max_frag_size }, try split(a, f + f / 4, opts));
    try testing.expectEqualSlices(u64, &.{ f, max_frag_size, 10 }, try split(a, f + max_frag_size + 10, opts));
    // Up to MAX_FRAG_SIZE rides in the vector Doc.
    try testing.expectEqual(0, (try split(a, max_frag_size, opts)).len);
}

test "an empty body is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const k: CacheKey = .{ .hash_type = .md5 };
    try testing.expectError(error.EmptyBody, plan(arena.allocator(), k, k, testAlternate(), "", .{}));
}
