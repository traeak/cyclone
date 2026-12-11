//! A cache as ATS sees it: its spans, the stripe assignment table, and
//! lookups of keys in stripe directories confirmed against their Docs.

const std = @import("std");
const Io = std.Io;
const hash = @import("hash.zig");
const CacheKey = @import("key.zig").CacheKey;
const Span = @import("span.zig").Span;
const Stripe = @import("stripe.zig").Stripe;
const stripe_fmt = @import("format/stripe.zig");
const assign = @import("assign.zig");
const dir = @import("dir.zig");
const doc = @import("doc.zig");

/// Test hooks for `cyclone-d` (`CYCLONE_READ_FAULT`, check 19): the first
/// read of the process to reach `point` while the file `pause` exists
/// waits there until it is removed; `unchecked` also skips the check after
/// reading at that point (a negative control).
pub const ReadFault = struct {
    pause: ?[]const u8 = null,
    /// Every check after reading at `point` skipped.
    unchecked: bool = false,
    /// With a writer, the check of a Doc read whole (magic, key, data
    /// length) skipped at `point`; the entry's validity still checked.
    unverified: bool = false,
    /// Readers hold nothing in the preservation table (`begin_read`
    /// skipped; check 25's control).
    unheld: bool = false,
    point: Point = .body,

    pub const Point = enum {
        /// `BodyReader`: before a data fragment's data is read (without a
        /// writer, after its Doc header is checked; with one, a later
        /// fragment's whole Doc, after its entry is looked up again).
        body,
        /// `BodyReader.open` with a writer: before the earliest fragment's
        /// Doc is read (before the answer).
        earliest,
        /// `BodyReader` with a writer: before a later fragment is looked
        /// up again.
        fragment,
        /// `Cache.probe`: after the candidates' Doc headers are read,
        /// before they are checked again.
        probe,
        /// `openHead`: after the probe, before the head fragment is read.
        head,
        /// `openHead`: after the head fragment is read, before it is
        /// checked again.
        head_read,
    };

    /// Waits while the pause file exists, if `p` is the point and no read
    /// has paused yet.
    pub fn at(f: ReadFault, io: Io, p: Point) void {
        const path = f.pause orelse return;
        if (p != f.point) return;
        Io.Dir.cwd().access(io, path, .{}) catch return;
        if (paused.swap(true, .acq_rel)) return;
        std.debug.print("cyclone-d: CYCLONE_READ_FAULT: read paused at {s} while {s} exists\n", .{ @tagName(p), path });
        for (0..600) |_| {
            Io.Dir.cwd().access(io, path, .{}) catch break;
            io.sleep(.fromMilliseconds(100), .awake) catch break;
        }
        std.debug.print("cyclone-d: CYCLONE_READ_FAULT: read resumed\n", .{});
    }

    /// Whether the check after reading at `p` runs.
    pub fn checks(f: ReadFault, p: Point) bool {
        return !(f.unchecked and f.point == p);
    }

    /// Whether a Doc read whole at `p` is checked to be the one found.
    pub fn verifies(f: ReadFault, p: Point) bool {
        return !((f.unchecked or f.unverified) and f.point == p);
    }
};
pub var read_fault: ReadFault = .{};
var paused: std.atomic.Value(bool) = .init(false);

pub const Config = struct {
    hash_type: hash.HashType = .default,
    /// proxy.config.cache.min_average_object_size.
    avg_obj_size: u32 = stripe_fmt.default_avg_obj_size,
    /// storage.yaml per-volume avg_obj_size.
    volume_avg_obj_size: []const VolumeSize = &.{},
    /// The host record's volumes, in order; null for all of them in the
    /// order ATS finds them (see `assign.collectStripes`).
    volumes: ?[]const i32 = null,
    /// Read the stripes as a restarted ATS would find them: each
    /// directory changed in memory as ATS's startup recovery changes it
    /// (`Stripe.recoverInMemory`).
    recover: bool = false,

    pub const VolumeSize = struct { volume: i32, size: u32 };

    pub fn avgObjSize(c: Config, volume: i32) u32 {
        for (c.volume_avg_obj_size) |v| if (v.volume == volume) return v.size;
        return c.avg_obj_size;
    }
};

/// A tag-matched directory entry and what its Doc says.
pub const Candidate = struct {
    /// Entry index within the segment.
    index: u16,
    dir: dir.Dir,
    /// Byte offset of the fragment in the span.
    offset: u64,
    /// Whether ATS would trust the entry (`dir_valid`): when the entry was
    /// taken and, with a writer, again after the Doc header was read.
    valid: bool,
    /// The header's lap when the entry was taken (`dir.stillValid`).
    mark: dir.Mark,
    /// Whether ATS would read it as a head or earliest fragment
    /// (`dir_agg_valid`).
    agg_valid: bool,
    /// Found in the writer's lookaside (`dir_lookaside_probe`), not in the
    /// bucket: an evacuated earliest fragment not yet filed. ATS looks
    /// there for an earliest fragment alone.
    lookaside: bool = false,
    /// Null when the Doc could not be read.
    verdict: ?doc.Verdict = null,
    doc: ?doc.Doc = null,
    read_error: ?anyerror = null,

    /// Whether ATS's reader of `key` finds this Doc without `DOC_MAGIC`:
    /// the magic wrong, or set to `DOC_CORRUPT` by `handleReadDone` for a
    /// future version, or for a length that does not fit what was read
    /// when the Doc has the key as `first_key` or `key` (another's stays a
    /// collision). Checksums are off by default and not checked. A debug
    /// build of ATS asserts on a wrong magic before this.
    pub fn corrupt(c: Candidate, key: *const CacheKey) bool {
        const v = c.verdict orelse return false;
        return switch (v) {
            .bad_magic, .future_version => true,
            .bad_length => c.doc.?.first_key.eql(key) or c.doc.?.key.eql(key),
            else => false,
        };
    }
};

/// Everything a probe of one key in one stripe saw.
pub const Probe = struct {
    slot: dir.Slot,
    /// Entries walked in the bucket's chain.
    chain_length: u64 = 0,
    chain_error: ?dir.ChainError = null,
    candidates: []Candidate = &.{},

    /// The first valid candidate whose Doc has the key as `want`, which is
    /// the one ATS would read (`Directory::probe` order).
    pub fn hit(p: Probe, want: Want) ?Candidate {
        for (p.candidates) |c| {
            if (c.lookaside and want != .earliest) continue;
            if (c.valid and c.verdict == want.verdict() and (c.agg_valid or want == .fragment)) return c;
        }
        return null;
    }

    /// The candidates whose entries ATS's read of `key` as a head or an
    /// earliest fragment removes on its way to the hit
    /// (`openReadStartHead`, `openReadStartEarliest`: an entry that passes
    /// `dir_agg_valid` whose Doc is `corrupt` is removed and the probe
    /// starts again, so every one ahead of the hit goes). Not one from the
    /// lookaside, which `Directory::remove` does not reach.
    pub fn corruptAhead(p: Probe, arena: std.mem.Allocator, key: *const CacheKey, want: Want) ![]const Candidate {
        std.debug.assert(want != .fragment);
        var out: std.ArrayList(Candidate) = .empty;
        for (p.candidates) |c| {
            if (c.lookaside or !c.valid or !c.agg_valid) continue;
            if (c.verdict == want.verdict()) break;
            if (c.corrupt(key)) try out.append(arena, c);
        }
        return out.items;
    }

    /// For a later fragment (`openReadReadDone`): the first valid
    /// candidate, in probe order, whose Doc is `corrupt` before one has
    /// the key. ATS's read fails there ("Middle: Doc magic does not
    /// match"), where `hit` would go on to a later candidate.
    pub fn corruptFirst(p: Probe, key: *const CacheKey) ?Candidate {
        for (p.candidates) |c| {
            if (c.lookaside or !c.valid) continue;
            if (c.verdict == .key) return null;
            if (c.corrupt(key)) return c;
        }
        return null;
    }

    /// The first candidate of any validity whose Doc has the key as `want`.
    pub fn anyMatch(p: Probe, want: Want) ?Candidate {
        for (p.candidates) |c| if (c.verdict == want.verdict()) return c;
        return null;
    }
};

/// Which Doc key a lookup must match.
pub const Want = enum {
    /// An object's head: the key is the Doc's `first_key`.
    head,
    /// A data fragment: the key is the Doc's own `key`.
    fragment,
    /// An alternate's earliest fragment, which ATS reads first
    /// (`openReadStartEarliest`): as `fragment`, but it must also pass
    /// `dir_agg_valid`, as a head must.
    earliest,

    fn verdict(w: Want) doc.Verdict {
        return switch (w) {
            .head => .first_key,
            .fragment, .earliest => .key,
        };
    }
};

pub const Cache = struct {
    gpa: std.mem.Allocator,
    io: Io,
    spans: []const Span,
    config: Config,
    stripes: []const assign.StripeRef,
    table: assign.Table,
    /// Stripes opened so far, by span and block index. Heap-allocated so
    /// pointers stay put.
    open: std.AutoHashMapUnmanaged([2]usize, *Stripe) = .empty,
    /// Guards `open`, so tasks can share the cache. Everything else is
    /// read-only once opened, and reads are positional.
    mutex: Io.Mutex = .init,

    /// `spans` must stay open, in configuration order, for the cache's life.
    pub fn init(gpa: std.mem.Allocator, io: Io, spans: []const Span, config: Config) !Cache {
        const refs = try assign.collectStripes(gpa, spans, config.volumes, config.hash_type);
        errdefer gpa.free(refs);
        if (refs.len == 0) return error.NoStripes;
        const table = try assign.Table.build(gpa, refs);
        return .{ .gpa = gpa, .io = io, .spans = spans, .config = config, .stripes = refs, .table = table };
    }

    pub fn deinit(self: *Cache) void {
        var it = self.open.valueIterator();
        while (it.next()) |s| {
            s.*.close(self.gpa);
            self.gpa.destroy(s.*);
        }
        self.open.deinit(self.gpa);
        self.table.deinit(self.gpa);
        self.gpa.free(self.stripes);
        self.* = undefined;
    }

    /// Stripe block `block_index` of span `span_index`, opened on first use.
    pub fn stripe(self: *Cache, span_index: usize, block_index: usize) !*Stripe {
        if (span_index >= self.spans.len) return error.NoSuchStripe;
        const span = &self.spans[span_index];
        if (block_index >= span.blocks.len or span.blocks[block_index].free) return error.NoSuchStripe;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const gop = try self.open.getOrPut(self.gpa, .{ span_index, block_index });
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer _ = self.open.remove(.{ span_index, block_index });
        const s = try self.gpa.create(Stripe);
        errdefer self.gpa.destroy(s);
        s.* = try Stripe.open(self.gpa, self.io, span, block_index, self.config.avgObjSize(span.blocks[block_index].number));
        errdefer s.close(self.gpa);
        if (self.config.recover) try s.recoverInMemory(self.gpa, self.io);
        gop.value_ptr.* = s;
        return s;
    }

    /// Opens every stripe of every span, as a long-running reader wants to
    /// up front. Returns how many have no usable directory.
    pub fn openAll(self: *Cache) !usize {
        var unusable: usize = 0;
        for (self.spans, 0..) |span, si| {
            for (span.blocks, 0..) |b, bi| {
                if (b.free) continue;
                const s = try self.stripe(si, bi);
                if (s.chosen == null) unusable += 1;
            }
        }
        return unusable;
    }

    /// Reads the directory of every open stripe into memory, one task per
    /// stripe, so stripes on different disks load at once. Lookups then
    /// walk buckets without reading the spans. Returns the bytes held.
    pub fn loadDirectories(self: *Cache) !u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const stripes = try self.gpa.alloc(*Stripe, self.open.count());
        defer self.gpa.free(stripes);
        const results = try self.gpa.alloc(?anyerror, stripes.len);
        defer self.gpa.free(results);
        var it = self.open.valueIterator();
        var n: usize = 0;
        while (it.next()) |s| : (n += 1) stripes[n] = s.*;

        var group: Io.Group = .init;
        for (stripes, results) |s, *r| {
            r.* = null;
            group.async(self.io, loadOne, .{ self.gpa, self.io, s, r });
        }
        try group.await(self.io);
        var bytes: u64 = 0;
        for (stripes, results) |s, r| {
            if (r) |err| return err;
            if (s.entries) |e| bytes += e.len;
        }
        return bytes;
    }

    fn loadOne(gpa: std.mem.Allocator, io: Io, s: *Stripe, result: *?anyerror) void {
        s.loadDirectory(gpa, io) catch |err| {
            result.* = err;
        };
    }

    /// The table entry for the stripe ATS stores `key`'s object in.
    pub fn home(self: *const Cache, key: *const CacheKey) *const assign.StripeRef {
        return self.table.stripeFor(key);
    }

    pub fn homeStripe(self: *Cache, key: *const CacheKey) !*Stripe {
        const ref = self.home(key);
        return self.stripe(ref.span_index, ref.block_index);
    }

    /// Walks `key`'s bucket in `s` and checks every tag match against its
    /// Doc. Candidates are allocated with `arena`. With a writer on the
    /// stripe, the walk and the validity checks hold its lock; the Docs are
    /// read after.
    pub fn probe(self: *Cache, arena: std.mem.Allocator, s: *const Stripe, key: *const CacheKey) !Probe {
        if (s.chosen == null) return error.NoUsableDirectory;
        const slot = dir.Slot.of(key, s.geometry.segments, s.geometry.buckets);
        var p: Probe = .{ .slot = slot };
        var candidates: std.ArrayList(Candidate) = .empty;
        {
            s.readLock();
            defer s.readUnlock();
            const h = s.headerLocked() orelse return error.NoUsableDirectory;
            var chain = try dir.BucketChain.init(self.io, s, slot.segment, slot.bucket);
            while (try chain.next()) |link| {
                p.chain_length += 1;
                const d = link.dir;
                if (d.isEmpty() or d.tag() != slot.tag) continue;
                try candidates.append(arena, .{
                    .index = link.index,
                    .dir = d,
                    .offset = dir.contentOffset(s, d),
                    .valid = dir.entryValidUnder(h, s.geometry, d),
                    .mark = .of(h),
                    .agg_valid = dir.entryAggValidUnder(h, s.geometry, d),
                });
            }
            p.chain_error = chain.err;
            if (s.live) |l| if (l.evac) |t| if (t.lookasideProbe(&l.dir, key)) |d| {
                try candidates.append(arena, .{
                    .index = 0,
                    .dir = d,
                    .offset = dir.contentOffset(s, d),
                    .valid = true,
                    .mark = .of(h),
                    .agg_valid = dir.entryAggValidUnder(h, s.geometry, d),
                    .lookaside = true,
                });
            };
        }
        for (candidates.items) |*c| {
            if (doc.readHeader(self.io, s.span.file, self.config.hash_type, c.offset)) |h| {
                c.doc = h;
                c.verdict = doc.check(h, c.dir, key);
            } else |err| {
                c.read_error = err;
            }
        }
        read_fault.at(self.io, .probe);
        if (s.live) |l| if (read_fault.checks(.probe)) {
            // Doc headers read while the writer may have reached them.
            l.lock.lockUncancelable(l.io);
            defer l.lock.unlock(l.io);
            const h = l.dir.header();
            for (candidates.items) |*c| {
                const still = dir.stillValidUnder(h, s.geometry, c.dir, c.mark);
                c.valid = c.valid and still;
                c.agg_valid = c.agg_valid and still;
            }
        };
        p.candidates = candidates.items;
        return p;
    }

    /// The Doc ATS would read for `key` in `s`, or null for a miss.
    pub fn find(self: *Cache, s: *const Stripe, key: *const CacheKey, want: Want) !?Candidate {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        return (try self.probe(arena.allocator(), s, key)).hit(want);
    }
};

test "a read's corrupt Docs: removed ahead of a head, failing a later fragment" {
    const testing = std.testing;
    const fmt_doc = @import("format/doc.zig");
    const k = try CacheKey.parseHex(.md5, "00112233445566778899aabbccddeeff");
    const other = try CacheKey.parseHex(.md5, "ffeeddccbbaa99887766554433221100");
    var b: [10]u8 = @splat(0);
    std.mem.writeInt(u16, b[0..2], 1, .little);
    const d = dir.Dir.decode(&b);
    const good: doc.Doc = .{
        .magic = fmt_doc.magic,
        .len = 500,
        .total_len = 0,
        .first_key = k,
        .key = k,
        .hlen = 0,
        .doc_type = .http,
        .v_major = 24,
        .v_minor = 3,
        .unused = 0,
        .sync_serial = 0,
        .write_serial = 0,
        .pinned = 0,
        .checksum = fmt_doc.no_checksum,
    };
    var future = good;
    future.v_major = 99;
    var long_other = good;
    long_other.first_key = other;
    long_other.key = other;
    const base: Candidate = .{ .index = 0, .dir = d, .offset = 0, .valid = true, .mark = .{ .cycle = 0 }, .agg_valid = true };
    var cands = [_]Candidate{ base, base, base, base };
    cands[0].doc = future;
    cands[0].verdict = .future_version;
    // Another key's Doc too long for its entry: a collision, not corrupt.
    cands[1].doc = long_other;
    cands[1].verdict = .bad_length;
    // Corrupt, but not agg-valid: skipped by a head's read.
    cands[2].doc = future;
    cands[2].verdict = .future_version;
    cands[2].agg_valid = false;
    cands[3].doc = good;
    cands[3].verdict = .first_key;
    const p: Probe = .{ .slot = .{ .segment = 0, .bucket = 0, .tag = 0 }, .candidates = &cands };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ahead = try p.corruptAhead(arena.allocator(), &k, .head);
    try testing.expectEqual(1, ahead.len);
    try testing.expectEqual(.future_version, ahead[0].verdict.?);
    try testing.expect(!cands[1].corrupt(&k));
    // A later fragment: the first corrupt candidate fails the read, even
    // with a good one after it.
    try testing.expect(p.corruptFirst(&k) != null);
    cands[0].valid = false;
    try testing.expect(p.corruptFirst(&k) != null); // cands[2] is valid, not agg-valid
    cands[2].valid = false;
    cands[3].verdict = .key;
    try testing.expect(p.corruptFirst(&k) == null);
}
