//! Writing objects into a cache while serving it (cyclone-d --writable,
//! PLAN.md Phase 4 step 3): the stripes' directories kept in memory and
//! changed as ATS's writer changes them, Docs written at `write_pos` as
//! `cyc-insert` writes them (`insert.zig`), and the directories written
//! back as ATS's sync writes them.
//!
//! - **Opening** runs ATS's startup recovery on every stripe (`recover.zig`)
//!   and writes the recovered directory back, as ATS does before using a
//!   stripe; a stripe ATS would clear at start (no usable copy, or
//!   recovery finding no valid directory) is cleared as ATS clears it
//!   (`clearStripe`). Each stripe then goes live (`Stripe.goLive`): readers see the
//!   directory in memory, under its lock.
//! - **Storing** an object changes a stripe under its lock (`Owned.lock`,
//!   as ATS's writers take the stripe's mutex), each stripe with its own
//!   buffer (`Owned.writer`). A streamed store (`storeStreamed`) takes the
//!   lock only to add each fragment and its head, so stores to one stripe
//!   go on at once, their Docs sharing the buffer. It probes the key,
//!   checks the Docs fit (`Writer.reserve`: no pinned entry in the way
//!   unless pinning is said, no Doc over 4 MB), then writes its Docs,
//!   evacuating pinned objects ahead of them with `--permit-pinning 1`
//!   (`evacuate.zig`), and flushes the last buffer, so
//!   the object is readable when `put` returns. A URL cached already gets
//!   a new alternate as ATS adds one (`insert.planStore`): its head Doc is
//!   rewritten with the whole vector and its entry overwritten in place. Entries are filed only once their buffer is written,
//!   never for Docs still in memory (ATS also reads from its buffer; here
//!   nothing is published before it is on the device's page cache).
//! - **Reads that write**: a read that finds no first fragment rewrites
//!   the vector (`readRewrite`), and one that meets a corrupt head or
//!   earliest Doc, or a later fragment gone, removes entries
//!   (`removeForRead`), each as ATS's read does.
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
//!   changed since it was last written, `dirty` cleared, as `CacheSync`
//!   (CacheDir.cc) does: the directory is copied under the stripe's lock,
//!   and the copy written while stores go on. Stores after the copy are
//!   in no directory on disk until the next sync, as in ATS; recovery
//!   finds them after a crash (or drops them). The sync before a store
//!   passes a lap, and the one on closing, are written before anything
//!   goes on: what follows depends on them.
//!
//! Locks: a stripe's `Owned.lock` (one store, delete, or start of a sync
//! of that stripe at a time), then `sync_lock` (one directory written at a
//! time, whatever the stripe; never waits for a stripe's lock),
//! then `Owned.state` (a few fields, held for no I/O).
//!
//! - **Deleting** (`delete`) removes an object's head entries from the
//!   live directory, as `cyc-delete` removes them from a copy, under the
//!   stripe's lock like a store; the next sync writes the directory.
//!
//! - **Streamed bodies** (`putStream`, `storeStreamed`): planned and
//!   checked before the first byte is read, then read fragment by fragment
//!   into a buffer of the store's own and added to the stripe's; a source
//!   that fails drops that store alone (`dropStore`).
//!
//! One store per URL key at a time (`Owned.writing`, ATS's `OpenDir`). A
//! read of a URL being stored follows the store once it has a fragment
//! (`readFromWriter`, `follow.zig`; ATS's read while writer), the
//! stripe's buffer written early if the fragment it needs is there.

const std = @import("std");
const Io = std.Io;
const Cache = @import("cache.zig").Cache;
const cache_mod = @import("cache.zig");
const CacheKey = @import("key.zig").CacheKey;
const Stripe = @import("stripe.zig").Stripe;
const Directory = @import("dir_edit.zig").Directory;
const insert = @import("insert.zig");
const delete_mod = @import("delete.zig");
const recover = @import("recover.zig");
const response = @import("response.zig");
const url_mod = @import("url.zig");
const http = @import("format/http.zig");
const stripe_fmt = @import("format/stripe.zig");
const evacuate = @import("evacuate.zig");
const span_mod = @import("span.zig");
const dir_mod = @import("dir.zig");
const init_mod = @import("init.zig");

/// Test hook for `cyclone-d` (`CYCLONE_SYNC_PAUSE`, check 18): a sync's
/// directory write waits, once the copy is taken, while this file exists.
pub var sync_pause: ?[]const u8 = null;

pub const Options = struct {
    insert: insert.Options = .{},
    update: insert.UpdateOptions = .{},
    /// `proxy.config.cache.hit_evacuate_percent` and
    /// `hit_evacuate_size_limit` (evacuate.zig).
    hit_evacuate_percent: u32 = 0,
    /// `proxy.config.cache.force_sector_size`, for a stripe cleared at
    /// start (`span.sectorSize`).
    force_sector_size: u32 = 0,
    hit_evacuate_size_limit: u64 = 0,
    /// `proxy.config.cache.enable_read_while_writer` (1 or 0; 2, which
    /// differs only for an origin, is not taken),
    /// `read_while_writer.max_retries` and `read_while_writer_retry.delay`
    /// (milliseconds).
    read_while_writer: bool = true,
    read_while_writer_max_retries: u32 = 10,
    read_while_writer_delay_ms: u32 = 50,
};

/// One stripe the store writes.
const Owned = struct {
    stripe: *Stripe,
    live: *Stripe.Live,
    /// One store, delete, or start of a sync of this stripe at a time, as
    /// ATS's writers serialize on the stripe's mutex. Stores to different
    /// stripes go on at once.
    lock: Io.Mutex = .init,
    /// This stripe's aggregation buffer and reservations; used under `lock`.
    /// Streamed stores share it, as ATS's writers share the stripe's.
    writer: insert.Writer,
    /// The stripe's preservation table, from its opening on, as ATS's: the
    /// writer evacuates its blocks, readers add theirs (`begin_read`).
    /// Under `live.lock`.
    table: *evacuate.Table,
    /// The store, as of the last time `lock` was taken (for the writer's
    /// `before_write`).
    store: *Store = undefined,
    /// A sync is flushing the buffer: `before_write` does not sync.
    syncing: bool = false,
    /// The URL keys being written (ATS's `OpenDir`): a second store of one
    /// is refused, a delete marks it, a read follows it. Changed (and
    /// `Writing.added`) under both `lock` and `writers_lock`, read under
    /// either: a read looks for a store of its URL under `writers_lock`
    /// alone, so it never waits for a buffer being written.
    writing: std.AutoHashMapUnmanaged([16]u8, *Writing) = .empty,
    writers_lock: Io.Mutex = .init,
    /// The next streamed store's tag for its Docs in the buffer.
    next_owner: u64 = 1,
    /// Held by a streamed store from start to end with the fault
    /// `hold_stripe` (the control for stores to one stripe at once).
    serial: Io.Mutex = .init,
    /// Guards the fields below; a sync in progress sets them without the
    /// stripe's `lock`.
    state: Io.Mutex = .init,
    /// `write_pos` of the directory last written to disk: recovery starts
    /// from there.
    synced_pos: u64,
    syncs: u64 = 0,
    failed: ?anyerror = null,

    fn get(o: *Owned, io: Io) struct { synced_pos: u64, syncs: u64, failed: ?anyerror } {
        o.state.lockUncancelable(io);
        defer o.state.unlock(io);
        return .{ .synced_pos = o.synced_pos, .syncs = o.syncs, .failed = o.failed };
    }

    fn fail(o: *Owned, io: Io, err: anyerror) void {
        o.state.lockUncancelable(io);
        defer o.state.unlock(io);
        if (o.failed == null) o.failed = err;
    }

    fn synced(o: *Owned, io: Io, pos: u64) void {
        o.state.lockUncancelable(io);
        defer o.state.unlock(io);
        o.synced_pos = pos;
        o.syncs += 1;
    }

    pub fn failure(o: *Owned, io: Io) ?anyerror {
        return o.get(io).failed;
    }
};

pub const Stored = struct {
    key: CacheKey,
    span_index: usize,
    block_index: usize,
    docs: usize,
    bytes: u64,
    /// The new alternate's index and how many the vector holds.
    alternate: usize,
    alternates: usize,
    /// The alternate it replaced, if any (by index).
    replaced: ?usize,
    /// Alternate 0 evicted for `max_alts`.
    evicted: bool,
    /// What became of the old head's resident body: "refiled" (its entry
    /// moved to its own key), "rewritten" (copied into the new head), or
    /// null.
    resident: ?[]const u8,
    /// Whether the stripe was synced first, to keep recovery able to find
    /// what was written.
    synced_first: bool,
};

/// A URL key being written (`OpenDirEntry`).
const Writing = struct {
    /// Removed while written (`dont_update_directory`): the head is not
    /// filed.
    deleted: bool = false,
    /// The store's tag for its Docs (`Piece.owner`); a later store of the
    /// same URL has another, and is not the writer a read follows.
    owner: u64 = 0,
    /// The alternates a read chooses from while this store goes on
    /// (`openReadChooseWriter`: the vector the store found, with its own
    /// alternate where it goes), and which is its own.
    vector: []const http.Alternate = &.{},
    index: usize = 0,
    earliest: CacheKey = undefined,
    body_len: u64 = 0,
    /// Data fragments added to the stripe's buffer (ATS's
    /// `write_vc->fragment`).
    added: u32 = 0,
};

/// What a read finds of a store of its URL under way (`openReadFromWriter`).
pub const WriterRead = union(enum) {
    /// None, or one whose alternate the read does not choose: a read as
    /// any other.
    none,
    /// One that has not added a fragment in time, or read while writer
    /// off: ATS's `ECACHE_DOC_BUSY`.
    busy,
    follow: Follow,
};

/// A store a read follows: its alternate's response (copied), its keys
/// and length, and the hook to wait for its fragments.
pub const Follow = struct {
    stripe: *Stripe,
    owner: u64,
    earliest: CacheKey,
    body_len: u64,
    status: i16,
    reason: []const u8,
    fields: []const http.Field,
    received: i64,
    hook: @import("follow.zig").Hook,
};

fn keyId(k: CacheKey) [16]u8 {
    return k.bytes[0..16].*;
}

pub const Deleted = struct {
    key: CacheKey,
    span_index: usize,
    block_index: usize,
    /// The head entries removed (normally one).
    removed: []const delete_mod.Removed,
    /// Head entries ATS no longer trusts, left as they are.
    stale: usize,
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cache: *Cache,
    opts: Options,
    owned: std.AutoArrayHashMapUnmanaged(*Stripe, *Owned) = .empty,
    /// Held by every store from start to end, whatever its stripe: only
    /// with the fault `one_lock` (the control for stores to different
    /// stripes going on at once).
    one: Io.Mutex = .init,
    /// One directory written at a time; taken after a stripe's `lock`, if
    /// at all, and never held while waiting for one.
    sync_lock: Io.Mutex = .init,
    /// The copy a sync writes, taken under the stripe's lock and written under
    /// `sync_lock` (one, as ATS's `CacheSync` has; as long as the largest
    /// directory).
    snap: []u8 = &.{},

    /// Recovers every stripe of `cache` (all opened) as ATS would on
    /// start, writes the recovered directories back, and takes the stripes
    /// over. A stripe ATS would clear is cleared as ATS clears it
    /// (`clearStripe`). Fails on a stripe whose directory looks sized
    /// with another `avg_obj_size` (`error.DirectoryNotFound`), changing
    /// nothing further.
    pub fn open(gpa: std.mem.Allocator, io: Io, cache: *Cache, opts: Options) !Store {
        var self: Store = .{ .gpa = gpa, .io = io, .cache = cache, .opts = opts };
        errdefer self.deinit();
        _ = try cache.openAll();
        // Every stripe is looked at before any is cleared.
        var it = cache.open.valueIterator();
        while (it.next()) |sp| {
            if (sizedOtherwise(sp.*)) return error.DirectoryNotFound;
            // Not a directory sized with another avg_obj_size: its segments
            // would look corrupt and be cleared (`dir.geometryConfirmed`).
            if (try dir_mod.geometryConfirmed(gpa, io, sp.*, cache.config.hash_type) == false) return error.GeometryMismatch;
        }
        it = cache.open.valueIterator();
        while (it.next()) |sp| {
            const s = sp.*;
            var outcome: recover.Outcome = .unsynced;
            if (s.header()) |h| {
                outcome = try recover.scan(gpa, io, s.span.file, s.geometry, h);
                if (outcome == .clear_all) try clearStripe(gpa, io, s, @tagName(outcome.clear_all), opts);
            } else {
                try clearStripe(gpa, io, s, "no usable directory copy", opts);
            }
            if (outcome == .clear_all) outcome = .unsynced;

            const o = try gpa.create(Owned);
            errdefer gpa.destroy(o);
            const live = try gpa.create(Stripe.Live);
            errdefer gpa.destroy(live);
            live.* = .{ .dir = try Directory.read(gpa, io, s), .io = io };
            errdefer live.dir.deinit(gpa);
            if (live.dir.cleared_segments != 0) std.debug.print("cyc: warning: stripe {s} {d}:{d}: cleared {d} of {d} directory segments with corrupt links or offsets, as ATS does when it loads them\n", .{ s.span.path, s.block.offset, s.block.len, live.dir.cleared_segments, s.geometry.segments });
            if (outcome == .clear) {
                // handle_recover_from_data, Ldone: the serial is already
                // the next one, of the other copy's parity.
                const c = outcome.clear;
                _ = try recover.apply(&live.dir, c);
                const target: stripe_fmt.Copy = if (c.next_sync_serial & 1 == 1) .b else .a;
                try writeDirectory(io, s, &live.dir, target);
            }
            if (live.dir.raw.len > self.snap.len) self.snap = try gpa.realloc(self.snap, live.dir.raw.len);
            // As ATS opens the stripe (`handle_recover_write_dir`): the
            // table, and a scan for pinned heads if pinning is permitted.
            const t = try gpa.create(evacuate.Table);
            errdefer gpa.destroy(t);
            const now: u32 = opts.insert.now orelse @intCast(Io.Clock.real.now(io).toSeconds());
            t.* = try evacuate.Table.init(gpa, s.geometry, now);
            errdefer t.deinit();
            t.pinning = opts.insert.pinning == .on and opts.insert.fault != .no_evacuate;
            t.setHitEvacuate(opts.hit_evacuate_percent, opts.hit_evacuate_size_limit);
            try t.open(&live.dir);
            live.evac = t;
            o.* = .{
                .stripe = s,
                .live = live,
                .writer = .{ .gpa = gpa, .io = io, .opts = opts.insert, .check_sync_target = false, .table = t, .before_write = .{ .ctx = o, .func = beforeWrite } },
                .table = t,
                .synced_pos = @intCast(live.dir.header().write_pos),
            };
            try self.owned.put(gpa, s, o);
            s.goLive(gpa, live);
        }
        return self;
    }

    /// Frees the store. Call `close` first to keep what was stored, and
    /// only once nothing reads the cache any more.
    pub fn deinit(self: *Store) void {
        for (self.owned.values()) |o| {
            o.writer.deinit();
            o.live.evac = null;
            o.table.deinit();
            self.gpa.destroy(o.table);
            o.writing.deinit(self.gpa);
            o.live.dir.deinit(self.gpa);
            self.gpa.destroy(o.live);
            self.gpa.destroy(o);
        }
        self.owned.deinit(self.gpa);
        self.gpa.free(self.snap);
    }

    /// Stores `raw`, a whole HTTP/1.x response, as the cached response to
    /// a GET of `url_text` with fields `request` after Host. A URL cached
    /// already gets it as an alternate, as ATS's writer adds one
    /// (`insert.planStore`). `now` is the request and response time
    /// recorded, and the time selection ages alternates at. With
    /// `headers_only`, `raw` is a response head alone: new headers for the
    /// cached alternate the request selects, as ATS writes them after a
    /// 304 (`insert.planHeaders`).
    pub fn put(self: *Store, arena: std.mem.Allocator, url_text: []const u8, raw: []const u8, request: []const http.Field, sel: @import("select.zig").Config, now: i64, headers_only: bool) !Stored {
        const key = url_mod.cacheKey(url_text, .md5, .{}) catch return error.BadUrl;
        const built = if (headers_only)
            try response.alternateForHead(arena, url_text, raw, request, now)
        else
            try response.alternateFor(arena, url_text, raw, request, now);
        return self.store(arena, key, built.alt, .{ .bytes = built.body }, headers_only, sel, now);
    }

    /// As `put`, the response given as its head and a body of `body_len`
    /// bytes still to come from `source`. Everything is planned and checked
    /// before the first body byte is read; each data fragment is then read
    /// into a buffer of the store's own and added to the stripe's
    /// (`storeStreamed`), so a store holds one fragment in memory, not the
    /// body. A body that rides in the head Doc (no data fragments: at most
    /// `MAX_FRAG_SIZE`) is read whole first. A source that fails or ends
    /// early is `error.BodyIncomplete`: the store's Docs still in the
    /// buffer are filed under nothing, and its earliest fragment's entry,
    /// if already filed, is removed, as ATS's `openWriteCloseDir` removes
    /// it for a write closed with an error; the stripe goes on.
    pub fn putStream(self: *Store, arena: std.mem.Allocator, url_text: []const u8, head: []const u8, source: *Io.Reader, body_len: u64, request: []const http.Field, sel: @import("select.zig").Config, now: i64) !Stored {
        const key = url_mod.cacheKey(url_text, .md5, .{}) catch return error.BadUrl;
        const built = try response.alternateForHead(arena, url_text, head, request, now);
        if (built.content_length) |n| if (n != body_len) return error.LengthMismatch;
        if ((try insert.split(arena, body_len, self.opts.insert)).len == 0) {
            const body = try arena.alloc(u8, @intCast(body_len));
            source.readSliceAll(body) catch return error.BodyIncomplete;
            return self.store(arena, key, built.alt, .{ .bytes = body }, false, sel, now);
        }
        return self.storeStreamed(arena, key, built.alt, body_len, source, sel, now);
    }

    /// A store whose body is in memory (or a header update), under the
    /// stripe's lock from start to end: it waits for nothing but the disk.
    fn store(self: *Store, arena: std.mem.Allocator, key: CacheKey, alt: http.Alternate, body: insert.Body, headers_only: bool, sel: @import("select.zig").Config, now: i64) !Stored {
        const earliest = insert.randomEarliestKey(self.io, key);

        const ref = self.cache.home(&key);
        const s = try self.cache.stripe(ref.span_index, ref.block_index);
        const o = self.owned.get(s) orelse return error.NotOwned;
        self.lockControl(o, false);
        defer self.unlockControl(o, false);
        self.lockStripe(o);
        defer self.unlockStripe(o);
        if (o.failure(self.io) != null) return error.StripeFailed;
        if (o.writing.contains(keyId(key))) return error.Busy;

        // Checks first, changing nothing.
        const probe = try self.cache.probe(arena, s, &key);
        if (probe.chain_error != null) return error.CorruptChain;
        const so: insert.StoreOptions = .{ .update = self.opts.update, .select = sel, .now = now };
        const plan = if (headers_only)
            try insert.planHeaders(arena, self.cache, s, probe, key, earliest, alt, self.opts.insert, so)
        else
            try insert.planStoreBody(arena, self.cache, s, probe, key, earliest, alt, body, self.opts.insert, so);
        const synced_first, const done = try self.writePlan(o, plan.pieces);
        return .{
            .key = key,
            .span_index = ref.span_index,
            .block_index = ref.block_index,
            .docs = plan.pieces.len,
            .bytes = done,
            .alternate = if (plan.update) |u| u.index else 0,
            .alternates = if (plan.update) |u| u.count else 1,
            .replaced = if (plan.update) |u| u.replaced else null,
            .evicted = if (plan.update) |u| u.evicted else false,
            .resident = if (plan.update) |u| (if (u.moved) "refiled" else if (u.rewritten) "rewritten" else null) else null,
            .synced_first = synced_first,
        };
    }

    /// Reserves `pieces` (synced first if the run would pass a lap) and
    /// writes them; the stripe's lock is held. A failure after the reserve
    /// leaves the stripe to recovery. Returns whether it synced first, and
    /// the bytes written.
    fn writePlan(self: *Store, o: *Owned, pieces: []const insert.Piece) !struct { bool, u64 } {
        const s = o.stripe;
        const d = &o.live.dir;
        var synced_first = false;
        o.writer.forget(s);
        try o.writer.reserve(s, d, pieces);
        const g = s.geometry;
        const lap = g.skip + g.len - g.start;
        if (self.sinceSync(o) + o.writer.reach(s) + insert.run_margin > lap) {
            o.writer.forget(s);
            try self.syncNow(o, .periodic);
            synced_first = true;
            try o.writer.reserve(s, d, pieces);
        }
        const done = self.write(o, pieces) catch |err| {
            o.fail(self.io, err);
            return err;
        };
        return .{ synced_first, done };
    }

    /// What an alternate delete did (`deleteAlternate`).
    pub const AltDeleted = struct {
        key: CacheKey,
        span_index: usize,
        block_index: usize,
        /// The alternate deleted, by its old index, and how many are left.
        alternate: usize,
        left: usize,
        /// No alternate left: the head entry removed, nothing written.
        head_removed: bool,
        evicted: bool,
        resident: ?[]const u8,
        bytes: u64,
        synced_first: bool,
    };

    /// Deletes the alternate of `url_text`'s object that a GET with
    /// `request` (after a Host field from the URL) selects, as ATS's writer
    /// closed with no alternate does (`insert.planAltDelete`): a new head
    /// with the rest, or, for the last one, the head entry removed. It is
    /// a write (`open_write`), not a remove: refused while the URL is
    /// being stored (`error.Busy`).
    pub fn deleteAlternate(self: *Store, arena: std.mem.Allocator, url_text: []const u8, request: []const http.Field, sel: @import("select.zig").Config, now: i64) !AltDeleted {
        const key = url_mod.cacheKey(url_text, .md5, .{}) catch return error.BadUrl;
        const fields = try response.requestFields(arena, url_text, request);
        const earliest = insert.randomEarliestKey(self.io, key);
        const ref = self.cache.home(&key);
        const s = try self.cache.stripe(ref.span_index, ref.block_index);
        const o = self.owned.get(s) orelse return error.NotOwned;
        self.lockControl(o, false);
        defer self.unlockControl(o, false);
        self.lockStripe(o);
        defer self.unlockStripe(o);
        if (o.failure(self.io) != null) return error.StripeFailed;
        if (o.writing.contains(keyId(key))) return error.Busy;
        const probe = try self.cache.probe(arena, s, &key);
        if (probe.chain_error != null) return error.CorruptChain;
        const so: insert.StoreOptions = .{ .update = self.opts.update, .select = sel, .now = now };
        const plan = try insert.planAltDeleteSelected(arena, self.cache, s, probe, key, earliest, fields, self.opts.insert, so);
        const u = plan.update.?;
        var r: AltDeleted = .{
            .key = key,
            .span_index = ref.span_index,
            .block_index = ref.block_index,
            .alternate = u.replaced.?,
            .left = u.count,
            .head_removed = plan.remove_head != null,
            .evicted = u.evicted,
            .resident = if (u.moved) "refiled" else if (u.rewritten) "rewritten" else null,
            .bytes = 0,
            .synced_first = false,
        };
        if (plan.remove_head) |e| {
            // `directory.remove(&first_key, ..., &od->first_dir)`, under
            // the lock readers take.
            const g = s.geometry;
            o.live.lock.lockUncancelable(self.io);
            defer o.live.lock.unlock(self.io);
            _ = try o.live.dir.remove(@import("format/dir.zig").Slot.of(&key, g.segments, g.buckets), e.offset());
            return r;
        }
        r.synced_first, r.bytes = try self.writePlan(o, plan.pieces);
        return r;
    }

    /// A read's vector rewrite done (`readRewrite`).
    pub const ReadRewritten = struct {
        /// The alternate dropped, by its old index, and how many are left.
        dropped: usize,
        left: usize,
        /// None left: the head entry removed, nothing written.
        head_removed: bool,
        /// The old head's entry copied to its own key.
        moved: bool,
    };

    /// What ATS's read of `key`'s object does when the alternate a GET
    /// with `request` selects, `selected` (as the read chose it), has lost
    /// its earliest fragment (`insert.planReadRewrite`,
    /// `openReadStartEarliest`): the alternate dropped from the vector and
    /// the rest written in a new head Doc, or the head's entry removed
    /// with none left. Null when nothing is done: a store of the key is
    /// under way (ATS's `open_write` fails, and the read just misses), or
    /// the alternate selected now differs or is whole. Under the stripe's
    /// lock from planning to filing, as `deleteAlternate`.
    pub fn readRewrite(self: *Store, arena: std.mem.Allocator, key: CacheKey, request: []const http.Field, sel: @import("select.zig").Config, now: i64, selected: usize) !?ReadRewritten {
        const head_key = insert.randomHeadKey(self.io, key);
        const ref = self.cache.home(&key);
        const s = try self.cache.stripe(ref.span_index, ref.block_index);
        const o = self.owned.get(s) orelse return error.NotOwned;
        self.lockControl(o, false);
        defer self.unlockControl(o, false);
        self.lockStripe(o);
        defer self.unlockStripe(o);
        if (o.failure(self.io) != null) return error.StripeFailed;
        if (o.writing.contains(keyId(key))) return null;
        const probe = try self.cache.probe(arena, s, &key);
        if (probe.chain_error != null) return error.CorruptChain;
        const so: insert.StoreOptions = .{ .update = self.opts.update, .select = sel, .now = now };
        const r = insert.planReadRewriteSelected(arena, self.cache, s, probe, key, head_key, request, self.opts.insert, so) catch |err| switch (err) {
            error.NotCached, error.NoAlternate => return null,
            else => return err,
        };
        if (r.selected != selected) return null;
        const plan = r.plan orelse return null;
        const u = plan.update.?;
        const done: ReadRewritten = .{ .dropped = r.selected, .left = u.count, .head_removed = plan.remove_head != null, .moved = u.moved };
        if (plan.remove_head) |e| {
            const g = s.geometry;
            o.live.lock.lockUncancelable(self.io);
            defer o.live.lock.unlock(self.io);
            _ = try o.live.dir.remove(@import("format/dir.zig").Slot.of(&key, g.segments, g.buckets), e.offset());
            return done;
        }
        _ = try self.writePlan(o, plan.pieces);
        return done;
    }

    /// Why a read removes an entry (`removeForRead`), with ATS's warning.
    pub const ReadRemoval = enum {
        /// `openReadStartHead`: a head Doc without `DOC_MAGIC`.
        head,
        /// `openReadStartEarliest`: an earliest fragment's.
        earliest,
        /// `openReadReadDone`: a later fragment missing or corrupt; the
        /// earliest fragment's entry goes.
        truncated,
    };

    /// Removes the entries `entries` of `key`'s bucket in `s` (each by tag
    /// and offset, `Directory::remove`), as ATS's read does (`why`). For a
    /// head or earliest fragment, only an entry still valid as it was
    /// taken: ATS checks `dir_agg_valid` under the stripe's lock before
    /// removing. Returns how many went. Under the stripe's lock, as
    /// `delete`; the directory is marked dirty.
    pub fn removeForRead(self: *Store, s: *Stripe, key: CacheKey, entries: []const cache_mod.Candidate, why: ReadRemoval) !usize {
        const o = self.owned.get(s) orelse return error.NotOwned;
        self.lockStripe(o);
        defer self.unlockStripe(o);
        if (o.failure(self.io) != null) return error.StripeFailed;
        const g = s.geometry;
        const slot = @import("format/dir.zig").Slot.of(&key, g.segments, g.buckets);
        o.live.lock.lockUncancelable(self.io);
        defer o.live.lock.unlock(self.io);
        var n: usize = 0;
        for (entries) |c| {
            if (why != .truncated and !dir_mod.stillValidUnder(o.live.dir.header(), g, c.dir, c.mark)) continue;
            if (!try o.live.dir.remove(slot, c.dir.offset())) continue;
            n += 1;
            switch (why) {
                .head, .earliest => std.debug.print("cyclone-d: warning: {s}: Doc {s} does not match for {f}: entry at {d} removed, as ATS's read removes it\n", .{
                    if (why == .head) "Head" else "Earliest",
                    if (c.verdict == .bad_magic) "magic" else "checksum",
                    key,
                    c.offset,
                }),
                .truncated => std.debug.print("cyclone-d: warning: Document {f} truncated .. clearing: its entry at {d} removed, as ATS's read removes it\n", .{ key, c.offset }),
            }
        }
        return n;
    }

    /// Removes `key`'s object, as ATS's `Cache::remove` does
    /// (`delete.removeHeads`): its head entries leave the live directory
    /// under the stripe's lock, so a reader either finds the object or
    /// misses it. A read already under way goes on to its end, as in ATS:
    /// the Docs stay where they are, and `dir.stillValid` checks only where
    /// the writer is (ATS's `dir_valid`). Nothing is written to the content area; the
    /// directory is marked dirty (`Directory::delete_entry`), so the next
    /// sync writes it. Until then a crash brings the object back, as in
    /// ATS. `removed` is empty when nothing was cached.
    pub fn delete(self: *Store, arena: std.mem.Allocator, key: CacheKey) !Deleted {
        const ref = self.cache.home(&key);
        const s = try self.cache.stripe(ref.span_index, ref.block_index);
        const o = self.owned.get(s) orelse return error.NotOwned;
        self.lockStripe(o);
        defer self.unlockStripe(o);
        if (o.failure(self.io) != null) return error.StripeFailed;
        // A store of the key under way files no head (`removeEvent` sets
        // `dont_update_directory`).
        if (o.writing.get(keyId(key))) |w| w.deleted = true;
        // The probe reads under the stripe's lock; only stores change the
        // directory, and the stripe's lock keeps them out until the removal.
        const probe = try self.cache.probe(arena, s, &key);
        if (probe.chain_error != null) return error.CorruptChain;
        const r = blk: {
            o.live.lock.lockUncancelable(self.io);
            defer o.live.lock.unlock(self.io);
            break :blk try delete_mod.removeHeads(arena, &o.live.dir, probe);
        };
        return .{ .key = key, .span_index = ref.span_index, .block_index = ref.block_index, .removed = r.removed, .stale = r.stale };
    }

    /// Writes the Docs (`Writer` takes the stripe's lock to change the
    /// directory: the new head's entry and a moved resident alternate's
    /// in one hold). Returns the bytes written.
    fn write(self: *Store, o: *Owned, pieces: []const insert.Piece) !u64 {
        _ = self;
        const s = o.stripe;
        const w = try o.writer.begin(s, &o.live.dir);
        var bytes: u64 = 0;
        for (pieces) |p| {
            try o.writer.add(w, p);
            bytes += p.bytes.len;
        }
        try o.writer.flush(w);
        o.writer.forget(s);
        return bytes;
    }

    /// A store whose body comes from `source`, as ATS's writers share a
    /// stripe: planned and checked at the start (`openWriteStartDone`),
    /// the stripe's lock then taken only to add each data fragment, read
    /// first into the store's own buffer, and at the end to add the head
    /// and write the buffer (`openWriteCloseHead`). Other stores to the
    /// stripe go on meanwhile, their Docs and this one's sharing the
    /// buffer. One store per URL key at a time (`OpenDir::open_write`
    /// without multiple writers: `error.Busy`, ATS's `ECACHE_DOC_BUSY`).
    /// A store cut short (the source, a pinned object met, the stripe's
    /// lap) drops its own Docs still in the buffer and its earliest
    /// fragment's entry (`openWriteCloseDir`); one removed meanwhile files
    /// no head (`dont_update_directory`); one whose earliest fragment
    /// other stores overwrote files no head either (ATS would file it,
    /// and fail the reads).
    fn storeStreamed(self: *Store, arena: std.mem.Allocator, key: CacheKey, alt: http.Alternate, body_len: u64, source: *Io.Reader, sel: @import("select.zig").Config, now: i64) !Stored {
        const earliest = insert.randomEarliestKey(self.io, key);
        const ref = self.cache.home(&key);
        const s = try self.cache.stripe(ref.span_index, ref.block_index);
        const o = self.owned.get(s) orelse return error.NotOwned;
        self.lockControl(o, true);
        defer self.unlockControl(o, true);

        var writing: Writing = .{};
        var plan: insert.Plan = undefined;
        var owner: u64 = undefined;
        {
            self.lockStripe(o);
            defer self.unlockStripe(o);
            if (o.failure(self.io) != null) return error.StripeFailed;
            if (o.writing.contains(keyId(key))) return error.Busy;
            const probe = try self.cache.probe(arena, s, &key);
            if (probe.chain_error != null) return error.CorruptChain;
            const so: insert.StoreOptions = .{ .update = self.opts.update, .select = sel, .now = now };
            plan = try insert.planStoreBody(arena, self.cache, s, probe, key, earliest, alt, .{ .stream = body_len }, self.opts.insert, so);
            // What the store alone must pass, from where the stripe is.
            o.writer.forget(s);
            defer o.writer.forget(s);
            try o.writer.reserve(s, &o.live.dir, plan.pieces);
            owner = o.next_owner;
            o.next_owner += 1;
            writing.owner = owner;
            writing.earliest = earliest;
            writing.body_len = body_len;
            writing.vector, writing.index = try readerVector(arena, plan);
            o.writers_lock.lockUncancelable(self.io);
            defer o.writers_lock.unlock(self.io);
            try o.writing.put(self.gpa, keyId(key), &writing);
        }
        defer {
            self.lockStripe(o);
            o.writers_lock.lockUncancelable(self.io);
            _ = o.writing.remove(keyId(key));
            o.writers_lock.unlock(self.io);
            self.unlockStripe(o);
        }

        var max: usize = 0;
        for (plan.pieces) |p| max = @max(max, @as(usize, @intCast(p.len())));
        const staging = try self.gpa.alloc(u8, max);
        defer self.gpa.free(staging);
        // Where the earliest fragment is filed, once its buffer is written.
        var earliest_dir: ?insert.Filed = null;
        var synced_first = false;
        var bytes: u64 = 0;
        const head = plan.pieces[plan.pieces.len - 1];
        for (plan.pieces[0 .. plan.pieces.len - 1], 0..) |p, i| {
            const len: usize = @intCast(p.len());
            @memcpy(staging[0..p.bytes.len], p.bytes);
            source.readSliceAll(staging[p.bytes.len..len]) catch {
                self.dropStore(o, owner, earliest, &earliest_dir);
                return error.BodyIncomplete;
            };
            var piece = p;
            piece.bytes = staging[0..len];
            piece.stream_len = 0;
            piece.owner = owner;
            if (i == 0) piece.filed = &earliest_dir;
            if (self.append(o, piece, &writing) catch |err| {
                self.dropStore(o, owner, earliest, &earliest_dir);
                return err;
            }) synced_first = true;
            bytes += len;
        }

        // The head, as `openWriteCloseHead` files it.
        self.lockStripe(o);
        defer self.unlockStripe(o);
        const w = o.writer.stripes.get(s);
        if (writing.deleted) {
            // The fragments are written and filed, unreachable, as ATS's.
            if (w) |x| o.writer.flush(x) catch |err| {
                o.fail(self.io, err);
                return err;
            };
            return error.Removed;
        }
        // By lap as well as position: the phase bit repeats every two laps.
        if (earliest_dir) |e| if (!@import("dir.zig").stillValidUnder(o.live.dir.header(), s.geometry, e.dir, .{ .cycle = e.cycle })) {
            self.dropStoreLocked(o, owner, earliest, &earliest_dir);
            return error.Overwritten;
        };
        var hp = head;
        hp.owner = owner;
        if (self.appendLocked(o, hp) catch |err| {
            self.dropStoreLocked(o, owner, earliest, &earliest_dir);
            return err;
        }) synced_first = true;
        bytes += hp.bytes.len;
        o.writer.flush(o.writer.stripes.get(s).?) catch |err| {
            o.fail(self.io, err);
            return err;
        };
        return .{
            .key = key,
            .span_index = ref.span_index,
            .block_index = ref.block_index,
            .docs = plan.pieces.len,
            .bytes = bytes,
            .alternate = if (plan.update) |u| u.index else 0,
            .alternates = if (plan.update) |u| u.count else 1,
            .replaced = if (plan.update) |u| u.replaced else null,
            .evicted = if (plan.update) |u| u.evicted else false,
            .resident = if (plan.update) |u| (if (u.moved) "refiled" else if (u.rewritten) "rewritten" else null) else null,
            .synced_first = synced_first,
        };
    }

    /// Adds one Doc of a streamed store to the stripe's buffer, under the
    /// stripe's lock: checked against where the stripe is now (a pinned
    /// object in the way, the run since the last sync, synced first if a
    /// lap would pass), then added. Returns whether it synced first.
    fn append(self: *Store, o: *Owned, piece: insert.Piece, writing: *Writing) !bool {
        self.lockStripe(o);
        defer self.unlockStripe(o);
        const synced = try self.appendLocked(o, piece);
        o.writers_lock.lockUncancelable(self.io);
        writing.added += 1;
        o.writers_lock.unlock(self.io);
        return synced;
    }

    /// The alternates a read chooses from while a store goes on
    /// (`openReadChooseWriter`): the vector it found, with its alternate
    /// over the one it replaces (`f.update`) or after the others; and the
    /// index of its own.
    fn readerVector(arena: std.mem.Allocator, plan: insert.Plan) !struct { []const http.Alternate, usize } {
        const replaced: ?usize = if (plan.update) |u| u.replaced else null;
        if (replaced) |r| if (r < plan.existing.len) {
            const v = try arena.dupe(http.Alternate, plan.existing);
            v[r] = plan.alternate;
            return .{ v, r };
        };
        const v = try arena.alloc(http.Alternate, plan.existing.len + 1);
        @memcpy(v[0..plan.existing.len], plan.existing);
        v[plan.existing.len] = plan.alternate;
        return .{ v, plan.existing.len };
    }

    /// `openReadFromWriter` for a read of `key` choosing with `request`: a
    /// store of it under way, its alternate chosen, is followed once it
    /// has added a fragment, waited for until then (`max_retries` times,
    /// `VC_SCHED_WRITER_RETRY`: the delay, doubled after the second), and
    /// busy after. A store that ends meanwhile, or one whose alternate is
    /// not chosen, leaves an ordinary read. Under `writers_lock` alone: a
    /// fragment the read then needs from the buffer is written by
    /// `followWait`.
    pub fn readFromWriter(self: *Store, arena: std.mem.Allocator, key: CacheKey, request: []const http.Field, sel: @import("select.zig").Config, now: i64) !WriterRead {
        const ref = self.cache.home(&key);
        const s = self.cache.stripe(ref.span_index, ref.block_index) catch return .none;
        const o = self.owned.get(s) orelse return .none;
        var owner: ?u64 = null;
        var retry: u32 = 0;
        while (true) {
            found: {
                o.writers_lock.lockUncancelable(self.io);
                defer o.writers_lock.unlock(self.io);
                const w = o.writing.get(keyId(key)) orelse return .none;
                if (owner) |x| {
                    // `writer_done`: not the store first found.
                    if (w.owner != x) return .none;
                } else {
                    if (!self.opts.read_while_writer) return .busy;
                    const fields = try @import("select.zig").normalizeAcceptEncoding(arena, request, sel.normalize_ae);
                    const chosen = try @import("select.zig").select(arena, sel, fields, w.vector, now);
                    if (chosen.index != w.index) return .none;
                    owner = w.owner;
                }
                if (w.added == 0) break :found;
                const a = w.vector[w.index];
                const resp = a.response;
                const fields: []http.Field = if (resp) |h| try arena.alloc(http.Field, h.fields.len) else &.{};
                if (resp) |h| for (h.fields, fields) |f, *d| {
                    d.* = .{ .name = try arena.dupe(u8, f.name), .value = try arena.dupe(u8, f.value) };
                };
                return .{ .follow = .{
                    .stripe = s,
                    .owner = w.owner,
                    .earliest = w.earliest,
                    .body_len = w.body_len,
                    .status = if (resp) |h| h.status else 200,
                    .reason = if (resp) |h| try arena.dupe(u8, h.reason) else "",
                    .fields = fields,
                    .received = a.response_received_time,
                    .hook = .{ .ctx = self, .wait = followWait },
                } };
            }
            if (retry >= self.opts.read_while_writer_max_retries) return .busy;
            retry += 1;
            self.writerRetry(retry);
        }
    }

    /// `VC_SCHED_WRITER_RETRY`: the delay, twice it from the third retry.
    fn writerRetry(self: *Store, retry: u32) void {
        const ms: i64 = @as(i64, self.opts.read_while_writer_delay_ms) * @as(i64, if (retry > 2) 2 else 1);
        self.io.sleep(.fromMilliseconds(ms), .awake) catch {};
    }

    /// The stripe's buffer written now, its entries filed, if it holds
    /// Docs of the store `owner`, for a read of one of them: ATS reads
    /// them from its buffer (`load_from_aggregation_buffer`), cyclone from
    /// the span. Takes the stripe's `lock`.
    fn writeBufferFor(self: *Store, o: *Owned, owner: u64) !void {
        self.lockStripe(o);
        defer self.unlockStripe(o);
        const w = o.writer.stripes.get(o.stripe) orelse return;
        if (!o.writer.holds(w, owner)) return;
        o.writer.flush(w) catch |err| {
            o.fail(self.io, err);
            return err;
        };
    }

    /// `follow.Hook.wait`: fragment `index` of store `owner` not found.
    /// While the store is on it, waited for (`openReadMain` retries every
    /// `delay`, `writer_lock_retry` reset at each); once added, its buffer
    /// written; once the store is over, gone.
    fn followWait(ctx: *anyopaque, s: *Stripe, key: CacheKey, owner: u64, index: u32) @import("follow.zig").Wait {
        const self: *Store = @ptrCast(@alignCast(ctx));
        const o = self.owned.get(s) orelse return .gone;
        const added = blk: {
            o.writers_lock.lockUncancelable(self.io);
            defer o.writers_lock.unlock(self.io);
            const w = o.writing.get(keyId(key)) orelse return .gone;
            if (w.owner != owner) return .gone;
            break :blk w.added > index;
        };
        if (o.failure(self.io) != null) return .gone;
        if (added) {
            self.writeBufferFor(o, owner) catch return .gone;
            return .ready;
        }
        self.writerRetry(1);
        return .retry;
    }

    fn appendLocked(self: *Store, o: *Owned, piece: insert.Piece) !bool {
        if (o.failure(self.io) != null) return error.StripeFailed;
        const s = o.stripe;
        const d = &o.live.dir;
        const one = [_]insert.Piece{piece};
        o.writer.forget(s);
        defer o.writer.forget(s);
        try o.writer.reserve(s, d, &one);
        var synced = false;
        const g = s.geometry;
        if (self.sinceSync(o) + o.writer.reach(s) + insert.run_margin > g.skip + g.len - g.start) {
            o.writer.forget(s);
            try self.syncNow(o, .periodic);
            synced = true;
            try o.writer.reserve(s, d, &one);
        }
        const w = try o.writer.begin(s, d);
        o.writer.add(w, piece) catch |err| {
            o.fail(self.io, err);
            return err;
        };
        return synced;
    }

    /// A streamed store cut short: its Docs still in the buffer filed under
    /// nothing, and its earliest fragment's entry removed if already filed
    /// (`openWriteCloseDir`: `closed < 0 && fragment`). Fragments filed
    /// after it stay, unreachable, as after ATS's aborted write.
    fn dropStore(self: *Store, o: *Owned, owner: u64, earliest: CacheKey, earliest_dir: *?insert.Filed) void {
        self.lockStripe(o);
        defer self.unlockStripe(o);
        self.dropStoreLocked(o, owner, earliest, earliest_dir);
    }

    fn dropStoreLocked(self: *Store, o: *Owned, owner: u64, earliest: CacheKey, earliest_dir: *?insert.Filed) void {
        if (o.writer.stripes.get(o.stripe)) |w| {
            if (self.opts.insert.fault == .drop_all) {
                w.pending.clearRetainingCapacity();
            } else _ = o.writer.dropOwned(w, owner);
        }
        if (self.opts.insert.fault == .keep_aborted) return;
        const e = earliest_dir.* orelse return;
        const g = o.stripe.geometry;
        o.live.lock.lockUncancelable(self.io);
        defer o.live.lock.unlock(self.io);
        _ = o.live.dir.remove(@import("format/dir.zig").Slot.of(&earliest, g.segments, g.buckets), e.dir.offset()) catch |err| o.fail(self.io, err);
    }

    /// The periodic sync (`CacheSync`): every stripe whose directory
    /// changed since it was last written, each copied under the store
    /// lock and written without it. Returns how many were written.
    pub fn syncDirty(self: *Store) !usize {
        if (self.opts.insert.fault == .no_directory) return 0;
        var n: usize = 0;
        for (self.owned.values()) |o| {
            if (try self.syncPeriodic(o)) n += 1;
        }
        return n;
    }

    fn syncPeriodic(self: *Store, o: *Owned) !bool {
        var target: stripe_fmt.Copy = undefined;
        var pos: u64 = undefined;
        {
            self.lockStripe(o);
            defer o.lock.unlock(self.io);
            if (o.failure(self.io) != null) return false;
            self.sync_lock.lockUncancelable(self.io);
            errdefer self.sync_lock.unlock(self.io);
            pos = (self.take(o, .periodic) catch |err| {
                o.fail(self.io, err);
                return err;
            }) orelse {
                self.sync_lock.unlock(self.io);
                return false;
            };
            target = self.snapTarget(o);
        }
        // Stores go on while the copy is written.
        defer self.sync_lock.unlock(self.io);
        self.writeCopy(o, target, pos) catch |err| {
            o.fail(self.io, err);
            return err;
        };
        return true;
    }

    /// Bytes from the `write_pos` last synced to the one now, the gap at
    /// the stripe's end included.
    fn sinceSync(self: *Store, o: *Owned) u64 {
        const g = o.stripe.geometry;
        const synced = o.get(self.io).synced_pos;
        const now: u64 = @intCast(o.live.dir.header().write_pos);
        if (now >= synced) return now - synced;
        return (g.skip + g.len - synced) + (now - g.start);
    }

    /// Writes every stripe's directory, as ATS's shutdown does. Stripes
    /// that failed are left as they are on disk.
    pub fn close(self: *Store) !void {
        if (self.opts.insert.fault == .no_directory) return;
        for (self.owned.values()) |o| {
            self.lockStripe(o);
            defer o.lock.unlock(self.io);
            const st = o.table.stats;
            if (st.evacuated + st.expired + st.skipped != 0)
                std.debug.print("cyclone-d: {s}: evacuated {d} Docs ({d} earliest fragments held by readers, {d} earliest fragments refiled), {d} expired pins, {d} skipped\n", .{ o.stripe.span.path, st.evacuated, st.held, st.fixed_up, st.expired, st.skipped });
            if (o.failure(self.io) != null) continue;
            try self.syncNow(o, .shutdown);
        }
    }

    /// The stripe's lock, for a store or delete.
    fn lockStripe(self: *Store, o: *Owned) void {
        o.lock.lockUncancelable(self.io);
        o.store = self;
    }

    /// The writer's `before_write`, under the stripe's lock: a buffer about
    /// to be written that would take the stripe more than a lap less
    /// `run_margin` past its last sync is preceded by a sync of the
    /// directory as it is (the buffer's entries not in it yet). Stores
    /// check this before they add their Docs; this catches what evacuation
    /// adds to them, which readers can change meanwhile.
    fn beforeWrite(ctx: *anyopaque, bytes: u64) anyerror!void {
        const o: *Owned = @ptrCast(@alignCast(ctx));
        if (o.syncing) return;
        const self = o.store;
        const g = o.stripe.geometry;
        if (self.opts.insert.fault != .sync_before_write and
            self.sinceSync(o) + bytes + insert.run_margin <= g.skip + g.len - g.start) return;
        self.sync_lock.lockUncancelable(self.io);
        defer self.sync_lock.unlock(self.io);
        const pos = (self.takeAsIs(o, .periodic) catch |err| {
            o.fail(self.io, err);
            return err;
        }) orelse return;
        self.writeCopy(o, self.snapTarget(o), pos) catch |err| {
            o.fail(self.io, err);
            return err;
        };
    }

    fn unlockStripe(self: *Store, o: *Owned) void {
        o.lock.unlock(self.io);
    }

    /// The controls' locks, held by a store from start to end: `one_lock`
    /// (one store at a time, whatever the stripe) and, for a streamed
    /// store, `hold_stripe` (one store per stripe at a time).
    fn lockControl(self: *Store, o: *Owned, streamed: bool) void {
        switch (self.opts.insert.fault) {
            .one_lock => self.one.lockUncancelable(self.io),
            .hold_stripe => if (streamed) o.serial.lockUncancelable(self.io),
            else => {},
        }
    }

    fn unlockControl(self: *Store, o: *Owned, streamed: bool) void {
        switch (self.opts.insert.fault) {
            .one_lock => self.one.unlock(self.io),
            .hold_stripe => if (streamed) o.serial.unlock(self.io),
            else => {},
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

    /// A sync written before the caller goes on, under the stripe's lock.
    fn syncNow(self: *Store, o: *Owned, kind: SyncKind) !void {
        self.sync_lock.lockUncancelable(self.io);
        defer self.sync_lock.unlock(self.io);
        const pos = (self.take(o, kind) catch |err| {
            o.fail(self.io, err);
            return err;
        }) orelse return;
        self.writeCopy(o, self.snapTarget(o), pos) catch |err| {
            o.fail(self.io, err);
            return err;
        };
    }

    /// Under the stripe's lock and `sync_lock`: the directory prepared for a
    /// sync and copied into `snap`, as `CacheSync` copies it. Returns its
    /// `write_pos`, or null when nothing changed since the last sync: both
    /// of ATS's syncs skip such a directory (a sync would only raise its
    /// serial and, on a stripe never written, leave one recovery cannot
    /// read).
    fn take(self: *Store, o: *Owned, kind: SyncKind) !?u64 {
        if (o.live.dir.header().dirty == 0) return null;
        if (o.writer.stripes.get(o.stripe)) |w| {
            o.syncing = true;
            defer o.syncing = false;
            try o.writer.flush(w);
        }
        return self.takeAsIs(o, kind);
    }

    /// `take` without writing the buffer first: its Docs' entries are not
    /// in the directory yet.
    fn takeAsIs(self: *Store, o: *Owned, kind: SyncKind) !?u64 {
        const d = &o.live.dir;
        if (d.header().dirty == 0) return null;
        _ = try d.syncTarget();
        o.live.lock.lockUncancelable(self.io);
        defer o.live.lock.unlock(self.io);
        switch (kind) {
            .periodic => d.preparePeriodicSync(),
            .shutdown => d.prepareSync(),
        }
        @memcpy(self.snap[0..d.raw.len], d.raw);
        return @intCast(d.header().write_pos);
    }

    /// The copy `snap` goes to, by its serial (`sync_serial & 1`).
    fn snapTarget(self: *Store, o: *Owned) stripe_fmt.Copy {
        _ = o;
        const h = stripe_fmt.HeaderFooter.decode(self.snap[0..stripe_fmt.header_footer_len]);
        return if (h.sync_serial & 1 == 1) .b else .a;
    }

    /// Under `sync_lock`: the Docs on the device (all of them up to the
    /// copy's `write_pos`, and any since), then the copy taken.
    fn writeCopy(self: *Store, o: *Owned, target: stripe_fmt.Copy, pos: u64) !void {
        const s = o.stripe;
        const d = &o.live.dir;
        const file = try Io.Dir.cwd().openFile(self.io, s.span.path, .{ .mode = .read_write });
        defer file.close(self.io);
        try file.sync(self.io);
        if (self.opts.insert.fault == .crash_in_sync) {
            // Header and entries on the device, the footer not.
            const off = d.geometry.copyOffset(target);
            const split: usize = @intCast(d.geometry.dirLen() - d.geometry.footerLen());
            try file.writePositionalAll(self.io, self.snap[0..split], off);
            try file.sync(self.io);
            std.debug.print("cyclone-d: CYCLONE_INSERT_FAULT=crash_in_sync: ending before the footer of copy {t}\n", .{target});
            std.process.exit(137);
        }
        if (sync_pause) |p| insert.pauseWhile(self.io, p, "directory write");
        const snap = self.snap[0..d.raw.len];
        if (self.opts.insert.fault == .sync_live_directory) {
            // The control: what the stores since the copy changed, too.
            o.live.lock.lockUncancelable(self.io);
            @memcpy(snap, d.raw);
            o.live.lock.unlock(self.io);
        }
        try Directory.writeRaw(d.geometry, snap, self.io, file, target);
        // `source` is read only by syncs, under `sync_lock`.
        d.source = target;
        o.synced(self.io, pos);
    }

    pub fn stats(self: *Store, s: *Stripe) ?struct { syncs: u64, failed: ?anyerror } {
        const o = self.owned.get(s) orelse return null;
        const st = o.get(self.io);
        return .{ .syncs = st.syncs, .failed = st.failed };
    }
};

/// Writes `d` at `target` as `Directory.write` does and makes it the copy
/// in use.
/// Whether `s`, with no usable directory, has a header's magic but no
/// footer where its geometry puts one: a directory sized with another
/// `avg_obj_size` than cyclone was given, more likely than a damaged one.
/// ATS would clear it (it knows its own setting); cyclone-d refuses it,
/// so that a wrong `--avg-obj-size` cannot clear a cache.
fn sizedOtherwise(s: *const Stripe) bool {
    if (s.chosen != null or s.copies[0].magicOk() or s.copies[1].magicOk()) return false;
    for (s.copies) |c| if (c.header) |h| if (h.magic == stripe_fmt.stripe_magic) return true;
    return false;
}

/// `StripeSM::clear_dir_aio`, where ATS clears a stripe's directory at
/// start: no copy usable (`handle_header_read`, `handle_dir_read`,
/// `_dir_header_is_valid`) or recovery finding none (`Lclear` in
/// `handle_recover_from_data`). Copy A written whole and copy B's header
/// block (`init.clearDirectory`), then the stripe opened again from the
/// span, as ATS goes on without recovery (`dir_init_done`).
fn clearStripe(gpa: std.mem.Allocator, io: Io, s: *Stripe, why: []const u8, opts: Options) !void {
    // The sector size ATS gives the stripe (`Span::init`, then
    // `CacheProcessor::start_internal`): the device's logical sector size,
    // or the file system's block size for a file.
    const sector = span_mod.sectorSize((try span_mod.geometry(io, s.span.file)).hw_sector_size, opts.force_sector_size);
    std.debug.print("cyclone-d: clearing cache directory of stripe {s} {d}:{d} ({s}), as ATS does\n", .{ s.span.path, s.block.offset, s.block.len, why });
    const g = s.geometry;
    const raw = try gpa.alloc(u8, @intCast(g.dirLen()));
    defer gpa.free(raw);
    init_mod.clearDirectory(raw, g, sector, if (opts.insert.now) |t| t else Io.Clock.real.now(io).toSeconds());
    const file = try Io.Dir.cwd().openFile(io, s.span.path, .{ .mode = .read_write });
    defer file.close(io);
    try file.writePositionalAll(io, raw, g.copyOffset(.a));
    try file.writePositionalAll(io, raw[0..@intCast(init_mod.copyBHeaderLen(g))], g.copyOffset(.b));
    try file.sync(io);
    var again = try Stripe.open(gpa, io, s.span, s.block_index, s.avg_obj_size);
    errdefer again.close(gpa);
    if (again.chosen != .a) return error.ClearedCopyNotChosen;
    s.close(gpa);
    s.* = again;
}

fn writeDirectory(io: Io, s: *const Stripe, d: *Directory, target: stripe_fmt.Copy) !void {
    const file = try Io.Dir.cwd().openFile(io, s.span.path, .{ .mode = .read_write });
    defer file.close(io);
    try d.write(io, file, target);
    d.source = target;
}
