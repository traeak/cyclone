//! An open stripe: geometry, both directory copies' headers and footers,
//! and the copy ATS would use.

const std = @import("std");
const Io = std.Io;
const fmt = @import("format/stripe.zig");
const span_mod = @import("span.zig");
const span_fmt = @import("format/span.zig");
const Span = span_mod.Span;
const StripeBlock = span_mod.StripeBlock;
const Issue = span_mod.Issue;
const recover_mod = @import("recover.zig");
const Directory = @import("dir_edit.zig").Directory;
const dir_fmt = @import("format/dir.zig");

const seg_unknown = 0;
const seg_ok = 1;
const seg_corrupt = 2;

pub const Geometry = fmt.Geometry;
pub const HeaderFooter = fmt.HeaderFooter;
pub const Copy = fmt.Copy;

/// Header and footer of one directory copy. Null when the bytes could not
/// be read (past the end of the span).
pub const CopyInfo = struct {
    header: ?HeaderFooter,
    footer: ?HeaderFooter,

    /// Header and footer both present with the stripe magic.
    pub fn magicOk(c: CopyInfo) bool {
        const h = c.header orelse return false;
        const f = c.footer orelse return false;
        return h.magic == fmt.stripe_magic and f.magic == fmt.stripe_magic;
    }
};

pub const Stripe = struct {
    span: *const Span,
    /// Index of this stripe's block in `span.blocks`.
    block_index: usize,
    block: StripeBlock,
    avg_obj_size: u32,
    geometry: Geometry,
    copies: [2]CopyInfo,
    /// The copy ATS would use, or null if it would clear the stripe.
    chosen: ?Copy,
    /// `freelist[segments]` of the chosen copy: head entry of each
    /// segment's free list. Empty when no copy is usable.
    freelist: []u16,
    /// The chosen copy's entries, as on disk (10 bytes each, segment after
    /// segment), once `loadDirectory` has read them. Null: lookups read
    /// the directory from the span.
    entries: ?[]u8 = null,
    /// Per segment, whether ATS clears it when it loads the directory
    /// (`_clear_corrupt_dir_segments`), as far as known: `seg_unknown`,
    /// `seg_ok` or `seg_corrupt`. Found when a lookup first reads the
    /// segment from the span; a directory loaded into memory has its
    /// corrupt segments cleared there (`cleared_segments`).
    seg_state: []std.atomic.Value(u8) = &.{},
    /// Segments `loadDirectory` cleared as ATS clears them at load.
    cleared_segments: u64 = 0,
    /// What ATS's startup recovery does to this stripe, once
    /// `recoverInMemory` has applied it to `entries`.
    recovery: ?Recovery = null,
    /// Set while a writer owns the stripe (`store.zig`, cyclone-d
    /// --writable): its directory in memory, changed as Docs are written.
    /// `header()` and `entries` then come from it, and every reader holds
    /// `live.lock` while it uses them (`readLock`).
    live: ?*Live = null,

    pub const Live = struct {
        dir: Directory,
        io: Io,
        lock: Io.Mutex = .init,
        /// The writer's preservation table (`cyclone-d --writable`): readers
        /// hold their earliest fragments in it (`begin_read`), and its
        /// lookaside holds evacuated earliest fragments not yet filed
        /// (`dir_lookaside_probe`). Under `lock`.
        evac: ?*@import("evacuate.zig").Table = null,
    };

    pub const Recovery = struct {
        outcome: recover_mod.Outcome,
        /// Entries in use that the clearing emptied.
        cleared: u64,
    };

    /// Reads the stripe's directory headers and footers. Fails only on I/O
    /// errors; an unusable stripe opens with `chosen == null`.
    pub fn open(gpa: std.mem.Allocator, io: Io, span: *const Span, block_index: usize, avg_obj_size: u32) !Stripe {
        const block = span.blocks[block_index];
        const g = Geometry.compute(block.offset, block.byteLen(), avg_obj_size);

        var copies: [2]CopyInfo = undefined;
        for (&copies, [_]Copy{ .a, .b }) |*c, which| {
            c.* = .{
                .header = try readHeaderFooter(io, span, g.copyOffset(which)),
                .footer = try readHeaderFooter(io, span, g.footerOffset(which)),
            };
        }

        var chosen: ?Copy = null;
        if (copies[0].header != null and copies[0].footer != null and copies[1].header != null and copies[1].footer != null) {
            chosen = fmt.chooseCopy(copies[0].header.?.sync_serial, copies[0].footer.?.sync_serial, copies[1].header.?.sync_serial, copies[1].footer.?.sync_serial);
        }
        if (chosen) |c| {
            const info = copies[@backingInt(c)];
            if (!info.header.?.usable() or info.footer.?.magic != fmt.stripe_magic) chosen = null;
            // _dir_header_is_valid: ATS clears a directory whose positions
            // lie outside the stripe.
            if (chosen != null and !g.positionsInside(info.header.?)) chosen = null;
        }

        var freelist: []u16 = &.{};
        if (chosen) |c| {
            const raw = try gpa.alloc(u8, g.segments * 2);
            defer gpa.free(raw);
            if (try span.file.readPositionalAll(io, raw, g.copyOffset(c) + fmt.freelist_offset) != raw.len) return error.Truncated;
            freelist = try gpa.alloc(u16, g.segments);
            for (freelist, 0..) |*f, i| f.* = std.mem.readInt(u16, raw[i * 2 ..][0..2], .little);
        }
        errdefer gpa.free(freelist);
        const seg_state = try gpa.alloc(std.atomic.Value(u8), freelist.len);
        @memset(seg_state, .init(seg_unknown));

        return .{
            .span = span,
            .block_index = block_index,
            .block = block,
            .avg_obj_size = avg_obj_size,
            .geometry = g,
            .copies = copies,
            .chosen = chosen,
            .freelist = freelist,
            .seg_state = seg_state,
        };
    }

    pub fn close(self: *Stripe, gpa: std.mem.Allocator) void {
        gpa.free(self.freelist);
        gpa.free(self.seg_state);
        // A writer's entries are its directory's, freed with it.
        if (self.live == null) if (self.entries) |e| gpa.free(e);
        self.* = undefined;
    }

    /// Reads the chosen copy's entries into memory, as ATS keeps them, so a
    /// lookup walks its bucket without reading the span. Takes
    /// `geometry.entryCount() * 10` bytes. Does nothing for a stripe with
    /// no usable directory, or one already loaded.
    pub fn loadDirectory(self: *Stripe, gpa: std.mem.Allocator, io: Io) !void {
        if (self.entries != null) return;
        const copy = self.chosen orelse return;
        const g = self.geometry;
        const raw = try gpa.alloc(u8, g.entryCount() * fmt.dir_entry_len);
        errdefer gpa.free(raw);
        // A segment (at most 640 KB) per read.
        const seg_len = g.buckets * fmt.dir_depth * fmt.dir_entry_len;
        const base = g.entriesOffset(copy);
        var off: u64 = 0;
        var s: usize = 0;
        while (off < raw.len) : ({
            off += seg_len;
            s += 1;
        }) {
            const chunk = raw[@intCast(off)..][0..@intCast(seg_len)];
            if (try self.span.file.readPositionalAll(io, chunk, base + off) != chunk.len) return error.Truncated;
            if (self.clearIfCorrupt(s, chunk)) self.cleared_segments += 1;
            self.seg_state[s].store(seg_ok, .release);
        }
        self.entries = raw;
    }

    /// Loads the directory and changes it in memory as ATS's startup
    /// recovery would (`recover.zig`), so lookups see what a restarted ATS
    /// would find. The span is not written. Does nothing for a stripe with
    /// no usable directory, or one already recovered.
    pub fn recoverInMemory(self: *Stripe, gpa: std.mem.Allocator, io: Io) !void {
        if (self.recovery != null) return;
        const h = self.header() orelse return;
        try self.loadDirectory(gpa, io);
        const outcome = try recover_mod.scan(gpa, io, self.span.file, self.geometry, h);
        var cleared: u64 = 0;
        switch (outcome) {
            .unsynced, .nothing => {},
            .clear => |c| {
                var d = try @import("dir_edit.zig").Directory.read(gpa, io, self);
                defer d.deinit(gpa);
                cleared = try recover_mod.apply(&d, c);
                @memcpy(self.entries.?, d.entriesBytes());
                for (self.freelist, 0..) |*f, s| f.* = d.freelistHead(s);
            },
            .clear_all => {
                const e = self.entries.?;
                for (0..e.len / 10) |i| {
                    if (std.mem.readInt(u16, e[i * 10 ..][0..2], .little) != 0 or e[i * 10 + 2] != 0 or
                        std.mem.readInt(u16, e[i * 10 + 8 ..][0..2], .little) != 0) cleared += 1;
                }
                @memset(e, 0);
            },
        }
        self.recovery = .{ .outcome = outcome, .cleared = cleared };
    }

    /// `Directory::clear_corrupt_segments` for segment `s`, read from the
    /// span into `seg`: when ATS would clear it at load, it is cleared
    /// (`init_segment`) and its free list head set. Returns whether it was.
    pub fn clearIfCorrupt(self: *const Stripe, s: usize, seg: []u8) bool {
        const g = self.geometry;
        if (!dir_fmt.segmentCorrupt(seg, g.buckets, self.freelist[s], g.maxDirOffset())) return false;
        self.freelist[s] = dir_fmt.initSegment(seg, g.buckets);
        return true;
    }

    /// Whether ATS clears segment `s` when it loads the directory, for a
    /// stripe read from the span (`entries` null): read and checked the
    /// first time it is asked.
    pub fn segmentCleared(self: *const Stripe, io: Io, s: u64) !bool {
        switch (self.seg_state[@intCast(s)].load(.acquire)) {
            seg_ok => return false,
            seg_corrupt => return true,
            else => {},
        }
        const copy = self.chosen orelse return error.NoUsableDirectory;
        const g = self.geometry;
        const n: usize = @intCast(g.buckets * fmt.dir_depth * fmt.dir_entry_len);
        // Up to 640 KB: not on a connection thread's stack.
        const buf = try std.heap.page_allocator.alloc(u8, n);
        defer std.heap.page_allocator.free(buf);
        if (try self.span.file.readPositionalAll(io, buf, g.entriesOffset(copy) + s * n) != n) return error.Truncated;
        const bad = dir_fmt.segmentCorrupt(buf[0..n], g.buckets, self.freelist[@intCast(s)], g.maxDirOffset());
        self.seg_state[@intCast(s)].store(if (bad) seg_corrupt else seg_ok, .release);
        return bad;
    }

    /// Hands the stripe to a writer: from now on `header()` and `entries`
    /// are `live`'s, which must outlive the stripe's use.
    pub fn goLive(self: *Stripe, gpa: std.mem.Allocator, live: *Live) void {
        if (self.entries) |e| gpa.free(e);
        self.entries = live.dir.entriesMut();
        self.live = live;
    }

    /// Held while reading `header()` or `entries` of a stripe a writer
    /// owns; nothing for others. Not recursive.
    pub fn readLock(self: *const Stripe) void {
        if (self.live) |l| l.lock.lockUncancelable(l.io);
    }

    pub fn readUnlock(self: *const Stripe) void {
        if (self.live) |l| l.lock.unlock(l.io);
    }

    /// Header of the copy in use, or a snapshot of the writer's directory
    /// header (taking its lock: not under `readLock`).
    pub fn header(self: *const Stripe) ?HeaderFooter {
        if (self.live) |l| {
            l.lock.lockUncancelable(l.io);
            defer l.lock.unlock(l.io);
            return l.dir.header();
        }
        return self.headerLocked();
    }

    /// `header()` for a caller already under `readLock`.
    pub fn headerLocked(self: *const Stripe) ?HeaderFooter {
        if (self.live) |l| return l.dir.header();
        const c = self.chosen orelse return null;
        return self.copies[@backingInt(c)].header;
    }

    /// The text ATS hashes to place this stripe.
    pub fn hashText(self: *const Stripe, w: *Io.Writer) Io.Writer.Error!void {
        try self.span.stripeHashText(w, self.block);
    }

    /// Consistency checks on the chosen header.
    pub fn check(self: *const Stripe, arena: std.mem.Allocator) ![]Issue {
        var issues: std.ArrayList(Issue) = .empty;
        const add = struct {
            fn f(list: *std.ArrayList(Issue), a: std.mem.Allocator, sev: Issue.Severity, comptime f_: []const u8, args: anytype) !void {
                try list.append(a, .{ .severity = sev, .message = try std.fmt.allocPrint(a, f_, args) });
            }
        }.f;

        const g = self.geometry;
        const a_header_ok = if (self.copies[0].header) |h| h.magic == fmt.stripe_magic else false;
        if (!self.copies[0].magicOk() and !self.copies[1].magicOk()) {
            if (a_header_ok) {
                try add(&issues, arena, .warning, "header magic found but no footer where avg_obj_size {d} puts it; the volume's avg_obj_size is probably different (see the suggestion below)", .{self.avg_obj_size});
            } else {
                try add(&issues, arena, .warning, "no stripe header magic: this stripe was never initialized, or it was cleared", .{});
            }
            return issues.items;
        }
        const h = self.header() orelse {
            const by_serial = fmt.chooseCopy(
                if (self.copies[0].header) |x| x.sync_serial else 0,
                if (self.copies[0].footer) |x| x.sync_serial else 0,
                if (self.copies[1].header) |x| x.sync_serial else 0,
                if (self.copies[1].footer) |x| x.sync_serial else 0,
            );
            if (by_serial) |c| if (self.copies[@backingInt(c)].header) |ch| if (!g.positionsInside(ch)) {
                try add(&issues, arena, .warning, "write position outside the stripe in copy {s}: ATS clears this directory", .{@tagName(c)});
                return issues.items;
            };
            try add(&issues, arena, .warning, "no usable directory copy (sync serials disagree, or the version is unsupported); ATS would clear this stripe", .{});
            return issues.items;
        };

        if (h.version.major != fmt.db_version.major or h.version.minor > fmt.db_version.minor)
            try add(&issues, arena, .note, "cache DB version {f}; cyclone targets {f}", .{ h.version, fmt.db_version });
        const end = g.skip + g.len;
        if (h.write_pos < g.start or h.write_pos > end)
            try add(&issues, arena, .warning, "write_pos {d} is outside the content area [{d}, {d})", .{ h.write_pos, g.start, end });
        if (h.agg_pos < g.start or h.agg_pos > end)
            try add(&issues, arena, .note, "agg_pos {d} is outside the content area", .{h.agg_pos});
        if (h.phase > 1)
            try add(&issues, arena, .warning, "phase is {d}, expected 0 or 1", .{h.phase});
        if (h.sector_size == 0 or h.sector_size > span_fmt.store_block_size or !std.math.isPowerOfTwo(h.sector_size))
            try add(&issues, arena, .warning, "sector_size {d} is not a power of two up to 8192", .{h.sector_size});
        // Not checked: `dirty` (the shutdown sync writes it still set) and
        // `generation` (ATS master never sets it, so it stays 0).
        const per_segment = g.buckets * fmt.dir_depth;
        for (self.freelist, 0..) |head, s| {
            if (head >= per_segment)
                try add(&issues, arena, .warning, "segment {d}: freelist head {d} is past the segment's {d} entries", .{ s, head, per_segment });
        }
        return issues.items;
    }
};

fn readHeaderFooter(io: Io, span: *const Span, offset: u64) !?HeaderFooter {
    var buf: [fmt.header_footer_len]u8 = undefined;
    if (offset + buf.len > span.size) return null;
    if (try span.file.readPositionalAll(io, &buf, offset) != buf.len) return null;
    return HeaderFooter.decode(&buf);
}

/// A geometry that fits a directory length found on disk, and the range of
/// `avg_obj_size` values that produce it.
pub const Candidate = struct {
    avg_min: u32,
    avg_max: u32,
    segments: u64,
    buckets: u64,
};

pub const Diagnosis = struct {
    /// Directory copy length implied by where the footer was found.
    dir_len: u64,
    candidates: []Candidate,
};

/// When the footer is not where `avg_obj_size` says, look for it: scan the
/// stripe in store-block steps for a block that matches header A's magic,
/// serial and create time. Its position gives the directory length, which
/// narrows down `avg_obj_size`. Returns null if header A is not valid or no
/// footer is found.
pub fn diagnoseGeometry(gpa: std.mem.Allocator, io: Io, span: *const Span, block: StripeBlock) !?Diagnosis {
    const a = try readHeaderFooter(io, span, block.offset) orelse return null;
    if (a.magic != fmt.stripe_magic) return null;

    const store = span_fmt.store_block_size;
    // A directory never takes more than 1/8 of a stripe with sane
    // avg_obj_size values; cap the scan so huge stripes stay quick.
    const limit = @min(block.byteLen() / 8, 256 * 1024 * 1024);
    var chunk = try gpa.alloc(u8, 4 * 1024 * 1024);
    defer gpa.free(chunk);

    var pos: u64 = 2 * store; // smallest copy: header + entries + footer
    const found: u64 = scan: while (pos < limit) {
        const n = try span.file.readPositionalAll(io, chunk, block.offset + pos);
        if (n < fmt.header_footer_len) return null;
        var off: usize = 0;
        while (off + fmt.header_footer_len <= n) : (off += store) {
            const f = HeaderFooter.decode(chunk[off..][0..fmt.header_footer_len]);
            if (f.magic == fmt.stripe_magic and f.sync_serial == a.sync_serial and f.create_time == a.create_time)
                break :scan pos + off;
        }
        pos += n / store * store;
    } else return null;

    const dir_len = found + store;
    var candidates: std.ArrayList(Candidate) = .empty;
    errdefer candidates.deinit(gpa);
    // Directory size shrinks as avg_obj_size grows (nearly monotonic), so
    // binary-search the edges of the matching range, then sweep it with a
    // margin to catch any small wiggles from the three-pass sizing.
    const min_avg: u32 = 64;
    const max_avg: u32 = 4 * 1024 * 1024;
    const dirLenAt = struct {
        fn f(blk: StripeBlock, avg_size: u32) u64 {
            return Geometry.compute(blk.offset, blk.byteLen(), avg_size).dirLen();
        }
    }.f;
    var lo = min_avg; // first avg with dirLen <= dir_len
    var hi = max_avg;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (dirLenAt(block, mid) <= dir_len) hi = mid else lo = mid + 1;
    }
    var top = lo; // last avg with dirLen >= dir_len
    hi = max_avg;
    while (top < hi) {
        const mid = top + (hi - top + 1) / 2;
        if (dirLenAt(block, mid) >= dir_len) top = mid else hi = mid - 1;
    }
    const margin = 1024;
    var avg: u32 = @max(min_avg, lo -| margin);
    while (avg <= @min(max_avg, top + margin)) : (avg += 1) {
        const g = Geometry.compute(block.offset, block.byteLen(), avg);
        if (g.dirLen() != dir_len) continue;
        if (candidates.items.len != 0) {
            const last = &candidates.items[candidates.items.len - 1];
            if (last.segments == g.segments and last.buckets == g.buckets and last.avg_max + 1 == avg) {
                last.avg_max = avg;
                continue;
            }
        }
        try candidates.append(gpa, .{ .avg_min = avg, .avg_max = avg, .segments = g.segments, .buckets = g.buckets });
    }
    return .{ .dir_len = dir_len, .candidates = try candidates.toOwnedSlice(gpa) };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Writes a span with one 128 MB stripe whose copies have the given sync
/// serials, laid out for `avg_obj_size` 8000.
fn writeTestStripe(io: Io, dir: Io.Dir, name: []const u8, serials: [4]u32) !Geometry {
    const size: u64 = 160 * 1024 * 1024;
    const file = try dir.createFile(io, name, .{});
    defer file.close(io);
    try file.setLength(io, size);

    var dh: [span_fmt.header_fixed_len + span_fmt.stripe_block_len]u8 = @splat(0);
    std.mem.writeInt(u32, dh[0..4], span_fmt.disk_header_magic, .little);
    std.mem.writeInt(u32, dh[4..8], 1, .little);
    std.mem.writeInt(u32, dh[12..16], 1, .little);
    std.mem.writeInt(u32, dh[16..20], 1, .little);
    std.mem.writeInt(u64, dh[24..32], span_fmt.expectedBlocks(size, 8192), .little);
    std.mem.writeInt(u64, dh[32..40], 16384, .little);
    std.mem.writeInt(u64, dh[40..48], 16384, .little); // 128 MB
    std.mem.writeInt(i32, dh[48..52], 1, .little);
    std.mem.writeInt(u32, dh[52..56], 1, .little);
    try file.writePositionalAll(io, &dh, 8192);

    const g = Geometry.compute(16384, 128 * 1024 * 1024, fmt.default_avg_obj_size);
    const spots = [_]u64{ g.copyOffset(.a), g.footerOffset(.a), g.copyOffset(.b), g.footerOffset(.b) };
    for (spots, serials) |off, serial| {
        var hf: [fmt.header_footer_len]u8 = @splat(0);
        std.mem.writeInt(u32, hf[0..4], fmt.stripe_magic, .little);
        std.mem.writeInt(u16, hf[4..6], 24, .little);
        std.mem.writeInt(u16, hf[6..8], 3, .little);
        std.mem.writeInt(i64, hf[8..16], 1700000000, .little);
        std.mem.writeInt(i64, hf[16..24], @intCast(g.start), .little);
        std.mem.writeInt(i64, hf[24..32], @intCast(g.start), .little);
        std.mem.writeInt(i64, hf[32..40], @intCast(g.start), .little);
        std.mem.writeInt(u32, hf[52..56], serial, .little);
        std.mem.writeInt(u32, hf[64..68], 4096, .little);
        std.mem.writeInt(u16, hf[72..74], 4181 * 4 + 3, .little); // freelist[0]
        try file.writePositionalAll(io, &hf, off);
    }
    return g;
}

test "open a stripe and choose its directory copy" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const g = try writeTestStripe(io, tmp.dir, "s.db", .{ 3, 3, 2, 2 });
    const path = try tmp.dir.realPathFileAlloc(io, "s.db", testing.allocator);
    defer testing.allocator.free(path);

    var span = try Span.open(testing.allocator, io, path, .{});
    defer span.close(testing.allocator, io);
    var stripe = try Stripe.open(testing.allocator, io, &span, 0, fmt.default_avg_obj_size);
    defer stripe.close(testing.allocator);

    try testing.expectEqual(Copy.a, stripe.chosen.?);
    try testing.expectEqual(3, stripe.header().?.sync_serial);
    try testing.expectEqualSlices(u16, &.{4181 * 4 + 3}, stripe.freelist);
    try testing.expectEqual(g.start, stripe.geometry.start);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(0, (try stripe.check(arena.allocator())).len);
}

test "torn copy A falls back to B" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try writeTestStripe(io, tmp.dir, "s.db", .{ 4, 3, 2, 2 });
    const path = try tmp.dir.realPathFileAlloc(io, "s.db", testing.allocator);
    defer testing.allocator.free(path);

    var span = try Span.open(testing.allocator, io, path, .{});
    defer span.close(testing.allocator, io);
    var stripe = try Stripe.open(testing.allocator, io, &span, 0, fmt.default_avg_obj_size);
    defer stripe.close(testing.allocator);
    try testing.expectEqual(Copy.b, stripe.chosen.?);
}

test "wrong avg_obj_size: no copy, and the footer scan finds the real size" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const g = try writeTestStripe(io, tmp.dir, "s.db", .{ 3, 3, 2, 2 });
    const path = try tmp.dir.realPathFileAlloc(io, "s.db", testing.allocator);
    defer testing.allocator.free(path);

    var span = try Span.open(testing.allocator, io, path, .{});
    defer span.close(testing.allocator, io);
    var stripe = try Stripe.open(testing.allocator, io, &span, 0, 32000);
    defer stripe.close(testing.allocator);
    try testing.expectEqual(null, stripe.chosen);

    const d = (try diagnoseGeometry(testing.allocator, io, &span, span.blocks[0])).?;
    defer testing.allocator.free(d.candidates);
    try testing.expectEqual(g.dirLen(), d.dir_len);
    const first = d.candidates[0].avg_min;
    const last = d.candidates[d.candidates.len - 1].avg_max;
    try testing.expect(first <= fmt.default_avg_obj_size and fmt.default_avg_obj_size <= last);
}

test "a directory with its write position outside the stripe is not used" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const g = try writeTestStripe(io, tmp.dir, "s.db", .{ 3, 3, 2, 2 });
    const file = try tmp.dir.openFile(io, "s.db", .{ .mode = .read_write });
    var b: [8]u8 = undefined;
    std.mem.writeInt(i64, &b, @intCast(g.skip + g.len + 8192), .little);
    try file.writePositionalAll(io, &b, g.copyOffset(.a) + 16);
    file.close(io);
    const path = try tmp.dir.realPathFileAlloc(io, "s.db", testing.allocator);
    defer testing.allocator.free(path);
    var span = try Span.open(testing.allocator, io, path, .{});
    defer span.close(testing.allocator, io);
    var stripe = try Stripe.open(testing.allocator, io, &span, 0, fmt.default_avg_obj_size);
    defer stripe.close(testing.allocator);
    // ATS: "write position outside the stripe ... clearing".
    try testing.expectEqual(null, stripe.chosen);
}
