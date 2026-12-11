//! Inserting objects into a cache offline, laid out as ATS's own writer
//! leaves them (PLAN.md, Phase 4 step 2).
//!
//! An object becomes Docs (`plan`): data fragments first, each filed under
//! its own key, then the vector Doc filed under the URL's key; a body that
//! fits one fragment rides in the vector Doc instead. The Docs go into
//! aggregation buffers of at most `agg_size` bytes, written at the stripe's
//! `write_pos` one after another (`Writer`), and each Doc's directory entry
//! is inserted once its buffer is written, as ATS does after its write
//! completes. The directories themselves are written by the caller, as for
//! `cyc-delete` (see `dir_edit.zig`), after the Docs are on the device.
//!
//! Pinned objects in the space a write overwrites are evacuated ahead of
//! it, as ATS evacuates them with `proxy.config.cache.permit.pinning`
//! (`Options.pinning`, `evacuate.zig`).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const CacheKey = @import("key.zig").CacheKey;
const Cache = @import("cache.zig").Cache;
const Stripe = @import("stripe.zig").Stripe;
const Directory = @import("dir_edit.zig").Directory;
const dir_fmt = @import("format/dir.zig");
const doc_fmt = @import("format/doc.zig");
const stripe_fmt = @import("format/stripe.zig");
const http = @import("format/http.zig");
const marshal = @import("format/marshal.zig");
const cache_mod = @import("cache.zig");
const doc_io = @import("doc.zig");
const select = @import("select.zig");
const evacuate = @import("evacuate.zig");

/// `AGG_SIZE` (AggregateWriteBuffer.h): the largest aggregation write.
pub const agg_size: u64 = 4 * 1024 * 1024;
/// `DEFAULT_TARGET_FRAGMENT_SIZE` (`proxy.config.cache.target_fragment_size`).
pub const default_target_fragment_size: u32 = 1048576;

/// Whether C `char` is signed, which `Doc::calculate_checksum` depends on:
/// unsigned on ARM and PowerPC, signed on x86.
const default_signed_char = switch (builtin.cpu.arch) {
    .arm, .armeb, .aarch64, .aarch64_be, .powerpc, .powerpc64, .powerpc64le => false,
    else => true,
};

pub const Options = struct {
    /// `proxy.config.cache.target_fragment_size`, Doc included.
    target_fragment_size: u32 = default_target_fragment_size,
    /// `proxy.config.cache.enable_checksum`.
    checksum: bool = false,
    signed_char: bool = default_signed_char,
    marshal: marshal.Options = .{},
    /// `proxy.config.cache.permit.pinning` in the ATS that runs on the
    /// cache.
    pinning: Pinning = .unknown,
    /// Seconds since the epoch, against pinned Docs' `pinned` (an expired
    /// pin is not evacuated); null for the clock.
    now: ?u32 = null,
    /// For the negative controls of tools/fixture/check-insert.sh only.
    fault: Fault = .none,
};

/// What a write does with pinned objects in the space it overwrites.
pub const Pinning = enum {
    /// Not said: a write that would overwrite a valid pinned entry, or the
    /// `EVACUATION_SIZE` after it, is refused (`error.PinnedInRange`).
    unknown,
    /// Permit pinning 0 (ATS's default): written over like any other.
    off,
    /// Permit pinning 1: evacuated ahead of the write, as ATS does.
    on,
};

/// Mistakes made on purpose, to show the checks would catch them
/// (`CYCLONE_INSERT_FAULT` in cyc-insert).
pub const Fault = enum {
    none,
    /// Docs written and filed, but `write_pos` not moved past them. Use
    /// with one small object only: a second buffer would land on the first.
    no_advance,
    /// Docs with a `write_serial` above the header's.
    write_serial,
    /// Docs written and synced, then no directory: an insert cut short.
    /// The cache must be as before, but for what the Docs overwrote.
    no_directory,
    /// A wrap that keeps phase and cycle.
    wrap_keeping_phase,
    /// A full segment purges the heads after those ATS purges.
    purge_shifted,
    /// A vector rewritten over an old head that held a body does not
    /// refile that body's entry (`move_resident_alt` ignored).
    no_move,
    /// Pinning permitted, but nothing evacuated: pinned objects written
    /// over (check-evacuate.sh's control).
    no_evacuate,
    /// `no_directory` after a run the run-length limit would refuse: a
    /// crash after most of a lap written without a sync, for which ATS's
    /// recovery clears the stripe or more than the run.
    long_run_no_directory,
    /// cyclone-d: the process ends in its first directory sync, after the
    /// header and entries are written and before the footer, as a crash
    /// there would leave the copy (`store.zig`).
    crash_in_sync,
    /// cyclone-d: the directory synced before every buffer is written, as
    /// the sync before a lap is (`Store.beforeWrite`), whatever the run
    /// since the last sync (check 18).
    sync_before_write,
    /// cyclone-d: `agg_pos` not moved before a buffer is written, so a
    /// reader overlapping the write passes its check (check 19's control).
    no_write_limit,
    /// cyclone-d: a periodic sync writes the directory as it is when the
    /// write starts, not the copy it took (check 18's control).
    sync_live_directory,
    /// cyclone-d: a streamed store cut short leaves its earliest fragment's
    /// entry (`openWriteCloseDir` ignored).
    keep_aborted,
    /// cyclone-d: every store holds one lock from start to end, as before
    /// stores to different stripes went on at once.
    one_lock,
    /// cyclone-d: a streamed store holds its stripe from start to end, as
    /// before stores to one stripe went on at once.
    hold_stripe,
    /// cyclone-d: a store cut short drops every Doc in the buffer, other
    /// stores' too (the control for dropping its own alone).
    drop_all,
    /// An alternate delete keeps the old head's resident body even when it
    /// is the deleted alternate's own (`move_resident_alt` not cleared).
    keep_deleted_resident,
    /// A vector rewritten by a read refiles the old head's body by the
    /// writer's test (`single_fragment()`), not the read's (`total_len >
    /// 0`).
    read_move_single,
    /// An empty body replacing an alternate takes the write's earliest
    /// key as its object key, as a write of data would (`CacheVC::die`
    /// ignored).
    empty_new_key,
    /// An empty object's head Doc (stored, or given new headers) keyed as
    /// a vector written alone (the key before the earliest key), as if
    /// `allow_empty_doc` were not set.
    empty_prev_key,
};

/// `EVACUATION_SIZE` (PreservationTable.h): what ATS evacuates ahead of a
/// write, and what its recovery clears past the last Doc it accepts.
pub const evacuation_size: u64 = 2 * agg_size;

/// How far short of a whole lap a run must stop. ATS's recovery clears
/// entries up to `EVACUATION_SIZE` past the last Doc of an interrupted run,
/// and clears the whole stripe when that end lands within another
/// `EVACUATION_SIZE` behind the `write_pos` on disk
/// (`handle_recover_from_data`, `Ldone`); one more buffer for the last
/// write.
pub const run_margin: u64 = 2 * evacuation_size + agg_size;

/// One Doc to write and the entry it is filed under.
pub const Piece = struct {
    /// The whole Doc, `len` bytes. `sync_serial`, `write_serial` and the
    /// checksum are filled in when it is copied to a buffer.
    bytes: []u8,
    dir_key: CacheKey,
    head: bool,
    /// A new head for a cached object: the entry it takes the place of
    /// (`Directory::overwrite`), and the resident alternate to refile.
    update: ?HeadUpdate = null,
    /// A data fragment whose body is streamed (`Body.stream`): `bytes` is
    /// its Doc header alone, and this many bytes of body follow, to be put
    /// after it before the piece is added (`Writer.add` takes whole Docs).
    stream_len: u64 = 0,
    /// The store the Doc belongs to, when several share a buffer
    /// (`Writer.dropOwned`); 0 for none.
    owner: u64 = 0,
    /// Set to the entry the Doc is filed under, and the stripe's lap then,
    /// once its buffer is written. The pointee must outlive the Doc's time
    /// in the buffer.
    filed: ?*?Filed = null,

    /// The Doc's length.
    pub fn len(p: Piece) u64 {
        return p.bytes.len + p.stream_len;
    }
};

/// An object's body: in memory, or `stream` bytes still to come, read
/// into each data fragment before it is added. A streamed body
/// must go to data fragments (`split` gives some): one that rides in the
/// head Doc is needed whole when the head is made.
pub const Body = union(enum) {
    bytes: []const u8,
    stream: u64,

    pub fn len(b: Body) u64 {
        return switch (b) {
            .bytes => |x| x.len,
            .stream => |n| n,
        };
    }
};

/// What `openWriteCloseHeadDone` does to the directory for a vector
/// rewritten over an object's old head Doc.
/// Where a Doc was filed (`Piece.filed`): its entry, and the header's
/// `cycle` when it was, for `dir.stillValidUnder`.
pub const Filed = struct { dir: dir_fmt.Dir, cycle: u32 };

pub const HeadUpdate = struct {
    /// The old head's entry (`od->first_dir`), overwritten in place.
    old: dir_fmt.Dir,
    /// The old head's resident alternate, filed under its own key at the
    /// old head (`single_doc_key`, `single_doc_dir`) if still valid then.
    moved: ?CacheKey,
    /// For a vector rewritten by a read (`openReadVecWrite`, see
    /// `planReadRewrite`): the entry the moved one copies
    /// (`od->single_doc_dir`). There the new head is filed only over the
    /// old one (`overwrite` with `must_overwrite`), and the moved entry
    /// without the validity check a writer makes.
    read: ?dir_fmt.Dir = null,
};

pub const Plan = struct {
    pieces: []Piece,
    /// The alternate as written in the vector.
    alternate: http.Alternate,
    /// For an object cached already (`planUpdate`): what happened to its
    /// vector.
    update: ?UpdateResult = null,
    /// For an alternate delete (`planAltDelete`) that leaves no
    /// alternates: the head entry to remove, with nothing written.
    remove_head: ?dir_fmt.Dir = null,
    /// For a store into an object cached already: its alternates as the
    /// store found them (ATS's `od->vector`, which readers choose from
    /// with the writer's alternate, `openReadChooseWriter`).
    existing: []const http.Alternate = &.{},
};

/// The records.yaml settings an update of a cached object depends on.
pub const UpdateOptions = struct {
    /// `proxy.config.cache.limits.http.max_alts`.
    max_alts: u32 = 5,
    /// `proxy.config.cache.alt_rewrite_max_size`.
    alt_rewrite_max_size: u32 = 4096,
};

/// A cached object as `openWriteStartDone` finds it.
pub const Existing = struct {
    /// Its head Doc and directory entry (`od->first_dir`).
    doc: doc_fmt.Doc,
    entry: dir_fmt.Dir,
    /// The head Doc's data: the resident alternate's body, if any.
    data: []const u8,
    alternates: []const http.Alternate,
};

pub const UpdateResult = struct {
    /// Where the new alternate went in the vector, and how many it holds.
    index: usize,
    count: usize,
    /// The alternate replaced (`f.update`), by its old index.
    replaced: ?usize,
    /// Alternate 0 evicted for `max_alts`.
    evicted: bool,
    /// The old resident body refiled under its own key at the old head, or
    /// copied into the new head (`rewrite_resident_alt`).
    moved: bool,
    rewritten: bool,
};

/// Data bytes per fragment: `target_fragment_size` in CacheWrite.cc.
pub fn fragmentSize(opts: Options) u64 {
    return opts.target_fragment_size - doc_fmt.headerLen(.md5);
}

/// `MAX_FRAG_SIZE` (StripeSM.h): the most data one Doc can carry.
pub const max_frag_size: u64 = agg_size - 72;

/// Splits a body of `n` bytes into data fragments. ATS's own split depends
/// on how the body arrived (`CacheVC::openWriteMain` writes a fragment
/// when enough is buffered, `openWriteClose` the rest); this fixed rule
/// reproduces the fixture's four multi-fragment objects: a full fragment
/// while more than a fragment and a quarter is still to come, then the rest
/// in one (in pieces of `MAX_FRAG_SIZE`, as `openWriteClose` writes them).
/// No fragments means the body rides in the vector Doc: ATS writes the rest
/// with the vector when no fragment was written before close and the rest
/// is not over `MAX_FRAG_SIZE`.
pub fn split(arena: std.mem.Allocator, n: u64, opts: Options) ![]u64 {
    const f = fragmentSize(opts);
    var out: std.ArrayList(u64) = .empty;
    var rest = n;
    while (rest > f + f / 4) : (rest -= f) try out.append(arena, f);
    if (out.items.len == 0 and rest <= max_frag_size) return out.items;
    while (rest > max_frag_size) : (rest -= max_frag_size) try out.append(arena, max_frag_size);
    try out.append(arena, rest);
    return out.items;
}

/// The Docs of one object: `alt` (request, response and times) with body
/// `body`, filed under `first_key`, its data keyed from `earliest_key`.
pub fn plan(arena: std.mem.Allocator, first_key: CacheKey, earliest_key: CacheKey, alt: http.Alternate, body: []const u8, opts: Options) !Plan {
    return planBody(arena, first_key, earliest_key, alt, .{ .bytes = body }, opts);
}

/// `plan` for a body in memory or streamed.
pub fn planBody(arena: std.mem.Allocator, first_key: CacheKey, earliest_key: CacheKey, alt: http.Alternate, body: Body, opts: Options) !Plan {
    var d = try dataPieces(arena, first_key, earliest_key, alt, body, opts);
    const vector = try marshal.encodeVector(arena, &.{d.alternate}, opts.marshal);
    try d.pieces.append(arena, try headPiece(arena, first_key, earliest_key, vector, body, headSingle(d, body, opts), null));
    return .{ .pieces = d.pieces.items, .alternate = d.alternate };
}

/// The Docs of a new alternate for an object cached already, as ATS's
/// writer leaves them (`CacheVC::updateVector`, `openWriteCloseHeadDone`):
/// the data fragments, then a head Doc with the whole vector over the old
/// one. `replace` is the alternate the request matched, which ATS
/// replaces in place when it revalidates it (`f.update`, `update_key`);
/// null adds the new one at the end, after evicting alternate 0 when the
/// vector holds `max_alts` already. When the old head Doc held a body
/// (`single_fragment`), that alternate, if kept, still reads it there: its
/// entry moves to its own key (`move_resident_alt`), unless the body is
/// under `alt_rewrite_max_size` and the new head carries no body of its
/// own, in which case it is copied into the new head
/// (`rewrite_resident_alt`).
pub fn planUpdate(arena: std.mem.Allocator, first_key: CacheKey, earliest_key: CacheKey, alt: http.Alternate, body: []const u8, opts: Options, existing: Existing, replace: ?usize, uo: UpdateOptions) !Plan {
    return planUpdateBody(arena, first_key, earliest_key, alt, .{ .bytes = body }, opts, existing, replace, uo);
}

/// `planUpdate` for a body in memory or streamed.
pub fn planUpdateBody(arena: std.mem.Allocator, first_key: CacheKey, earliest_key: CacheKey, alt: http.Alternate, body: Body, opts: Options, existing: Existing, replace: ?usize, uo: UpdateOptions) !Plan {
    var d = try dataPieces(arena, first_key, earliest_key, alt, body, opts);
    var alts: std.ArrayList(http.Alternate) = .empty;
    try alts.appendSlice(arena, existing.alternates);
    // `openWriteStartDone`: the old head's own body.
    var move_resident = existing.doc.singleFragment();
    const single_doc_key = existing.doc.key;
    var result: UpdateResult = .{ .index = 0, .count = 0, .replaced = replace, .evicted = false, .moved = false, .rewritten = false };
    // `get_alternate_index`: the replaced alternate by its object key.
    var index: ?usize = null;
    // An empty body replacing an alternate (`f.update` with `total_len` 0
    // and `f.allow_empty_doc`): the alternate keeps its object key, as
    // `set_http_info` gives it `update_key` and only a write of data
    // (`CacheVC::die`) gives it the earliest key.
    const empty_update = replace != null and body.len() == 0;
    if (replace) |r| {
        index = altIndex(alts.items, existing.alternates[r].object_key);
        if (existing.alternates[r].object_key.eql(&single_doc_key)) move_resident = false;
        if (empty_update and opts.fault != .empty_new_key) d.alternate.object_key = existing.alternates[r].object_key;
    }
    if (uo.max_alts > 1 and alts.items.len >= uo.max_alts and index == null) {
        if (move_resident and altIndex(alts.items, single_doc_key) == 0) move_resident = false;
        _ = alts.orderedRemove(0);
        result.evicted = true;
    }
    if (index) |i| alts.items[i] = d.alternate else try alts.append(arena, d.alternate);
    result.index = index orelse alts.items.len - 1;
    result.count = alts.items.len;

    var resident: ?Resident = null;
    if (move_resident) {
        // ATS checks `have_res_alt` (the head's key is `single_doc_key`),
        // true here by construction; and a fragment written, which is a
        // body not carried by the head, or an update with no data
        // (`f.update && !total_len`: an empty body replacing another
        // alternate).
        if (existing.data.len < uo.alt_rewrite_max_size and (!d.single or empty_update)) {
            move_resident = false;
            result.rewritten = true;
            resident = .{ .key = single_doc_key, .data = existing.data };
        }
    }
    result.moved = move_resident;
    const vector = try marshal.encodeVector(arena, alts.items, opts.marshal);
    var head = try headPiece(arena, first_key, earliest_key, vector, body, headSingle(d, body, opts), resident);
    head.update = .{ .old = existing.entry, .moved = if (move_resident) single_doc_key else null };
    try d.pieces.append(arena, head);
    return .{ .pieces = d.pieces.items, .alternate = d.alternate, .update = result };
}

/// How a store into a URL cached already proceeds.
pub const StoreOptions = struct {
    update: UpdateOptions = .{},
    /// For choosing the alternate a stored request replaces.
    select: select.Config = .{},
    /// The time selection ages alternates at.
    now: i64,
};

/// The Docs for storing `alt` with `body` under `first_key`, in stripe `s`
/// whose probe for the key is `probe`. Without a cached object, a new one
/// (`plan`). With one (`openWriteStartDone`: the first valid entry whose
/// Doc names `first_key`; collisions are passed over), a new alternate for
/// it (`planUpdate`), replacing the alternate the stored request selects
/// (`SelectFromAlternates`) as ATS does after revalidating it. ATS would
/// not write when that alternate is still fresh; a store always does.
/// Refused, as ATS fails the write (`ECACHE_BAD_META_DATA`): a head Doc
/// without a vector that decodes.
pub fn planStore(arena: std.mem.Allocator, cache: *Cache, s: *Stripe, probe: cache_mod.Probe, first_key: CacheKey, earliest_key: CacheKey, given: http.Alternate, body: []const u8, opts: Options, so: StoreOptions) !Plan {
    return planStoreBody(arena, cache, s, probe, first_key, earliest_key, given, .{ .bytes = body }, opts, so);
}

/// `planStore` for a body in memory or streamed.
pub fn planStoreBody(arena: std.mem.Allocator, cache: *Cache, s: *Stripe, probe: cache_mod.Probe, first_key: CacheKey, earliest_key: CacheKey, given: http.Alternate, body: Body, opts: Options, so: StoreOptions) !Plan {
    const alt = try normalizeRequest(arena, given, so.select);
    const existing = (try existingFor(arena, cache, s, probe)) orelse return planBody(arena, first_key, earliest_key, alt, body, opts);
    const request: []const http.Field = if (alt.request) |r| r.fields else &.{};
    const chosen = try select.select(arena, so.select, request, existing.alternates, so.now);
    var p = try planUpdateBody(arena, first_key, earliest_key, alt, body, opts, existing, chosen.index, so.update);
    p.existing = existing.alternates;
    return p;
}

/// The head Doc for new headers of an alternate cached already (`alt`: its
/// request, merged response and times), in stripe `s` whose probe for the
/// key is `probe`: the alternate the stored request selects, as ATS
/// updates the one it read for the client (`object_read`). Refused, as
/// ATS would not update: no cached object (`error.NotCached`;
/// `ECACHE_NO_DOC`), no alternate selected (`error.NoAlternate`), a head
/// Doc without a vector that decodes (`error.BadVector`).
pub fn planHeaders(arena: std.mem.Allocator, cache: *Cache, s: *Stripe, probe: cache_mod.Probe, first_key: CacheKey, earliest_key: CacheKey, given: http.Alternate, opts: Options, so: StoreOptions) !Plan {
    const alt = try normalizeRequest(arena, given, so.select);
    const existing = (try existingFor(arena, cache, s, probe)) orelse return error.NotCached;
    const request: []const http.Field = if (alt.request) |r| r.fields else &.{};
    const chosen = try select.select(arena, so.select, request, existing.alternates, so.now);
    const target = chosen.index orelse return error.NoAlternate;
    return planHeaderUpdate(arena, first_key, earliest_key, alt, opts, existing, target, so.update);
}

/// The cached object as `openWriteStartDone` finds it: the first valid
/// entry whose Doc names `first_key` (collisions are passed over); null
/// without one. `error.BadVector`, as ATS fails the write
/// (`ECACHE_BAD_META_DATA`), for a head Doc without a vector that decodes.
fn existingFor(arena: std.mem.Allocator, cache: *Cache, s: *Stripe, probe: cache_mod.Probe) !?Existing {
    const c = for (probe.candidates) |c| {
        if (c.valid and c.verdict == .first_key) break c;
    } else return null;
    const d = c.doc.?;
    if (d.doc_type != .http or d.hlen == 0) return error.BadVector;
    const frag = try doc_io.readFragmentWithin(arena, cache.io, s.span.file, cache.config.hash_type, c.offset, c.dir.approxSize());
    const alts = doc_io.alternates(arena, frag, d) catch return error.BadVector;
    if (alts.len == 0) return error.BadVector;
    return .{
        .doc = d,
        .entry = c.dir,
        .data = frag[@intCast(d.prefixLen())..][0..@intCast(d.dataLen())],
        .alternates = alts,
    };
}

/// A header-only update of alternate `target` of a cached object: ATS's
/// commit of a revalidation answered 304 (`HttpSM::issue_cache_update`:
/// `set_http_info`, then the write closed with no data, so
/// `CacheVC::updateVector` with `f.update` and `total_len` 0). `alt` holds
/// the new headers and times; the alternate keeps its object key, size
/// and fragment offsets (`set_http_info`, `copy_frag_offsets_from`), and
/// only a head Doc is written, with the whole vector, over the old one.
/// A resident body stays where readers find it: copied into the new head
/// when under `alt_rewrite_max_size` (`rewrite_resident_alt`, which a
/// header-only update allows), else its entry moved to its own key
/// (`move_resident_alt`). Nothing is evicted: the alternate is in the
/// vector. Merging the 304's fields into the cached response
/// (`merge_and_update_headers_for_cache_update`) is the caller's.
/// New headers saying the body is empty (`emptyObject`: an empty object
/// revalidated) set `f.allow_empty_doc`: the alternate's size is 0, its
/// resident body, if the head holds it, is neither copied nor moved
/// (`update_key == od->single_doc_key` clears `move_resident_alt`), and a
/// head Doc with no data is keyed with the earliest key itself
/// (`update_document_key`). Refused (`error.EmptyObject`): such headers
/// for an alternate with a body, which ATS would empty (its fragment
/// offsets dropped); no check reaches that.
pub fn planHeaderUpdate(arena: std.mem.Allocator, first_key: CacheKey, earliest_key: CacheKey, alt: http.Alternate, opts: Options, existing: Existing, target: usize, uo: UpdateOptions) !Plan {
    const old = existing.alternates[target];
    const empty = emptyObject(alt);
    if (empty and old.object_size != 0) return error.EmptyObject;
    var a = alt;
    a.id = -1;
    a.rid = -1;
    a.object_key = old.object_key;
    a.object_size = old.object_size;
    a.frag_offsets = old.frag_offsets;

    const alts = try arena.dupe(http.Alternate, existing.alternates);
    // `get_alternate_index` by `update_key`: found, so nothing is evicted.
    const index = altIndex(alts, old.object_key) orelse target;
    alts[index] = a;
    // `openWriteStartDone` sets `move_resident_alt` for a head holding a
    // body; a header-only update does not clear it, even for that body's
    // own alternate (`total_len` is 0).
    var move_resident = existing.doc.singleFragment();
    const single_doc_key = existing.doc.key;
    if (empty and old.object_key.eql(&single_doc_key)) move_resident = false;
    var result: UpdateResult = .{ .index = index, .count = alts.len, .replaced = target, .evicted = false, .moved = false, .rewritten = false };
    var resident: ?Resident = null;
    if (move_resident and existing.data.len < uo.alt_rewrite_max_size) {
        move_resident = false;
        result.rewritten = true;
        resident = .{ .key = single_doc_key, .data = existing.data };
    }
    result.moved = move_resident;
    const vector = try marshal.encodeVector(arena, alts, opts.marshal);
    // An empty object's head is keyed as one holding its (empty) body.
    var head = try headPiece(arena, first_key, earliest_key, vector, .{ .bytes = &.{} }, empty and opts.fault != .empty_prev_key, resident);
    head.update = .{ .old = existing.entry, .moved = if (move_resident) single_doc_key else null };
    const pieces = try arena.alloc(Piece, 1);
    pieces[0] = head;
    return .{ .pieces = pieces, .alternate = a, .update = result };
}

/// Deletes the cached alternate that `request` (the request's header
/// fields) selects, in stripe `s` whose probe for the key is `probe`, as
/// ATS's writer closed with no alternate set does (`CacheAction_t::DELETE`
/// after a revalidation whose answer may not be cached: `close_write`, so
/// `CacheVC::updateVector` with `f.update` and no `alternate`). Refused as
/// `planHeaders` is: `error.NotCached`, `error.NoAlternate`,
/// `error.BadVector`.
pub fn planAltDeleteSelected(arena: std.mem.Allocator, cache: *Cache, s: *Stripe, probe: cache_mod.Probe, first_key: CacheKey, earliest_key: CacheKey, request: []const http.Field, opts: Options, so: StoreOptions) !Plan {
    const fields = try select.normalizeAcceptEncoding(arena, request, so.select.normalize_ae);
    const existing = (try existingFor(arena, cache, s, probe)) orelse return error.NotCached;
    const chosen = try select.select(arena, so.select, fields, existing.alternates, so.now);
    const target = chosen.index orelse return error.NoAlternate;
    return planAltDelete(arena, first_key, earliest_key, opts, existing, target, so.update);
}

/// The delete of alternate `target` of a cached object (`updateVector`
/// with `!vec`): the alternate leaves the vector, found again by its
/// object key (`get_alternate_index` by `update_key`). With none left,
/// the head's entry is removed (`directory.remove(&first_key, ...,
/// &od->first_dir)`) and nothing written (`remove_head`). Otherwise a new
/// head Doc carries the rest, over the old one, as a header-only update
/// writes it: a resident body is copied into it under
/// `alt_rewrite_max_size`, else its entry moved to its own key; unless
/// the body is the deleted alternate's own (`update_key ==
/// single_doc_key` with `!vec` clears `move_resident_alt`), which goes
/// with the old head. Alternate 0 is still evicted when the vector holds
/// `max_alts` or more after the removal (`alternate_index` is then
/// `CACHE_ALT_REMOVED`, below 0). The deleted alternate's fragments stay
/// where they are, as in ATS.
pub fn planAltDelete(arena: std.mem.Allocator, first_key: CacheKey, earliest_key: CacheKey, opts: Options, existing: Existing, target: usize, uo: UpdateOptions) !Plan {
    const old = existing.alternates[target];
    var alts: std.ArrayList(http.Alternate) = .empty;
    try alts.appendSlice(arena, existing.alternates);
    const index = altIndex(alts.items, old.object_key) orelse target;
    _ = alts.orderedRemove(index);
    var result: UpdateResult = .{ .index = index, .count = alts.items.len, .replaced = target, .evicted = false, .moved = false, .rewritten = false };
    if (alts.items.len == 0) {
        return .{ .pieces = &.{}, .alternate = old, .update = result, .remove_head = existing.entry };
    }
    // `openWriteStartDone`: the old head's own body.
    var move_resident = existing.doc.singleFragment();
    const single_doc_key = existing.doc.key;
    if (old.object_key.eql(&single_doc_key)) move_resident = false;
    if (opts.fault == .keep_deleted_resident) move_resident = existing.doc.singleFragment();
    if (uo.max_alts > 1 and alts.items.len >= uo.max_alts) {
        if (move_resident and altIndex(alts.items, single_doc_key) == 0) move_resident = false;
        _ = alts.orderedRemove(0);
        result.evicted = true;
        result.count = alts.items.len;
    }
    var resident: ?Resident = null;
    // `small_doc && have_res_alt && f.update && !total_len`.
    if (move_resident and existing.data.len < uo.alt_rewrite_max_size) {
        move_resident = false;
        result.rewritten = true;
        resident = .{ .key = single_doc_key, .data = existing.data };
    }
    result.moved = move_resident;
    const vector = try marshal.encodeVector(arena, alts.items, opts.marshal);
    var head = try headPiece(arena, first_key, earliest_key, vector, .{ .bytes = &.{} }, false, resident);
    head.update = .{ .old = existing.entry, .moved = if (move_resident) single_doc_key else null };
    const pieces = try arena.alloc(Piece, 1);
    pieces[0] = head;
    return .{ .pieces = pieces, .alternate = old, .update = result };
}

/// What a read does when the alternate it selected has lost its earliest
/// fragment (`CacheVC::openReadStartEarliest`, CacheRead.cc: the probe
/// for it finds nothing): "rewrite the vector", unless another writer has
/// the object (`open_write` fails; the read just misses). The alternate
/// is removed from the vector by its index (`write_vector->remove`); with
/// none left, the head's entry is removed (`directory.remove(&first_key,
/// ..., &first_dir)`) and nothing written. Otherwise a head Doc with the
/// rest is written (`openReadVecWrite`): not through `updateVector`, so
/// nothing is evicted at `max_alts` and no resident body is copied into
/// it (`write_len` 0); its key is random (`earliest_key` cleared:
/// `update_document_key`), `head_key` here. When the old head Doc's
/// `total_len` is above 0 (not `single_fragment()`, as a writer tests),
/// its entry is copied to the old head Doc's key (`move_resident_alt`) from
/// `single_doc_dir`: the read's `dir`, which is the last entry the
/// earliest probe returned, or the head's. So a vector-only head of a
/// fragmented alternate, whose `total_len` is that alternate's size, gets
/// an entry under its own key too. ATS then selects again from what is
/// left (`SelectFromAlternates`) and reads from the start, which may
/// rewrite the vector again.
pub fn planReadRewrite(arena: std.mem.Allocator, first_key: CacheKey, head_key: CacheKey, opts: Options, existing: Existing, target: usize, single_doc_dir: dir_fmt.Dir) !Plan {
    const old = existing.alternates[target];
    var alts: std.ArrayList(http.Alternate) = .empty;
    try alts.appendSlice(arena, existing.alternates);
    _ = alts.orderedRemove(target);
    var result: UpdateResult = .{ .index = target, .count = alts.items.len, .replaced = target, .evicted = false, .moved = false, .rewritten = false };
    if (alts.items.len == 0) {
        return .{ .pieces = &.{}, .alternate = old, .update = result, .remove_head = existing.entry };
    }
    const move_resident = if (opts.fault == .read_move_single) existing.doc.singleFragment() else existing.doc.total_len > 0;
    result.moved = move_resident;
    const vector = try marshal.encodeVector(arena, alts.items, opts.marshal);
    // headPiece writes a vector-only head under the key before the earliest.
    var head = try headPiece(arena, first_key, head_key.next(), vector, .{ .bytes = &.{} }, false, null);
    head.update = .{ .old = existing.entry, .moved = if (move_resident) existing.doc.key else null, .read = single_doc_dir };
    const pieces = try arena.alloc(Piece, 1);
    pieces[0] = head;
    return .{ .pieces = pieces, .alternate = old, .update = result };
}

/// The alternate a read selects (`planReadRewriteSelected`), and the
/// vector rewrite it makes, if any.
pub const ReadRewrite = struct {
    selected: usize,
    /// Null when the selected alternate has its earliest fragment.
    plan: ?Plan,
};

/// The vector rewrite a GET with `request` makes of the object `probe`
/// found in `s` (`planReadRewrite`); none when the alternate it selects
/// has its earliest fragment: the body rides in the head Doc (`key ==
/// doc->key`), the object is empty, or the earliest probe finds a Doc for
/// it that ATS trusts (`dir_agg_valid`); and none when its Content-Length
/// is not its size, which fails the read before it gets that far
/// (`openReadStartHead`, `ECACHE_BAD_META_DATA`). Refused as
/// `planHeaders` is: `error.NotCached`, `error.NoAlternate`,
/// `error.BadVector`.
pub fn planReadRewriteSelected(arena: std.mem.Allocator, cache: *Cache, s: *Stripe, probe: cache_mod.Probe, first_key: CacheKey, head_key: CacheKey, request: []const http.Field, opts: Options, so: StoreOptions) !ReadRewrite {
    const fields = try select.normalizeAcceptEncoding(arena, request, so.select.normalize_ae);
    const existing = (try existingFor(arena, cache, s, probe)) orelse return error.NotCached;
    const chosen = try select.select(arena, so.select, fields, existing.alternates, so.now);
    const target = chosen.index orelse return error.NoAlternate;
    const a = existing.alternates[target];
    if (a.object_key.eql(&existing.doc.key) or a.object_size == 0) return .{ .selected = target, .plan = null };
    if (a.response) |r| if (r.get("Content-Length")) |cl| {
        const n = std.fmt.parseInt(u64, std.mem.trim(u8, cl, " \t"), 10) catch null;
        if (n == null or n.? != @as(u64, @intCast(a.object_size))) return .{ .selected = target, .plan = null };
    };
    const ep = try cache.probe(arena, s, &a.object_key);
    if (ep.hit(.earliest) != null) return .{ .selected = target, .plan = null };
    // `dir`: each entry `Directory::probe` returns (valid, the tag
    // matching) is assigned to it before its Doc is found wanting: a tag
    // collision, or the fragment itself when ATS's write window covers it
    // (`dir_valid` but not `dir_agg_valid`). When none is, the head's.
    var sdd = existing.entry;
    for (ep.candidates) |c| if (c.valid) {
        sdd = c.dir;
    };
    return .{ .selected = target, .plan = try planReadRewrite(arena, first_key, head_key, opts, existing, target, sdd) };
}

/// `rand_CacheKey` for a head Doc that carries the vector alone, redrawn
/// while its tag equals `first_key`'s (`update_document_key`).
pub fn randomHeadKey(io: Io, first_key: CacheKey) CacheKey {
    var k: CacheKey = .{ .hash_type = first_key.hash_type };
    const tag_mask: u32 = (1 << dir_fmt.tag_bits) - 1;
    while (true) {
        io.random(k.bytes[0..16]);
        if (k.slice32(2) & tag_mask != first_key.slice32(2) & tag_mask) return k;
    }
}

/// `set_http_info`'s test for an empty object: a Content-Length of 0, or a
/// 204. A Content-Length that is not a number counts as 0, as ATS's
/// `value_get_int64` reads it.
/// Headers saying the body is empty, as `CacheVC::set_http_info` reads
/// them for `f.allow_empty_doc`: a Content-Length of 0 (or one
/// `value_get_int64` reads as 0), or a 204.
pub fn emptyObject(alt: http.Alternate) bool {
    const resp = alt.response orelse return false;
    if (resp.status == 204) return true;
    for (resp.fields) |f| if (std.ascii.eqlIgnoreCase(f.name, "Content-Length")) {
        const n = std.fmt.parseInt(i64, std.mem.trim(u8, f.value, " \t"), 10) catch return true;
        return n == 0;
    };
    return false;
}

/// `alt` with its request's Accept-Encoding normalized as ATS normalizes
/// the client's request before the cache sees it
/// (`proxy.config.http.normalize_ae`): ATS selects with that request and
/// stores it, so a `br` and an `identity` request, normalized alike, share
/// one alternate (the fixture's `/vary/1`).
pub fn normalizeRequest(arena: std.mem.Allocator, alt: http.Alternate, cfg: select.Config) !http.Alternate {
    var a = alt;
    if (a.request) |r| {
        var req = r;
        req.fields = try select.normalizeAcceptEncoding(arena, r.fields, cfg.normalize_ae);
        a.request = req;
    }
    return a;
}

fn altIndex(alts: []const http.Alternate, key: CacheKey) ?usize {
    for (alts, 0..) |a, i| if (a.object_key.eql(&key)) return i;
    return null;
}

/// The head Doc is keyed as one holding the body (fault `empty_prev_key`
/// aside, for an empty one).
fn headSingle(d: DataPieces, body: Body, opts: Options) bool {
    return d.single and !(body.len() == 0 and opts.fault == .empty_prev_key);
}

/// An old resident body carried into the new head Doc.
const Resident = struct { key: CacheKey, data: []const u8 };

/// The new head Doc: the vector alone, keyed just before the earliest key;
/// or with the whole body, keyed with it (`update_document_key`); or with
/// an old resident body, keyed with its key, its length as `total_len`
/// (`rewrite_resident_alt` in `_copy_writer_to_aggregation`).
fn headPiece(arena: std.mem.Allocator, first_key: CacheKey, earliest_key: CacheKey, vector: []const u8, body: Body, single: bool, resident: ?Resident) !Piece {
    const dl = doc_fmt.headerLen(.md5);
    // A body in the head is in memory (`Body`).
    if (single and resident == null and body == .stream) return error.StreamedSingleFragment;
    const data: []const u8 = if (resident) |r| r.data else if (single) body.bytes else &.{};
    const bytes = try arena.alloc(u8, dl + vector.len + data.len);
    const key = if (resident) |r| r.key else if (single) earliest_key else earliest_key.prev();
    const total: u64 = if (resident) |r| r.data.len else body.len();
    docHeader(first_key, key, @intCast(vector.len), total).encode(bytes);
    @memcpy(bytes[dl..][0..vector.len], vector);
    @memcpy(bytes[dl + vector.len ..], data);
    return .{ .bytes = bytes, .dir_key = first_key, .head = true };
}

const DataPieces = struct {
    pieces: std.ArrayList(Piece),
    alternate: http.Alternate,
    /// No data fragments: the body rides in the head Doc.
    single: bool,
};

/// The alternate as the vector records it, and the data fragments.
fn dataPieces(arena: std.mem.Allocator, first_key: CacheKey, earliest_key: CacheKey, alt: http.Alternate, body: Body, opts: Options) !DataPieces {
    // An empty body is no fragment: the head Doc holds no data and is
    // keyed with the earliest key (`f.allow_empty_doc`,
    // `update_document_key`).
    const frags = try split(arena, body.len(), opts);
    const offsets = try arena.alloc(u64, if (frags.len == 0) 0 else frags.len - 1);
    var pos: u64 = 0;
    for (frags[0..offsets.len], offsets) |f, *o| {
        pos += f;
        o.* = pos;
    }

    var a = alt;
    a.id = -1;
    a.rid = -1;
    a.object_key = earliest_key;
    a.object_size = @intCast(body.len());
    a.frag_offsets = offsets;

    const dl = doc_fmt.headerLen(.md5);
    var pieces: std.ArrayList(Piece) = .empty;
    var key = earliest_key;
    var at: u64 = 0;
    for (frags, 0..) |f, i| {
        const streamed = body == .stream;
        const bytes = try arena.alloc(u8, if (streamed) dl else dl + f);
        // ATS writes the bytes received so far as a data fragment's
        // total_len; here, the body through this fragment.
        docHeader(first_key, key, 0, at + f).encode(bytes);
        if (!streamed) @memcpy(bytes[dl..], body.bytes[at..][0..f]);
        try pieces.append(arena, .{ .bytes = bytes, .dir_key = key, .head = i == 0, .stream_len = if (streamed) f else 0 });
        at += f;
        key = key.next();
    }

    return .{ .pieces = pieces, .alternate = a, .single = frags.len == 0 };
}

/// `init_document`: everything but the serials, which the aggregator sets.
fn docHeader(first_key: CacheKey, key: CacheKey, hlen: u32, total_len: u64) doc_fmt.Doc {
    return .{
        .magic = doc_fmt.magic,
        .len = 0,
        .total_len = total_len,
        .first_key = first_key,
        .key = key,
        .hlen = hlen,
        .doc_type = .http,
        .v_major = stripe_fmt.db_version.major,
        .v_minor = stripe_fmt.db_version.minor,
        .unused = 0,
        .sync_serial = 0,
        .write_serial = 0,
        .pinned = 0,
        .checksum = doc_fmt.no_checksum,
    };
}

/// `rand_CacheKey`, redrawn while its tag equals `first_key`'s, as
/// `Cache::open_write` does: a vector Doc filed under `first_key` must not
/// be mistaken for the earliest fragment.
pub fn randomEarliestKey(io: Io, first_key: CacheKey) CacheKey {
    var k: CacheKey = .{ .hash_type = first_key.hash_type };
    const tag_mask: u32 = (1 << dir_fmt.tag_bits) - 1;
    while (true) {
        io.random(k.bytes[0..16]);
        if (k.slice32(2) & tag_mask != first_key.slice32(2) & tag_mask) return k;
    }
}

/// One stripe's aggregation buffer and the entries waiting for it.
const Pending = struct {
    /// Where the Doc starts in the buffer.
    at: u64,
    approx: u64,
    dir_key: CacheKey,
    head: bool,
    update: ?HeadUpdate,
    owner: u64,
    filed: ?*?Filed,
    /// An evacuated Doc (no `owner`), and the entry it takes.
    evac: ?evacuate.Evacuator = null,
    new: dir_fmt.Dir = .empty,
};

/// Where the next Doc would go if everything reserved so far were written:
/// the stripe's `write_pos`, the bytes in its current buffer, how far the
/// run has come from where it began (the gap left at the stripe's end by a
/// wrap included), the wraps, and at most how much evacuation adds.
const Cursor = struct { write_pos: u64, pos: u64, covered: u64 = 0, wraps: u32 = 0, evac: u64 = 0 };

/// Reads Docs from a span for `evacuate.Table.done`.
const FileReader = struct {
    io: Io,
    file: Io.File,

    fn read(ctx: *anyopaque, offset: u64, buf: []u8) anyerror!void {
        const r: *FileReader = @ptrCast(@alignCast(ctx));
        if (try r.file.readPositionalAll(r.io, buf, offset) != buf.len) return error.Truncated;
    }

    fn reader(r: *FileReader) evacuate.Reader {
        return .{ .ctx = r, .readFn = read };
    }
};

/// Test hook for `cyclone-d` (`CYCLONE_WRITE_PAUSE`, check 19): each
/// buffer, once written and before `write_pos` moves past it and its
/// entries are filed, waits while this file exists.
pub var write_pause: ?[]const u8 = null;

/// Waits while `path` exists (at most a minute), logging it.
pub fn pauseWhile(io: Io, path: []const u8, what: []const u8) void {
    Io.Dir.cwd().access(io, path, .{}) catch return;
    std.debug.print("cyclone-d: {s} paused while {s} exists\n", .{ what, path });
    for (0..600) |_| {
        Io.Dir.cwd().access(io, path, .{}) catch break;
        io.sleep(.fromMilliseconds(100), .awake) catch break;
    }
    std.debug.print("cyclone-d: {s} resumed\n", .{what});
}

pub const StripeWrite = struct {
    stripe: *Stripe,
    dir: *Directory,
    file: Io.File,
    buf: []u8,
    pos: u64 = 0,
    pending: std.ArrayList(Pending) = .empty,
    /// `write_pos` before this run, and the bytes written since.
    first_write_pos: u64,
    written: u64 = 0,
    docs: u64 = 0,
    flushes: u64 = 0,
    wraps: u32 = 0,
    /// The preservation table: the Writer's own with pinning permitted
    /// offline, or `Writer.table` (cyclone-d's, which readers share).
    evac: ?*evacuate.Table = null,
    own_evac: bool = false,
    /// Evacuated Docs not yet in the buffer, in ATS's queue order (ahead
    /// of writers).
    queue: std.ArrayList(evacuate.Evacuator) = .empty,
};

pub const Writer = struct {
    gpa: std.mem.Allocator,
    io: Io,
    opts: Options,
    /// Whether `reserve` checks the next sync's copy. cyclone-d's store
    /// checks that as it syncs, where a sync may be under way.
    check_sync_target: bool = true,
    /// Each allocated on its own, so pointers to it stay valid.
    stripes: std.AutoArrayHashMapUnmanaged(*Stripe, *StripeWrite) = .empty,
    /// What `reserve` has accepted so far, by stripe.
    cursors: std.AutoHashMapUnmanaged(*Stripe, Cursor) = .empty,
    /// cyclone-d's preservation table for the one stripe this Writer
    /// writes, made when the stripe was opened and shared with its readers
    /// (`begin_read`); not freed by `deinit`. Null offline.
    table: ?*evacuate.Table = null,
    /// Called before each buffer is written, with the bytes about to be
    /// written: cyclone-d syncs there when they would take the stripe too
    /// far past its last sync, which evacuation for readers, unforeseen by
    /// `reserve`, may do.
    before_write: ?BeforeWrite = null,

    pub const BeforeWrite = struct {
        ctx: *anyopaque,
        func: *const fn (ctx: *anyopaque, bytes: u64) anyerror!void,
    };

    pub fn deinit(self: *Writer) void {
        for (self.stripes.values()) |w| {
            w.file.close(self.io);
            self.gpa.free(w.buf);
            for (w.pending.items) |p| if (p.evac) |e| self.gpa.free(e.bytes);
            w.pending.deinit(self.gpa);
            for (w.queue.items) |e| self.gpa.free(e.bytes);
            w.queue.deinit(self.gpa);
            if (w.evac) |t| if (w.own_evac) {
                if (w.stripe.live) |l| {
                    l.lock.lockUncancelable(l.io);
                    l.evac = null;
                    l.lock.unlock(l.io);
                }
                t.deinit();
                self.gpa.destroy(t);
            };
            self.gpa.destroy(w);
        }
        self.stripes.deinit(self.gpa);
        self.cursors.deinit(self.gpa);
        self.* = undefined;
    }

    /// Checks, before anything is changed, that all of `pieces` can be
    /// written to `s` after everything reserved before them, packed and
    /// wrapped as `add` does: the stripe's next sync would not overwrite the
    /// directory copy in use, every Doc fits an aggregation buffer, the run
    /// stays `run_margin` short of a whole lap (with pinning permitted, the
    /// most evacuation could add counted in: `evacuate.bound`), and, when
    /// pinning is not said, no valid pinned entry lies in what it
    /// overwrites or the `EVACUATION_SIZE` after. Records them only when
    /// all hold.
    pub fn reserve(self: *Writer, s: *Stripe, dir: *const Directory, pieces: []const Piece) !void {
        const h = dir.header();
        if (self.check_sync_target) _ = try dir.syncTarget();
        const g = s.geometry;
        const end = g.skip + g.len;
        const lap = end - g.start;
        const from: u64 = @intCast(h.write_pos);
        // Docs already in the buffer (other stores' in cyclone-d) come first.
        const buffered: u64 = if (self.stripes.get(s)) |w| w.pos else 0;
        var c = self.cursors.get(s) orelse Cursor{ .write_pos = from, .pos = buffered };
        for (pieces) |p| {
            const approx = dir_fmt.roundToApproxSize(p.len(), h.sector_size);
            if (approx > agg_size) return error.FragmentTooLarge;
            if (c.pos + approx > agg_size) {
                c.write_pos += c.pos;
                c.covered += c.pos;
                c.pos = 0;
            }
            if (c.write_pos + c.pos + approx > end) {
                c.covered += end - c.write_pos;
                c.write_pos = g.start;
                c.pos = 0;
                c.wraps += 1;
            }
            c.pos += approx;
            if (self.opts.fault != .long_run_no_directory and c.covered + c.pos + run_margin > lap) return error.RunTooLong;
        }
        switch (self.opts.pinning) {
            .unknown => {
                // What the run overwrites, and the evacuation window after it.
                const overwrites = c.covered + c.pos + evacuation_size;
                const first_end = @min(end, from + overwrites);
                if (dir.pinnedIn(from, first_end) != null) return error.PinnedInRange;
                if (from + overwrites > end and dir.pinnedIn(g.start, g.start + (from + overwrites - end)) != null) return error.PinnedInRange;
            },
            .off => {},
            .on => {
                c.evac = evacuate.bound(dir, from, c.covered + c.pos);
                if (self.opts.fault != .long_run_no_directory and c.covered + c.pos + c.evac + run_margin > lap) return error.RunTooLong;
            },
        }
        try self.cursors.put(self.gpa, s, c);
    }

    /// How far the pieces reserved for `s` reach past the stripe's
    /// `write_pos` when the reservation began, any gap left by a wrap
    /// included; 0 when nothing is reserved.
    pub fn reach(self: *const Writer, s: *Stripe) u64 {
        const c = self.cursors.get(s) orelse return 0;
        return c.covered + c.pos + c.evac;
    }

    /// Forgets what was reserved for `s`, so the next `reserve` starts from
    /// its header as it is then. For a writer that keeps going after a
    /// flush (cyclone-d), where `write_pos` has moved since.
    pub fn forget(self: *Writer, s: *Stripe) void {
        _ = self.cursors.remove(s);
    }

    /// Opens `dir`'s stripe for writing. Call `reserve` first.
    pub fn begin(self: *Writer, s: *Stripe, dir: *Directory) !*StripeWrite {
        if (self.stripes.get(s)) |w| return w;
        const h = dir.header();
        const file = try Io.Dir.cwd().openFile(self.io, s.span.path, .{ .mode = .read_write });
        errdefer file.close(self.io);
        const buf = try self.gpa.alloc(u8, agg_size);
        errdefer self.gpa.free(buf);
        @memset(buf, 0);
        const w = try self.gpa.create(StripeWrite);
        errdefer self.gpa.destroy(w);
        w.* = .{ .stripe = s, .dir = dir, .file = file, .buf = buf, .first_write_pos = @intCast(h.write_pos) };
        try self.stripes.put(self.gpa, s, w);
        if (self.table) |t| {
            w.evac = t;
        } else if (self.opts.pinning == .on and self.opts.fault != .no_evacuate) {
            // As ATS opens the stripe: a scan from `write_pos`.
            const t = try self.gpa.create(evacuate.Table);
            errdefer self.gpa.destroy(t);
            const now: u32 = self.opts.now orelse @intCast(Io.Clock.real.now(self.io).toSeconds());
            t.* = try evacuate.Table.init(self.gpa, s.geometry, now);
            errdefer t.deinit();
            try t.open(dir);
            w.evac = t;
            w.own_evac = true;
            if (s.live) |l| {
                l.lock.lockUncancelable(l.io);
                l.evac = t;
                l.lock.unlock(l.io);
            }
        }
        return w;
    }

    /// Copies a Doc into the stripe's buffer (`_copy_writer_to_aggregation`),
    /// as `aggWrite` does: Docs waiting for evacuation go first
    /// (`aggregate_pending_writes`, evacuators ahead of writers); a Doc that
    /// would not fit the buffer, or would not fit before the stripe's end,
    /// waits for the buffer to be written, and with an empty buffer, for a
    /// wrap (`agg_wrap`). After each copy one Doc of the space the buffer
    /// and `EVACUATION_SIZE` after it cover is read for evacuation
    /// (`evac_range`), until none is left; only then is a full buffer
    /// written.
    pub fn add(self: *Writer, w: *StripeWrite, piece: Piece) !void {
        std.debug.assert(piece.stream_len == 0);
        const approx = dir_fmt.roundToApproxSize(piece.bytes.len, w.dir.header().sector_size);
        if (approx > agg_size) return error.FragmentTooLarge;
        var waiting = true;
        while (true) {
            while (w.queue.items.len != 0) {
                const e = w.queue.items[0];
                if (!fits(w, dir_fmt.roundToApproxSize(e.doc().len, w.dir.header().sector_size))) break;
                _ = w.queue.orderedRemove(0);
                self.copyEvacuated(w, e) catch |err| {
                    self.gpa.free(e.bytes);
                    return err;
                };
            }
            if (waiting and w.queue.items.len == 0 and fits(w, approx)) {
                try self.copyPiece(w, piece, approx);
                waiting = false;
            }
            const pending = waiting or w.queue.items.len != 0;
            if (pending and w.pos == 0) {
                // Nothing fits before the stripe's end.
                lockLive(w);
                defer unlockLive(w);
                try w.dir.wrap(self.opts.fault == .wrap_keeping_phase);
                w.wraps += 1;
                if (w.evac) |t| try t.wrapped(w.dir);
                continue;
            }
            if (try self.evacuateOne(w)) continue;
            if (!pending) return;
            try self.flush(w);
        }
    }

    fn fits(w: *const StripeWrite, approx: u64) bool {
        const g = w.stripe.geometry;
        return w.pos + approx <= agg_size and @as(u64, @intCast(w.dir.header().write_pos)) + w.pos + approx <= g.skip + g.len;
    }

    fn copyPiece(self: *Writer, w: *StripeWrite, piece: Piece, approx: u64) !void {
        const h = w.dir.header();
        const len = piece.bytes.len;
        const out = w.buf[@intCast(w.pos)..][0..len];
        @memcpy(out, piece.bytes);
        var d = doc_fmt.Doc.decode(.md5, out);
        d.len = @intCast(len);
        d.sync_serial = h.sync_serial;
        d.write_serial = h.write_serial +% @as(u32, if (self.opts.fault == .write_serial) 2 else 0);
        d.encode(out);
        if (self.opts.checksum) {
            d.checksum = doc_fmt.checksum(.md5, out, self.opts.signed_char);
            d.encode(out);
        }
        try w.pending.append(self.gpa, .{ .at = w.pos, .approx = approx, .dir_key = piece.dir_key, .head = piece.head, .update = piece.update, .owner = piece.owner, .filed = piece.filed });
        w.pos += approx;
        w.docs += 1;
    }

    /// `_copy_evacuator_to_aggregation`: the Doc as read, with the
    /// header's serials. Takes `e.bytes`.
    fn copyEvacuated(self: *Writer, w: *StripeWrite, e: evacuate.Evacuator) !void {
        const h = w.dir.header();
        const approx = dir_fmt.roundToApproxSize(e.doc().len, h.sector_size);
        const new = w.evac.?.copy(e, h, @as(u64, @intCast(h.write_pos)) + w.pos);
        @memcpy(w.buf[@intCast(w.pos)..][0..@intCast(approx)], e.bytes[0..@intCast(approx)]);
        try w.pending.append(self.gpa, .{ .at = w.pos, .approx = approx, .dir_key = e.key, .head = e.overwrite.head(), .update = null, .owner = 0, .filed = null, .evac = e, .new = new });
        w.pos += approx;
        w.docs += 1;
    }

    /// `evac_range` over the space the buffer will take and
    /// `EVACUATION_SIZE` after it (entries of the other phase), and past the
    /// stripe's end, from its start (the current phase): reads the next
    /// block's Doc and queues it if it is to be written again. Returns
    /// whether there was a block.
    fn evacuateOne(self: *Writer, w: *StripeWrite) !bool {
        const t = w.evac orelse return false;
        const h = w.dir.header();
        const g = w.stripe.geometry;
        const stripe_end = g.skip + g.len;
        const wp: u64 = @intCast(h.write_pos);
        const end = wp + w.pos + evacuation_size;
        // The table under the readers' lock; the Doc read without it.
        const at: dir_fmt.Dir, const len: u64 = blk: {
            lockLive(w);
            defer unlockLive(w);
            var b = t.range(wp, end, @intCast((h.phase ^ 1) & 1));
            if (b == null and end > stripe_end) b = t.range(g.start, g.start + (end - stripe_end), @intCast(h.phase & 1));
            const found = b orelse return false;
            break :blk .{ found.dir, t.readLen(found) };
        };
        const buf = try self.gpa.alloc(u8, @intCast(len));
        const got = w.file.readPositionalAll(self.io, buf, evacuate.docOffset(g, at)) catch |err| {
            self.gpa.free(buf);
            return err;
        };
        @memset(buf[got..], 0);
        const ev = ev: {
            lockLive(w);
            defer unlockLive(w);
            t.now = self.opts.now orelse @intCast(Io.Clock.real.now(self.io).toSeconds());
            break :ev try t.readDone(w.dir, at, buf);
        };
        if (ev) |e| {
            // `evacuateWrite`: after the other evacuators.
            w.queue.append(self.gpa, e) catch |err| {
                self.gpa.free(e.bytes);
                return err;
            };
        }
        return true;
    }

    /// Writes the buffer at `write_pos` (`flush_aggregate_write_buffer`),
    /// advances the header, and inserts the entries of the Docs in it.
    /// On a stripe cyclone-d serves, readers see `agg_pos` moved past the
    /// buffer before it is written (`setWriteLimit`), and the entries once
    /// it is; the write itself is outside the stripe's lock.
    pub fn flush(self: *Writer, w: *StripeWrite) !void {
        if (w.pos == 0) return;
        if (self.before_write) |b| try b.func(b.ctx, w.pos);
        const h = w.dir.header();
        const at: u64 = @intCast(h.write_pos);
        if (self.opts.fault != .no_advance and self.opts.fault != .no_write_limit) {
            lockLive(w);
            defer unlockLive(w);
            w.dir.setWriteLimit(w.pos);
        }
        try w.file.writePositionalAll(self.io, w.buf[0..@intCast(w.pos)], at);
        if (write_pause) |p| pauseWhile(self.io, p, "write");
        lockLive(w);
        defer unlockLive(w);
        if (self.opts.fault != .no_advance) w.dir.advance(w.pos);
        const g = w.stripe.geometry;
        const purged = w.dir.purged;
        defer if (w.dir.purged != purged) {
            // ATS's warning, from `freelist_clean`.
            std.debug.print("cyclone: cache directory overflow on '{s}', purging: {d} heads purged\n", .{ w.stripe.span.path, w.dir.purged - purged });
        };
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var reader_ctx: FileReader = .{ .io = self.io, .file = w.file };
        for (w.pending.items, 0..) |*p, i| {
            if (p.evac) |ev| {
                // `evacuateDocDone`, the Docs after it still to be freed
                // by `deinit` if this fails.
                defer {
                    self.gpa.free(ev.bytes);
                    p.evac = null;
                }
                errdefer for (w.pending.items[i + 1 ..]) |*q| if (q.evac) |x| {
                    self.gpa.free(x.bytes);
                    q.evac = null;
                };
                try w.evac.?.done(w.dir, ev, p.new, reader_ctx.reader(), arena.allocator());
                continue;
            }
            var e: dir_fmt.Dir = .empty;
            // `offset_to_vol_offset`: 512-byte blocks from the content
            // start, plus one.
            e.setOffset((at + p.at - g.start) / dir_fmt.cache_block_size + 1);
            e.setApproxSize(p.approx);
            e.setPhase(@intCast(h.phase & 1));
            e.setHead(p.head);
            e.setPinned(false);
            w.dir.purge_shifted = self.opts.fault == .purge_shifted;
            const slot = dir_fmt.Slot.of(&p.dir_key, g.segments, g.buckets);
            if (p.filed) |f| f.* = .{ .dir = e, .cycle = h.cycle };
            if (p.update) |u| {
                // `od->first_dir`, which the evacuator moves with the head;
                // `od->single_doc_dir`, copied from it before, it does not.
                const first_dir = if (w.evac) |t| t.relocate(u.old) else u.old;
                if (u.read) |sdd| {
                    // `openReadVecWrite`: the head only over the old one
                    // (`must_overwrite`), then the moved entry, unchecked.
                    _ = try w.dir.overwriteOnly(slot, e, first_dir);
                    if (u.moved) |k| if (self.opts.fault != .no_move)
                        try w.dir.insert(dir_fmt.Slot.of(&k, g.segments, g.buckets), sdd);
                } else {
                    // `openWriteCloseHeadDone`: the head in place of the
                    // old one, then the moved resident alternate, a copy
                    // of the old head's entry under its own tag, if still
                    // valid.
                    _ = try w.dir.overwrite(slot, e, first_dir);
                    if (u.moved) |k| if (w.dir.valid(u.old) and self.opts.fault != .no_move)
                        try w.dir.insert(dir_fmt.Slot.of(&k, g.segments, g.buckets), u.old);
                }
            } else try w.dir.insert(slot, e);
        }
        w.pending.clearRetainingCapacity();
        // `aggWriteDone`: a scan once `write_pos` nears `scan_pos`.
        if (w.evac) |t| try t.written(w.dir);
        w.written += w.pos;
        w.flushes += 1;
        @memset(w.buf[0..@intCast(w.pos)], 0);
        w.pos = 0;
    }

    /// Forgets the entries of `owner`'s Docs still in the buffer: they are
    /// written with it, but filed under nothing (a store cut short, whose
    /// Docs share the buffer with other stores'). Returns how many.
    /// Whether the buffer holds a Doc of the store tagged `owner`.
    pub fn holds(self: *const Writer, w: *const StripeWrite, owner: u64) bool {
        _ = self;
        for (w.pending.items) |p| if (p.owner == owner) return true;
        return false;
    }

    pub fn dropOwned(self: *Writer, w: *StripeWrite, owner: u64) usize {
        _ = self;
        var n: usize = 0;
        var i: usize = 0;
        while (i < w.pending.items.len) {
            if (w.pending.items[i].owner == owner) {
                _ = w.pending.orderedRemove(i);
                n += 1;
            } else i += 1;
        }
        return n;
    }

    /// The stripe's reader lock when cyclone-d serves it: readers take
    /// the header and walk buckets under it. The writer alone changes the
    /// directory, so it reads it without the lock.
    fn lockLive(w: *StripeWrite) void {
        if (w.stripe.live) |l| l.lock.lockUncancelable(l.io);
    }

    fn unlockLive(w: *StripeWrite) void {
        if (w.stripe.live) |l| l.lock.unlock(l.io);
    }

    /// Writes every buffer and syncs the spans written, so the Docs are on
    /// the device before any directory points at them.
    pub fn finish(self: *Writer) !void {
        for (self.stripes.values()) |w| try self.flush(w);
        for (self.stripes.values()) |w| try w.file.sync(self.io);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "fragments split as the fixture's objects are" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualSlices(u64, &.{ 1048504, 1048504, 1052819 }, try split(a, 3149827, .{}));
    try testing.expectEqualSlices(u64, &.{ 1048504, 1048504, 1061017 }, try split(a, 3158025, .{}));
    const huge = try split(a, 9441283, .{});
    try testing.expectEqual(9, huge.len);
    try testing.expectEqual(1053251, huge[8]);
    // Up to a fragment and a quarter rides in the vector Doc.
    try testing.expectEqual(0, (try split(a, 1374, .{})).len);
    try testing.expectEqual(0, (try split(a, 1048504 + 262126, .{})).len);
    try testing.expectEqualSlices(u64, &.{ 1048504, 262127 }, try split(a, 1048504 + 262127, .{}));
}

fn testAlternate() http.Alternate {
    return .{
        .magic = 0,
        .id = 0,
        .rid = 0,
        .object_key = .{ .hash_type = .md5 },
        .object_size = 0,
        .request_sent_time = 1700000000,
        .response_received_time = 1700000001,
        .frag_offsets = &.{},
        .request = .{
            .polarity = .request,
            .version_major = 1,
            .version_minor = 1,
            .method = "GET",
            .url = .{ .scheme = "http", .host = "example.com", .path = "a" },
            .fields = &.{.{ .name = "Host", .value = "example.com" }},
        },
        .response = .{
            .polarity = .response,
            .version_major = 1,
            .version_minor = 1,
            .status = 200,
            .reason = "OK",
            .has_reason = true,
            .fields = &.{.{ .name = "Cache-Control", .value = "max-age=60" }},
        },
        .wks_identity = null,
        .marshal_len = 0,
    };
}

test "a small body rides in the vector Doc, keyed with the earliest key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try CacheKey.parseHex(.md5, "82a0ff8bdca282d3df6360b2b143c908");
    const earliest = try CacheKey.parseHex(.md5, "56802d3541088ab8d10ee0cf50a755f4");
    const p = try plan(a, first, earliest, testAlternate(), "hello", .{});
    try testing.expectEqual(1, p.pieces.len);
    const d = doc_fmt.Doc.decode(.md5, p.pieces[0].bytes);
    try testing.expect(d.key.eql(&earliest));
    try testing.expect(d.first_key.eql(&first));
    try testing.expectEqual(5, d.total_len);
    try testing.expectEqual(5, p.pieces[0].bytes.len - 72 - d.hlen);
    try testing.expect(p.pieces[0].dir_key.eql(&first));
    try testing.expect(p.pieces[0].head);
    // The vector decodes to the alternate, with its object key and size.
    const alts = try http.decodeVector(a, p.pieces[0].bytes[72..][0..d.hlen], .md5, true);
    try testing.expectEqual(1, alts.len);
    try testing.expect(alts[0].object_key.eql(&earliest));
    try testing.expectEqual(5, alts[0].object_size);
    try testing.expectEqual(-1, alts[0].id);
    try testing.expectEqualStrings("hello", p.pieces[0].bytes[72 + d.hlen ..]);
}

test "a large body: data fragments keyed in a chain, then the vector alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try CacheKey.parseHex(.md5, "6117b096ce440d4367364eb2c033047a");
    const earliest = try CacheKey.parseHex(.md5, "41ee2d64af0fd23db183b2a4cc84226d");
    const body = try a.alloc(u8, 3149827);
    for (body, 0..) |*b, i| b.* = @truncate(i);
    const p = try plan(a, first, earliest, testAlternate(), body, .{});
    try testing.expectEqual(4, p.pieces.len);
    // The keys ATS gave /large/1's fragments and vector Doc.
    const want = [_][]const u8{ "41ee2d64af0fd23db183b2a4cc84226d", "ed2257164da0125773611870a8539163", "95e8e54b0507ac338adacafcfa5dd547", "2f98889600e3ae5400250bdf295c5798" };
    for (p.pieces, want, 0..) |piece, hex, i| {
        const k = try CacheKey.parseHex(.md5, hex);
        const d = doc_fmt.Doc.decode(.md5, piece.bytes);
        try testing.expect(d.key.eql(&k));
        try testing.expect(d.first_key.eql(&first));
        try testing.expectEqual(i == 0 or i == 3, piece.head);
        try testing.expect(piece.dir_key.eql(if (i == 3) &first else &k));
    }
    try testing.expectEqualSlices(u64, &.{ 1048504, 2097008 }, p.alternate.frag_offsets);
    const v = doc_fmt.Doc.decode(.md5, p.pieces[3].bytes);
    try testing.expectEqual(0, p.pieces[3].bytes.len - 72 - v.hlen);
    try testing.expectEqual(3149827, v.total_len);
    try testing.expectEqualSlices(u8, body[1048504..][0..100], p.pieces[1].bytes[72..][0..100]);
}

test "a fragment over MAX_FRAG_SIZE is written in pieces" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // With 3.5 MB fragments, a fragment and a quarter exceeds MAX_FRAG_SIZE.
    const opts: Options = .{ .target_fragment_size = 3584 * 1024 };
    const f = fragmentSize(opts);
    try testing.expect(f + f / 4 > max_frag_size);
    try testing.expectEqualSlices(u64, &.{ max_frag_size, f + f / 4 - max_frag_size }, try split(a, f + f / 4, opts));
    try testing.expectEqualSlices(u64, &.{ f, max_frag_size, 10 }, try split(a, f + max_frag_size + 10, opts));
    // Up to MAX_FRAG_SIZE rides in the vector Doc.
    try testing.expectEqual(0, (try split(a, max_frag_size, opts)).len);
}

test "an empty body is a head Doc with no data, keyed with the earliest key" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const p = try plan(t.arena.allocator(), t.first, UpdateTest.key(1), testAlternate(), "", .{});
    try testing.expectEqual(1, p.pieces.len);
    try testing.expect(p.pieces[0].head);
    const h = UpdateTest.head(p);
    try testing.expect(h.key.eql(&UpdateTest.key(1)));
    try testing.expectEqual(0, h.total_len);
    try testing.expectEqual(0, UpdateTest.headData(p).len);
    try testing.expect(p.alternate.object_key.eql(&UpdateTest.key(1)));
    try testing.expectEqual(0, p.alternate.object_size);
}

/// The cached object `p` leaves, as `planUpdate` takes it.
/// An object of data fragments and a vector, all pinned, laid out on the
/// previous lap ahead of the write position in a span kept in memory, for
/// the evacuation tests.
const EvacTest = struct {
    a: std.mem.Allocator,
    g: stripe_fmt.Geometry,
    dir: Directory,
    span: []u8,
    plan: Plan,
    /// The pieces' entries, in plan order (earliest, fragments, vector).
    old: []dir_fmt.Dir,
    table: evacuate.Table,
    first: CacheKey,

    fn init(a: std.mem.Allocator, pin_until: u32, now: u32) !EvacTest {
        const g = stripe_fmt.Geometry.compute(0, 64 * 1024 * 1024, 8000);
        const raw = try a.alloc(u8, @intCast(g.dirLen()));
        @memset(raw, 0);
        // The header's `sector_size`.
        std.mem.writeInt(u32, raw[64..68], 4096, .little);
        var dir: Directory = .{ .geometry = g, .source = .a, .raw = raw };
        // Phase 1 from the content start: the old object is ahead, phase 0.
        try dir.wrap(false);
        const first = try CacheKey.parseHex(.md5, "6117b096ce440d4367364eb2c033047a");
        const earliest = try CacheKey.parseHex(.md5, "41ee2d64af0fd23db183b2a4cc84226d");
        const body = try a.alloc(u8, 3500);
        for (body, 0..) |*b, i| b.* = @truncate(i);
        const p = try plan(a, first, earliest, testAlternate(), body, .{ .target_fragment_size = 1072 });
        const span = try a.alloc(u8, 1024 * 1024);
        @memset(span, 0);
        const old = try a.alloc(dir_fmt.Dir, p.pieces.len);
        for (p.pieces, old, 0..) |piece, *e, i| {
            // 64 KB apart, from 256 KB on.
            const at = (256 + 64 * i) * 1024;
            var d = doc_fmt.Doc.decode(.md5, piece.bytes);
            d.len = @intCast(piece.bytes.len);
            d.pinned = pin_until;
            d.encode(span[at..][0..piece.bytes.len]);
            @memcpy(span[at + 72 ..][0 .. piece.bytes.len - 72], piece.bytes[72..]);
            e.* = .empty;
            e.setOffset(at / dir_fmt.cache_block_size + 1);
            e.setApproxSize(dir_fmt.roundToApproxSize(piece.bytes.len, 4096));
            e.setHead(piece.head);
            e.setPinned(true);
            try dir.insert(dir_fmt.Slot.of(&piece.dir_key, g.segments, g.buckets), e.*);
            e.setTag(@truncate(piece.dir_key.slice32(2)));
        }
        return .{ .a = a, .g = g, .dir = dir, .span = span, .plan = p, .old = old, .table = try evacuate.Table.init(a, g, now), .first = first };
    }

    fn read(ctx: *anyopaque, offset: u64, buf: []u8) anyerror!void {
        const t: *EvacTest = @ptrCast(@alignCast(ctx));
        @memcpy(buf, t.span[@intCast(offset - t.g.start)..][0..buf.len]);
    }

    /// Evacuates the table's blocks in `[start, start + upto)` one at a
    /// time, as the writer does: each Doc copied to the next place from the
    /// content start, then the write position advanced past them all and
    /// each filed. Returns how many.
    fn evacuateUpTo(t: *EvacTest, upto: u64) !usize {
        const Done = struct { ev: evacuate.Evacuator, new: dir_fmt.Dir };
        var done: std.ArrayList(Done) = .empty;
        var pos: u64 = 0;
        while (t.table.range(t.g.start, t.g.start + upto, 0)) |b| {
            const buf = try t.a.alloc(u8, @intCast(t.table.readLen(b)));
            try read(t, evacuate.docOffset(t.g, b.dir), buf);
            const ev = try t.table.readDone(&t.dir, b.dir, buf) orelse continue;
            const h = t.dir.header();
            const new = t.table.copy(ev, h, @as(u64, @intCast(h.write_pos)) + pos);
            const approx = dir_fmt.roundToApproxSize(ev.doc().len, 4096);
            @memcpy(t.span[@intCast(@as(u64, @intCast(h.write_pos)) + pos - t.g.start)..][0..@intCast(approx)], ev.bytes[0..@intCast(approx)]);
            try done.append(t.a, .{ .ev = ev, .new = new });
            pos += approx;
        }
        t.dir.advance(pos);
        for (done.items) |d| try t.table.done(&t.dir, d.ev, d.new, .{ .ctx = t, .readFn = read }, t.a);
        return done.items.len;
    }

    /// The entry the directory gives `key`'s Doc now.
    fn lookup(t: *EvacTest, key: CacheKey) !?dir_fmt.Dir {
        const hit = try t.dir.probe(dir_fmt.Slot.of(&key, t.g.segments, t.g.buckets), null) orelse return null;
        return hit.dir;
    }
};

test "evacuation: the vector, the earliest fragment and its fragments, all moved and filed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t = try EvacTest.init(arena.allocator(), 2000, 1000);
    const n = t.plan.pieces.len;
    try testing.expect(n >= 4);
    // The scan's work: the pinned heads, the vector and the earliest fragment.
    for (t.plan.pieces, t.old) |piece, e| if (piece.head) try t.table.forceEvacuateHeadForTest(e);
    try testing.expectEqual(n, try t.evacuateUpTo(1024 * 1024));
    try testing.expectEqual(1, t.table.stats.fixed_up);
    try testing.expectEqual(0, t.table.lookaside.items.len);
    for (t.plan.pieces, t.old) |piece, old| {
        const now = (try t.lookup(piece.dir_key)).?;
        // Moved to this lap, at the start; nothing else about it changed.
        try testing.expectEqual(1, now.phase());
        try testing.expect(now.offset() < old.offset());
        try testing.expectEqual(old.head(), now.head());
        try testing.expect(now.pinned());
        try testing.expectEqual(old.approxSize(), now.approxSize());
        const d = doc_fmt.Doc.decode(.md5, t.span[@intCast((now.offset() - 1) * 512)..][0..72]);
        try testing.expect(d.first_key.eql(&t.first));
    }
    // A writer holding the vector's old entry is pointed at the new one.
    const v = t.old[n - 1];
    try testing.expectEqual((try t.lookup(t.first)).?.offset(), t.table.relocate(v).offset());
}

test "evacuation: an earliest fragment waits in the lookaside until its fragments are evacuated" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t = try EvacTest.init(arena.allocator(), 2000, 1000);
    const earliest = doc_fmt.Doc.decode(.md5, t.plan.pieces[0].bytes).key;
    try t.table.forceEvacuateHeadForTest(t.old[0]);
    // Only as far as the earliest fragment and the next one.
    _ = try t.evacuateUpTo((256 + 64 + 1) * 1024);
    try testing.expectEqual(0, t.table.stats.fixed_up);
    try testing.expectEqual(1, t.table.lookaside.items.len);
    // The directory still has the old entry, which a restart is left with;
    // a reader finds the new one in the lookaside meanwhile.
    try testing.expectEqual(t.old[0].offset(), (try t.lookup(earliest)).?.offset());
    const moved = t.table.lookasideProbe(&t.dir, &earliest).?;
    try testing.expectEqual(1, moved.phase());
    // The rest: filed once their data adds up to the alternate's size.
    _ = try t.evacuateUpTo(1024 * 1024);
    try testing.expectEqual(1, t.table.stats.fixed_up);
    try testing.expectEqual(0, t.table.lookaside.items.len);
    try testing.expectEqual(moved.offset(), (try t.lookup(earliest)).?.offset());
}

test "evacuation for a reader: its earliest fragment written again but left, its fragments moved and filed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t = try EvacTest.init(arena.allocator(), 2000, 1000);
    const n = t.plan.pieces.len;
    const earliest = doc_fmt.Doc.decode(.md5, t.plan.pieces[0].bytes).key;
    // `begin_read`: the reader has read the earliest fragment.
    try t.table.acquire(t.old[0], earliest);
    try t.table.acquire(t.old[0], earliest);
    try testing.expectEqual(2, t.table.readersOf(t.old[0]).?);
    // Everything but the vector, which no one asked for.
    try testing.expectEqual(n - 1, try t.evacuateUpTo(1024 * 1024));
    try testing.expectEqual(1, t.table.stats.held);
    try testing.expectEqual(0, t.table.stats.fixed_up);
    try testing.expectEqual(0, t.table.lookaside.items.len);
    try testing.expectEqual(t.old[0].offset(), (try t.lookup(earliest)).?.offset());
    for (t.plan.pieces[1 .. n - 1], t.old[1 .. n - 1]) |piece, old| {
        const now = (try t.lookup(piece.dir_key)).?;
        try testing.expectEqual(1, now.phase());
        try testing.expect(now.offset() < old.offset());
    }
    try testing.expectEqual(t.old[n - 1].offset(), (try t.lookup(t.first)).?.offset());
    // `close_read`: the last reader's block goes, done or not.
    t.table.release(t.old[0]);
    try testing.expectEqual(1, t.table.readersOf(t.old[0]).?);
    t.table.release(t.old[0]);
    try testing.expect(t.table.readersOf(t.old[0]) == null);
}

test "evacuation: a head a scan forces is no longer a reader's, and stays at its release" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t = try EvacTest.init(arena.allocator(), 2000, 1000);
    const earliest = doc_fmt.Doc.decode(.md5, t.plan.pieces[0].bytes).key;
    try t.table.acquire(t.old[0], earliest);
    try t.table.forceEvacuateHeadForTest(t.old[0]);
    try testing.expectEqual(0, t.table.readersOf(t.old[0]).?);
    // A reader after it does not make it a reader's.
    try t.table.acquire(t.old[0], earliest);
    try testing.expectEqual(0, t.table.readersOf(t.old[0]).?);
    t.table.release(t.old[0]);
    try testing.expectEqual(0, t.table.readersOf(t.old[0]).?);
    // Evacuated as a pinned head: filed through the lookaside.
    try t.table.forceEvacuateHeadForTest(t.old[t.plan.pieces.len - 1]);
    _ = try t.evacuateUpTo(1024 * 1024);
    try testing.expectEqual(0, t.table.stats.held);
    try testing.expectEqual(1, t.table.stats.fixed_up);
}

test "evacuation: a reader's block released while its Doc is read is not evacuated" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t = try EvacTest.init(arena.allocator(), 2000, 1000);
    const earliest = doc_fmt.Doc.decode(.md5, t.plan.pieces[0].bytes).key;
    try t.table.acquire(t.old[0], earliest);
    const b = t.table.range(t.g.start, t.g.start + 1024 * 1024, 0).?;
    const at = b.dir;
    const buf = try t.a.alloc(u8, @intCast(t.table.readLen(b)));
    try EvacTest.read(&t, evacuate.docOffset(t.g, at), buf);
    // `evacuateDocReadDone` finds the block again by offset.
    t.table.release(at);
    try testing.expect(try t.table.readDone(&t.dir, at, buf) == null);
    try testing.expectEqual(1, t.table.stats.skipped);
}

test "evacuation: a pinned head whose pin has expired is not written again" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t = try EvacTest.init(arena.allocator(), 999, 1000);
    for (t.plan.pieces, t.old) |piece, e| if (piece.head) try t.table.forceEvacuateHeadForTest(e);
    try testing.expectEqual(0, try t.evacuateUpTo(1024 * 1024));
    try testing.expectEqual(2, t.table.stats.expired);
    const n = t.plan.pieces.len;
    try testing.expectEqual(t.old[n - 1].offset(), (try t.lookup(t.first)).?.offset());
}

fn existingFrom(a: std.mem.Allocator, p: Plan, offset: u64) !Existing {
    const head = p.pieces[p.pieces.len - 1].bytes;
    var d = doc_fmt.Doc.decode(.md5, head);
    // Set when the Doc is copied to a buffer.
    d.len = @intCast(head.len);
    var e: dir_fmt.Dir = .empty;
    e.setOffset(offset);
    e.setHead(true);
    return .{
        .doc = d,
        .entry = e,
        .data = head[72 + d.hlen ..],
        .alternates = try http.decodeVector(a, head[72..][0..d.hlen], .md5, true),
    };
}

const UpdateTest = struct {
    arena: std.heap.ArenaAllocator,
    first: CacheKey,

    fn init() !UpdateTest {
        return .{ .arena = .init(testing.allocator), .first = try CacheKey.parseHex(.md5, "82a0ff8bdca282d3df6360b2b143c908") };
    }
    fn key(n: u8) CacheKey {
        var k: CacheKey = .{ .hash_type = .md5 };
        @memset(k.bytes[0..16], n);
        return k;
    }
    fn head(p: Plan) doc_fmt.Doc {
        return doc_fmt.Doc.decode(.md5, p.pieces[p.pieces.len - 1].bytes);
    }
    fn headData(p: Plan) []const u8 {
        const b = p.pieces[p.pieces.len - 1].bytes;
        return b[72 + head(p).hlen ..];
    }
    fn objectKeys(t: *UpdateTest, p: Plan, out: []CacheKey) ![]CacheKey {
        const b = p.pieces[p.pieces.len - 1].bytes;
        const alts = try http.decodeVector(t.arena.allocator(), b[72..][0..head(p).hlen], .md5, true);
        for (alts, 0..) |x, i| out[i] = x.object_key;
        return out[0..alts.len];
    }
};

const multi: Options = .{ .target_fragment_size = 72 + 4 };

test "a second alternate: the old resident body's entry moves to its own key" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "world", .{}, try existingFrom(a, p0, 100), null, .{});
    const u = p.update.?;
    try testing.expectEqual(1, u.index);
    try testing.expectEqual(2, u.count);
    try testing.expect(u.moved and !u.rewritten and !u.evicted);
    // The new head carries the new body, keyed with its earliest key.
    try testing.expect(UpdateTest.head(p).key.eql(&UpdateTest.key(2)));
    try testing.expectEqualStrings("world", UpdateTest.headData(p));
    const hu = p.pieces[p.pieces.len - 1].update.?;
    try testing.expectEqual(100, hu.old.offset());
    try testing.expect(hu.moved.?.eql(&UpdateTest.key(1)));
    var buf: [8]CacheKey = undefined;
    const keys = try t.objectKeys(p, &buf);
    try testing.expect(keys[0].eql(&UpdateTest.key(1)) and keys[1].eql(&UpdateTest.key(2)));
}

test "a body in fragments over a small resident body: that body is copied into the new head" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "0123456789", multi, try existingFrom(a, p0, 100), null, .{});
    const u = p.update.?;
    try testing.expect(u.rewritten and !u.moved);
    try testing.expectEqual(4, p.pieces.len);
    const h = UpdateTest.head(p);
    try testing.expect(h.key.eql(&UpdateTest.key(1)));
    try testing.expectEqual(5, h.total_len);
    try testing.expectEqualStrings("hello", UpdateTest.headData(p));
    try testing.expect(p.pieces[3].update.?.moved == null);
    // At alt_rewrite_max_size or over, the entry moves instead and the new
    // head is the vector alone.
    const q = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "0123456789", multi, try existingFrom(a, p0, 100), null, .{ .alt_rewrite_max_size = 5 });
    try testing.expect(q.update.?.moved and !q.update.?.rewritten);
    try testing.expect(UpdateTest.head(q).key.eql(&UpdateTest.key(2).prev()));
    try testing.expectEqual(10, UpdateTest.head(q).total_len);
    try testing.expectEqual(0, UpdateTest.headData(q).len);
}

test "replacing an alternate keeps its place, and its old body is not refiled" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "world", .{}, try existingFrom(a, p0, 100), null, .{});
    // Replace alternate 1, whose body is the resident one.
    const p = try planUpdate(a, t.first, UpdateTest.key(3), testAlternate(), "again", .{}, try existingFrom(a, p1, 200), 1, .{});
    const u = p.update.?;
    try testing.expectEqual(1, u.index);
    try testing.expectEqual(2, u.count);
    try testing.expectEqual(1, u.replaced.?);
    try testing.expect(!u.moved and !u.evicted);
    var buf: [8]CacheKey = undefined;
    const keys = try t.objectKeys(p, &buf);
    try testing.expect(keys[0].eql(&UpdateTest.key(1)) and keys[1].eql(&UpdateTest.key(3)));
    // Replacing alternate 0 (not resident) moves alternate 1's.
    const r = try planUpdate(a, t.first, UpdateTest.key(3), testAlternate(), "again", .{}, try existingFrom(a, p1, 200), 0, .{});
    try testing.expect(r.update.?.moved);
    try testing.expectEqual(0, r.update.?.index);
}

test "at max_alts alternate 0 is evicted, and its resident body not refiled" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const two: UpdateOptions = .{ .max_alts = 2 };
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "world", .{}, try existingFrom(a, p0, 100), null, two);
    // Resident: alternate 1 (key 2). Alternate 0 goes; 1's body moves.
    const p = try planUpdate(a, t.first, UpdateTest.key(3), testAlternate(), "third", .{}, try existingFrom(a, p1, 200), null, two);
    try testing.expect(p.update.?.evicted and p.update.?.moved);
    var buf: [8]CacheKey = undefined;
    var keys = try t.objectKeys(p, &buf);
    try testing.expect(keys.len == 2 and keys[0].eql(&UpdateTest.key(2)) and keys[1].eql(&UpdateTest.key(3)));
    // Resident alternate 0 (copied into a head over fragments): evicted
    // with it, nothing moves.
    const q1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "0123456789", multi, try existingFrom(a, p0, 100), null, two);
    try testing.expect(q1.update.?.rewritten);
    const q = try planUpdate(a, t.first, UpdateTest.key(3), testAlternate(), "third", .{}, try existingFrom(a, q1, 300), null, two);
    try testing.expect(q.update.?.evicted and !q.update.?.moved);
    keys = try t.objectKeys(q, &buf);
    try testing.expect(keys.len == 2 and keys[0].eql(&UpdateTest.key(2)) and keys[1].eql(&UpdateTest.key(3)));
    // max_alts 1 (or 0) evicts nothing: ATS checks max_alts > 1.
    const n = try planUpdate(a, t.first, UpdateTest.key(3), testAlternate(), "third", .{}, try existingFrom(a, p1, 200), null, .{ .max_alts = 1 });
    try testing.expect(!n.update.?.evicted);
    try testing.expectEqual(3, n.update.?.count);
}

test "the stored request's Accept-Encoding is normalized as ATS normalizes it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var alt = testAlternate();
    alt.request.?.fields = &.{ .{ .name = "Host", .value = "example.com" }, .{ .name = "Accept-Encoding", .value = "br" }, .{ .name = "Accept", .value = "*/*" } };
    // normalize_ae 1: gzip if accepted, else no Accept-Encoding at all.
    const n = try normalizeRequest(a, alt, .{});
    try testing.expectEqual(2, n.request.?.fields.len);
    try testing.expectEqualStrings("Accept", n.request.?.fields[1].name);
    alt.request.?.fields = &.{ .{ .name = "Host", .value = "example.com" }, .{ .name = "Accept-Encoding", .value = "br, gzip" } };
    const g = try normalizeRequest(a, alt, .{});
    try testing.expectEqualStrings("gzip", g.request.?.fields[1].value);
}

/// New headers for a header-only update: another Cache-Control, later times.
fn revalidated(fields: []const http.Field) http.Alternate {
    var a = testAlternate();
    a.request_sent_time = 1700000100;
    a.response_received_time = 1700000101;
    a.response.?.fields = fields;
    return a;
}

test "a header-only update keeps the body: a small resident one copied into the new head" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const new = revalidated(&.{.{ .name = "Cache-Control", .value = "max-age=120" }});
    const p = try planHeaderUpdate(a, t.first, UpdateTest.key(2), new, .{}, try existingFrom(a, p0, 100), 0, .{});
    const u = p.update.?;
    try testing.expectEqual(1, p.pieces.len);
    try testing.expectEqual(0, u.index);
    try testing.expectEqual(1, u.count);
    try testing.expectEqual(0, u.replaced.?);
    try testing.expect(u.rewritten and !u.moved and !u.evicted);
    // The body rides in the new head as before, keyed with its own key.
    const h = UpdateTest.head(p);
    try testing.expect(h.key.eql(&UpdateTest.key(1)));
    try testing.expectEqual(5, h.total_len);
    try testing.expectEqualStrings("hello", UpdateTest.headData(p));
    try testing.expectEqual(100, p.pieces[0].update.?.old.offset());
    try testing.expect(p.pieces[0].update.?.moved == null);
    // The alternate: the new headers and times, the old key and size.
    const alts = try http.decodeVector(a, p.pieces[0].bytes[72..][0..h.hlen], .md5, true);
    try testing.expectEqual(1, alts.len);
    try testing.expect(alts[0].object_key.eql(&UpdateTest.key(1)));
    try testing.expectEqual(5, alts[0].object_size);
    try testing.expectEqual(1700000101, alts[0].response_received_time);
    try testing.expectEqualStrings("max-age=120", alts[0].response.?.fields[0].value);
}

test "a header-only update over a resident body at alt_rewrite_max_size moves its entry" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p = try planHeaderUpdate(a, t.first, UpdateTest.key(2), revalidated(&.{}), .{}, try existingFrom(a, p0, 100), 0, .{ .alt_rewrite_max_size = 5 });
    try testing.expect(p.update.?.moved and !p.update.?.rewritten);
    // The vector alone, keyed before the write's earliest key, total_len 0.
    const h = UpdateTest.head(p);
    try testing.expect(h.key.eql(&UpdateTest.key(2).prev()));
    try testing.expectEqual(0, h.total_len);
    try testing.expectEqual(0, UpdateTest.headData(p).len);
    try testing.expect(p.pieces[0].update.?.moved.?.eql(&UpdateTest.key(1)));
}

test "a header-only update of a body in fragments keeps its offsets and writes no data" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "0123456789", multi);
    const ex = try existingFrom(a, p0, 100);
    const p = try planHeaderUpdate(a, t.first, UpdateTest.key(2), revalidated(&.{}), multi, ex, 0, .{});
    try testing.expectEqual(1, p.pieces.len);
    try testing.expect(!p.update.?.moved and !p.update.?.rewritten);
    try testing.expectEqualSlices(u64, ex.alternates[0].frag_offsets, p.alternate.frag_offsets);
    try testing.expect(p.alternate.object_key.eql(&UpdateTest.key(1)));
    try testing.expectEqual(10, p.alternate.object_size);
}

test "a header-only update of one alternate keeps another's resident body" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const two: UpdateOptions = .{ .max_alts = 2 };
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "world", .{}, try existingFrom(a, p0, 100), null, two);
    // Alternate 1's body is resident; alternate 0 gets new headers, at
    // max_alts, and nothing is evicted.
    const p = try planHeaderUpdate(a, t.first, UpdateTest.key(3), revalidated(&.{}), .{}, try existingFrom(a, p1, 200), 0, two);
    const u = p.update.?;
    try testing.expect(u.rewritten and !u.evicted);
    try testing.expectEqual(0, u.index);
    try testing.expectEqual(2, u.count);
    try testing.expect(UpdateTest.head(p).key.eql(&UpdateTest.key(2)));
    try testing.expectEqualStrings("world", UpdateTest.headData(p));
    var buf: [8]CacheKey = undefined;
    const keys = try t.objectKeys(p, &buf);
    try testing.expect(keys[0].eql(&UpdateTest.key(1)) and keys[1].eql(&UpdateTest.key(2)));
}

test "an empty body replacing an alternate keeps its object key" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    var buf: [8]CacheKey = undefined;
    // s, then e (the resident body's entry moves), then e again: e's own
    // resident (empty) body is neither copied nor moved, and the head
    // holds no data, keyed with the write's earliest key.
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "", .{}, try existingFrom(a, p0, 100), null, .{});
    try testing.expect(p1.update.?.moved);
    try testing.expect(UpdateTest.head(p1).key.eql(&UpdateTest.key(2)));
    const p = try planUpdate(a, t.first, UpdateTest.key(3), testAlternate(), "", .{}, try existingFrom(a, p1, 200), 1, .{});
    try testing.expect(!p.update.?.moved and !p.update.?.rewritten);
    try testing.expect(UpdateTest.head(p).key.eql(&UpdateTest.key(3)));
    try testing.expectEqual(0, UpdateTest.headData(p).len);
    var keys = try t.objectKeys(p, &buf);
    try testing.expect(keys[0].eql(&UpdateTest.key(1)) and keys[1].eql(&UpdateTest.key(2)));
    // e, then s (resident), then e again: s's body is copied into the
    // head (`f.update && !total_len`), which keeps its key.
    const q0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "", .{});
    const q1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "hello", .{}, try existingFrom(a, q0, 100), null, .{});
    const q = try planUpdate(a, t.first, UpdateTest.key(3), testAlternate(), "", .{}, try existingFrom(a, q1, 200), 0, .{});
    try testing.expect(q.update.?.rewritten);
    try testing.expect(UpdateTest.head(q).key.eql(&UpdateTest.key(2)));
    try testing.expectEqualStrings("hello", UpdateTest.headData(q));
    keys = try t.objectKeys(q, &buf);
    try testing.expect(keys[0].eql(&UpdateTest.key(1)) and keys[1].eql(&UpdateTest.key(2)));
}

test "new headers for an empty alternate: its head keyed with the earliest key" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "", .{}, try existingFrom(a, p0, 100), null, .{});
    const p = try planHeaderUpdate(a, t.first, UpdateTest.key(3), revalidated(&.{.{ .name = "Content-Length", .value = "0" }}), .{}, try existingFrom(a, p1, 200), 1, .{});
    const u = p.update.?;
    try testing.expect(!u.moved and !u.rewritten);
    try testing.expect(UpdateTest.head(p).key.eql(&UpdateTest.key(3)));
    try testing.expectEqual(0, UpdateTest.headData(p).len);
    try testing.expect(p.alternate.object_key.eql(&UpdateTest.key(2)));
    try testing.expectEqual(0, p.alternate.object_size);
}

test "a header-only update saying the body is empty is refused for an alternate with a body" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const ex = try existingFrom(a, p0, 100);
    try testing.expectError(error.EmptyObject, planHeaderUpdate(a, t.first, UpdateTest.key(2), revalidated(&.{.{ .name = "Content-Length", .value = "0" }}), .{}, ex, 0, .{}));
    try testing.expectError(error.EmptyObject, planHeaderUpdate(a, t.first, UpdateTest.key(2), revalidated(&.{.{ .name = "Content-Length", .value = "x" }}), .{}, ex, 0, .{}));
    var no_content = revalidated(&.{});
    no_content.response.?.status = 204;
    try testing.expectError(error.EmptyObject, planHeaderUpdate(a, t.first, UpdateTest.key(2), no_content, .{}, ex, 0, .{}));
}

test "deleting the last alternate removes the head entry and writes nothing" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p = try planAltDelete(a, t.first, UpdateTest.key(2), .{}, try existingFrom(a, p0, 100), 0, .{});
    try testing.expectEqual(0, p.pieces.len);
    try testing.expectEqual(100, p.remove_head.?.offset());
    try testing.expectEqual(0, p.update.?.count);
    try testing.expectEqual(0, p.update.?.replaced.?);
}

test "deleting the resident alternate: a vector-only head, its body neither moved nor copied" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "world", .{}, try existingFrom(a, p0, 100), null, .{});
    // Alternate 1 ("world", key 2) is resident; it is deleted.
    const p = try planAltDelete(a, t.first, UpdateTest.key(3), .{}, try existingFrom(a, p1, 200), 1, .{});
    const u = p.update.?;
    try testing.expect(p.remove_head == null);
    try testing.expect(!u.moved and !u.rewritten and !u.evicted);
    try testing.expectEqual(1, u.count);
    const h = UpdateTest.head(p);
    try testing.expect(h.key.eql(&UpdateTest.key(3).prev()));
    try testing.expectEqual(0, UpdateTest.headData(p).len);
    try testing.expect(p.pieces[0].update.?.moved == null);
    try testing.expectEqual(200, p.pieces[0].update.?.old.offset());
    var buf: [8]CacheKey = undefined;
    const keys = try t.objectKeys(p, &buf);
    try testing.expectEqual(1, keys.len);
    try testing.expect(keys[0].eql(&UpdateTest.key(1)));
    // The control: the deleted alternate's body copied into the head.
    const c = try planAltDelete(a, t.first, UpdateTest.key(3), .{ .fault = .keep_deleted_resident }, try existingFrom(a, p1, 200), 1, .{});
    try testing.expect(c.update.?.rewritten);
}

test "deleting another alternate keeps the resident body: copied when small, else refiled" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "world", .{}, try existingFrom(a, p0, 100), null, .{});
    const ex = try existingFrom(a, p1, 200);
    const p = try planAltDelete(a, t.first, UpdateTest.key(3), .{}, ex, 0, .{});
    try testing.expect(p.update.?.rewritten and !p.update.?.moved);
    try testing.expect(UpdateTest.head(p).key.eql(&UpdateTest.key(2)));
    try testing.expectEqualStrings("world", UpdateTest.headData(p));
    const m = try planAltDelete(a, t.first, UpdateTest.key(3), .{}, ex, 0, .{ .alt_rewrite_max_size = 5 });
    try testing.expect(m.update.?.moved and !m.update.?.rewritten);
    try testing.expect(m.pieces[0].update.?.moved.?.eql(&UpdateTest.key(2)));
    try testing.expectEqual(0, UpdateTest.headData(m).len);
}

test "an alternate delete still evicts alternate 0 when max_alts or more are left" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "0123456789", multi);
    const p1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "abcdefghij", multi, try existingFrom(a, p0, 100), null, .{});
    const p2 = try planUpdate(a, t.first, UpdateTest.key(3), testAlternate(), "klmnopqrst", multi, try existingFrom(a, p1, 200), null, .{});
    // Three cached; max_alts now 2: deleting alternate 2 leaves two, at
    // max_alts, so alternate 0 goes too (`alternate_index` is
    // CACHE_ALT_REMOVED, below 0).
    const p = try planAltDelete(a, t.first, UpdateTest.key(4), multi, try existingFrom(a, p2, 300), 2, .{ .max_alts = 2 });
    try testing.expect(p.update.?.evicted);
    var buf: [8]CacheKey = undefined;
    const keys = try t.objectKeys(p, &buf);
    try testing.expectEqual(1, keys.len);
    try testing.expect(keys[0].eql(&UpdateTest.key(2)));
}

test "a read's vector rewrite: the alternate dropped, nothing evicted, the old head refiled by its total_len" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "0123456789", multi);
    const p1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "abcdefghij", multi, try existingFrom(a, p0, 100), null, .{});
    const p2 = try planUpdate(a, t.first, UpdateTest.key(3), testAlternate(), "klmnopqrst", multi, try existingFrom(a, p1, 200), null, .{});
    const ex = try existingFrom(a, p2, 300);
    // A vector-only head: no body, but total_len is the last write's size.
    try testing.expect(!ex.doc.singleFragment() and ex.doc.total_len == 10);
    var sdd: dir_fmt.Dir = .empty;
    sdd.setOffset(777);
    const p = try planReadRewrite(a, t.first, UpdateTest.key(9), multi, ex, 0, sdd);
    const u = p.update.?;
    try testing.expect(u.moved and !u.rewritten and !u.evicted);
    try testing.expectEqual(2, u.count);
    try testing.expectEqual(0, u.replaced.?);
    const h = UpdateTest.head(p);
    try testing.expect(h.key.eql(&UpdateTest.key(9)));
    try testing.expectEqual(0, h.total_len);
    try testing.expectEqual(0, UpdateTest.headData(p).len);
    const hu = p.pieces[0].update.?;
    try testing.expectEqual(300, hu.old.offset());
    try testing.expectEqual(777, hu.read.?.offset());
    try testing.expect(hu.moved.?.eql(&ex.doc.key));
    var buf: [8]CacheKey = undefined;
    const keys = try t.objectKeys(p, &buf);
    try testing.expectEqual(2, keys.len);
    try testing.expect(keys[0].eql(&UpdateTest.key(2)) and keys[1].eql(&UpdateTest.key(3)));
    // The control: the writer's test, single_fragment(), refiles nothing.
    const c = try planReadRewrite(a, t.first, UpdateTest.key(9), .{ .target_fragment_size = 72 + 4, .fault = .read_move_single }, ex, 0, sdd);
    try testing.expect(!c.update.?.moved);
    // A head whose total_len is 0 (after a header-only update) refiles nothing.
    var ex0 = ex;
    ex0.doc.total_len = 0;
    try testing.expect(!(try planReadRewrite(a, t.first, UpdateTest.key(9), multi, ex0, 0, sdd)).update.?.moved);
}

test "a read's vector rewrite over a resident body refiles it, copies nothing; the last one removes the head" {
    var t = try UpdateTest.init();
    defer t.arena.deinit();
    const a = t.arena.allocator();
    const p0 = try plan(a, t.first, UpdateTest.key(1), testAlternate(), "hello", .{});
    const p1 = try planUpdate(a, t.first, UpdateTest.key(2), testAlternate(), "0123456789", multi, try existingFrom(a, p0, 100), null, .{});
    const ex = try existingFrom(a, p1, 200);
    // "hello" rides in the head; alternate 1 lost its earliest fragment.
    try testing.expectEqualStrings("hello", ex.data);
    const p = try planReadRewrite(a, t.first, UpdateTest.key(9), multi, ex, 1, ex.entry);
    try testing.expect(p.update.?.moved and !p.update.?.rewritten);
    try testing.expectEqual(0, UpdateTest.headData(p).len);
    try testing.expect(p.pieces[0].update.?.moved.?.eql(&UpdateTest.key(1)));
    try testing.expectEqual(1, p.update.?.count);
    const last = try planReadRewrite(a, t.first, UpdateTest.key(9), .{}, try existingFrom(a, p0, 100), 0, .empty);
    try testing.expectEqual(0, last.pieces.len);
    try testing.expectEqual(100, last.remove_head.?.offset());
}
