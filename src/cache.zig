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
