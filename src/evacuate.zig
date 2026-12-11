//! Evacuating pinned objects ahead of the write position, as ATS's writer
//! does (`PreservationTable` in PreservationTable.cc; `evac_range`,
//! `evacuateDocReadDone`, `evacuate_fragments` and
//! `_copy_evacuator_to_aggregation` in StripeSM.cc; `evacuateDocDone` and
//! `evacuateReadHead` in CacheEvacuateDocVC.cc; the lookaside in
//! CacheDir.cc).
//!
//! The preservation table lives in memory only. Offline its one source is
//! `scan_for_pinned_documents`, with `proxy.config.cache.permit.pinning`:
//! pinned head entries a little ahead of the write position, scanned when
//! the stripe is opened (`handle_recover_write_dir`), after a buffer is
//! written once the write position nears `scan_pos` (`aggWriteDone`), and
//! at a wrap. Before each aggregation write (`aggWrite`) the Docs of the
//! table's blocks in the space to be written and `EVACUATION_SIZE` after it
//! are read and written again with the next buffers:
//!
//! - a vector (a head whose tag is its Doc's `first_key`'s) is filed over
//!   its old entry (`Directory::overwrite`, `must_overwrite`);
//! - an earliest fragment (a head whose tag is not) adds its next
//!   fragment to the table (`evacuate_fragments`), each of which adds the
//!   next as it is evacuated; its new entry waits in the lookaside until
//!   the fragments evacuated hold the alternate's whole size, read from
//!   the vector (`evacuateReadHead`), and then replaces the old one
//!   (`dir_lookaside_fixup`); readers find it there meanwhile
//!   (`openReadStartHead`);
//! - a fragment is filed over its old entry once evacuated.
//!
//! A pinned head whose Doc's pin has expired (`Doc::pinned` before now) is
//! not evacuated. Entries keep their size, tag, head and pinned bits; only
//! offset and phase change. Docs keep their bytes but for the serials.
//!
//! Readers add blocks too (`StripeSM::begin_read`, `PreservationTable::
//! acquire`): a read of an object whose body is not in its vector holds a
//! block on its earliest fragment from when that Doc is read to when the
//! read ends (`close_read`, `release`). Such a block is evacuated whatever
//! the pinning: its Doc written again but its entry not moved (the reader
//! has the Doc already; neither is it in `evacuate_head`), and its next
//! fragment, and the one after each, moved and filed, so the reader finds
//! them when it gets there. Only `cyclone-d --writable` has readers; there
//! the table lives as long as the stripe is served, and every use of it is
//! under the stripe's `Live.lock`.
//!
//! Hit evacuation (`proxy.config.cache.hit_evacuate_percent`, 0 by
//! default) makes more of reads: a read whose earliest fragment lies within
//! that share of the stripe ahead of the write position
//! (`within_hit_evacuate_window`), and whose object is no larger than
//! `hit_evacuate_size_limit` (0: any), forces its vector and earliest
//! fragment into the table when it ends (`openReadClose`,
//! `force_evacuate_head`), so the object is evacuated as a pinned one is.

const std = @import("std");
const dir_fmt = @import("format/dir.zig");
const doc_fmt = @import("format/doc.zig");
const stripe_fmt = @import("format/stripe.zig");
const http = @import("format/http.zig");
const CacheKey = @import("key.zig").CacheKey;
const Directory = @import("dir_edit.zig").Directory;

const Dir = dir_fmt.Dir;
const Slot = dir_fmt.Slot;
const Geometry = stripe_fmt.Geometry;

const agg_size: u64 = 4 * 1024 * 1024;
/// `EVACUATION_SIZE`.
pub const evacuation_size: u64 = 2 * agg_size;
/// `EVACUATION_BUCKET_SIZE`: the table's buckets, by Doc offset.
const bucket_size: u64 = 2 * evacuation_size;
/// `PIN_SCAN_EVERY`: the scan looks this fraction of the stripe ahead.
const pin_scan_every: u64 = 16;
const block = dir_fmt.cache_block_size;
const header_len = 72;

/// `offset_to_vol_offset`: 512-byte blocks from the content start, plus
/// one, as a directory entry's offset.
fn volOffset(g: Geometry, pos: u64) i64 {
    return @divTrunc(@as(i64, @intCast(pos)) - @as(i64, @intCast(g.start)), block) + 1;
}

/// `vol_offset`: where an entry's Doc starts in the span.
pub fn docOffset(g: Geometry, d: Dir) u64 {
    return g.start + (d.offset() - 1) * block;
}

/// `dir_offset_evac_bucket`.
fn bucketOf(vol_off: i64) i64 {
    return @divTrunc(vol_off, @as(i64, bucket_size / block));
}

/// `dir_compare_tag`.
fn sameTag(d: Dir, key: *const CacheKey) bool {
    return d.tag() == @as(u12, @truncate(key.slice32(2)));
}

/// `CryptoHash::fold`: zero for a cleared key.
fn fold(key: *const CacheKey) u64 {
    var x: u64 = 0;
    var i: usize = 0;
    while (i < key.slice().len) : (i += 8) x ^= std.mem.readInt(u64, key.bytes[i..][0..8], .little);
    return x;
}

/// `EvacuationKey`.
pub const Key = struct { key: CacheKey, earliest: CacheKey };

/// `EvacuationBlock`.
pub const Block = struct {
    dir: Dir,
    done: bool = false,
    pinned: bool = false,
    evacuate_head: bool = false,
    /// Readers holding it (`readers`); 0 for a block a scan, a force or
    /// `evacuate_fragments` made or took over.
    readers: u32 = 0,
    /// `evac_frags`: the block's own first, then the ones
    /// `evacuate_fragments` added, the latest first after it.
    frags: std.ArrayList(Key) = .empty,
};

/// A lookaside entry (`lookaside`, `dir_lookaside_insert`), with its
/// earliest evacuator's count (`earliest_evacuator->total_len`,
/// `doc_len`).
pub const Look = struct {
    key: CacheKey,
    /// The old entry (`b->dir`) and the evacuated Doc's (`new_dir`).
    old: Dir,
    new: Dir,
    total_len: u64,
    /// The alternate's size, once its vector is read; null before.
    doc_len: ?u64 = null,
};

/// A Doc read for evacuation (`CacheEvacuateDocVC`), waiting for a place
/// in the buffer.
pub const Evacuator = struct {
    /// The Doc as read, at least the length it is written with.
    bytes: []u8,
    /// The entry it was read through (`overwrite_dir`).
    overwrite: Dir,
    key: CacheKey,
    earliest_key: CacheKey,

    pub fn doc(e: Evacuator) doc_fmt.Doc {
        return doc_fmt.Doc.decode(.md5, e.bytes);
    }
};

/// Reads Docs for `done` (a vector, for `evacuateReadHead`).
pub const Reader = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, offset: u64, buf: []u8) anyerror!void,

    fn read(r: Reader, offset: u64, buf: []u8) !void {
        return r.readFn(r.ctx, offset, buf);
    }
};

/// What evacuation did, for the tools' reports.
pub const Stats = struct {
    /// Pinned heads the scans put in the table.
    scanned: u64 = 0,
    /// Docs read and written again.
    evacuated: u64 = 0,
    /// Pinned heads not evacuated: the pin had expired.
    expired: u64 = 0,
    /// Docs read but not evacuated otherwise (no magic, an unknown key, the
    /// block gone meanwhile).
    skipped: u64 = 0,
    /// Of those evacuated, earliest fragments held by a reader: written
    /// again, their entries left.
    held: u64 = 0,
    /// Earliest fragments filed from the lookaside once whole.
    fixed_up: u64 = 0,
    /// Lookaside entries dropped: the vector or the alternate was gone.
    dropped: u64 = 0,
};

/// A head moved by evacuation, for writers that hold its old entry
/// (`cod->first_dir = this->dir` in `evacuateDocDone`).
const Moved = struct { old: Dir, new: Dir };

/// One stripe's `PreservationTable`, lookaside and `scan_pos`.
pub const Table = struct {
    gpa: std.mem.Allocator,
    geometry: Geometry,
    buckets: []std.ArrayList(*Block),
    scan_pos: u64 = 0,
    lookaside: std.ArrayList(*Look) = .empty,
    moved: std.ArrayList(Moved) = .empty,
    /// Seconds since the epoch, against Docs' `pinned`; the writer sets it
    /// before each evacuation.
    now: u32,
    /// `proxy.config.cache.permit.pinning`: whether scans look for pinned
    /// heads (`scan_for_pinned_documents`).
    pinning: bool = true,
    /// `hit_evacuate_window` in 512-byte blocks
    /// (`recompute_hit_evacuate_window`), and
    /// `proxy.config.cache.hit_evacuate_size_limit`; 0 for none.
    hit_window: i64 = 0,
    hit_size_limit: u64 = 0,
    stats: Stats = .{},

    /// An empty table (`PreservationTable(len)`: `len / 16 MB + 2`
    /// buckets).
    pub fn init(gpa: std.mem.Allocator, g: Geometry, now: u32) !Table {
        const n: usize = @intCast(g.len / bucket_size + 2);
        const buckets = try gpa.alloc(std.ArrayList(*Block), n);
        @memset(buckets, .empty);
        return .{ .gpa = gpa, .geometry = g, .buckets = buckets, .now = now };
    }

    pub fn deinit(self: *Table) void {
        for (self.buckets) |*l| {
            for (l.items) |b| self.freeBlock(b);
            l.deinit(self.gpa);
        }
        self.gpa.free(self.buckets);
        for (self.lookaside.items) |l| self.gpa.destroy(l);
        self.lookaside.deinit(self.gpa);
        self.moved.deinit(self.gpa);
        self.* = undefined;
    }

    fn freeBlock(self: *Table, b: *Block) void {
        b.frags.deinit(self.gpa);
        self.gpa.destroy(b);
    }

    fn bucketValid(self: *const Table, i: i64) bool {
        return i >= 0 and i < self.buckets.len;
    }

    /// `PreservationTable::find`: the block for `d`'s offset, whatever its
    /// phase.
    pub fn find(self: *const Table, d: Dir) ?*Block {
        const i = bucketOf(@intCast(d.offset()));
        if (!self.bucketValid(i)) return null;
        return self.findIn(d, @intCast(i));
    }

    fn findIn(self: *const Table, d: Dir, i: usize) ?*Block {
        // A DLL pushed at its head: the latest first.
        var j = self.buckets[i].items.len;
        while (j > 0) {
            j -= 1;
            const b = self.buckets[i].items[j];
            if (b.dir.offset() == d.offset()) return b;
        }
        return null;
    }

    fn push(self: *Table, i: usize, b: *Block) !void {
        try self.buckets[i].append(self.gpa, b);
    }

    /// The stripe opened (`handle_recover_write_dir`): `scan_pos` at the
    /// write position, then a scan.
    pub fn open(self: *Table, dir: *const Directory) !void {
        self.scan_pos = @intCast(dir.header().write_pos);
        try self.periodicScan(dir);
    }

    /// After a buffer is written (`aggWriteDone`): a scan once the write
    /// position is within `EVACUATION_SIZE` of `scan_pos`.
    pub fn written(self: *Table, dir: *const Directory) !void {
        if (@as(u64, @intCast(dir.header().write_pos)) + evacuation_size > self.scan_pos) try self.periodicScan(dir);
    }

    /// After a wrap (`agg_wrap`): lookaside entries no longer valid go
    /// (`dir_lookaside_cleanup`), then a scan. Call after the directory's
    /// own wrap.
    pub fn wrapped(self: *Table, dir: *const Directory) !void {
        var i: usize = 0;
        while (i < self.lookaside.items.len) {
            const l = self.lookaside.items[i];
            if (!dir.valid(l.new)) {
                self.gpa.destroy(l);
                _ = self.lookaside.orderedRemove(i);
            } else i += 1;
        }
        try self.periodicScan(dir);
    }

    /// `PreservationTable::periodic_scan`.
    pub fn periodicScan(self: *Table, dir: *const Directory) !void {
        self.cleanup(dir);
        try self.scanPinned(dir);
        const h = dir.header();
        if (@as(u64, @intCast(h.write_pos)) == self.geometry.start) self.scan_pos = self.geometry.start;
        self.scan_pos += self.geometry.len / pin_scan_every;
        // Heads moved since: forgotten once their new entry is.
        var i: usize = 0;
        while (i < self.moved.items.len) {
            if (!dir.valid(self.moved.items[i].new)) {
                _ = self.moved.orderedRemove(i);
            } else i += 1;
        }
    }

    /// `scan_for_pinned_documents`: every pinned head entry from `AGG_SIZE`
    /// past the write position to `2 * EVACUATION_SIZE` and a sixteenth of
    /// the stripe past it; entries of the current phase only where that
    /// passes the stripe's end. Entries are not checked for validity.
    fn scanPinned(self: *Table, dir: *const Directory) !void {
        if (!self.pinning) return;
        const g = self.geometry;
        const h = dir.header();
        const wp: u64 = @intCast(h.write_pos);
        // `int` in ATS, as are the offsets compared.
        const ps = volOffset(g, wp + agg_size);
        const pe = volOffset(g, wp + 2 * evacuation_size + g.len / pin_scan_every);
        const vol_end = volOffset(g, g.len + g.skip);
        const before_end = pe < vol_end;
        for (0..g.segments) |s| {
            for (0..g.buckets * dir_fmt.depth) |i| {
                const d = dir.entry(s, i);
                if (d.isEmpty() or !d.pinned() or !d.head()) continue;
                const o: i64 = @intCast(d.offset());
                if (d.phase() == h.phase) {
                    if (before_end or o >= pe - vol_end) continue;
                } else {
                    if (o < ps or o >= pe) continue;
                }
                try self.forceEvacuateHead(d, true);
            }
        }
    }

    /// `PreservationTable::force_evacuate_head`.
    fn forceEvacuateHead(self: *Table, d: Dir, pinned: bool) !void {
        const i = bucketOf(@intCast(d.offset()));
        if (!self.bucketValid(i)) return;
        var b = self.findIn(d, @intCast(i));
        // Started already: too late for the head.
        if (b) |x| if (x.done) return;
        if (b == null) {
            const n = try self.gpa.create(Block);
            n.* = .{ .dir = d };
            try n.frags.append(self.gpa, .{ .key = .{ .hash_type = .md5 }, .earliest = .{ .hash_type = .md5 } });
            try self.push(@intCast(i), n);
            b = n;
        }
        const x = b.?;
        x.pinned = pinned;
        x.evacuate_head = true;
        x.frags.items[0].key = .{ .hash_type = .md5 };
        // "ensure that the block does not disappear" at a reader's release.
        x.readers = 0;
        self.stats.scanned += 1;
    }

    /// `recompute_hit_evacuate_window`, with
    /// `proxy.config.cache.hit_evacuate_percent` and `_size_limit`.
    pub fn setHitEvacuate(self: *Table, percent: u32, size_limit: u64) void {
        self.hit_window = @intCast(self.dataBlocks() * percent / 100);
        self.hit_size_limit = size_limit;
    }

    /// `data_blocks`, in 512-byte blocks.
    fn dataBlocks(self: *const Table) u64 {
        const g = self.geometry;
        return (g.len - (g.start - g.skip)) / 8192 * (8192 / block);
    }

    /// `within_hit_evacuate_window` and the size limit: whether a read of
    /// an object of `size` bytes whose earliest fragment is `d` forces it
    /// to be evacuated when it ends.
    pub fn hitEvacuates(self: *const Table, h: stripe_fmt.HeaderFooter, d: Dir, size: u64) bool {
        if (self.hit_size_limit != 0 and size > self.hit_size_limit) return false;
        const oft: i64 = @as(i64, @intCast(d.offset())) - 1;
        const write_off = @divTrunc(h.write_pos + @as(i64, agg_size) - @as(i64, @intCast(self.geometry.start)), block);
        const delta = oft - write_off;
        const data: i64 = @intCast(self.dataBlocks());
        if (delta >= 0) return delta < self.hit_window;
        return -delta > data - self.hit_window and -delta < data;
    }

    /// `force_evacuate_head`, for a read that hit within the window.
    pub fn forceHead(self: *Table, d: Dir, pinned: bool) !void {
        try self.forceEvacuateHead(d, pinned);
    }

    /// A pinned head put in the table as a scan would, for tests.
    pub fn forceEvacuateHeadForTest(self: *Table, d: Dir) !void {
        try self.forceEvacuateHead(d, true);
    }

    /// `PreservationTable::acquire` (`begin_read`): a reader of the object
    /// whose earliest fragment `d` holds, keyed `key`, has read it. A
    /// block there already gains a reader only if readers hold it; it is
    /// not made one otherwise ("evacuations are rare").
    pub fn acquire(self: *Table, d: Dir, key: CacheKey) !void {
        const i = bucketOf(@intCast(d.offset()));
        // ATS indexes the bucket unchecked; an entry's offset is always in
        // the table.
        if (!self.bucketValid(i)) return;
        if (self.findIn(d, @intCast(i))) |b| {
            if (b.readers != 0) b.readers += 1;
            return;
        }
        const n = try self.gpa.create(Block);
        errdefer self.gpa.destroy(n);
        n.* = .{ .dir = d, .readers = 1 };
        try n.frags.append(self.gpa, .{ .key = key, .earliest = .{ .hash_type = .md5 } });
        errdefer n.frags.deinit(self.gpa);
        try self.push(@intCast(i), n);
    }

    /// `PreservationTable::release` (`close_read`): the read ended. The
    /// last reader's block goes, evacuated or not.
    pub fn release(self: *Table, d: Dir) void {
        const i = bucketOf(@intCast(d.offset()));
        if (!self.bucketValid(i)) return;
        const l = &self.buckets[@intCast(i)];
        var j = l.items.len;
        while (j > 0) {
            j -= 1;
            const b = l.items[j];
            if (b.dir.offset() != d.offset()) continue;
            if (b.readers != 0) {
                b.readers -= 1;
                if (b.readers == 0) {
                    self.freeBlock(b);
                    _ = l.orderedRemove(j);
                }
            }
            return;
        }
    }

    /// Readers holding the block at `d`'s offset, for tests.
    pub fn readersOf(self: *const Table, d: Dir) ?u32 {
        const b = self.find(d) orelse return null;
        return b.readers;
    }

    /// `PreservationTable::cleanup`: drops evacuated blocks the write
    /// position has passed, in the buckets behind it.
    fn cleanup(self: *Table, dir: *const Directory) void {
        const g = self.geometry;
        const h = dir.header();
        const n: i64 = @intCast(self.buckets.len);
        const eo = @divTrunc(h.write_pos - @as(i64, @intCast(g.start)), block) + 1;
        var e = bucketOf(eo);
        const sx = e - @divTrunc(n, @as(i64, pin_scan_every)) - 1;
        var s = sx;
        if (e > n) e = n;
        if (sx < 0) s = 0;
        var i = s;
        while (i < e) : (i += 1) self.removeFinished(dir, @intCast(i));
        // Wrapped: the end too.
        if (sx <= 0) {
            s = n + sx - 2;
            if (s < 0) s = 0;
            i = s;
            while (i < n) : (i += 1) self.removeFinished(dir, @intCast(i));
        }
    }

    /// `remove_finished_blocks`.
    fn removeFinished(self: *Table, dir: *const Directory, i: usize) void {
        const h = dir.header();
        const wp: u64 = @intCast(h.write_pos);
        var j: usize = 0;
        const l = &self.buckets[i];
        while (j < l.items.len) {
            const b = l.items[j];
            const at = docOffset(self.geometry, b.dir);
            if (b.done and ((h.phase != b.dir.phase() and wp > at) or (h.phase == b.dir.phase() and wp <= at))) {
                self.freeBlock(b);
                _ = l.orderedRemove(j);
            } else j += 1;
        }
    }

    /// `evac_range`: the block to evacuate next among those whose Doc
    /// starts in `[low, high)` (span byte offsets) with phase `phase`: in
    /// the first bucket that has any, the one at the lowest offset. Marks
    /// it done.
    pub fn range(self: *Table, low: u64, high: u64, phase: u1) ?*Block {
        const s = volOffset(self.geometry, low);
        const e = volOffset(self.geometry, high);
        var i = bucketOf(s);
        const ei = bucketOf(e);
        while (i <= ei) : (i += 1) {
            if (!self.bucketValid(i)) continue;
            var first: ?*Block = null;
            var first_offset: i64 = std.math.maxInt(i64);
            const l = self.buckets[@intCast(i)].items;
            var j = l.len;
            while (j > 0) {
                j -= 1;
                const b = l[j];
                const o: i64 = @intCast(b.dir.offset());
                if (o >= s and o < e and !b.done and b.dir.phase() == phase and o < first_offset) {
                    first = b;
                    first_offset = o;
                }
            }
            if (first) |b| {
                b.done = true;
                return b;
            }
        }
        return null;
    }

    /// How many bytes `range`'s caller reads for `b`: its entry's size,
    /// cut at the stripe's end.
    pub fn readLen(self: *const Table, b: *const Block) u64 {
        const at = docOffset(self.geometry, b.dir);
        const end = self.geometry.skip + self.geometry.len;
        return @min(b.dir.approxSize(), end - at);
    }

    /// `evacuateDocReadDone`: what to do with the Doc of the block `range`
    /// gave at `at` (its entry), read into `bytes` (allocated with the
    /// table's allocator; taken). The block is found again by offset: a
    /// reader may have released it while its Doc was read. Returns the Doc
    /// to write again, or null (and frees `bytes`) when it is not.
    pub fn readDone(self: *Table, dir: *const Directory, at: Dir, bytes: []u8) !?Evacuator {
        var keep = false;
        defer if (!keep) self.gpa.free(bytes);
        const b = self.find(at) orelse {
            self.stats.skipped += 1;
            return null;
        };
        if (bytes.len < header_len) {
            self.stats.skipped += 1;
            return null;
        }
        const d = doc_fmt.Doc.decode(.md5, bytes);
        // ATS asserts here (a debug build aborts).
        if (d.magic != doc_fmt.magic) {
            self.stats.skipped += 1;
            return null;
        }
        // A pin decides only where no reader holds the block.
        if (b.pinned and b.readers == 0 and d.pinned < self.now) {
            self.stats.expired += 1;
            return null;
        }
        var ev: Evacuator = .{ .bytes = bytes, .overwrite = at, .key = d.key, .earliest_key = .{ .hash_type = .md5 } };
        if (b.dir.head() and b.evacuate_head) {
            if (sameTag(b.dir, &d.first_key)) {
                // A vector: written again as it is.
                ev.key = d.first_key;
                b.frags.items[0].key = d.first_key;
            } else {
                // An earliest fragment: its fragments follow it.
                ev.key = d.key;
                ev.earliest_key = d.key;
                b.frags.items[0] = .{ .key = d.key, .earliest = d.key };
            }
        } else {
            const ek = for (b.frags.items) |k| {
                if (k.key.eql(&d.key)) break k;
            } else {
                self.stats.skipped += 1;
                return null;
            };
            ev.key = ek.key;
            ev.earliest_key = ek.earliest;
        }
        // The buffer copy takes `round_to_approx_size(doc->len)` bytes;
        // ATS asserts they fit an aggregation buffer.
        const approx = dir_fmt.roundToApproxSize(d.len, dir.header().sector_size);
        if (approx > agg_size) {
            self.stats.skipped += 1;
            return null;
        }
        if (!b.dir.head() or !sameTag(b.dir, &d.first_key)) try self.evacuateFragments(dir, d.key.next(), ev.earliest_key, b.readers == 0);
        if (b.readers != 0 and b.dir.head() and !b.evacuate_head) self.stats.held += 1;
        if (approx > bytes.len) {
            const grown = try self.gpa.realloc(bytes, @intCast(approx));
            @memset(grown[bytes.len..], 0);
            ev.bytes = grown;
        }
        keep = true;
        self.stats.evacuated += 1;
        return ev;
    }

    /// `evacuate_fragments`: a block for every valid entry of `key` but
    /// heads, or the key added to the block already there; with `force`
    /// (the block evacuated has no readers), readers no longer hold it.
    fn evacuateFragments(self: *Table, dir: *const Directory, key: CacheKey, earliest: CacheKey, force: bool) !void {
        const slot = Slot.of(&key, self.geometry.segments, self.geometry.buckets);
        var after: ?u16 = null;
        while (try dir.probe(slot, after)) |hit| {
            after = hit.index;
            if (hit.dir.head()) continue;
            const b = if (self.find(hit.dir)) |b| blk: {
                try b.frags.insert(self.gpa, 1, .{ .key = key, .earliest = earliest });
                break :blk b;
            } else blk: {
                const i = bucketOf(@intCast(hit.dir.offset()));
                if (!self.bucketValid(i)) continue;
                const n = try self.gpa.create(Block);
                n.* = .{ .dir = hit.dir };
                try n.frags.append(self.gpa, .{ .key = key, .earliest = earliest });
                try self.push(@intCast(i), n);
                break :blk n;
            };
            if (force) b.readers = 0;
        }
    }

    /// `_copy_evacuator_to_aggregation`: the Doc's bytes for the buffer
    /// (its serials the header's), and the entry it takes: the old one,
    /// moved to `at` (a span byte offset) in the current phase.
    pub fn copy(self: *const Table, ev: Evacuator, h: stripe_fmt.HeaderFooter, at: u64) Dir {
        var d = ev.doc();
        d.sync_serial = h.sync_serial;
        d.write_serial = h.write_serial;
        d.encode(ev.bytes);
        var e = ev.overwrite;
        e.setOffset(@intCast(volOffset(self.geometry, at)));
        e.setPhase(@intCast(h.phase & 1));
        return e;
    }

    /// `evacuateDocDone` (and `evacuateReadHead`), once the Doc's buffer is
    /// written: its new entry `new` filed in `dir`.
    pub fn done(self: *Table, dir: *Directory, ev: Evacuator, new: Dir, reader: Reader, arena: std.mem.Allocator) !void {
        const g = self.geometry;
        const b = self.find(ev.overwrite) orelse return;
        const d = ev.doc();
        if (!ev.overwrite.head()) {
            const evac = for (b.frags.items) |k| {
                if (k.key.eql(&d.key)) break k;
            } else return;
            if (fold(&evac.earliest) != 0) {
                if (self.lookasideFind(dir, &evac.earliest)) |li| {
                    const l = self.lookaside.items[li];
                    l.total_len += d.dataLen();
                    if (l.doc_len != null and l.total_len == l.doc_len.?) try self.fixup(dir, li);
                }
            }
            _ = try dir.overwriteOnly(Slot.of(&d.key, g.segments, g.buckets), new, ev.overwrite);
        }
        if (ev.overwrite.head() and b.evacuate_head) {
            if (sameTag(ev.overwrite, &d.first_key)) {
                // A writer of this object files its head over the new entry.
                try self.moved.append(self.gpa, .{ .old = ev.overwrite, .new = new });
                _ = try dir.overwriteOnly(Slot.of(&d.first_key, g.segments, g.buckets), new, ev.overwrite);
            } else {
                const look = try self.gpa.create(Look);
                look.* = .{ .key = b.frags.items[0].earliest, .old = b.dir, .new = new, .total_len = d.dataLen() };
                const slot = Slot.of(&d.first_key, g.segments, g.buckets);
                var after: ?u16 = null;
                const first = try dir.probe(slot, after) orelse {
                    self.gpa.destroy(look);
                    return;
                };
                // `dir_lookaside_insert`, then the vector read.
                try self.lookaside.append(self.gpa, look);
                var hit = first;
                while (true) {
                    after = hit.index;
                    if (self.readHead(dir, look, hit.dir, &d.first_key, reader, arena)) |doc_len| {
                        look.doc_len = doc_len;
                        if (doc_len == look.total_len) try self.fixup(dir, self.lookaside.items.len - 1);
                        return;
                    } else |err| switch (err) {
                        error.Collision => hit = try dir.probe(slot, after) orelse break,
                        error.Gone => break,
                        else => return err,
                    }
                }
                // `Ldone`: `dir_lookaside_remove`.
                self.lookasideRemove(&look.key);
                self.stats.dropped += 1;
            }
        }
    }

    /// `evacuateReadHead`: the size of the alternate whose object key is
    /// the lookaside's, read from the vector at `at`.
    fn readHead(self: *Table, dir: *const Directory, look: *const Look, at: Dir, first_key: *const CacheKey, reader: Reader, arena: std.mem.Allocator) error{ Collision, Gone, OutOfMemory, ReadFailed }!u64 {
        if (!dir.valid(at)) return error.Collision;
        const g = self.geometry;
        const off = docOffset(g, at);
        const len = @min(at.approxSize(), g.skip + g.len - off);
        const buf = try arena.alloc(u8, @intCast(len));
        reader.read(off, buf) catch return error.ReadFailed;
        if (buf.len < header_len) return error.Collision;
        const d = doc_fmt.Doc.decode(.md5, buf);
        if (d.magic != doc_fmt.magic or !d.first_key.eql(first_key)) return error.Collision;
        if (d.doc_type == .http and d.hlen != 0) {
            if (header_len + d.hlen > buf.len) return error.Gone;
            const alts = http.decodeVector(arena, buf[header_len..][0..d.hlen], .md5, http.fullFragTable(d.v_major, d.v_minor)) catch return error.Gone;
            for (alts) |a| if (a.object_key.eql(&look.key)) return @intCast(a.object_size);
            return error.Gone;
        }
        if (!d.key.next().eql(&look.key)) return error.Gone;
        return d.total_len;
    }

    fn lookasideFind(self: *const Table, dir: *const Directory, key: *const CacheKey) ?usize {
        for (self.lookaside.items, 0..) |l, i| {
            if (l.key.eql(key) and dir.valid(l.new)) return i;
        }
        return null;
    }

    /// `dir_lookaside_fixup`: the evacuated earliest fragment filed over
    /// its old entry, or as a new one if that is gone.
    fn fixup(self: *Table, dir: *Directory, i: usize) !void {
        const l = self.lookaside.orderedRemove(i);
        defer self.gpa.destroy(l);
        _ = try dir.overwrite(Slot.of(&l.key, self.geometry.segments, self.geometry.buckets), l.new, l.old);
        self.stats.fixed_up += 1;
    }

    fn lookasideRemove(self: *Table, key: *const CacheKey) void {
        for (self.lookaside.items, 0..) |l, i| {
            if (l.key.eql(key)) {
                self.gpa.destroy(l);
                _ = self.lookaside.orderedRemove(i);
                return;
            }
        }
    }

    /// `dir_lookaside_probe`, for readers of an earliest fragment.
    pub fn lookasideProbe(self: *const Table, dir: *const Directory, key: *const CacheKey) ?Dir {
        const i = self.lookasideFind(dir, key) orelse return null;
        return self.lookaside.items[i].new;
    }

    /// The entry a writer holding a head's old entry must use: where
    /// evacuation moved it, if it did.
    pub fn relocate(self: *const Table, old: Dir) Dir {
        var d = old;
        var n: usize = 0;
        while (n < self.moved.items.len) : (n += 1) {
            const m = for (self.moved.items) |m| {
                if (m.old.offset() == d.offset() and m.old.phase() == d.phase() and m.old.tag() == d.tag()) break m;
            } else break;
            d = m.new;
        }
        return d;
    }
};

/// An upper bound on what evacuation adds to a run that writes `n` bytes
/// from `from`: the approximate sizes of every pinned entry in that space,
/// the `EVACUATION_SIZE` after it, and the space what is counted adds.
pub fn bound(dir: *const Directory, from: u64, n: u64) u64 {
    const g = dir.geometry;
    const end = g.skip + g.len;
    const lap = end - g.start;
    var total: u64 = 0;
    var rounds: usize = 0;
    while (rounds < 64) : (rounds += 1) {
        const reach = @min(lap, n + total + evacuation_size);
        var sum: u64 = 0;
        for (0..g.segments) |s| {
            for (0..g.buckets * dir_fmt.depth) |i| {
                const d = dir.entry(s, i);
                if (d.isEmpty() or !d.pinned()) continue;
                const at = docOffset(g, d);
                const ahead = if (at >= from) at - from else at + lap - from;
                if (ahead < reach) sum += d.approxSize();
            }
        }
        if (sum <= total) break;
        total = sum;
    }
    return total;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "the scan window: past AGG_SIZE, other phase ahead, current phase only past the end" {
    const g: Geometry = .{ .skip = 0, .len = 256 * 1024 * 1024, .segments = 1, .buckets = 16, .start = 4096 };
    var t = try Table.init(testing.allocator, g, 0);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 18), t.buckets.len);
    // Write position at 100 MB: ps = +4 MB, pe = +16 MB + 16 MB.
    const wp: u64 = g.start + 100 * 1024 * 1024;
    const vo = volOffset(g, wp);
    try testing.expectEqual(@as(i64, 100 * 2048 + 1), vo);
    try testing.expectEqual(@as(i64, 104 * 2048 + 1), volOffset(g, wp + agg_size));
}

test "evac_range takes the lowest offset in the first bucket that has one" {
    const g: Geometry = .{ .skip = 0, .len = 256 * 1024 * 1024, .segments = 1, .buckets = 16, .start = 4096 };
    var t = try Table.init(testing.allocator, g, 0);
    defer t.deinit();
    inline for (.{ 300, 100, 40000 }) |o| {
        var d: Dir = .empty;
        d.setOffset(o);
        d.setHead(true);
        d.setPinned(true);
        try t.forceEvacuateHead(d, true);
    }
    const s = g.start;
    const b1 = t.range(s, s + 64 * 1024 * 1024, 0).?;
    try testing.expectEqual(@as(u64, 100), b1.dir.offset());
    const b2 = t.range(s, s + 64 * 1024 * 1024, 0).?;
    try testing.expectEqual(@as(u64, 300), b2.dir.offset());
    try testing.expectEqual(@as(u64, 40000), t.range(s, s + 64 * 1024 * 1024, 0).?.dir.offset());
    try testing.expect(t.range(s, s + 64 * 1024 * 1024, 0) == null);
    // The other phase is not taken.
    var d: Dir = .empty;
    d.setOffset(500);
    d.setPhase(1);
    try t.forceEvacuateHead(d, true);
    try testing.expect(t.range(s, s + 64 * 1024 * 1024, 0) == null);
    // A block evacuated already is not forced again.
    try t.forceEvacuateHead(b1.dir, true);
    try testing.expect(t.range(s, s + 64 * 1024 * 1024, 0) == null);
}

test "the hit evacuation window: within a share of the stripe past AGG_SIZE, around its end" {
    const g: Geometry = .{ .skip = 0, .len = 256 * 1024 * 1024, .segments = 1, .buckets = 16, .start = 4096 };
    var t = try Table.init(testing.allocator, g, 0);
    defer t.deinit();
    t.setHitEvacuate(10, 0);
    // (256 MB - 4 KB) / 8 KB store blocks, in 512-byte blocks.
    try testing.expectEqual(@as(i64, 32767 * 16 / 10), t.hit_window);
    var h = std.mem.zeroInit(stripe_fmt.HeaderFooter, .{ .write_pos = @as(i64, @intCast(g.start + 100 * 1024 * 1024)) });
    const write_off: u64 = 104 * 2048; // write_pos + AGG_SIZE, in blocks
    var d: Dir = .empty;
    d.setOffset(write_off + 1 + 1000);
    try testing.expect(t.hitEvacuates(h, d, 1));
    d.setOffset(write_off + 1 + @as(u64, @intCast(t.hit_window)));
    try testing.expect(!t.hitEvacuates(h, d, 1));
    // Within AGG_SIZE of the write position: no.
    d.setOffset(write_off);
    try testing.expect(!t.hitEvacuates(h, d, 1));
    // Near the end, the window goes on from the start.
    h.write_pos = @intCast(g.start + 250 * 1024 * 1024);
    d.setOffset(1001);
    try testing.expect(t.hitEvacuates(h, d, 1));
    d.setOffset(60001);
    try testing.expect(!t.hitEvacuates(h, d, 1));
    // The size limit.
    t.setHitEvacuate(10, 1000);
    d.setOffset(1001);
    try testing.expect(!t.hitEvacuates(h, d, 1001));
    try testing.expect(t.hitEvacuates(h, d, 1000));
}
