//! ATS's startup recovery (`StripeSM::handle_recover_from_data`,
//! StripeSM.cc): what it clears from a stripe's directory before using it.
//!
//! The directory on disk is the last one synced. Docs written after that
//! sync are past its `write_pos`, and entries the stripe held there may
//! point at bytes since overwritten. Recovery starts at the header's
//! `last_write_pos`, checks the Docs up to `write_pos` (written before the
//! sync), then walks on over Docs whose `sync_serial` it accepts, wrapping
//! at the stripe's end, until it meets one it does not. Every entry whose
//! Doc starts between `write_pos` and that point plus `EVACUATION_SIZE` is
//! cleared (`Directory::clear_range`), whatever its phase; if that point
//! comes to within `EVACUATION_SIZE` short of `write_pos`, or the Docs
//! before `write_pos` are not whole, the whole directory is cleared. The
//! header's positions stay as they were: ATS resumes writing at
//! `write_pos`.
//!
//! `scan` reads what ATS reads, in the same 8 MB pieces into one buffer,
//! so even its reads past a piece's end see what ATS's would (the previous
//! piece's bytes). Quirks kept: the first piece takes `last_sync_serial`
//! from the last Doc before `write_pos` (it compares with
//! `last_write_serial`, still 0); `max_sync_serial` counts only Docs of the
//! piece recovery ends in; a `recover_pos` past the stripe's end has the
//! stripe's end subtracted, not its length, so the range it clears to
//! starts before the content area.

const std = @import("std");
const Io = std.Io;
const stripe_fmt = @import("format/stripe.zig");
const dir_fmt = @import("format/dir.zig");
const doc_fmt = @import("format/doc.zig");
const Directory = @import("dir_edit.zig").Directory;

/// `RECOVERY_SIZE`, `EVACUATION_SIZE` (Stripe.h).
pub const recovery_size: u64 = 8 * 1024 * 1024;
pub const evacuation_size: u64 = 8 * 1024 * 1024;
/// `AGG_SIZE` (AggregateWriteBuffer.h).
pub const agg_size: u64 = 4 * 1024 * 1024;
/// `DIR_OFFSET_MAX` (P_CacheDir.h): `(1 << 40) - 1`.
const dir_offset_max: i64 = (1 << 40) - 1;

pub const Outcome = union(enum) {
    /// `sync_serial` 0: a directory never synced, written back unchanged.
    unsynced,
    /// Recovery came round to `write_pos` again: nothing cleared.
    nothing,
    /// Entries whose Doc starts in `[write_pos, recover_pos)` are cleared,
    /// as ATS logs "recovery clearing offsets of Stripe ... : [write_pos,
    /// recover_pos]".
    clear: Clear,
    /// The whole directory is cleared (`clear_dir_aio`).
    clear_all: Why,

    pub const Clear = struct {
        write_pos: i64,
        recover_pos: i64,
        /// The header's, and the one recovery writes the directory with.
        sync_serial: u32,
        next_sync_serial: u32,
    };

    pub const Why = enum {
        /// "disk read error on recover".
        read_error,
        /// "no valid directory found while recovering": a Doc before
        /// `write_pos` is not whole or newer than the header, or recovery
        /// ended within `EVACUATION_SIZE` before `write_pos` (it lapped the
        /// stripe since the sync).
        no_valid_directory,
        /// Recovery stopped moving (ATS's guard against a loop).
        stuck,
    };
};

pub const Error = error{
    /// Cases a debug build of ATS asserts on and a release build reads
    /// past its buffer: `write_pos` not after `last_write_pos` by less
    /// than a piece, or the Docs before `write_pos` not ending at it.
    Unmodelled,
    /// A Doc with ATS's magic and a length that rounds to 0: ATS would
    /// loop for ever.
    ZeroLengthDoc,
    OutOfMemory,
};

/// The Doc fields recovery reads, at `s` in `buf`. ATS reads them through a
/// pointer that may run past the bytes read (stale bytes of an earlier
/// piece) or past the buffer (undefined); the latter reads as zeros here.
const DocFields = struct {
    magic: u32,
    len: u32,
    sync_serial: u32,
    write_serial: u32,

    fn at(buf: []const u8, s: usize) DocFields {
        return .{
            .magic = field(buf, s, 0),
            .len = field(buf, s, 4),
            .sync_serial = field(buf, s, 56),
            .write_serial = field(buf, s, 60),
        };
    }

    fn field(buf: []const u8, s: usize, off: usize) u32 {
        if (s + off + 4 > buf.len) return 0;
        return std.mem.readInt(u32, buf[s + off ..][0..4], .little);
    }
};

/// `Stripe::round_to_approx_size` in ATS's `uint32_t`.
fn approx(len: u32, sector_size: u32) Error!u32 {
    const r = dir_fmt.roundToApproxSize(len, sector_size);
    if (r == 0) return error.ZeroLengthDoc;
    return @truncate(r);
}

/// Reads what ATS's recovery reads of the stripe and returns what it
/// would do. `h` is the header of the copy ATS chose.
pub fn scan(gpa: std.mem.Allocator, io: Io, file: Io.File, g: stripe_fmt.Geometry, h: stripe_fmt.HeaderFooter) Error!Outcome {
    if (h.sync_serial == 0) return .unsynced;
    const start: i64 = @intCast(g.start);
    const end: i64 = @intCast(g.skip + g.len);
    const evac: i64 = @intCast(evacuation_size);
    const agg: i64 = @intCast(agg_size);
    const sector = h.sector_size;

    const buf = try gpa.alloc(u8, recovery_size);
    defer gpa.free(buf);
    @memset(buf, 0);

    var recover_wrapped = false;
    var last_sync_serial: u32 = 0;
    var last_write_serial: u32 = 0;
    var recover_pos: i64 = h.last_write_pos;
    var prev_recover_pos: i64 = 0;
    if (recover_pos >= end) {
        recover_wrapped = true;
        recover_pos = start;
    }
    var nbytes: i64 = @intCast(recovery_size);
    if (recover_pos + nbytes > end) nbytes = end - recover_pos;
    // EVENT_IMMEDIATE ends at the loop guard, then reads.
    if (recover_pos == prev_recover_pos) return .{ .clear_all = .stuck };
    prev_recover_pos = recover_pos;
    var offset = recover_pos;

    var max_sync_serial: u32 = undefined;
    while (true) {
        // AIO_EVENT_DONE: one piece read at `offset`.
        max_sync_serial = h.sync_serial;
        const n: usize = @intCast(nbytes);
        const got = file.readPositionalAll(io, buf[0..n], @intCast(offset)) catch return .{ .clear_all = .read_error };
        if (got != n) return .{ .clear_all = .read_error };

        var s: usize = 0;
        var e: usize = 0;
        if (offset == h.last_write_pos) {
            // Docs written before the sync must be whole and no newer
            // than the header.
            const to_check: u32 = @truncate(@as(u64, @bitCast(h.write_pos -% h.last_write_pos)));
            if (to_check == 0 or to_check >= n) return error.Unmodelled;
            var done: u32 = 0;
            while (done < to_check) {
                const d = DocFields.at(buf, done);
                if (d.magic != doc_fmt.magic or d.write_serial > h.write_serial)
                    return .{ .clear_all = .no_valid_directory };
                done +%= try approx(d.len, sector);
                // ATS compares with last_write_serial here (still 0).
                if (d.sync_serial > last_write_serial) last_sync_serial = d.sync_serial;
            }
            if (done != to_check) return error.Unmodelled;
            recover_pos += nbytes;
            s = done;
            e = n;
        } else {
            recover_pos += nbytes;
            s = 0;
            e = n;
        }

        // Examine what was read (got_len is never 0 here).
        var last_len: u32 = 0;
        if (recover_wrapped and offset == start) {
            const d = DocFields.at(buf, s);
            if (d.magic != doc_fmt.magic or d.write_serial < last_write_serial) {
                recover_pos = end - evac;
                return finish(h, start, end, recover_pos, recover_wrapped, max_sync_serial);
            }
        }
        var broke = false;
        while (s < e) {
            const d = DocFields.at(buf, s);
            last_len = d.len;
            if (d.magic != doc_fmt.magic or d.sync_serial != last_sync_serial) {
                const left: i64 = @intCast(e - s);
                if (d.magic == doc_fmt.magic) {
                    if (d.sync_serial > h.sync_serial) max_sync_serial = d.sync_serial;
                    // Cases 1 and 2: a later sync began while writing.
                    if (d.sync_serial > last_sync_serial and d.sync_serial <= h.sync_serial +% 1) {
                        last_sync_serial = d.sync_serial;
                        s += try approx(d.len, sector);
                        continue;
                    }
                    // Case 3: near the end, the writer may have wrapped
                    // early; go on from the start.
                    if (recover_pos - left > end - agg) {
                        recover_wrapped = true;
                        recover_pos = start;
                        nbytes = @intCast(recovery_size);
                        broke = true;
                        break;
                    }
                    recover_pos -= left;
                    return finish(h, start, end, recover_pos, recover_wrapped, max_sync_serial);
                }
                recover_pos -= left;
                if (recover_pos > end - agg) {
                    recover_wrapped = true;
                    recover_pos = start;
                    nbytes = @intCast(recovery_size);
                    broke = true;
                    break;
                }
                return finish(h, start, end, recover_pos, recover_wrapped, max_sync_serial);
            }
            last_write_serial = d.write_serial;
            s += try approx(d.len, sector);
        }
        if (!broke and s >= e) {
            // The last Doc ran past the piece: read it again from its start.
            if (s > e) s -= try approx(last_len, sector);
            recover_pos -= @as(i64, @intCast(e)) - @as(i64, @intCast(s));
            if (recover_pos >= end) {
                recover_wrapped = true;
                recover_pos = start;
            }
            nbytes = @intCast(recovery_size);
            if (recover_pos + nbytes > end) nbytes = end - recover_pos;
        }
        if (recover_pos == prev_recover_pos) return .{ .clear_all = .stuck };
        prev_recover_pos = recover_pos;
        offset = recover_pos;
    }
}

/// `Ldone`.
fn finish(h: stripe_fmt.HeaderFooter, start: i64, end: i64, pos: i64, wrapped: bool, max_sync_serial: u32) Outcome {
    _ = start;
    if (pos == h.write_pos and wrapped) return .nothing;
    var recover_pos = pos + @as(i64, @intCast(evacuation_size));
    if (recover_pos < h.write_pos and recover_pos + @as(i64, @intCast(evacuation_size)) >= h.write_pos)
        return .{ .clear_all = .no_valid_directory };
    if (recover_pos > end) recover_pos -= end;
    var next = max_sync_serial +% 1;
    // The next sync must not overwrite the copy just recovered.
    if ((h.sync_serial & 1 == 0) == (next & 1 == 0)) next +%= 1;
    return .{ .clear = .{ .write_pos = h.write_pos, .recover_pos = recover_pos, .sync_serial = h.sync_serial, .next_sync_serial = next } };
}

/// `Stripe::offset_to_vol_offset`, in `off_t`.
fn volOffset(g: stripe_fmt.Geometry, pos: i64) i64 {
    return @divTrunc(pos - @as(i64, @intCast(g.start)) + dir_fmt.cache_block_size, dir_fmt.cache_block_size);
}

/// Applies a `clear` outcome to `d` as recovery does before writing it
/// back: the range cleared, and `sync_serial` set to `next_sync_serial`.
/// Returns how many entries were emptied.
pub fn apply(d: *Directory, c: Outcome.Clear) error{CorruptChain}!u64 {
    const from = volOffset(d.geometry, c.write_pos);
    const to = volOffset(d.geometry, c.recover_pos);
    var n: u64 = 0;
    if (from <= to) {
        n += try d.clearRange(from, to);
    } else {
        n += try d.clearRange(from, dir_offset_max);
        n += try d.clearRange(1, to);
    }
    d.setSyncSerial(c.next_sync_serial);
    return n;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A stripe of 64 MB content in a temporary file, with Docs written as
/// `docs` lists them: (offset from start, len, sync_serial, write_serial).
const base = 1 << 20;

const TestDoc = struct { at: u64, len: u32, sync: u32, write: u32 };

fn testStripe(io: Io, file: Io.File, docs: []const TestDoc) !stripe_fmt.Geometry {
    // The content area starts 1 MB in (ATS's starts after the directory
    // copies, never at 0) and holds 64 MB.
    const g: stripe_fmt.Geometry = .{ .skip = 0, .len = 65 << 20, .segments = 1, .buckets = 4, .start = base };
    try file.setLength(io, g.len);
    for (docs) |d| {
        var b: [72]u8 = @splat(0);
        std.mem.writeInt(u32, b[0..4], doc_fmt.magic, .little);
        std.mem.writeInt(u32, b[4..8], d.len, .little);
        std.mem.writeInt(u32, b[56..60], d.sync, .little);
        std.mem.writeInt(u32, b[60..64], d.write, .little);
        try file.writePositionalAll(io, &b, base + d.at);
    }
    return g;
}

/// Positions are from the content area's start.
fn testHeader(write_pos: i64, last_write_pos: i64, sync: u32, write: u32) stripe_fmt.HeaderFooter {
    var h: stripe_fmt.HeaderFooter = std.mem.zeroes(stripe_fmt.HeaderFooter);
    h.write_pos = base + write_pos;
    h.last_write_pos = base + last_write_pos;
    h.sync_serial = sync;
    h.write_serial = write;
    h.sector_size = 512;
    return h;
}

test "recovery clears from write_pos to past the last Doc it accepts" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(io, "span", .{ .read = true });
    defer f.close(io);
    // A 1 MB write before the sync (serial 5), then two after it.
    const mb = 1 << 20;
    const g = try testStripe(io, f, &.{
        .{ .at = 0, .len = mb, .sync = 5, .write = 3 },
        .{ .at = mb, .len = mb, .sync = 5, .write = 4 },
        .{ .at = 2 * mb, .len = mb, .sync = 5, .write = 5 },
    });
    const o = try scan(testing.allocator, io, f, g, testHeader(mb, 0, 5, 4));
    try testing.expectEqual(@as(i64, base + mb), o.clear.write_pos);
    // Stops at 3 MB (zeros), plus EVACUATION_SIZE.
    try testing.expectEqual(@as(i64, base + 3 * mb + 8 * mb), o.clear.recover_pos);
    // One past the highest serial seen, already of the other parity.
    try testing.expectEqual(@as(u32, 6), o.clear.next_sync_serial);
}

test "a Doc before write_pos newer than the header clears the stripe" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(io, "span", .{ .read = true });
    defer f.close(io);
    const g = try testStripe(io, f, &.{.{ .at = 0, .len = 1 << 20, .sync = 5, .write = 9 }});
    const o = try scan(testing.allocator, io, f, g, testHeader(1 << 20, 0, 5, 4));
    try testing.expectEqual(Outcome.Why.no_valid_directory, o.clear_all);
}

test "ending just short of write_pos clears the stripe" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(io, "span", .{ .read = true });
    defer f.close(io);
    // Written from 40 MB to the end and on from the start to 28 MB, all
    // after the sync at 40 MB: recovery ends 12 MB short of write_pos,
    // and 8 MB more do not reach it.
    const mb = 1 << 20;
    var docs: [64]TestDoc = undefined;
    var n: usize = 0;
    docs[n] = .{ .at = 39 * mb, .len = mb, .sync = 5, .write = 1 };
    n += 1;
    var at: u64 = 40 * mb;
    while (at < 64 * mb) : (at += mb) {
        docs[n] = .{ .at = at, .len = mb, .sync = 5, .write = 2 };
        n += 1;
    }
    at = 0;
    while (at < 28 * mb) : (at += mb) {
        docs[n] = .{ .at = at, .len = mb, .sync = 5, .write = 2 };
        n += 1;
    }
    const g = try testStripe(io, f, docs[0..n]);
    const o = try scan(testing.allocator, io, f, g, testHeader(40 * mb, 39 * mb, 5, 1));
    try testing.expectEqual(Outcome.Why.no_valid_directory, o.clear_all);
}

test "applying a clear empties entries in the range and unlinks them" {
    var raw: [3 * 8192 + 16 * 10]u8 = @splat(0);
    const g: stripe_fmt.Geometry = .{ .skip = 0, .len = 0, .segments = 1, .buckets = 4, .start = 0 };
    var d: Directory = .{ .geometry = g, .source = .a, .raw = raw[0..@intCast(g.dirLen())] };
    // write_pos 1 GB, phase 0: entries below are valid.
    std.mem.writeInt(i64, d.raw[16..24], 1 << 30, .little);
    std.mem.writeInt(i64, d.raw[32..40], 1 << 30, .little);
    // Bucket 0: head at block 10 (offset 11), chained to row 1 at block 100.
    var a: dir_fmt.Dir = .empty;
    a.setOffset(11);
    a.setNext(1);
    var b: dir_fmt.Dir = .empty;
    b.setOffset(101);
    b.setPrev(0);
    a.encode(raw[g.headerLen()..][0..10]);
    b.encode(raw[g.headerLen() + 10 ..][0..10]);
    // Clear [write_pos 50 blocks, recover_pos 200 blocks).
    const n = try apply(&d, .{ .write_pos = 50 * 512, .recover_pos = 200 * 512, .sync_serial = 4, .next_sync_serial = 6 });
    try testing.expectEqual(1, n);
    try testing.expectEqual(11, d.entry(0, 0).offset());
    try testing.expectEqual(0, d.entry(0, 0).next());
    try testing.expectEqual(6, d.header().sync_serial);
    try testing.expectEqual(6, d.footer().sync_serial);
}
