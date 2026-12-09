//! Writing objects into a cache while serving it (cyclone-d --writable,
//! PLAN.md Phase 4 step 3): the stripes' directories kept in memory and
//! changed as ATS's writer changes them, Docs written at `write_pos` as
//! `cyc-insert` writes them (`insert.zig`), and the directories written
//! back as ATS's sync writes them.
//!
//! - **Opening** runs ATS's startup recovery on every stripe (`recover.zig`)
//!   and writes the recovered directory back, as ATS does before using a
//!   stripe; a stripe whose recovery would clear the whole directory is
//!   refused. Each stripe then goes live (`Stripe.goLive`): readers see the
//!   directory in memory, under its lock.
//! - **Storing** an object is one at a time (`lock`). It probes the key,
//!   checks the Docs fit (`Writer.reserve`: no pinned entry in the way, no
//!   Doc over 4 MB), removes the object's old head entries, then writes its
//!   Docs and flushes the last buffer, so the object is readable when
//!   `put` returns. Entries are filed only once their buffer is written,
//!   never for Docs still in memory (ATS also reads from its buffer; here
//!   nothing is published before it is on the device's page cache).
//! - **Syncing** writes the directory to the copy not in use, after the
//!   Docs are synced, as `cyc-delete` does. Before a store would take the
//!   space written since the last sync past a lap less `run_margin` (where
//!   ATS's recovery would clear the stripe or lose track of overwritten
//!   objects; see docs/format.md, "Startup recovery"), the stripe is synced
//!   first. `close` syncs every stripe.
//! - **A failure** after a store began writing leaves the stripe failed:
//!   no more stores, and no sync, so the directory on disk stays the last
//!   one synced and the next start's recovery deals with the rest, as after
//!   a crash.
//!
//! - **Periodic syncs** (`syncDirty`, every `proxy.config.cache.dir.
//!   sync_frequency` seconds in ATS, 60 by default) write each directory
//!   changed since it was last written, `dirty` cleared as `CacheSync`
//!   writes it.
//!
//! Not yet: a buffer shared by concurrent stores, streamed bodies, ATS's
//! alternate vector update (a store replaces the object), writing the
//! directory outside the store lock (stores wait while it is written).

const std = @import("std");
const Io = std.Io;
const Cache = @import("cache.zig").Cache;
const CacheKey = @import("key.zig").CacheKey;
const Stripe = @import("stripe.zig").Stripe;
const Directory = @import("dir_edit.zig").Directory;
const insert = @import("insert.zig");
const recover = @import("recover.zig");
const response = @import("response.zig");
const url_mod = @import("url.zig");
const http = @import("format/http.zig");
const stripe_fmt = @import("format/stripe.zig");

pub const Options = struct {
    insert: insert.Options = .{},
};

/// One stripe the store writes.
const Owned = struct {
    stripe: *Stripe,
    live: *Stripe.Live,
    /// `write_pos` of the directory last written to disk: recovery starts
    /// from there.
    synced_pos: u64,
    syncs: u64 = 0,
    failed: ?anyerror = null,
};

pub const Stored = struct {
    key: CacheKey,
    span_index: usize,
    block_index: usize,
    docs: usize,
    bytes: u64,
    /// Head entries of an earlier copy removed.
    replaced: usize,
    /// Whether the stripe was synced first, to keep recovery able to find
    /// what was written.
    synced_first: bool,
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cache: *Cache,
    opts: Options,
    writer: insert.Writer,
    owned: std.AutoArrayHashMapUnmanaged(*Stripe, *Owned) = .empty,
    /// One store or sync at a time.
    lock: Io.Mutex = .init,

    /// Recovers every stripe of `cache` (all opened) as ATS would on
    /// start, writes the recovered directories back, and takes the stripes
    /// over. Fails, changing nothing further, on a stripe with no usable
    /// directory or one recovery would clear.
    pub fn open(gpa: std.mem.Allocator, io: Io, cache: *Cache, opts: Options) !Store {
        var self: Store = .{ .gpa = gpa, .io = io, .cache = cache, .opts = opts, .writer = .{ .gpa = gpa, .io = io, .opts = opts.insert } };
        errdefer self.deinit();
        if (try cache.openAll() != 0) return error.NoUsableDirectory;
        var it = cache.open.valueIterator();
        while (it.next()) |sp| {
            const s = sp.*;
            const h = s.header() orelse return error.NoUsableDirectory;
            const outcome = try recover.scan(gpa, io, s.span.file, s.geometry, h);
            if (outcome == .clear_all) return error.RecoveryClearsStripe;

            const o = try gpa.create(Owned);
            errdefer gpa.destroy(o);
            const live = try gpa.create(Stripe.Live);
            errdefer gpa.destroy(live);
            live.* = .{ .dir = try Directory.read(gpa, io, s), .io = io };
            errdefer live.dir.deinit(gpa);
            if (outcome == .clear) {
                // handle_recover_from_data, Ldone: the serial is already
                // the next one, of the other copy's parity.
                const c = outcome.clear;
                _ = try recover.apply(&live.dir, c);
                const target: stripe_fmt.Copy = if (c.next_sync_serial & 1 == 1) .b else .a;
                try writeDirectory(io, s, &live.dir, target);
            }
            o.* = .{ .stripe = s, .live = live, .synced_pos = @intCast(live.dir.header().write_pos) };
            try self.owned.put(gpa, s, o);
            s.goLive(gpa, live);
        }
        return self;
    }

    /// Frees the store. Call `close` first to keep what was stored, and
    /// only once nothing reads the cache any more.
    pub fn deinit(self: *Store) void {
        self.writer.deinit();
        for (self.owned.values()) |o| {
            o.live.dir.deinit(self.gpa);
            self.gpa.destroy(o.live);
            self.gpa.destroy(o);
        }
        self.owned.deinit(self.gpa);
    }

    /// Stores `raw`, a whole HTTP/1.x response, as the cached response to
    /// a GET of `url_text`, replacing any copy cached. `now` is the request
    /// and response time recorded.
    pub fn put(self: *Store, arena: std.mem.Allocator, url_text: []const u8, raw: []const u8, now: i64) !Stored {
        const key = url_mod.cacheKey(url_text, .md5, .{}) catch return error.BadUrl;
        const built = try response.alternateFor(arena, url_text, raw, &.{}, now);
        const plan = try insert.plan(arena, key, insert.randomEarliestKey(self.io, key), built.alt, built.body, self.opts.insert);

        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const ref = self.cache.home(&key);
        const s = try self.cache.stripe(ref.span_index, ref.block_index);
        const o = self.owned.get(s) orelse return error.NotOwned;
        if (o.failed != null) return error.StripeFailed;
        const d = &o.live.dir;

        // Checks first, changing nothing.
        const probe = try self.cache.probe(arena, s, &key);
        if (probe.chain_error != null) return error.CorruptChain;
        var synced_first = false;
        self.writer.forget(s);
        try self.writer.reserve(s, d, plan.pieces);
        const g = s.geometry;
        const lap = g.skip + g.len - g.start;
        if (self.sinceSync(o) + self.writer.reach(s) + insert.run_margin > lap) {
            self.writer.forget(s);
            try self.syncLocked(o, .periodic);
            synced_first = true;
            try self.writer.reserve(s, d, plan.pieces);
        }

        // From here a failure leaves the stripe to recovery.
        const done = self.write(o, probe, plan.pieces) catch |err| {
            o.failed = err;
            return err;
        };
        return .{
            .key = key,
            .span_index = ref.span_index,
            .block_index = ref.block_index,
            .docs = plan.pieces.len,
            .bytes = done.bytes,
            .replaced = done.replaced,
            .synced_first = synced_first,
        };
    }

    /// Removes the old head entries (under the stripe's lock) and writes
    /// the Docs (`Writer` takes the lock to change the directory).
    fn write(self: *Store, o: *Owned, probe: @import("cache.zig").Probe, pieces: []const insert.Piece) !struct { bytes: u64, replaced: usize } {
        const s = o.stripe;
        const d = &o.live.dir;
        var replaced: usize = 0;
        {
            o.live.lock.lockUncancelable(self.io);
            defer o.live.lock.unlock(self.io);
            for (probe.candidates) |c| {
                if (!c.valid or c.verdict != .first_key) continue;
                if (try d.remove(probe.slot, c.dir.offset())) replaced += 1;
            }
        }
        const w = try self.writer.begin(s, d);
        var bytes: u64 = 0;
        for (pieces) |p| {
            try self.writer.add(w, p);
            bytes += p.bytes.len;
        }
        try self.writer.flush(w);
        self.writer.forget(s);
        return .{ .bytes = bytes, .replaced = replaced };
    }

    /// The periodic sync (`CacheSync`): every stripe whose directory
    /// changed since it was last written. Returns how many were written.
    pub fn syncDirty(self: *Store) !usize {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.opts.insert.fault == .no_directory) return 0;
        var n: usize = 0;
        for (self.owned.values()) |o| {
            if (o.failed != null or o.live.dir.header().dirty == 0) continue;
            try self.syncLocked(o, .periodic);
            n += 1;
        }
        return n;
    }

    /// Bytes from the `write_pos` last synced to the one now, the gap at
    /// the stripe's end included.
    fn sinceSync(self: *Store, o: *Owned) u64 {
        _ = self;
        const g = o.stripe.geometry;
        const now: u64 = @intCast(o.live.dir.header().write_pos);
        if (now >= o.synced_pos) return now - o.synced_pos;
        return (g.skip + g.len - o.synced_pos) + (now - g.start);
    }

    /// Writes every stripe's directory, as ATS's shutdown does. Stripes
    /// that failed are left as they are on disk.
    pub fn close(self: *Store) !void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.opts.insert.fault == .no_directory) return;
        for (self.owned.values()) |o| {
            if (o.failed != null) continue;
            try self.syncLocked(o, .shutdown);
        }
    }

    /// The Docs on the device, then the directory at the copy not in use
    /// with the next `sync_serial` (`StripeSM::shutdown`).
    const SyncKind = enum {
        /// As `CacheSync`: `dirty` cleared in the copy written.
        periodic,
        /// As `StripeSM::shutdown`: written with `dirty` set.
        shutdown,
    };

    fn syncLocked(self: *Store, o: *Owned, kind: SyncKind) !void {
        self.syncInner(o, kind) catch |err| {
            o.failed = err;
            return err;
        };
    }

    fn syncInner(self: *Store, o: *Owned, kind: SyncKind) !void {
        const s = o.stripe;
        // Both of ATS's syncs skip a directory nothing changed since it
        // was last written; a sync would only raise its serial (and, on a
        // stripe never written, leave one recovery cannot read).
        if (o.live.dir.header().dirty == 0) return;
        if (self.writer.stripes.get(s)) |w| {
            try self.writer.flush(w);
            try w.file.sync(self.io);
        }
        const d = &o.live.dir;
        const target = try d.syncTarget();
        {
            o.live.lock.lockUncancelable(self.io);
            defer o.live.lock.unlock(self.io);
            switch (kind) {
                .periodic => d.preparePeriodicSync(),
                .shutdown => d.prepareSync(),
            }
        }
        // Only the store changes the directory, and it holds `lock`.
        if (self.opts.insert.fault == .crash_in_sync) {
            // Header and entries on the device, the footer not.
            const file = try Io.Dir.cwd().openFile(self.io, s.span.path, .{ .mode = .read_write });
            const off = d.geometry.copyOffset(target);
            const split: usize = @intCast(d.geometry.dirLen() - d.geometry.footerLen());
            try file.writePositionalAll(self.io, d.raw[0..split], off);
            try file.sync(self.io);
            std.debug.print("cyclone-d: CYCLONE_INSERT_FAULT=crash_in_sync: ending before the footer of copy {t}\n", .{target});
            std.process.exit(137);
        }
        try writeDirectory(self.io, s, d, target);
        o.synced_pos = @intCast(d.header().write_pos);
        o.syncs += 1;
    }

    pub fn stats(self: *Store, s: *Stripe) ?struct { syncs: u64, failed: ?anyerror } {
        const o = self.owned.get(s) orelse return null;
        return .{ .syncs = o.syncs, .failed = o.failed };
    }
};

/// Writes `d` at `target` as `Directory.write` does and makes it the copy
/// in use.
fn writeDirectory(io: Io, s: *const Stripe, d: *Directory, target: stripe_fmt.Copy) !void {
    const file = try Io.Dir.cwd().openFile(io, s.span.path, .{ .mode = .read_write });
    defer file.close(io);
    try d.write(io, file, target);
    d.source = target;
}
