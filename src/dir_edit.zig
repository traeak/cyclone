//! Changing a stripe's directory and writing it back, as ATS does.
//!
//! A `Directory` holds one whole copy in memory: header (with the segment
//! free lists), entries and footer, exactly as on disk. Entries are removed
//! with ports of `Directory::remove` and `Directory::delete_entry`
//! (CacheDir.cc, P_CacheDir.h), and the copy is written back the way ATS's
//! shutdown sync writes it (`StripeSM::shutdown`): `sync_serial` goes up by
//! one in header and footer, and the copy goes where that serial's parity
//! puts it (A for even, B for odd). That is the copy not in use, so until
//! the new one is complete the old one stays the one ATS chooses.
//!
//! Nothing here touches the content area: a removed entry's Doc stays where
//! it is until the cyclone buffer overwrites it, as after ATS's own remove.

const std = @import("std");
const Io = std.Io;
const dir_fmt = @import("format/dir.zig");
const stripe_fmt = @import("format/stripe.zig");
const Stripe = @import("stripe.zig").Stripe;

const Dir = dir_fmt.Dir;
const Slot = dir_fmt.Slot;
const Geometry = stripe_fmt.Geometry;
const Copy = stripe_fmt.Copy;
const HeaderFooter = stripe_fmt.HeaderFooter;

/// Offsets of fields written in a `StripeHeaderFooter`.
const write_pos_offset = 16;
const last_write_pos_offset = 24;
const agg_pos_offset = 32;
const sync_serial_offset = 52;
const write_serial_offset = 56;
const phase_offset = 44;
const cycle_offset = 48;
const dirty_offset = 60;

pub const Directory = struct {
    geometry: Geometry,
    /// The copy the directory was read from (the one ATS uses).
    source: Copy,
    /// The whole copy: `geometry.dirLen()` bytes.
    raw: []u8,
    /// Entries deleted so far.
    deleted: u64 = 0,
    /// Entries inserted so far.
    inserted: u64 = 0,
    /// Negative controls: a full segment cleaned but not purged, and a
    /// purge of the heads after those ATS purges (`n % 10 == 1`).
    no_purge: bool = false,
    purge_shifted: bool = false,
    /// Entries ATS would no longer trust, removed by `cleanSegment`.
    cleaned: u64 = 0,
    /// Head entries purged from full segments (`freelistClean`), and the
    /// purges (each one ATS's "cache directory overflow" warning).
    purged: u64 = 0,
    /// Entries overwritten in place (`overwrite`).
    overwritten: u64 = 0,
    purges: u64 = 0,

    /// Segments cleared when read, as ATS clears them at load.
    cleared_segments: u64 = 0,

    /// Reads the copy ATS would use.
    pub fn read(gpa: std.mem.Allocator, io: Io, stripe: *const Stripe) !Directory {
        const copy = stripe.chosen orelse return error.NoUsableDirectory;
        const g = stripe.geometry;
        const raw = try gpa.alloc(u8, @intCast(g.dirLen()));
        errdefer gpa.free(raw);
        if (try stripe.span.file.readPositionalAll(io, raw, g.copyOffset(copy)) != raw.len) return error.Truncated;
        var d: Directory = .{ .geometry = g, .source = copy, .raw = raw };
        d.clearCorruptSegments();
        return d;
    }

    /// `Directory::clear_corrupt_segments`, as ATS runs it when it loads a
    /// directory (`_clear_corrupt_dir_segments`, before recovery): each
    /// segment with corrupt links or an offset past the stripe emptied
    /// (`init_segment`, which sets `dirty`).
    fn clearCorruptSegments(self: *Directory) void {
        const g = self.geometry;
        const n: usize = @intCast(g.buckets * dir_fmt.depth * dir_fmt.entry_len);
        for (0..g.segments) |s| {
            const seg = self.entriesMut()[s * n ..][0..n];
            if (!dir_fmt.segmentCorrupt(seg, g.buckets, self.freelistHead(s), g.maxDirOffset())) continue;
            const head = dir_fmt.initSegment(seg, g.buckets);
            std.mem.writeInt(u16, self.raw[stripe_fmt.freelist_offset + 2 * s ..][0..2], head, .little);
            self.setDirty(1);
            self.cleared_segments += 1;
        }
    }

    pub fn deinit(self: *Directory, gpa: std.mem.Allocator) void {
        gpa.free(self.raw);
        self.* = undefined;
    }

    pub fn header(self: *const Directory) HeaderFooter {
        return .decode(self.raw[0..stripe_fmt.header_footer_len]);
    }

    pub fn footer(self: *const Directory) HeaderFooter {
        return .decode(self.raw[self.footerStart()..][0..stripe_fmt.header_footer_len]);
    }

    fn footerStart(self: *const Directory) usize {
        return @intCast(self.geometry.dirLen() - self.geometry.footerLen());
    }

    fn segmentEntries(self: *const Directory) u64 {
        return self.geometry.buckets * dir_fmt.depth;
    }

    fn entryBytes(self: *const Directory, s: u64, i: u64) *[dir_fmt.entry_len]u8 {
        const at = self.geometry.headerLen() + (s * self.segmentEntries() + i) * dir_fmt.entry_len;
        return self.raw[@intCast(at)..][0..dir_fmt.entry_len];
    }

    pub fn entry(self: *const Directory, s: u64, i: u64) Dir {
        return .decode(self.entryBytes(s, i));
    }

    fn put(self: *Directory, s: u64, i: u64, d: Dir) void {
        d.encode(self.entryBytes(s, i));
    }

    /// Head of segment `s`'s free list (`header->freelist[s]`).
    pub fn freelistHead(self: *const Directory, s: u64) u16 {
        return std.mem.readInt(u16, self.raw[@intCast(stripe_fmt.freelist_offset + s * 2)..][0..2], .little);
    }

    fn setFreelistHead(self: *Directory, s: u64, i: u16) void {
        std.mem.writeInt(u16, self.raw[@intCast(stripe_fmt.freelist_offset + s * 2)..][0..2], i, .little);
    }

    /// `Directory::max_bucket_depth`: longer chains are corrupt.
    fn maxBucketDepth(self: *const Directory) u64 {
        return (dir_fmt.depth - 1) * self.geometry.buckets + 1;
    }

    /// `Directory::remove`: deletes the first entry in `slot`'s bucket with
    /// the slot's tag and directory offset `offset` (`Dir.offset()`).
    /// Returns whether there was one. ATS repairs a looping chain here
    /// (`bucket_loop_fix`); this refuses instead.
    pub fn remove(self: *Directory, slot: Slot, offset: u64) error{CorruptChain}!bool {
        const s = slot.segment;
        const head: u16 = @intCast(slot.bucket * dir_fmt.depth);
        if (self.entry(s, head).isEmpty()) return false;
        var e: u16 = head;
        var p: ?u16 = null;
        var steps: u64 = 0;
        while (true) {
            steps += 1;
            if (steps > self.maxBucketDepth() or e >= self.segmentEntries()) return error.CorruptChain;
            const d = self.entry(s, e);
            if (d.tag() == slot.tag and d.offset() == offset) {
                _ = self.deleteEntry(s, e, p);
                return true;
            }
            if (d.next() == 0) return false;
            p = e;
            e = d.next();
        }
    }

    /// `Directory::delete_entry`: unlinks entry `e` (whose predecessor in
    /// the chain is `p`) and puts it on the segment's free list. A bucket's
    /// head cannot move, so deleting a head with a successor copies the
    /// successor into the head and deletes the successor instead. Returns
    /// the entry to look at next, as ATS's does: the successor, or the head
    /// again after a shuffle, or null.
    fn deleteEntry(self: *Directory, s: u64, e: u16, p: ?u16) ?u16 {
        self.setDirty(1);
        const no = self.entry(s, e).next();
        if (p) |pi| {
            self.deleted += 1;
            const fo = self.freelistHead(s);
            var pd = self.entry(s, pi);
            pd.setNext(no);
            self.put(s, pi, pd);
            var ed: Dir = .empty;
            ed.setNext(fo);
            self.put(s, e, ed);
            if (fo != 0) {
                var f = self.entry(s, fo);
                f.setPrev(e);
                self.put(s, fo, f);
            }
            self.setFreelistHead(s, e);
            return if (no != 0) no else null;
        } else if (no != 0) {
            self.put(s, e, self.entry(s, no));
            _ = self.deleteEntry(s, no, e);
            return e;
        } else {
            self.deleted += 1;
            self.put(s, e, .empty);
            return null;
        }
    }

    /// `Stripe::dir_valid` against this directory's header, with an empty
    /// write buffer: an entry of the current phase must be behind
    /// `write_pos`, one of the previous phase at or past `agg_pos`.
    pub fn valid(self: *const Directory, d: Dir) bool {
        if (d.isEmpty()) return false;
        const h = self.header();
        const start: i64 = @intCast(self.geometry.start);
        const block: i64 = @intCast(d.offset() - 1);
        if (d.phase() == h.phase) return block < @divFloor(h.write_pos - start, dir_fmt.cache_block_size);
        return block >= @divFloor(h.agg_pos - start, dir_fmt.cache_block_size);
    }

    /// `Directory::probe` (CacheDir.cc): the first valid entry with
    /// `slot`'s tag in its bucket, after the one at index `after` (an
    /// index it returned before: `last_collision`), or null. A chain too
    /// long gives null, as ATS abandons the probe.
    pub fn probe(self: *const Directory, slot: Slot, after: ?u16) error{CorruptChain}!?struct { index: u16, dir: Dir } {
        const s = slot.segment;
        const b: u16 = @intCast(slot.bucket * dir_fmt.depth);
        if (self.entry(s, b).offset() == 0) return null;
        var collision = after;
        var e: u16 = b;
        var steps: u64 = 0;
        while (true) {
            steps += 1;
            if (steps > self.maxBucketDepth()) return null;
            if (e >= self.segmentEntries()) return error.CorruptChain;
            const d = self.entry(s, e);
            if (d.tag() == slot.tag) {
                if (collision) |c| {
                    // Resumed by position: the entry handed back before is
                    // skipped whatever its validity now.
                    if (c == e) collision = null;
                } else if (self.valid(d)) return .{ .index = e, .dir = d };
            }
            if (d.next() == 0) return null;
            e = d.next();
        }
    }

    /// Every valid pinned entry whose Doc starts in `[from, to)` (span
    /// byte offsets), or null.
    pub fn pinnedIn(self: *const Directory, from: u64, to: u64) ?Dir {
        for (0..self.geometry.segments) |s| {
            for (0..self.segmentEntries()) |i| {
                const d = self.entry(s, i);
                if (!d.pinned() or !self.valid(d)) continue;
                const at = self.geometry.start + (d.offset() - 1) * dir_fmt.cache_block_size;
                if (at >= from and at < to) return d;
            }
        }
        return null;
    }

    /// `Directory::clean_segment`: in every bucket of segment `s`, deletes
    /// the entries ATS would no longer trust (`dir_clean_bucket`). ATS
    /// repairs a looping chain here (`bucket_loop_fix`); this refuses.
    pub fn cleanSegment(self: *Directory, s: u64) error{CorruptChain}!void {
        // `deleteEntry` counts deletions; these are counted as cleaned,
        // and only for entries in use (ATS's `direntries_used`).
        const deleted = self.deleted;
        defer self.deleted = deleted;
        for (0..self.geometry.buckets) |bi| {
            const b: u16 = @intCast(bi * dir_fmt.depth);
            var e: ?u16 = b;
            var p: ?u16 = null;
            var steps: u64 = 0;
            while (e) |ei| {
                steps += 1;
                if (steps > self.maxBucketDepth() or ei >= self.segmentEntries()) return error.CorruptChain;
                const d = self.entry(s, ei);
                if (!self.valid(d)) {
                    if (!d.isEmpty()) self.cleaned += 1;
                    e = self.deleteEntry(s, ei, p);
                    continue;
                }
                p = ei;
                e = if (d.next() != 0) d.next() else null;
            }
        }
    }

    /// `StripeSM::agg_wrap`: writing starts over at the start of the
    /// content area, in the other phase, and `Directory::cleanup` drops
    /// every entry that is no longer valid: those of the phase before the
    /// last one that were never overwritten (the end of the stripe that the
    /// last write did not reach). `dir_lookaside_cleanup` has nothing to do
    /// offline, nor does the preservation table's scan.
    /// `keep_phase` is for a negative control only: a wrap that leaves
    /// phase and cycle alone, which ATS must not accept.
    pub fn wrap(self: *Directory, keep_phase: bool) error{CorruptChain}!void {
        const h = self.header();
        const start: i64 = @intCast(self.geometry.start);
        std.mem.writeInt(i64, self.raw[write_pos_offset..][0..8], start, .little);
        if (!keep_phase) {
            std.mem.writeInt(u32, self.raw[phase_offset..][0..4], h.phase ^ 1, .little);
            std.mem.writeInt(u32, self.raw[cycle_offset..][0..4], h.cycle +% 1, .little);
        }
        std.mem.writeInt(i64, self.raw[agg_pos_offset..][0..8], start, .little);
        for (0..self.geometry.segments) |s| try self.cleanSegment(s);
    }

    /// `Directory::clear_range` (CacheDir.cc): empties every entry whose
    /// directory offset (`Dir.offset()`, blocks plus one) is in
    /// `[from, to)`, whatever its phase, then cleans every segment, which
    /// unlinks them (`Directory::cleanup`). Returns how many it emptied.
    pub fn clearRange(self: *Directory, from: i64, to: i64) error{CorruptChain}!u64 {
        var n: u64 = 0;
        for (0..self.geometry.segments) |s| {
            for (0..self.segmentEntries()) |i| {
                var d = self.entry(s, i);
                const o: i64 = @intCast(d.offset());
                if (o >= from and o < to) {
                    if (o != 0) n += 1;
                    d.setOffset(0);
                    self.put(s, i, d);
                }
            }
        }
        for (0..self.geometry.segments) |s| try self.cleanSegment(s);
        return n;
    }

    /// Sets `sync_serial` in header and footer, as recovery does before it
    /// writes the directory back (`handle_recover_from_data`, `Ldone`).
    pub fn setSyncSerial(self: *Directory, serial: u32) void {
        std.mem.writeInt(u32, self.raw[sync_serial_offset..][0..4], serial, .little);
        std.mem.writeInt(u32, self.raw[self.footerStart() + sync_serial_offset ..][0..4], serial, .little);
    }

    /// The entries alone, as `Stripe.entries` holds them.
    pub fn entriesBytes(self: *const Directory) []const u8 {
        const at: usize = @intCast(self.geometry.headerLen());
        return self.raw[at..][0..@intCast(self.geometry.entryCount() * dir_fmt.entry_len)];
    }

    pub fn entriesMut(self: *Directory) []u8 {
        const at: usize = @intCast(self.geometry.headerLen());
        return self.raw[at..][0..@intCast(self.geometry.entryCount() * dir_fmt.entry_len)];
    }

    /// "set write limit" (`flush_aggregate_write_buffer`, Stripe.cc):
    /// before `n` bytes are written at `write_pos`, `agg_pos` moves past
    /// them, so that an entry of the previous phase there is no longer
    /// valid (`vol_out_of_phase_valid`) to a reader checking after its
    /// read while the write is under way.
    pub fn setWriteLimit(self: *Directory, n: u64) void {
        const from: u64 = @intCast(self.header().write_pos);
        std.mem.writeInt(i64, self.raw[agg_pos_offset..][0..8], @intCast(from + n), .little);
    }

    /// Records an aggregation write of `n` bytes at the header's
    /// `write_pos`, as `flush_aggregate_write_buffer` (Stripe.cc) does:
    /// `agg_pos` and `write_pos` move past it, `last_write_pos` is where it
    /// began, and `write_serial` goes up by one. The header only; a sync
    /// does not copy these to the footer.
    pub fn advance(self: *Directory, n: u64) void {
        const h = self.header();
        const from: u64 = @intCast(h.write_pos);
        std.mem.writeInt(i64, self.raw[agg_pos_offset..][0..8], @intCast(from + n), .little);
        std.mem.writeInt(i64, self.raw[last_write_pos_offset..][0..8], @intCast(from), .little);
        std.mem.writeInt(i64, self.raw[write_pos_offset..][0..8], @intCast(from + n), .little);
        std.mem.writeInt(u32, self.raw[write_serial_offset..][0..4], h.write_serial +% 1, .little);
    }

    /// `Directory::insert`: files `to_part` (offset, size, phase, flags)
    /// under `slot`'s tag in its bucket. The entry is the bucket's head if
    /// that is empty, else an empty row of the bucket, else one off the
    /// segment's free list, appended at the chain's tail so that a probe
    /// resuming from a collision cannot miss it. When the free list is
    /// empty, ATS cleans the segment, purging every tenth head if cleaning
    /// frees nothing, and starts over (`freelist_pop` calls
    /// `freelist_clean`, then `goto Lagain`): `freelistClean`, as often as
    /// it takes. Refused: a pass that frees nothing (no stale entry and no
    /// head: ATS would start over for ever), and a bad free list (ATS
    /// reinitializes the segment).
    pub fn insert(self: *Directory, slot: Slot, to_part: Dir) error{ CorruptChain, SegmentFull, CorruptFreelist }!void {
        const e = try self.claim(slot);
        self.fill(slot, e, to_part);
        self.inserted += 1;
    }

    /// `Directory::overwrite` (CacheDir.cc): puts `to_part` in place of the
    /// entry in `slot`'s bucket with the slot's tag and `old`'s offset and
    /// phase, where it is in the chain; when there is none, files it as
    /// `insert` does (`must_overwrite` false, the only use ATS makes for
    /// HTTP heads). Returns whether an entry was overwritten.
    pub fn overwrite(self: *Directory, slot: Slot, to_part: Dir, old: Dir) error{ CorruptChain, SegmentFull, CorruptFreelist }!bool {
        const s = slot.segment;
        const b: u16 = @intCast(slot.bucket * dir_fmt.depth);
        if (!self.entry(s, b).isEmpty()) {
            var e: u16 = b;
            var steps: u64 = 0;
            while (true) {
                steps += 1;
                if (steps > self.maxBucketDepth() or e >= self.segmentEntries()) return error.CorruptChain;
                const d = self.entry(s, e);
                if (d.tag() == slot.tag and d.offset() == old.offset() and d.phase() == old.phase()) {
                    self.fill(slot, e, to_part);
                    self.overwritten += 1;
                    return true;
                }
                if (d.next() == 0) break;
                e = d.next();
            }
        }
        try self.insert(slot, to_part);
        return false;
    }

    /// `Directory::overwrite` with `must_overwrite` (its default, as
    /// `openReadVecWrite` calls it): `to_part` over the entry for `slot`
    /// that matches `old`, and nothing when there is none. Returns whether
    /// one was.
    pub fn overwriteOnly(self: *Directory, slot: Slot, to_part: Dir, old: Dir) error{CorruptChain}!bool {
        const s = slot.segment;
        const b: u16 = @intCast(slot.bucket * dir_fmt.depth);
        if (self.entry(s, b).isEmpty()) return false;
        var e: u16 = b;
        var steps: u64 = 0;
        while (true) {
            steps += 1;
            if (steps > self.maxBucketDepth() or e >= self.segmentEntries()) return error.CorruptChain;
            const d = self.entry(s, e);
            if (d.tag() == slot.tag and d.offset() == old.offset() and d.phase() == old.phase()) {
                self.fill(slot, e, to_part);
                self.overwritten += 1;
                return true;
            }
            if (d.next() == 0) return false;
            e = d.next();
        }
    }

    /// `dir_assign_data` and `dir_set_tag`: `to_part` into entry `e`, which
    /// keeps its own `next`.
    fn fill(self: *Directory, slot: Slot, e: u16, to_part: Dir) void {
        const s = slot.segment;
        var d = to_part;
        d.setNext(self.entry(s, e).next());
        d.setTag(slot.tag);
        self.put(s, e, d);
        self.setDirty(1);
    }

    /// The entry `insert` fills: the bucket's head if empty, else a free
    /// row or free list entry linked at the chain's tail.
    fn claim(self: *Directory, slot: Slot) error{ CorruptChain, SegmentFull, CorruptFreelist }!u16 {
        const s = slot.segment;
        const b: u16 = @intCast(slot.bucket * dir_fmt.depth);
        return again: while (true) {
            if (self.entry(s, b).isEmpty()) break :again b;
            const row: u16 = for (1..dir_fmt.depth) |l| {
                const r: u16 = b + @as(u16, @intCast(l));
                if (self.entry(s, r).isEmpty()) {
                    self.unlinkFromFreelist(s, r);
                    break r;
                }
            } else if (self.freelistHead(s) == 0) {
                // ATS starts over whatever the clean did: an emptied head
                // is not on the free list, and the next pass purges again.
                // Only a pass that frees nothing would repeat for ever.
                const before = self.cleaned + self.purged;
                try self.freelistClean(s);
                if (self.cleaned + self.purged == before) return error.SegmentFull;
                continue :again;
            } else try self.freelistPop(s);
            // Append at the tail.
            var last: u16 = b;
            var steps: u64 = 0;
            while (self.entry(s, last).next() != 0) {
                steps += 1;
                if (steps > self.maxBucketDepth()) return error.CorruptChain;
                last = self.entry(s, last).next();
                if (last >= self.segmentEntries()) return error.CorruptChain;
            }
            var ed = self.entry(s, row);
            ed.setNext(0);
            self.put(s, row, ed);
            var ld = self.entry(s, last);
            ld.setNext(row);
            self.put(s, last, ld);
            break :again row;
        };
    }

    /// `freelist_clean` (CacheDir.cc): cleans segment `s`; if its free
    /// list is still empty, deletes every tenth head entry, counting heads
    /// bucket by bucket and row by row from the segment's start (the first,
    /// the eleventh, ...), whatever their age, and cleans it again. ATS
    /// logs "cache directory overflow on '<span>' segment <s>, purging...".
    /// The purged objects' other fragments stay where they are, filed but
    /// unreachable, as in ATS.
    pub fn freelistClean(self: *Directory, s: u64) error{CorruptChain}!void {
        try self.cleanSegment(s);
        if (self.freelistHead(s) != 0) return;
        self.purges += 1;
        var n: u64 = 0;
        for (0..self.segmentEntries()) |i| {
            var d = self.entry(s, i);
            if (d.head()) {
                if (n % 10 == @intFromBool(self.purge_shifted) and !self.no_purge) {
                    d.setOffset(0);
                    self.put(s, i, d);
                    self.purged += 1;
                }
                n += 1;
            }
        }
        try self.cleanSegment(s);
    }

    /// `Directory::unlink_from_freelist`.
    fn unlinkFromFreelist(self: *Directory, s: u64, e: u16) void {
        const ed = self.entry(s, e);
        if (ed.prev() != 0) {
            var p = self.entry(s, ed.prev());
            p.setNext(ed.next());
            self.put(s, ed.prev(), p);
        } else self.setFreelistHead(s, ed.next());
        if (ed.next() != 0) {
            var n = self.entry(s, ed.next());
            n.setPrev(ed.prev());
            self.put(s, ed.next(), n);
        }
    }

    /// `freelist_pop`.
    fn freelistPop(self: *Directory, s: u64) error{ SegmentFull, CorruptFreelist }!u16 {
        const e = self.freelistHead(s);
        if (e == 0) return error.SegmentFull;
        if (e >= self.segmentEntries()) return error.CorruptFreelist;
        const ed = self.entry(s, e);
        if (!ed.isEmpty()) return error.CorruptFreelist;
        self.setFreelistHead(s, ed.next());
        if (ed.next() != 0) {
            var h = self.entry(s, ed.next());
            h.setPrev(0);
            self.put(s, ed.next(), h);
        }
        return e;
    }

    /// The copy a sync writes: where the next `sync_serial` puts it. An
    /// error when that is the copy in use, which happens only if ATS chose
    /// a copy against the serials' parity; writing it would leave no good
    /// copy if the write were cut short.
    pub fn syncTarget(self: *const Directory) error{WouldOverwriteCopyInUse}!Copy {
        const target: Copy = if ((self.header().sync_serial +% 1) & 1 == 1) .b else .a;
        if (target == self.source) return error.WouldOverwriteCopyInUse;
        return target;
    }

    /// The header's `dirty`, which ATS sets in `Directory::insert`,
    /// `overwrite`, `delete_entry` and `init_segment`. Its syncs skip a
    /// directory that is not dirty (`CacheSync`, `StripeSM::shutdown`).
    pub fn setDirty(self: *Directory, v: u32) void {
        std.mem.writeInt(u32, self.raw[dirty_offset..][0..4], v, .little);
    }

    /// Sets up the copy as ATS's periodic sync (`CacheSync`) writes it:
    /// `dirty` cleared, then `sync_serial` one higher in header and footer.
    pub fn preparePeriodicSync(self: *Directory) void {
        self.setDirty(0);
        const serial = self.header().sync_serial +% 1;
        std.mem.writeInt(u32, self.raw[sync_serial_offset..][0..4], serial, .little);
        std.mem.writeInt(u32, self.raw[self.footerStart() + sync_serial_offset ..][0..4], serial, .little);
    }

    /// Sets up the copy as `StripeSM::shutdown` writes it: `sync_serial`
    /// one higher in header and footer, and `dirty` set, as
    /// `delete_entry` leaves it.
    pub fn prepareSync(self: *Directory) void {
        const serial = self.header().sync_serial +% 1;
        std.mem.writeInt(u32, self.raw[sync_serial_offset..][0..4], serial, .little);
        std.mem.writeInt(u32, self.raw[self.footerStart() + sync_serial_offset ..][0..4], serial, .little);
        std.mem.writeInt(u32, self.raw[dirty_offset..][0..4], 1, .little);
    }

    /// Writes the copy at `target`: header and entries, then (once those
    /// are on the device) the footer, so a copy with a matching footer is
    /// whole. `file` must be the span, open for writing.
    pub fn write(self: *const Directory, io: Io, file: Io.File, target: Copy) !void {
        try writeRaw(self.geometry, self.raw, io, file, target);
    }

    /// `write` for a copy of a directory's bytes (`raw`, `dirLen` long),
    /// as ATS's `CacheSync` writes the copy it took.
    pub fn writeRaw(g: Geometry, raw: []const u8, io: Io, file: Io.File, target: Copy) !void {
        const off = g.copyOffset(target);
        const split: usize = @intCast(g.dirLen() - g.footerLen());
        try file.writePositionalAll(io, raw[0..split], off);
        try file.sync(io);
        try file.writePositionalAll(io, raw[split..], off + split);
        try file.sync(io);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A directory of one segment of 4 buckets (16 entries), all free but the
/// bucket heads, as ATS initializes one. Phase 0, written up to 1 GB, so
/// every phase-0 entry below that is valid.
fn testDirectory(raw: []u8) Directory {
    const g: Geometry = .{ .skip = 0, .len = 0, .segments = 1, .buckets = 4, .start = 0 };
    @memset(raw, 0);
    var d: Directory = .{ .geometry = g, .source = .a, .raw = raw[0..@intCast(g.dirLen())] };
    setPositions(&d, 1 << 30, 1 << 30);
    // Free list 1 -> 2 -> 3 -> 5 -> ... (every row but the heads).
    var prev: u16 = 0;
    for (1..16) |i| {
        if (i % dir_fmt.depth == 0) continue;
        var e: Dir = .empty;
        e.setPrev(prev);
        if (prev != 0) {
            var p = d.entry(0, prev);
            p.setNext(@intCast(i));
            d.put(0, prev, p);
        } else d.setFreelistHead(0, @intCast(i));
        d.put(0, i, e);
        prev = @intCast(i);
    }
    return d;
}

fn setPositions(d: *Directory, write_pos: i64, agg_pos: i64) void {
    std.mem.writeInt(i64, d.raw[write_pos_offset..][0..8], write_pos, .little);
    std.mem.writeInt(i64, d.raw[agg_pos_offset..][0..8], agg_pos, .little);
}

fn entryAt(offset: u64, tag: u12, next: u16) Dir {
    return .{ .w = .{ @truncate(offset), @as(u16, @truncate(offset >> 16)) & 0xff, tag, next, @truncate(offset >> 24) } };
}

fn inPhase(offset: u64, tag: u12, next: u16, phase: u1) Dir {
    var e = entryAt(offset, tag, next);
    e.setPhase(phase);
    return e;
}

test "cleaning a segment drops the entries ATS no longer trusts" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    // Phase 0, written up to block 1000; agg_pos there too. Valid: phase 0
    // below 1001 (directory offsets count from 1), phase 1 at 1001 or past.
    setPositions(&d, 1000 * 512, 1000 * 512);
    const a = pop(&d);
    const b = pop(&d);
    // Bucket 0: stale head (phase 1, behind agg_pos) -> valid -> stale.
    d.put(0, 0, inPhase(10, 7, a, 1));
    d.put(0, a, inPhase(20, 7, b, 0));
    d.put(0, b, inPhase(1500, 7, 0, 0)); // phase 0 past write_pos
    // Bucket 1: a valid previous-phase entry ahead of agg_pos.
    d.put(0, 4, inPhase(2000, 9, 0, 1));
    try d.cleanSegment(0);
    try testing.expectEqual(20, d.entry(0, 0).offset());
    try testing.expectEqual(0, d.entry(0, 0).next());
    try testing.expectEqual(2000, d.entry(0, 4).offset());
    try testing.expectEqual(2, d.cleaned);
    try testing.expectEqual(0, d.deleted);
    var buf: [16]u16 = undefined;
    try testing.expectEqual(12, (try freeList(&d, &buf)).len);
}

test "an insert into a full segment cleans it and starts over" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    const s0: Slot = .{ .segment = 0, .bucket = 0, .tag = 7 };
    for (0..13) |i| try d.insert(s0, inPhase(100 + i, 0, 0, 0));
    // All valid, and none a head: nothing to clean or purge. ATS would
    // start over for ever; this refuses.
    try testing.expectError(error.SegmentFull, d.insert(s0, inPhase(500, 0, 0, 0)));
    try testing.expectEqual(0, d.purged);
    try testing.expectEqual(0, d.cleaned);
    // write_pos moved back behind all but the first (block 100, offset 100
    // counting from 1): cleaning frees 12, and the insert goes to row 1.
    setPositions(&d, 100 * 512, 100 * 512);
    try d.insert(s0, inPhase(50, 0, 0, 0));
    try testing.expectEqual(12, d.cleaned);
    try testing.expectEqual(100, d.entry(0, 0).offset());
    try testing.expectEqual(1, d.entry(0, 0).next());
    try testing.expectEqual(50, d.entry(0, 1).offset());
    try testing.expectEqual(0, d.entry(0, 1).next());
}

test "wrapping starts over in the other phase and drops what it leaves behind" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    // Phase 1, cycle 3, written up to block 9000 of a stripe starting at
    // byte 8192; phase-0 entries ahead of agg_pos are the previous lap.
    d.geometry.start = 8192;
    std.mem.writeInt(u32, d.raw[phase_offset..][0..4], 1, .little);
    std.mem.writeInt(u32, d.raw[cycle_offset..][0..4], 3, .little);
    setPositions(&d, 8192 + 9000 * 512, 8192 + 9000 * 512);
    d.put(0, 0, inPhase(100, 7, 0, 1)); // this lap
    d.put(0, 4, inPhase(9500, 7, 0, 0)); // previous lap, never overwritten
    d.put(0, 8, inPhase(50, 7, 0, 0)); // previous lap, overwritten: stale
    try d.wrap(false);
    const h = d.header();
    try testing.expectEqual(0, h.phase);
    try testing.expectEqual(4, h.cycle);
    try testing.expectEqual(8192, h.write_pos);
    try testing.expectEqual(8192, h.agg_pos);
    // The lap just finished is now the previous one, all ahead of agg_pos.
    try testing.expectEqual(100, d.entry(0, 0).offset());
    try testing.expect(d.entry(0, 4).isEmpty());
    try testing.expect(d.entry(0, 8).isEmpty());
    try testing.expectEqual(2, d.cleaned);
}

/// Takes entries off the free list, as `freelist_pop` does.
fn pop(d: *Directory) u16 {
    const e = d.freelistHead(0);
    const n = d.entry(0, e).next();
    d.setFreelistHead(0, n);
    if (n != 0) {
        var nd = d.entry(0, n);
        nd.setPrev(0);
        d.put(0, n, nd);
    }
    return e;
}

/// Free list as a slice, checking each back link.
fn freeList(d: *const Directory, buf: []u16) ![]u16 {
    var n: usize = 0;
    var prev: u16 = 0;
    var e = d.freelistHead(0);
    while (e != 0) : (n += 1) {
        const x = d.entry(0, e);
        try testing.expect(x.isEmpty());
        try testing.expectEqual(prev, x.prev());
        buf[n] = e;
        prev = e;
        e = x.next();
    }
    return buf[0..n];
}

test "remove a chain's middle, its head, and a bucket's only entry" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    // Bucket 0: 0 -> a -> b, all tag 7; bucket 1: head only.
    const a = pop(&d);
    const b = pop(&d);
    d.put(0, 0, entryAt(100, 7, a));
    d.put(0, a, entryAt(200, 7, b));
    d.put(0, b, entryAt(300, 7, 0));
    d.put(0, 4, entryAt(400, 9, 0));

    const s0: Slot = .{ .segment = 0, .bucket = 0, .tag = 7 };
    try testing.expect(!try d.remove(s0, 999)); // no such offset
    try testing.expect(!try d.remove(.{ .segment = 0, .bucket = 0, .tag = 8 }, 200)); // tag differs

    // Middle: 0 -> b, and a heads the free list.
    try testing.expect(try d.remove(s0, 200));
    try testing.expectEqual(b, d.entry(0, 0).next());
    var buf: [16]u16 = undefined;
    try testing.expectEqual(a, (try freeList(&d, &buf))[0]);

    // Head with a successor: b's entry moves into the head; b is freed.
    try testing.expect(try d.remove(s0, 100));
    try testing.expectEqual(300, d.entry(0, 0).offset());
    try testing.expectEqual(0, d.entry(0, 0).next());
    const free = try freeList(&d, &buf);
    try testing.expectEqual(b, free[0]);
    try testing.expectEqual(a, free[1]);
    try testing.expectEqual(12, free.len); // 16 entries - 4 heads

    // The bucket's only entry: the head is cleared, not freed.
    try testing.expect(try d.remove(.{ .segment = 0, .bucket = 1, .tag = 9 }, 400));
    try testing.expect(d.entry(0, 4).isEmpty());
    try testing.expectEqual(12, (try freeList(&d, &buf)).len);
    try testing.expectEqual(3, d.deleted);
}

test "a looping chain is refused" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    const a = pop(&d);
    d.put(0, 0, entryAt(100, 7, a));
    d.put(0, a, entryAt(200, 7, 0 + a)); // points at itself
    try testing.expectError(error.CorruptChain, d.remove(.{ .segment = 0, .bucket = 0, .tag = 7 }, 999));
}

test "sync goes to the other copy with the next serial" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    std.mem.writeInt(u32, d.raw[sync_serial_offset..][0..4], 6, .little);
    try testing.expectEqual(Copy.b, try d.syncTarget());
    d.prepareSync();
    try testing.expectEqual(7, d.header().sync_serial);
    try testing.expectEqual(7, d.footer().sync_serial);
    try testing.expectEqual(1, d.header().dirty);
    // Copy B in use with an odd serial: the next one goes to A.
    d.source = .b;
    try testing.expectEqual(Copy.a, try d.syncTarget());
    // B in use with an even serial: the sync would land on it.
    std.mem.writeInt(u32, d.raw[sync_serial_offset..][0..4], 8, .little);
    try testing.expectError(error.WouldOverwriteCopyInUse, d.syncTarget());
}

test "insert fills the head, then the bucket's rows, then the free list, at the tail" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    const s0: Slot = .{ .segment = 0, .bucket = 0, .tag = 7 };
    var buf: [16]u16 = undefined;

    try d.insert(s0, entryAt(100, 0, 0));
    try testing.expectEqual(100, d.entry(0, 0).offset());
    try testing.expectEqual(7, d.entry(0, 0).tag());
    try testing.expectEqual(12, (try freeList(&d, &buf)).len);

    // Rows 1-3 of bucket 0 next, each unlinked from the free list.
    for ([_]u64{ 200, 300, 400 }, 1..) |off, row| {
        try d.insert(.{ .segment = 0, .bucket = 0, .tag = 9 }, entryAt(off, 0, 0));
        try testing.expectEqual(off, d.entry(0, row).offset());
        try testing.expectEqual(9, d.entry(0, row).tag());
        try testing.expectEqual(16 - 4 - row, (try freeList(&d, &buf)).len);
    }
    // The bucket's rows are full: the free list's head, linked at the tail.
    const want = d.freelistHead(0);
    try d.insert(s0, entryAt(500, 0, 0));
    try testing.expectEqual(500, d.entry(0, want).offset());
    var chain: [8]u64 = undefined;
    var n: usize = 0;
    var e: u16 = 0;
    while (true) {
        chain[n] = d.entry(0, e).offset();
        n += 1;
        e = d.entry(0, e).next();
        if (e == 0) break;
    }
    try testing.expectEqualSlices(u64, &.{ 100, 200, 300, 400, 500 }, chain[0..n]);
    try testing.expectEqual(8, (try freeList(&d, &buf)).len);
    try testing.expectEqual(5, d.inserted);

    // An inserted entry can be removed again, and its slot reused.
    try testing.expect(try d.remove(s0, 500));
    try d.insert(s0, entryAt(600, 0, 0));
    try testing.expectEqual(600, d.entry(0, want).offset());
}

test "insert into a bucket whose head was emptied keeps the head's chain" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    try d.insert(.{ .segment = 0, .bucket = 1, .tag = 1 }, entryAt(10, 0, 0));
    try testing.expectEqual(10, d.entry(0, 4).offset());
    try testing.expectEqual(0, d.entry(0, 4).next());
}

/// `inPhase`, marked head.
fn headAt(offset: u64) Dir {
    var e = inPhase(offset, 0, 0, 0);
    e.setHead(true);
    return e;
}

/// The offsets reachable from bucket `bucket`'s chain in segment 0.
fn chainOffsets(d: *const Directory, bucket: u16, buf: []u64) []u64 {
    var n: usize = 0;
    var e: u16 = bucket * dir_fmt.depth;
    while (true) {
        const x = d.entry(0, e);
        if (x.isEmpty()) break;
        buf[n] = x.offset();
        n += 1;
        if (x.next() == 0) break;
        e = x.next();
    }
    return buf[0..n];
}

test "an insert into a full segment of heads purges every tenth head" {
    for ([_]bool{ false, true }) |control| {
        var raw: [3 * 8192 + 16 * 10]u8 = undefined;
        var d = testDirectory(&raw);
        d.no_purge = control;
        const s0: Slot = .{ .segment = 0, .bucket = 0, .tag = 7 };
        // Rows 0 to 3, then the free rows 5, 6, 7, 9, 10, 11, 13, 14, 15:
        // offsets 100 to 112, all heads, all valid.
        for (0..13) |i| try d.insert(s0, headAt(100 + i));
        try testing.expectEqual(0, d.freelistHead(0));
        if (control) {
            // Negative control: cleaned only, nothing is freed.
            try testing.expectError(error.SegmentFull, d.insert(s0, headAt(500)));
            continue;
        }
        try d.insert(s0, headAt(500));
        // Heads counted row by row from the segment's start: the first
        // (row 0, offset 100) and the eleventh (row 13, offset 110).
        try testing.expectEqual(2, d.purged);
        try testing.expectEqual(1, d.purges);
        try testing.expectEqual(0, d.cleaned);
        var buf: [16]u64 = undefined;
        const c = chainOffsets(&d, 0, &buf);
        try testing.expectEqual(12, c.len);
        for (c) |o| try testing.expect(o != 100 and o != 110);
        try testing.expectEqual(500, c[c.len - 1]);
        // One row purged is left free.
        var fbuf: [16]u16 = undefined;
        try testing.expectEqual(1, (try freeList(&d, &fbuf)).len);
    }
}

test "a purge counts heads only, and first cleans what it can" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    const s0: Slot = .{ .segment = 0, .bucket = 0, .tag = 7 };
    // Every third a fragment, not a head: heads are 100, 101, 103, 104,
    // 106, 107, 109, 110, 112.
    for (0..13) |i| {
        var e = inPhase(100 + i, 0, 0, 0);
        e.setHead(i % 3 != 2);
        try d.insert(s0, e);
    }
    try d.insert(s0, headAt(500));
    // Nine heads: only the first goes.
    try testing.expectEqual(1, d.purged);
    var buf: [16]u64 = undefined;
    for (chainOffsets(&d, 0, &buf)) |o| try testing.expect(o != 100);
    // A segment that cleaning frees is not purged: write_pos moved back
    // behind offset 105, so 106 to 112 and 500 are no longer valid.
    setPositions(&d, 105 * 512, 105 * 512);
    try d.insert(s0, headAt(50));
    try testing.expectEqual(1, d.purges);
    try testing.expectEqual(8, d.cleaned);
}

test "after a purge the insert starts over: an emptied bucket head takes it" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    // Bucket 0's head, rows and the 9 free rows: no heads.
    for (0..13) |i| try d.insert(.{ .segment = 0, .bucket = 0, .tag = 7 }, inPhase(100 + i, 0, 0, 0));
    // Bucket 1's head (index 4), the segment's only head.
    try d.insert(.{ .segment = 0, .bucket = 1, .tag = 8 }, headAt(200));
    try testing.expectEqual(0, d.freelistHead(0));
    // Bucket 1 is in use and the free list empty: the purge empties index
    // 4 (a head with no successor, not put on the free list); starting
    // over, the insert takes it, as ATS's `goto Lagain` does.
    try d.insert(.{ .segment = 0, .bucket = 1, .tag = 9 }, headAt(300));
    try testing.expectEqual(1, d.purged);
    try testing.expectEqual(300, d.entry(0, 4).offset());
    try testing.expectEqual(9, d.entry(0, 4).tag());
}

test "a purge that frees too little is repeated" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    // Two heads in bucket 0 (row 0 and row 1), the rest fragments; the
    // other buckets' heads empty but full rows: every free row used.
    for (0..13) |i| {
        var e = inPhase(100 + i, 0, 0, 0);
        e.setHead(i < 2);
        try d.insert(.{ .segment = 0, .bucket = 0, .tag = 7 }, e);
    }
    try testing.expectEqual(0, d.freelistHead(0));
    // First pass: the first head (row 0) goes; its successor moves into
    // row 0 and row 1 goes to the free list, which the insert takes.
    try d.insert(.{ .segment = 0, .bucket = 0, .tag = 7 }, headAt(500));
    try testing.expectEqual(1, d.purges);
    // Again full; heads now 101 (moved to row 0) and 500: the next pass
    // purges 101.
    try d.insert(.{ .segment = 0, .bucket = 0, .tag = 7 }, headAt(501));
    try testing.expectEqual(2, d.purges);
    try testing.expectEqual(2, d.purged);
}

test "a full segment with no head to purge is refused" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    var off: u64 = 1;
    // Bucket 0 takes its head, its 3 rows and the 9 free rows of the other
    // buckets; their heads are never on the free list.
    while (off <= 13) : (off += 1) try d.insert(.{ .segment = 0, .bucket = 0, .tag = 1 }, entryAt(off, 0, 0));
    try testing.expectEqual(0, d.freelistHead(0));
    try testing.expectError(error.SegmentFull, d.insert(.{ .segment = 0, .bucket = 0, .tag = 1 }, entryAt(99, 0, 0)));
    // Another bucket's empty head still takes one.
    try d.insert(.{ .segment = 0, .bucket = 2, .tag = 1 }, entryAt(99, 0, 0));
    try testing.expectEqual(99, d.entry(0, 8).offset());
}

test "overwrite replaces the entry with the old offset and phase, in its place" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    const slot: Slot = .{ .segment = 0, .bucket = 1, .tag = 9 };
    try d.insert(slot, headAt(100));
    try d.insert(slot, headAt(200));
    try d.insert(slot, headAt(300));
    var buf: [16]u64 = undefined;
    // The middle one, by offset and phase; another phase does not match.
    var other = headAt(200);
    other.setPhase(1);
    try testing.expect(!try d.overwrite(.{ .segment = 0, .bucket = 2, .tag = 9 }, headAt(250), headAt(200)));
    try testing.expect(try d.overwrite(slot, headAt(400), headAt(200)));
    try testing.expectEqualSlices(u64, &.{ 100, 400, 300 }, chainOffsets(&d, 1, &buf));
    try testing.expectEqual(1, d.overwritten);
    // Not there (other phase): filed at the tail, as insert does.
    try testing.expect(!try d.overwrite(slot, headAt(500), other));
    try testing.expectEqualSlices(u64, &.{ 100, 400, 300, 500 }, chainOffsets(&d, 1, &buf));
    try testing.expectEqual(1, d.overwritten);
}

test "overwriteOnly replaces the entry as overwrite does, and files nothing when it is gone" {
    var raw: [3 * 8192 + 16 * 10]u8 = undefined;
    var d = testDirectory(&raw);
    const slot: Slot = .{ .segment = 0, .bucket = 1, .tag = 9 };
    try d.insert(slot, headAt(100));
    try d.insert(slot, headAt(200));
    var buf: [16]u64 = undefined;
    try testing.expect(try d.overwriteOnly(slot, headAt(400), headAt(200)));
    try testing.expectEqualSlices(u64, &.{ 100, 400 }, chainOffsets(&d, 1, &buf));
    var other = headAt(100);
    other.setPhase(1);
    // `must_overwrite`: not there, so not filed (overwrite would insert it).
    try testing.expect(!try d.overwriteOnly(slot, headAt(500), other));
    try testing.expect(!try d.overwriteOnly(.{ .segment = 0, .bucket = 2, .tag = 9 }, headAt(500), headAt(100)));
    try testing.expectEqualSlices(u64, &.{ 100, 400 }, chainOffsets(&d, 1, &buf));
    try testing.expectEqual(0, chainOffsets(&d, 2, &buf).len);
    try testing.expectEqual(1, d.overwritten);
}
