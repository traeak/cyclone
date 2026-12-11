//! Directory entries (`Dir`), from ATS master src/iocore/cache/P_CacheDir.h.
//!
//! An entry is five little-endian u16 words. ATS reads them only through
//! the `dir_*` macros, so the bit layout below is the layout on disk:
//!
//!   w[0]           offset bits 0-15
//!   w[1] bits 0-7  offset bits 16-23
//!   w[1] bits 8-9  big    (size unit: 512 << 3*big)
//!   w[1] bits 10-15 size  (approximate size = (size+1) units)
//!   w[2] bits 0-11 tag    (12 bits of the key)
//!   w[2] bit 12    phase
//!   w[2] bit 13    head   (first fragment of an object: the vector Doc)
//!   w[2] bit 14    pinned
//!   w[3]           next   (index of the next entry in the segment; 0 = end)
//!   w[4]           offset bits 24-39
//!
//! A free entry reuses w[2] as `prev`, its back link in the free list.

const std = @import("std");
const CacheKey = @import("../key.zig").CacheKey;

pub const entry_len = 10;
/// `DIR_DEPTH`: entries per bucket. Row 0 is the bucket's chain head; rows
/// 1-3 hold overflow entries for any bucket in the segment, or are free.
pub const depth = 4;
pub const tag_bits = 12;
/// `CACHE_BLOCK_SIZE`: the unit of `offset`.
pub const cache_block_size = 512;

pub const Dir = struct {
    w: [5]u16,

    pub fn decode(b: *const [entry_len]u8) Dir {
        var d: Dir = undefined;
        for (&d.w, 0..) |*w, i| w.* = std.mem.readInt(u16, b[i * 2 ..][0..2], .little);
        return d;
    }

    /// Position in the content area, in 512-byte blocks, plus one. 0 means
    /// the entry is empty.
    pub fn offset(d: Dir) u64 {
        return @as(u64, d.w[0]) | (@as(u64, d.w[1] & 0xff) << 16) | (@as(u64, d.w[4]) << 24);
    }

    pub fn isEmpty(d: Dir) bool {
        return d.offset() == 0;
    }

    pub fn big(d: Dir) u2 {
        return @truncate(d.w[1] >> 8);
    }

    pub fn size(d: Dir) u6 {
        return @truncate(d.w[1] >> 10);
    }

    /// `dir_approx_size`: an upper bound on the fragment's length in bytes,
    /// rounded up to 512 << 3*big.
    pub fn approxSize(d: Dir) u64 {
        return (@as(u64, d.size()) + 1) * (@as(u64, cache_block_size) << (3 * @as(u6, d.big())));
    }

    pub fn tag(d: Dir) u12 {
        return @truncate(d.w[2]);
    }

    pub fn phase(d: Dir) u1 {
        return @truncate(d.w[2] >> 12);
    }

    pub fn head(d: Dir) bool {
        return (d.w[2] >> 13) & 1 != 0;
    }

    pub fn pinned(d: Dir) bool {
        return (d.w[2] >> 14) & 1 != 0;
    }

    pub fn next(d: Dir) u16 {
        return d.w[3];
    }

    /// Back link, meaningful only for entries on the free list.
    pub fn prev(d: Dir) u16 {
        return d.w[2];
    }

    pub fn encode(d: Dir, b: *[entry_len]u8) void {
        for (d.w, 0..) |w, i| std.mem.writeInt(u16, b[i * 2 ..][0..2], w, .little);
    }

    /// `dir_set_next`.
    pub fn setNext(d: *Dir, i: u16) void {
        d.w[3] = i;
    }

    /// `dir_set_prev`: overwrites the tag, phase and flags, as on a free
    /// entry.
    pub fn setPrev(d: *Dir, i: u16) void {
        d.w[2] = i;
    }

    /// `dir_set_offset`.
    pub fn setOffset(d: *Dir, o: u64) void {
        d.w[0] = @truncate(o);
        d.w[1] = (d.w[1] & 0xff00) | @as(u16, @as(u8, @truncate(o >> 16)));
        d.w[4] = @truncate(o >> 24);
    }

    /// `dir_set_approx_size`: the smallest unit whose 64 multiples reach
    /// `s`, and the count of units minus one. `s` is a length already
    /// rounded by `roundToApproxSize`, as ATS passes `agg_len`.
    pub fn setApproxSize(d: *Dir, s: u64) void {
        var b: u2 = 0;
        while (b < 3 and s > sizeWithBlock(b)) b += 1;
        const units = (s - 1) / blockSize(b);
        d.w[1] = (d.w[1] & 0xff) | @as(u16, b) << 8 | @as(u16, @as(u6, @intCast(units))) << 10;
    }

    /// `dir_set_tag`: the low 12 bits of `t`.
    pub fn setTag(d: *Dir, t: u32) void {
        d.w[2] = (d.w[2] & ~@as(u16, 0xfff)) | @as(u16, @as(u12, @truncate(t)));
    }

    pub fn setPhase(d: *Dir, p: u1) void {
        d.w[2] = (d.w[2] & ~@as(u16, 1 << 12)) | @as(u16, p) << 12;
    }

    pub fn setHead(d: *Dir, h: bool) void {
        d.w[2] = (d.w[2] & ~@as(u16, 1 << 13)) | @as(u16, @intFromBool(h)) << 13;
    }

    pub fn setPinned(d: *Dir, p: bool) void {
        d.w[2] = (d.w[2] & ~@as(u16, 1 << 14)) | @as(u16, @intFromBool(p)) << 14;
    }

    /// `dir_clear`.
    pub const empty: Dir = .{ .w = @splat(0) };
};

/// `DIR_BLOCK_SIZE(b)`: the size unit for `big` = b.
pub fn blockSize(b: u2) u64 {
    return @as(u64, cache_block_size) << (3 * @as(u6, b));
}

/// `DIR_SIZE_WITH_BLOCK(b)`: the largest size the 6-bit count reaches.
pub fn sizeWithBlock(b: u2) u64 {
    return 64 * blockSize(b);
}

/// `round_to_approx_dir_size`: `l` rounded up to the unit an entry would
/// record it in.
pub fn roundToApproxDirSize(l: u64) u64 {
    var b: u2 = 0;
    while (b < 3 and l > sizeWithBlock(b)) b += 1;
    return std.mem.alignForward(u64, l, blockSize(b));
}

/// `Stripe::round_to_approx_size`: the space a Doc of length `l` takes in
/// the content area, also rounded to the stripe's sector size.
pub fn roundToApproxSize(l: u64, sector_size: u64) u64 {
    return std.mem.alignForward(u64, roundToApproxDirSize(l), sector_size);
}

/// Where a key lives in a directory (`Directory::probe`).
pub const Slot = struct {
    segment: u64,
    bucket: u64,
    tag: u12,

    pub fn of(key: *const CacheKey, segments: u64, buckets: u64) Slot {
        return .{
            .segment = key.slice32(0) % segments,
            .bucket = key.slice32(1) % buckets,
            .tag = @truncate(key.slice32(2)),
        };
    }
};

/// `Directory::init_segment`: segment `seg` (`buckets * depth` entries)
/// emptied, the entries of rows 1 to 3 pushed on its free list bucket by
/// bucket, row by row, each on the front (`free_entry`). Returns the free
/// list's new head, `freelist[s]`.
pub fn initSegment(seg: []u8, buckets: u64) u16 {
    @memset(seg[0 .. buckets * depth * entry_len], 0);
    var head: u16 = 0;
    for (1..depth) |l| {
        for (0..buckets) |b| {
            const eo: u16 = @intCast(b * depth + l);
            std.mem.writeInt(u16, seg[@as(usize, eo) * entry_len + 6 ..][0..2], head, .little); // dir_set_next
            if (head != 0) std.mem.writeInt(u16, seg[@as(usize, head) * entry_len + 4 ..][0..2], eo, .little); // dir_set_prev
            head = eo;
        }
    }
    return head;
}

/// What `Directory::clear_corrupt_segments` clears a segment for: its
/// links (`segment_links_valid`: every chain from a bucket's head, then the
/// free list, may reach only entries of rows 1 to 3 inside the segment,
/// each once in all) or an entry's offset past `max_offset`, the stripe's
/// last block (`segment_offsets_valid`).
pub fn segmentCorrupt(seg: []const u8, buckets: u64, freelist_head: u16, max_offset: u64) bool {
    const entries = buckets * depth;
    var seen: std.StaticBitSet(1 << 16) = .empty;
    for (0..buckets) |b| {
        if (!walkLinks(seg, entries, &seen, nextOf(seg, b * depth))) return true;
    }
    if (!walkLinks(seg, entries, &seen, freelist_head)) return true;
    for (0..entries) |e| {
        if (Dir.decode(seg[e * entry_len ..][0..entry_len]).offset() > max_offset) return true;
    }
    return false;
}

fn nextOf(seg: []const u8, i: u64) u16 {
    return std.mem.readInt(u16, seg[i * entry_len + 6 ..][0..2], .little);
}

fn walkLinks(seg: []const u8, entries: u64, seen: *std.StaticBitSet(1 << 16), start: u16) bool {
    var next = start;
    while (next != 0) {
        if (next >= entries or next % depth == 0 or seen.isSet(next)) return false;
        seen.set(next);
        next = nextOf(seg, next);
    }
    return true;
}

test "decode entry bits" {
    // offset 0x12_3456_789A, big 2, size 5, tag 0xABC, phase 1, head 1,
    // pinned 0, next 77.
    var b: [entry_len]u8 = undefined;
    const w = [5]u16{ 0x789A, 0x56 | (2 << 8) | (5 << 10), 0xABC | (1 << 12) | (1 << 13), 77, 0x1234 };
    for (w, 0..) |v, i| std.mem.writeInt(u16, b[i * 2 ..][0..2], v, .little);
    const d = Dir.decode(&b);
    try std.testing.expectEqual(0x12_3456_789A, d.offset());
    try std.testing.expectEqual(2, d.big());
    try std.testing.expectEqual(5, d.size());
    try std.testing.expectEqual(6 * (512 << 6), d.approxSize());
    try std.testing.expectEqual(0xABC, d.tag());
    try std.testing.expectEqual(1, d.phase());
    try std.testing.expect(d.head());
    try std.testing.expect(!d.pinned());
    try std.testing.expectEqual(77, d.next());
    try std.testing.expect(!d.isEmpty());

    var again: [entry_len]u8 = undefined;
    d.encode(&again);
    try std.testing.expectEqualSlices(u8, &b, &again);
}

test "slot from key slices" {
    const k = try CacheKey.parseHex(.md5, "0a000000" ++ "07000000" ++ "cdab0000" ++ "00000000");
    const s = Slot.of(&k, 3, 5);
    try std.testing.expectEqual(10 % 3, s.segment);
    try std.testing.expectEqual(7 % 5, s.bucket);
    try std.testing.expectEqual(0xbcd, s.tag);
}

test "setters write the fields the getters read" {
    var d: Dir = .empty;
    d.setNext(77);
    d.setOffset(0x12_3456_789a);
    d.setApproxSize(roundToApproxSize(1052891, 4096));
    d.setTag(0xabcde);
    d.setPhase(1);
    d.setHead(true);
    d.setPinned(false);
    try std.testing.expectEqual(0x12_3456_789a, d.offset());
    try std.testing.expectEqual(0xcde, d.tag());
    try std.testing.expectEqual(1, d.phase());
    try std.testing.expect(d.head());
    try std.testing.expect(!d.pinned());
    try std.testing.expectEqual(77, d.next());
    d.setHead(false);
    try std.testing.expect(!d.head());
    try std.testing.expectEqual(1, d.phase());
}

test "approximate sizes as the fixture's entries have them" {
    // Doc lengths ATS wrote and the sizes its entries record (sector 4096).
    const cases = [_][2]u64{ .{ 3846, 4096 }, .{ 6409, 8192 }, .{ 2480, 4096 }, .{ 1048576, 1048576 }, .{ 1052891, 1081344 }, .{ 1061089, 1081344 } };
    for (cases) |c| {
        const r = roundToApproxSize(c[0], 4096);
        try std.testing.expectEqual(c[1], r);
        var d: Dir = .empty;
        d.setApproxSize(r);
        try std.testing.expectEqual(c[1], d.approxSize());
    }
    // Unit boundaries: 64 units of 512, then of 4 KB, 32 KB, 256 KB.
    try std.testing.expectEqual(32768, roundToApproxDirSize(32768));
    try std.testing.expectEqual(36864, roundToApproxDirSize(32769));
    try std.testing.expectEqual(2 * 1024 * 1024 + 256 * 1024, roundToApproxDirSize(2 * 1024 * 1024 + 1));
}

test "segment checks as ATS's" {
    const buckets = 8;
    var seg: [buckets * depth * entry_len]u8 = undefined;
    var head = initSegment(&seg, buckets);
    try std.testing.expectEqual(buckets * depth - 1, head);
    try std.testing.expect(!segmentCorrupt(&seg, buckets, head, 100));
    // A free list through a bucket head.
    try std.testing.expect(segmentCorrupt(&seg, buckets, 4, 100));
    // A chain from bucket 0 into an entry of the free list: seen twice.
    std.mem.writeInt(u16, seg[6..8], 5, .little);
    try std.testing.expect(segmentCorrupt(&seg, buckets, head, 100));
    head = initSegment(&seg, buckets);
    // An offset past the stripe.
    var d = Dir.decode(seg[0..entry_len]);
    d.setOffset(101);
    d.encode(seg[0..entry_len]);
    try std.testing.expect(segmentCorrupt(&seg, buckets, head, 100));
    try std.testing.expect(!segmentCorrupt(&seg, buckets, head, 101));
}
