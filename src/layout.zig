//! Spans laid out as ATS lays them out when it starts (`CacheDisk::open`,
//! then `cplist_reconfigure` on every span), for `cyc-init --update` and
//! `cyclone-d --writable --storage`: each span's header read, kept if ATS
//! accepts it and cleared otherwise, the volumes changed to storage.yaml,
//! the headers written, and the directories ATS clears when it opens the
//! cache cleared: those of the stripes made at this start and of every
//! stripe on a span cleared (`Cache::open`: `d->cleared || q->new_block`).

const std = @import("std");
const Io = std.Io;
const init = @import("init.zig");
const span = @import("span.zig");
const span_fmt = @import("format/span.zig");
const stripe_fmt = @import("format/stripe.zig");
const cli = @import("cli.zig");

pub const OpenError = error{
    /// A header ATS accepts (magic, num_blocks) whose counts do not add
    /// up: not changed.
    BadHeader,
    SpanTooSmall,
} || Io.File.ReadPositionalError || std.mem.Allocator.Error;

/// `CacheDisk::open` on a span: its size (the file's or device's, or
/// storage.yaml's if smaller), its header at `skip` (the default for its
/// alignment if not given), `header_len` bytes read. A header ATS does not
/// accept leaves the span cleared (`Disk.cleared`).
pub fn openDisk(arena: std.mem.Allocator, io: Io, file: Io.File, g: span.Geometry, skip_opt: ?u64, size_opt: ?u64) OpenError!init.Disk {
    const size = if (size_opt) |w| @min(w, g.size) else g.size;
    const skip = skip_opt orelse span.defaultSkip(g.alignment);
    const blocks = size / span_fmt.store_block_size;
    const len = try init.Disk.headerLenOf(arena, blocks, skip);
    const bytes = try arena.alloc(u8, len);
    @memset(bytes, 0);
    _ = try file.readPositionalAll(io, bytes, skip);
    return init.Disk.open(arena, blocks, skip, bytes);
}

/// One stripe after the layout, and whether ATS keeps its directory.
pub const Stripe = struct {
    span: usize,
    block: span_fmt.StripeBlock,
    /// False for a stripe ATS clears when it opens the cache: made at this
    /// start, or on a span cleared (`Disk.clearsStripe`).
    kept: bool,
};

/// The stripes of `disks` after `init.layOut`.
pub fn stripes(arena: std.mem.Allocator, disks: []const init.Disk) ![]Stripe {
    var out: std.ArrayList(Stripe) = .empty;
    for (disks, 0..) |d, si| for (d.stripeBlocks(), 0..) |b, i| {
        if (b.free) continue;
        try out.append(arena, .{ .span = si, .block = b, .kept = !d.clearsStripe(i) });
    };
    return out.items;
}

/// `StripeSM::init` with `clear` (`Cache::open` gives it for a stripe
/// made at this start): the directory cleared as ATS clears it
/// (`clear_dir_aio`: copy A written whole, copy B's header block), with
/// the sector size ATS gives the stripe.
pub fn clearStripe(gpa: std.mem.Allocator, io: Io, file: Io.File, block: span_fmt.StripeBlock, avg_obj_size: u32, sector: u32, now: i64) !void {
    const g = stripe_fmt.Geometry.compute(block.offset, block.byteLen(), avg_obj_size);
    const raw = try gpa.alloc(u8, @intCast(g.dirLen()));
    defer gpa.free(raw);
    init.clearDirectory(raw, g, sector, now);
    try file.writePositionalAll(io, raw, g.copyOffset(.a));
    try file.writePositionalAll(io, raw[0..@intCast(init.copyBHeaderLen(g))], g.copyOffset(.b));
}

/// Why `init.layOut` refused, for a message.
pub fn layOutRefusal(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.OverHundredPercent, error.NotEnoughSpace => "ATS would create no volumes",
        error.AtsCrashesGrowing => "a volume's spans of its own have no usable blocks: ATS master would crash at every start (cplist_reconfigure, growing a volume with no stripe)",
        error.AtsCrashes => "ATS master would write these span headers and then crash at every start (or use another volume's stripes)",
        else => null,
    };
}

pub const ApplyError = error{Refused} || OpenError || init.Error || Io.Writer.Error || Io.File.OpenError || Io.File.WritePositionalError || Io.File.SyncError || error{ NoDeviceGeometry, UnsupportedSpanType, Unsupported } || Io.File.StatError;

/// What `apply` did.
pub const Applied = struct {
    stripes: []Stripe,
    /// The spans whose header was written (changed).
    written: usize,
};

/// What ATS does to the spans at start with `volumes` as storage.yaml's,
/// done: every header read, the layout changed, the headers that changed
/// written (ATS writes them all, `CacheDisk::sync`; the others' bytes are
/// what is on the span already), then the directory of every stripe ATS
/// clears (`Cache::open`) cleared. Nothing is written if ATS would create
/// no volume or `init.layOut` refuses (`error.Refused`, the reason in
/// `refusal`), though ATS writes the cleared header of a span it did not
/// accept even then. Prints ATS's warnings and notes to `warn`.
pub fn apply(arena: std.mem.Allocator, io: Io, common: *const cli.Common, volumes: []const init.Volume, force_sector_size: u32, now: i64, warn: *Io.Writer, refusal: *[]const u8) ApplyError!Applied {
    const spans = common.spans.items;
    const files = try arena.alloc(Io.File, spans.len);
    var opened: usize = 0;
    defer for (files[0..opened]) |f| f.close(io);
    const disks = try arena.alloc(init.Disk, spans.len);
    const sectors = try arena.alloc(u32, spans.len);
    const old = try arena.alloc([]u8, spans.len);
    for (spans, files, disks, sectors, old) |s, *f, *d, *sec, *o| {
        f.* = try Io.Dir.cwd().openFile(io, s.path, .{ .mode = .read_write });
        opened += 1;
        const g = try span.geometry(io, f.*);
        sec.* = span.sectorSize(g.hw_sector_size, force_sector_size);
        d.* = try openDisk(arena, io, f.*, g, s.skip, s.size);
        d.name = s.name orelse s.path;
        o.* = try arena.dupe(u8, d.raw);
        if (d.cleared) try warn.print("WARNING: disk header different for disk {s}: clearing the disk\n", .{s.path});
    }
    init.layOut(arena, disks, volumes, warn) catch |err| {
        refusal.* = layOutRefusal(err) orelse return err;
        return error.Refused;
    };
    var written: usize = 0;
    for (disks, files, old) |d, f, o| {
        const raw = try arena.alloc(u8, d.header_len);
        d.encodeHeader(raw);
        if (std.mem.eql(u8, raw, o)) continue;
        try f.writePositionalAll(io, raw, d.skip);
        written += 1;
    }
    const out = try stripes(arena, disks);
    for (out) |p| if (!p.kept)
        try clearStripe(arena, io, files[p.span], p.block, common.avgObjSize(p.block.number), sectors[p.span], now);
    for (files) |f| try f.sync(io);
    return .{ .stripes = out, .written = written };
}
