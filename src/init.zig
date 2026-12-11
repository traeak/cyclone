//! Creating and clearing a cache, as ATS does on spans it clears: the span
//! header (`CacheDisk::open`, `clearDisk`, `delete_all_volumes`), the
//! volumes laid out on cleared spans (`cplist_reconfigure`, the static
//! `create_volume` in CacheProcessor.cc, `CacheDisk::create_volume`), and
//! each stripe's directory cleared (`StripeSM::clear_dir_aio`,
//! `Stripe::_clear_init`, `Stripe::_init_dir`). Pure: no I/O; `cyc-init`
//! writes the result.
//!
//! ATS clears a span when its header is not one it accepts ("disk header
//! different ... clearing the disk": a new span) and on every span with
//! `traffic_server -C clear`. Only that path is ported: every span is
//! cleared and the volumes are created from nothing. Spans already laid
//! out that ATS keeps, grows or partly deletes (`cplist_update`), and
//! spans given to one volume (storage.yaml volume `spans:`), are not.

const std = @import("std");
const span_fmt = @import("format/span.zig");
const stripe_fmt = @import("format/stripe.zig");
const dir_fmt = @import("format/dir.zig");

const StripeBlock = span_fmt.StripeBlock;
const DiskHeader = span_fmt.DiskHeader;
const Geometry = stripe_fmt.Geometry;

const store_block = span_fmt.store_block_size;
/// `STORE_BLOCKS_PER_STRIPE`: volumes are made of 128 MB pieces.
pub const blocks_per_vol: u64 = span_fmt.stripe_block_size / store_block;
/// `MAX_STRIPE_SIZE`, in store blocks.
const max_stripe_blocks: u64 = (512 << 40) / store_block;
/// The smallest volume ATS creates, in MB.
const min_volume_mb = 128;

/// A volume's storage.yaml `size`, as `parse_size_string` reads it.
pub const Size = union(enum) {
    /// No size given: `ConfigVolumes::complement` shares out what the
    /// others leave.
    empty,
    /// `N%`, 0 to 100.
    percent: i32,
    /// An absolute size, in MB (bytes / 1024 / 1024).
    mb: i64,
};

/// One storage.yaml volume. Only `scheme: http` exists in ATS master.
pub const Volume = struct {
    number: i32,
    size: Size,
};

/// One span as `CacheDisk::open` and `clearDisk` leave it, and the volumes
/// later carved out of it.
pub const Disk = struct {
    skip: u64,
    /// Store blocks from `skip` to the end: the header's `num_blocks`.
    len: u64,
    /// The header rounded up to a store block: the bytes ATS writes.
    header_len: u64,
    /// Where the first stripe starts: `skip + header_len`.
    start: u64,
    num_usable_blocks: u64,
    header: DiskHeader,
    /// `vol_info[]`, `num_diskvol_blks` of them.
    vol_info: std.ArrayList(StripeBlock) = .empty,
    /// The free blocks in ATS's queue order, as indexes into `vol_info`.
    free_queue: std.ArrayList(usize) = .empty,
    free_space: u64,
    /// The volume numbers of `disk_stripes`, in order: `num_volumes`.
    volumes: std.ArrayList(i32) = .empty,

    /// `CacheDisk::open` and `clearDisk` for a span of `blocks` store
    /// blocks (the file's size, or storage.yaml's `size` if smaller), its
    /// header at `skip`.
    pub fn init(gpa: std.mem.Allocator, blocks: u64, skip: u64) !Disk {
        if (blocks <= skip / store_block) return error.SpanTooSmall;
        // CacheProcessor::start_internal: blocks - (skip >> STORE_BLOCK_SHIFT).
        const len = blocks - skip / store_block;
        // The header's size by successive approximation, as CacheDisk::open.
        var start = skip;
        var header_len: u64 = 0;
        for (0..3) |_| {
            const l = len * store_block - (start - skip);
            header_len = if (l >= span_fmt.stripe_block_size)
                header_size + (l / span_fmt.stripe_block_size - 1) * span_fmt.stripe_block_len
            else
                header_size;
            start = skip + header_len;
        }
        header_len = std.mem.alignForward(u64, header_len, store_block);
        start = skip + header_len;
        if (len * store_block < start - skip) return error.SpanTooSmall;
        const usable = (len * store_block - (start - skip)) / store_block;

        var d: Disk = .{
            .skip = skip,
            .len = len,
            .header_len = header_len,
            .start = start,
            .num_usable_blocks = usable,
            .header = undefined,
            .free_space = 0,
        };
        errdefer d.deinit(gpa);
        // delete_all_volumes, then update_header: one free block of all.
        d.header = .{
            .magic = span_fmt.disk_header_magic,
            .num_volumes = 0,
            .num_free = 1,
            .num_used = 0,
            .num_diskvol_blks = 1,
            .num_blocks = len,
        };
        try d.vol_info.append(gpa, .{ .offset = start, .len = usable, .number = 0, .type = .none, .free = true });
        try d.free_queue.append(gpa, 0);
        d.free_space = usable;
        return d;
    }

    pub fn deinit(d: *Disk, gpa: std.mem.Allocator) void {
        d.vol_info.deinit(gpa);
        d.free_queue.deinit(gpa);
        d.volumes.deinit(gpa);
    }

    /// `CacheDisk::create_volume`: the first free block big enough, else
    /// the largest, cut down to 128 MB pieces; what is left of the block
    /// becomes a new free block if it is 128 MB or more, and is lost
    /// otherwise. Returns the index in `vol_info` of the block made.
    fn createVolume(d: *Disk, gpa: std.mem.Allocator, number: i32, size_in_blocks: u64) !?usize {
        if (size_in_blocks == 0 or d.free_queue.items.len == 0) return null;
        var size: u64 = @min(size_in_blocks, max_stripe_blocks);

        var found: ?usize = null;
        var closest: usize = 0;
        for (d.free_queue.items, 0..) |b, qi| {
            if (d.vol_info.items[b].len >= size) {
                found = qi;
                break;
            } else if (d.vol_info.items[d.free_queue.items[closest]].len < d.vol_info.items[b].len) {
                closest = qi;
            }
        }
        const qi = found orelse blk: {
            const p = d.vol_info.items[d.free_queue.items[closest]];
            size = p.len - p.len % blocks_per_vol;
            break :blk closest;
        };
        const pi = d.free_queue.orderedRemove(qi);
        d.free_space -= d.vol_info.items[pi].len;

        const new_size = d.vol_info.items[pi].len - size;
        if (new_size >= blocks_per_vol) {
            var rest = d.vol_info.items[pi];
            rest.len -= size;
            rest.offset += size * store_block;
            try d.vol_info.append(gpa, rest);
            try d.free_queue.append(gpa, d.vol_info.items.len - 1);
            d.free_space += rest.len;
            d.header.num_diskvol_blks += 1;
        } else {
            d.header.num_free -= 1;
        }

        const p = &d.vol_info.items[pi];
        p.len = size;
        p.free = false;
        p.number = number;
        p.type = .http;
        d.header.num_used += 1;
        if (std.mem.indexOfScalar(i32, d.volumes.items, number) == null) {
            try d.volumes.append(gpa, number);
            d.header.num_volumes += 1;
        }
        return pi;
    }

    /// The header as `CacheDisk::sync` writes it: `header_len` bytes, the
    /// rest zero.
    pub fn encodeHeader(d: *const Disk, out: []u8) void {
        std.debug.assert(out.len == d.header_len);
        @memset(out, 0);
        d.header.encode(out[0..span_fmt.header_fixed_len]);
        for (d.vol_info.items, 0..) |b, i|
            b.encode(out[span_fmt.header_fixed_len + i * span_fmt.stripe_block_len ..][0..span_fmt.stripe_block_len]);
    }
};

/// `sizeof(DiskHeader)`: the fixed part and one `vol_info`.
const header_size = span_fmt.header_fixed_len + span_fmt.stripe_block_len;

pub const Error = error{
    /// "total volume sizes added up to more than 100%!": ATS creates no
    /// volumes and runs without a cache.
    OverHundredPercent,
    /// "not enough space to create volume": the same.
    NotEnoughSpace,
} || std.mem.Allocator.Error;

/// `cplist_reconfigure` on spans all cleared: creates the volumes of
/// `volumes` (storage.yaml order), or with none one HTTP volume 0 filling
/// every span. Prints ATS's warnings to `warn`.
pub fn layOut(gpa: std.mem.Allocator, disks: []Disk, volumes: []const Volume, warn: *std.Io.Writer) (Error || std.Io.Writer.Error)!void {
    if (volumes.len == 0) {
        for (disks) |*d| {
            const vols = d.free_space * store_block / (max_stripe_blocks * store_block) + 1;
            for (0..vols) |p| {
                const b = d.free_space / (vols - p);
                _ = try d.createVolume(gpa, 0, b);
            }
        }
        return;
    }

    const vols = try gpa.dupe(Volume, volumes);
    defer gpa.free(vols);
    try complement(vols, warn);

    // Percentages to MB, of the space left on all spans in 128 MB pieces.
    var tot_space_in_blks: i64 = 0;
    for (disks) |d| tot_space_in_blks += @intCast(d.num_usable_blocks / blocks_per_vol * blocks_per_vol);
    const absolute = try gpa.alloc(i64, vols.len);
    defer gpa.free(absolute);
    var percent_remaining: f64 = 100.0;
    for (vols, absolute) |v, *abs| {
        abs.* = 0;
        switch (v.size) {
            .empty => {},
            .mb => |mb| abs.* = mb,
            .percent => |pc| {
                if (@as(f64, @floatFromInt(pc)) > percent_remaining) {
                    try warn.print("WARNING: total volume sizes added up to more than 100%!\nWARNING: no volumes created\n", .{});
                    return error.OverHundredPercent;
                }
                var space: i64 = @intFromFloat(@as(f64, @floatFromInt(pc)) / percent_remaining * @as(f64, @floatFromInt(tot_space_in_blks)));
                space >>= 20 - 13;
                space = (space >> 7) << 7; // round down to 128 MB
                abs.* = space;
                tot_space_in_blks -= space << (20 - 13);
                if (space >= min_volume_mb) percent_remaining -= @floatFromInt(pc);
            },
        }
        if (v.size != .empty and abs.* < min_volume_mb) {
            try warn.print("WARNING: the size of volume {d} ({d}) is less than the minimum required volume size {d}\n" ++
                "WARNING: volume {d} is not created\n", .{ v.number, abs.*, min_volume_mb, v.number });
        }
    }

    var next_disk: usize = 0;
    for (vols, absolute) |v, size| {
        if (size < min_volume_mb) continue;
        const size_in_blocks: u64 = @intCast(@divTrunc(size * 1024 * 1024, store_block));
        try createVolume(gpa, disks, v.number, size_in_blocks, &next_disk, warn);
    }
}

/// `ConfigVolumes::complement`: volumes without a size share what the
/// percentages leave, in whole percent.
fn complement(vols: []Volume, warn: *std.Io.Writer) std.Io.Writer.Error!void {
    var empty_node: i32 = 0;
    var remaining: i32 = 100;
    for (vols) |v| switch (v.size) {
        .empty => empty_node += 1,
        .percent => |pc| {
            if (remaining < pc) {
                try warn.print("ERROR: Total volume size (in percent) exceeded 100%\n", .{});
                continue;
            }
            remaining -= pc;
        },
        .mb => {},
    };
    if (empty_node == 0) return;
    for (vols) |*v| {
        if (v.size == .empty) v.size = .{ .percent = @divTrunc(remaining, empty_node) };
    }
}

/// The static `create_volume` in CacheProcessor.cc: 128 MB pieces dealt
/// round the spans from `next_disk`, each span taking one while it has
/// room, then each span's share made with `CacheDisk::create_volume`.
fn createVolume(gpa: std.mem.Allocator, disks: []Disk, number: i32, size_in_blocks: u64, next_disk: *usize, warn: *std.Io.Writer) (Error || std.Io.Writer.Error)!void {
    const sp = try gpa.alloc(u64, disks.len);
    defer gpa.free(sp);
    @memset(sp, 0);
    var left: i64 = @intCast(size_in_blocks);
    var full_disks: usize = 0;
    var i = next_disk.*;
    while (left > 0) {
        if (disks[i].free_space >= sp[i] + blocks_per_vol) {
            sp[i] += blocks_per_vol;
            left -= @intCast(blocks_per_vol);
            full_disks = 0;
        } else {
            full_disks += 1;
            if (full_disks == disks.len) {
                try warn.print("WARNING: not enough space to create volume: [{d}], size: [{d}]\n", .{ number, size_in_blocks >> (20 - 13) });
                return error.NotEnoughSpace;
            }
        }
        i = (i + 1) % disks.len;
    }
    next_disk.* = i;
    for (disks, sp) |*d, *s| {
        while (s.* > 0) {
            const pi = try d.createVolume(gpa, number, s.*) orelse return error.NotEnoughSpace;
            const got = d.vol_info.items[pi].len;
            // ATS asserts each piece is at least 128 MB.
            if (got < blocks_per_vol) return error.NotEnoughSpace;
            s.* -|= got;
        }
    }
}

/// `Stripe::_clear_init`: `raw` (one directory copy, `g.dirLen()` bytes)
/// as ATS clears it: every entry on its segment's free list (`_init_dir`),
/// the write position at the start of the content area, sync serial 0,
/// and the footer a copy of the header's members.
pub fn clearDirectory(raw: []u8, g: Geometry, sector_size: u32, create_time: i64) void {
    std.debug.assert(raw.len == g.dirLen());
    @memset(raw, 0);
    const entries = raw[g.headerLen()..][0 .. g.entryCount() * stripe_fmt.dir_entry_len];
    const per_segment = g.buckets * stripe_fmt.dir_depth;
    for (0..g.segments) |s| {
        // Directory::free_entry pushes each entry on the front of the list.
        var head: u16 = 0;
        const seg = entries[s * per_segment * stripe_fmt.dir_entry_len ..][0 .. per_segment * stripe_fmt.dir_entry_len];
        for (1..stripe_fmt.dir_depth) |l| {
            for (0..g.buckets) |b| {
                const eo: u16 = @intCast(b * stripe_fmt.dir_depth + l);
                std.mem.writeInt(u16, entryWord(seg, eo, 3), head, .little); // dir_set_next
                if (head != 0) std.mem.writeInt(u16, entryWord(seg, head, 2), eo, .little); // dir_set_prev
                head = eo;
            }
        }
        std.mem.writeInt(u16, raw[stripe_fmt.freelist_offset + 2 * s ..][0..2], head, .little);
    }

    const start: i64 = @intCast(g.start);
    const h = raw[0..stripe_fmt.header_footer_len];
    std.mem.writeInt(u32, h[0..4], stripe_fmt.stripe_magic, .little);
    std.mem.writeInt(u16, h[4..6], stripe_fmt.db_version.major, .little);
    std.mem.writeInt(u16, h[6..8], stripe_fmt.db_version.minor, .little);
    std.mem.writeInt(i64, h[8..16], create_time, .little);
    std.mem.writeInt(i64, h[16..24], start, .little); // write_pos
    std.mem.writeInt(i64, h[24..32], start, .little); // last_write_pos
    std.mem.writeInt(i64, h[32..40], start, .little); // agg_pos
    std.mem.writeInt(u32, h[64..68], sector_size, .little);
    // *footer = *header copies the members, freelist[0] the last of them,
    // and not the padding after it, where the header's freelist[1] is: ATS's
    // footer of a stripe of several segments has 0 there.
    const footer = g.footerOffset(.a) - g.skip;
    const members = stripe_fmt.freelist_offset + 2;
    @memcpy(raw[footer..][0..members], h[0..members]);
}

fn entryWord(seg: []u8, index: u16, word: usize) *[2]u8 {
    return seg[@as(usize, index) * stripe_fmt.dir_entry_len + word * 2 ..][0..2];
}

/// What `clear_dir_aio` writes, after `clearDirectory`: copy A whole, then
/// copy B's header block only (`handle_dir_clear`), so copy B is not whole
/// and ATS reads copy A.
pub fn copyBHeaderLen(g: Geometry) u64 {
    return g.footerLen();
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn testDisks(gpa: std.mem.Allocator, sizes: []const u64) ![]Disk {
    const disks = try gpa.alloc(Disk, sizes.len);
    for (disks, sizes) |*d, mb| d.* = try .init(gpa, mb * 1024 * 1024 / store_block, span_fmt.start_pos);
    return disks;
}

fn freeDisks(gpa: std.mem.Allocator, disks: []Disk) void {
    for (disks) |*d| d.deinit(gpa);
    gpa.free(disks);
}

test "one volume of 100% on 160 MB, as the fixture's span" {
    const gpa = testing.allocator;
    const disks = try testDisks(gpa, &.{160});
    defer freeDisks(gpa, disks);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try layOut(gpa, disks, &.{.{ .number = 1, .size = .{ .percent = 100 } }}, &w);
    const d = disks[0];
    // Logged by ATS: "Stripe: 1 Size: 16384", "Stripe Blocks: 1: Free space: 0".
    try testing.expectEqual(1, d.vol_info.items.len);
    try testing.expectEqual(16384, d.vol_info.items[0].offset);
    try testing.expectEqual(16384, d.vol_info.items[0].len);
    try testing.expectEqual(20479, d.header.num_blocks);
    try testing.expectEqual(0, d.header.num_free);
}

test "no volumes: one volume 0 of all, not rounded" {
    const gpa = testing.allocator;
    const disks = try testDisks(gpa, &.{600});
    defer freeDisks(gpa, disks);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try layOut(gpa, disks, &.{}, &w);
    // ATS: "Stripe: 0 Size: 76798".
    try testing.expectEqual(76798, disks[0].vol_info.items[0].len);
    try testing.expectEqual(0, disks[0].vol_info.items[0].number);
}

test "two spans, 30% and 70%, as ATS dealt them" {
    const gpa = testing.allocator;
    const disks = try testDisks(gpa, &.{ 300, 500 });
    defer freeDisks(gpa, disks);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try layOut(gpa, disks, &.{ .{ .number = 1, .size = .{ .percent = 30 } }, .{ .number = 2, .size = .{ .percent = 70 } } }, &w);
    // ATS: span0 "Block No: 1 Size: 16384", "Block No: 2 Size: 16384";
    // span1 "Block No: 2 Size: 49152".
    try testing.expectEqual(2, disks[0].vol_info.items.len);
    try testing.expectEqual(1, disks[0].vol_info.items[0].number);
    try testing.expectEqual(16384, disks[0].vol_info.items[0].len);
    try testing.expectEqual(2, disks[0].vol_info.items[1].number);
    try testing.expectEqual(16384, disks[0].vol_info.items[1].len);
    try testing.expectEqual(1, disks[1].vol_info.items.len);
    try testing.expectEqual(49152, disks[1].vol_info.items[0].len);
}

test "a volume that does not fit creates none" {
    const gpa = testing.allocator;
    const disks = try testDisks(gpa, &.{600});
    defer freeDisks(gpa, disks);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // ATS: "not enough space to create volume: [2], size: [512]".
    try testing.expectError(error.NotEnoughSpace, layOut(gpa, disks, &.{ .{ .number = 1, .size = .{ .mb = 256 } }, .{ .number = 2, .size = .{ .percent = 100 } } }, &w));
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "size: [512]") != null);
}

test "cleared directory as ATS's for a 128 MB stripe" {
    const g = Geometry.compute(16384, 128 * 1024 * 1024, stripe_fmt.default_avg_obj_size);
    const raw = try testing.allocator.alloc(u8, g.dirLen());
    defer testing.allocator.free(raw);
    clearDirectory(raw, g, 4096, 0x6b1b6445);
    // ATS's: freelist[0] 0x4157, the last entry pushed (bucket 4181, row 3).
    try testing.expectEqual(0x4157, std.mem.readInt(u16, raw[72..74], .little));
    const footer = g.footerOffset(.a) - g.skip;
    try testing.expectEqualSlices(u8, raw[0..74], raw[footer..][0..74]);
    const h = stripe_fmt.HeaderFooter.decode(raw[0..stripe_fmt.header_footer_len]);
    try testing.expectEqual(@as(i64, @intCast(g.start)), h.write_pos);
    try testing.expectEqual(4096, h.sector_size);
}
