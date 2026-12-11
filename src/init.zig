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
//! out that ATS keeps, grows or partly deletes (`cplist_update`) are not.
//! Volumes given spans (storage.yaml volume `spans:`) are laid out as ATS
//! lays them out, quirks included: a span a volume uses at 100% is the
//! volume's alone ("exclusive", `forced_volume_num`), filled first
//! (`fillExclusiveDisks`); a span used at less than 100% gives the volume
//! no space at all, and one used with a size in bytes gives it that size
//! dealt over every span with room, as a volume without spans.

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
    /// Its `spans:`, in order.
    spans: []const SpanUse = &.{},
};

/// One entry of a volume's `spans:` (`ConfigVol::Span`).
pub const SpanUse = struct {
    /// The span's storage.yaml `name`.
    use: []const u8,
    size: Size = .empty,
};

/// One span as `CacheDisk::open` and `clearDisk` leave it, and the volumes
/// later carved out of it.
pub const Disk = struct {
    /// The span's storage.yaml `name`, which volumes' `spans:` use.
    name: []const u8 = "",
    /// `forced_volume_num`: the volume this span is exclusive to (a
    /// `spans:` entry of 100% for it), set by `layOut`.
    forced: ?i32 = null,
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
    /// A span exclusive to a volume that got no stripe on it: ATS goes on
    /// to grow the volume (the rest of `cplist_reconfigure`), not ported.
    NotPorted,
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

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vols = try arena.dupe(Volume, volumes);
    for (vols) |*v| v.spans = try arena.dupe(SpanUse, v.spans);
    try complement(arena, vols, warn);

    // CacheProcessor::start_internal: a span is exclusive to a volume
    // whose `spans:` use it at 100%; the last such volume wins.
    for (disks) |*d| {
        d.forced = null;
        for (vols) |v| for (v.spans) |u| {
            if (std.mem.eql(u8, u.use, d.name) and u.size == .percent and u.size.percent == 100) {
                d.forced = v.number;
                break;
            }
        };
    }

    // Each `spans:` entry's size in MB (`absolute_value`): bytes as given;
    // a percentage only of an exclusive span, so 100%.
    const span_mb = try arena.alloc([]i64, vols.len);
    for (vols, span_mb) |v, *mb| {
        mb.* = try arena.alloc(i64, v.spans.len);
        for (v.spans, mb.*) |u, *m| m.* = switch (u.size) {
            .mb => |x| x,
            else => 0,
        };
    }
    // Percentages to MB, of the space left on the shared spans in 128 MB
    // pieces; exclusive spans are left out.
    var tot_space_in_blks: i64 = 0;
    for (disks) |d| {
        const whole: i64 = @intCast(d.num_usable_blocks / blocks_per_vol * blocks_per_vol);
        if (d.forced == null) {
            tot_space_in_blks += whole;
            continue;
        }
        for (vols, span_mb) |v, mb| for (v.spans, mb) |u, *m| {
            if (!std.mem.eql(u8, u.use, d.name) or u.size != .percent) continue;
            var space = @divTrunc(whole * u.size.percent, 100);
            space >>= 20 - 13;
            m.* = (space >> 7) << 7; // round down to 128 MB
        };
    }
    const absolute = try arena.alloc(i64, vols.len);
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
                // A volume with exclusive spans takes them whole.
                var forced_space: i64 = 0;
                for (disks) |d| if (d.forced == v.number) {
                    forced_space += @intCast(d.num_usable_blocks / blocks_per_vol * blocks_per_vol);
                };
                var space: i64 = if (forced_space != 0)
                    forced_space
                else
                    @intFromFloat(@as(f64, @floatFromInt(pc)) / percent_remaining * @as(f64, @floatFromInt(tot_space_in_blks)));
                space >>= 20 - 13;
                space = (space >> 7) << 7; // round down to 128 MB
                abs.* = space;
                if (forced_space == 0) {
                    tot_space_in_blks -= space << (20 - 13);
                    if (space >= min_volume_mb) percent_remaining -= @floatFromInt(pc);
                }
            },
        }
        if (v.size != .empty and abs.* < min_volume_mb) {
            try warn.print("WARNING: the size of volume {d} ({d}) is less than the minimum required volume size {d}\n" ++
                "WARNING: volume {d} is not created\n", .{ v.number, abs.*, min_volume_mb, v.number });
        }
    }

    // cplist_update, on spans all cleared: each volume with exclusive
    // spans fills them first, in storage.yaml order.
    const made = try arena.alloc(?u64, vols.len);
    for (vols, made) |v, *m| {
        m.* = null;
        for (disks) |d| if (d.forced == v.number) {
            m.* = try fillExclusive(gpa, disks, v.number);
            break;
        };
    }

    var next_disk: usize = 0;
    for (vols, absolute, span_mb, made) |v, abs, mb, m| {
        var size = abs;
        if (v.size == .empty) {
            size = 0;
            for (mb) |x| size += x;
        }
        if (size < min_volume_mb) continue;
        if (m) |stripes| {
            if (stripes > 0) continue;
            return error.NotPorted;
        }
        const size_in_blocks: u64 = @intCast(@divTrunc(size * 1024 * 1024, store_block));
        try createVolume(gpa, disks, v.number, size_in_blocks, &next_disk, warn);
    }
}

/// `fillExclusiveDisks` on cleared spans: each span exclusive to volume
/// `number` given to it whole, as `CacheDisk::create_volume` makes
/// stripes of its usable blocks. Returns the stripes made.
fn fillExclusive(gpa: std.mem.Allocator, disks: []Disk, number: i32) !u64 {
    var made: u64 = 0;
    for (disks) |*d| {
        if (d.forced != number) continue;
        var left: u64 = d.num_usable_blocks;
        while (left > 0) {
            const pi = try d.createVolume(gpa, number, left) orelse break;
            left -|= d.vol_info.items[pi].len;
            made += 1;
        }
    }
    return made;
}

/// `ConfigVolumes::complement`: volumes without spans and without a
/// size share what the others leave, in whole percent; so do a span's
/// `spans:` entries without a size, of that span.
fn complement(arena: std.mem.Allocator, vols: []Volume, warn: *std.Io.Writer) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
    const Tracker = struct { use: []const u8, empty_node: i32 = 0, remaining: i32 = 100 };
    var volume_tracker: Tracker = .{ .use = "" };
    var span_trackers: std.ArrayList(Tracker) = .empty;
    for (vols) |v| {
        if (v.spans.len == 0) {
            switch (v.size) {
                .empty => volume_tracker.empty_node += 1,
                .percent => |pc| {
                    if (volume_tracker.remaining < pc) {
                        try warn.print("ERROR: Total volume size (in percent) exceeded 100%\n", .{});
                        continue;
                    }
                    volume_tracker.remaining -= pc;
                },
                .mb => {},
            }
            continue;
        }
        for (v.spans) |u| {
            const t = for (span_trackers.items) |*t| {
                if (std.mem.eql(u8, t.use, u.use)) break t;
            } else blk: {
                try span_trackers.append(arena, .{ .use = u.use });
                break :blk &span_trackers.items[span_trackers.items.len - 1];
            };
            switch (u.size) {
                .empty => t.empty_node += 1,
                .percent => |pc| {
                    if (t.remaining < pc) {
                        try warn.print("ERROR: Total volume size (in percent) exceeded 100% - span.use={s}\n", .{u.use});
                        continue;
                    }
                    t.remaining -= pc;
                },
                .mb => {},
            }
        }
    }
    for (vols) |*v| {
        if (v.spans.len == 0) {
            if (v.size == .empty and volume_tracker.empty_node != 0)
                v.size = .{ .percent = @divTrunc(volume_tracker.remaining, volume_tracker.empty_node) };
            continue;
        }
        const spans = @constCast(v.spans);
        for (spans) |*u| {
            if (u.size != .empty) continue;
            for (span_trackers.items) |t| if (std.mem.eql(u8, t.use, u.use) and t.empty_node != 0) {
                u.size = .{ .percent = @divTrunc(t.remaining, t.empty_node) };
            };
        }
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
    const n = g.buckets * stripe_fmt.dir_depth * stripe_fmt.dir_entry_len;
    for (0..g.segments) |s| {
        const head = dir_fmt.initSegment(entries[s * n ..][0..n], g.buckets);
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

test "a span used whole by a volume is its alone, filled first" {
    const gpa = testing.allocator;
    const disks = try testDisks(gpa, &.{ 300, 500 });
    defer freeDisks(gpa, disks);
    disks[0].name = "a";
    disks[1].name = "b";
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // Volume 1 takes span b (its entry's size complemented to 100%);
    // volume 2, 100%, is of span a alone.
    try layOut(gpa, disks, &.{
        .{ .number = 1, .size = .empty, .spans = &.{.{ .use = "b" }} },
        .{ .number = 2, .size = .{ .percent = 100 } },
    }, &w);
    try testing.expectEqual(1, disks[1].vol_info.items.len);
    try testing.expectEqual(1, disks[1].vol_info.items[0].number);
    try testing.expectEqual(disks[1].num_usable_blocks, disks[1].vol_info.items[0].len);
    try testing.expectEqual(2, disks[0].vol_info.items[0].number);
    try testing.expectEqual(2 * blocks_per_vol, disks[0].vol_info.items[0].len);
}

test "a span used at less than 100% gives its volume nothing" {
    const gpa = testing.allocator;
    const disks = try testDisks(gpa, &.{600});
    defer freeDisks(gpa, disks);
    disks[0].name = "a";
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try layOut(gpa, disks, &.{
        .{ .number = 1, .size = .empty, .spans = &.{.{ .use = "a", .size = .{ .percent = 50 } }} },
        .{ .number = 2, .size = .{ .percent = 50 } },
    }, &w);
    for (disks[0].vol_info.items) |b| if (!b.free) try testing.expectEqual(2, b.number);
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
