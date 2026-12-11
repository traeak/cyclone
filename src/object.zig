//! Whole objects: the head Doc, its alternates, and the chain of fragments
//! holding an alternate's body, followed as `CacheVC::openReadStartHead`,
//! `openReadStartEarliest` and `openReadReadDone` do.
//!
//! Every Doc of an object lives in the stripe its key (`first_key`) picks.
//! The body starts at the alternate's `object_key` (the earliest key) and
//! goes on through `next_CacheKey`, each fragment a Doc whose own `key`
//! matches, until `object_size` bytes are covered. A small object's data can
//! sit in the head Doc itself, when the head's `key` is the object key.

const std = @import("std");
const Io = std.Io;
const CacheKey = @import("key.zig").CacheKey;
const Stripe = @import("stripe.zig").Stripe;
const cache_mod = @import("cache.zig");
const dir_mod = @import("dir.zig");
const Cache = cache_mod.Cache;
const doc_mod = @import("doc.zig");
const fmt_doc = @import("format/doc.zig");
const Doc = doc_mod.Doc;
const http = @import("format/http.zig");

/// ATS fragments are at most a few MB; refuse to read anything claiming more.
const max_fragment_len = 64 * 1024 * 1024;
/// A guard on following a chain through damaged data.
const max_fragments = 1 << 20;
/// Head Docs up to this size are read whole by `openHead`; past it, only
/// their header (the body is read from the span as it is sent).
const head_body_in_memory_max = 64 * 1024;

pub const Head = struct {
    key: CacheKey,
    stripe: *Stripe,
    /// The directory entry and Doc ATS reads for the key.
    entry: cache_mod.Candidate,
    doc: Doc,
    /// The head fragment; header strings point into it. Only its first
    /// `doc.prefixLen()` bytes when the Doc is larger than
    /// `head_body_in_memory_max` and has no checksum.
    fragment: []const u8,
    /// HTTP alternates; empty for a non-HTTP object.
    alternates: []const http.Alternate,
};

/// Finds and reads an object's head Doc and decodes its alternates. Null
/// for a miss. Allocates with `arena`.
pub fn openHead(arena: std.mem.Allocator, cache: *Cache, key: *const CacheKey) !?Head {
    const s = try cache.homeStripe(key);
    if (s.chosen == null) return error.NoUsableDirectory;
    const entry = (try cache.find(s, key, .head)) orelse return null;
    const d = entry.doc.?;
    // A large body stays on the span: BodyReader reads it from there as it
    // is sent, so a connection holds no copy of it. Whole when the checksum
    // is on, which covers the data (`docReport` checks it).
    const prefix_only = d.len > head_body_in_memory_max and d.checksum == fmt_doc.no_checksum;
    const fault = cache_mod.read_fault;
    fault.at(cache.io, .head);
    const read = if (prefix_only)
        doc_mod.readFragmentPrefix(arena, cache.io, s.span.file, cache.config.hash_type, entry.offset, d.prefixLen())
    else
        doc_mod.readFragmentWithin(arena, cache.io, s.span.file, cache.config.hash_type, entry.offset, @min(entry.dir.approxSize(), max_fragment_len));
    const checked = fault.checks(.head) and fault.checks(.head_read);
    const frag = read catch |err| {
        if (checked and !dir_mod.stillValid(s, entry.dir, entry.mark)) return null;
        return err;
    };
    fault.at(cache.io, .head_read);
    // Overwritten since the probe: a miss, as `handleReadDone` makes it.
    if (checked and !dir_mod.stillValid(s, entry.dir, entry.mark)) return null;
    var alts: []const http.Alternate = &.{};
    if (d.doc_type == .http) {
        if (d.hlen == 0) return error.HttpHeadWithoutHeader;
        alts = try doc_mod.alternates(arena, frag, d);
        if (alts.len == 0) return error.NoAlternates;
    }
    return .{ .key = key.*, .stripe = s, .entry = entry, .doc = d, .fragment = frag, .alternates = alts };
}

pub const Fragment = struct {
    index: usize,
    key: CacheKey,
    /// Where the body bytes start in the object.
    body_start: u64,
    /// Body bytes this fragment holds; 0 when missing.
    data_len: u64 = 0,
    /// Byte offset of the Doc in the span; null when the fragment is
    /// missing.
    offset: ?u64 = null,
    approx_size: u64 = 0,
    /// The directory entry and when it was taken, to check after reads.
    dir: ?dir_mod.Dir = null,
    mark: dir_mod.Mark = .{ .cycle = 0 },
    doc: ?Doc = null,
    /// The data is in the head Doc (a single-fragment object).
    in_head: bool = false,
    /// Missing, but a stale entry (one ATS no longer trusts) has the key.
    stale_only: bool = false,
    /// A later fragment whose probe meets a corrupt Doc first
    /// (`Probe.corruptFirst`): ATS's read fails there.
    corrupt: bool = false,
};

pub const Chain = struct {
    /// Index of the alternate, or null for a non-HTTP object.
    alternate: ?usize,
    object_size: u64,
    /// The bytes asked for; the whole object without a range.
    range: ByteRange,
    /// The fragments walked: all of them for the whole object, or those
    /// holding the range.
    fragments: []const Fragment,
    /// Body offset up to which the fragments found hold data, without a
    /// gap, from the first fragment walked.
    covered: u64,
    /// Everything there and consistent: what ATS would serve.
    complete: bool,
    /// Inconsistencies found on the way, in plain words.
    problems: []const []const u8,
    /// The earliest fragment (the body's first Doc, not the head), as
    /// found, whether or not the range starts there: ATS reads it first
    /// (`openReadStartEarliest`) and its reader holds it
    /// (`begin_read`). Null for a body in the head, or when it is missing.
    earliest: ?Fragment = null,
    /// The index of a later fragment, missing or `corrupt`, where ATS's
    /// read of the body fails after reading the earliest one: it removes
    /// the earliest fragment's entry then (`openReadReadDone`, "Document
    /// ... truncated .. clearing").
    read_fails_at: ?usize = null,

    /// Where ATS's answer stops, for a chain whose only fault is a later
    /// fragment missing or corrupt (`read_fails_at`): the body offset
    /// that fragment starts at. ATS answers such a read as a hit, its
    /// earliest fragment read (`openReadStartEarliest`), sends the body
    /// up to that offset and closes the connection when its read fails
    /// there (`openReadReadDone`, Lerror; `tunnel_handler_cache_read`).
    /// Null when the chain is complete or has another fault.
    pub fn cutAt(c: Chain) ?u64 {
        const i = c.read_fails_at orelse return null;
        // That fragment's is the only problem a walk records for it, and
        // it ends the walk.
        if (c.problems.len != 1) return null;
        const last = c.fragments[c.fragments.len - 1];
        if (last.index != i) return null;
        return @max(last.body_start, c.range.start);
    }
};

/// Body bytes `[start, end)`.
pub const ByteRange = struct {
    start: u64,
    end: u64,

    pub fn len(r: ByteRange) u64 {
        return r.end - r.start;
    }
};

/// One HTTP byte range (RFC 9110 14.1.1), before the object size is known.
pub const RangeSpec = union(enum) {
    /// `first-last` (last inclusive), or `first-` (last null).
    span: struct { first: u64, last: ?u64 },
    /// `-n`: the last n bytes.
    suffix: u64,

    /// Parses `[bytes=]first-[last]` or `[bytes=]-suffix`. Only one range.
    pub fn parse(text: []const u8) error{BadRange}!RangeSpec {
        var t = std.mem.trim(u8, text, " \t");
        if (std.ascii.startsWithIgnoreCase(t, "bytes=")) t = std.mem.trim(u8, t["bytes=".len..], " \t");
        const dash = std.mem.indexOfScalar(u8, t, '-') orelse return error.BadRange;
        const a = std.mem.trim(u8, t[0..dash], " \t");
        const b = std.mem.trim(u8, t[dash + 1 ..], " \t");
        if (a.len == 0) return .{ .suffix = try number(b) };
        const first = try number(a);
        if (b.len == 0) return .{ .span = .{ .first = first, .last = null } };
        const last = try number(b);
        if (last < first) return error.BadRange;
        return .{ .span = .{ .first = first, .last = last } };
    }

    fn number(s: []const u8) error{BadRange}!u64 {
        if (s.len == 0) return error.BadRange;
        for (s) |c| if (!std.ascii.isDigit(c)) return error.BadRange;
        return std.fmt.parseInt(u64, s, 10) catch error.BadRange;
    }

    /// The bytes of an object of `size` the range selects; null when it is
    /// unsatisfiable (416).
    pub fn resolve(spec: RangeSpec, size: u64) ?ByteRange {
        switch (spec) {
            .span => |r| {
                if (r.first >= size) return null;
                const last = if (r.last) |l| @min(l, size - 1) else size - 1;
                return .{ .start = r.first, .end = last + 1 };
            },
            .suffix => |n| {
                if (n == 0 or size == 0) return null;
                return .{ .start = size - @min(n, size), .end = size };
            },
        }
    }
};

/// Finds the fragments of alternate `alt` (ignored for a non-HTTP object)
/// that hold `range`, or all of them for a null range. With a range it
/// starts at the fragment the alternate's offset table puts the first byte
/// in, as ATS does for a seek (`CacheVC::openReadMain`), and stops once
/// the last byte is covered.
pub fn chain(arena: std.mem.Allocator, cache: *Cache, head: *const Head, alt: usize, range: ?RangeSpec) !Chain {
    var problems: std.ArrayList([]const u8) = .empty;
    var frags: std.ArrayList(Fragment) = .empty;

    var size: u64 = undefined;
    var key: CacheKey = undefined;
    var frag_offsets: []const u64 = &.{};
    var alternate: ?usize = null;
    if (head.alternates.len != 0) {
        if (alt >= head.alternates.len) return error.NoSuchAlternate;
        const a = head.alternates[alt];
        alternate = alt;
        if (a.object_size < 0) return error.BadObjectSize;
        size = @intCast(a.object_size);
        key = a.object_key;
        frag_offsets = a.frag_offsets;
        // ATS refuses an alternate whose Content-Length disagrees.
        if (a.response) |r| if (r.get("Content-Length")) |cl| {
            const n = std.fmt.parseInt(u64, std.mem.trim(u8, cl, " \t"), 10) catch null;
            if (n == null or n.? != size)
                try problems.append(arena, try std.fmt.allocPrint(arena, "Content-Length {s} is not the object size {d}; ATS refuses this alternate", .{ cl, size }));
        };
    } else {
        // A non-HTTP object: its data follows from the head's own key.
        size = head.doc.total_len;
        key = head.doc.key;
    }
    const want: ByteRange = if (range) |r| r.resolve(size) orelse return error.Unsatisfiable else .{ .start = 0, .end = size };

    var covered: u64 = 0;
    var earliest: ?Fragment = null;
    if (key.eql(&head.doc.key)) {
        // The data is in the head Doc (`if (key == doc->key)`).
        const n = head.doc.dataLen();
        try frags.append(arena, .{
            .index = 0,
            .key = key,
            .body_start = 0,
            .data_len = n,
            .offset = head.entry.offset,
            .approx_size = head.entry.dir.approxSize(),
            .dir = head.entry.dir,
            .mark = head.entry.mark,
            .doc = head.doc,
            .in_head = true,
        });
        covered = n;
        if (n != size) try problems.append(arena, try std.fmt.allocPrint(arena, "the head Doc holds {d} data bytes, not the object size {d}", .{ n, size }));
    } else if (want.len() != 0) {
        // The fragment holding the first byte: one past the last table
        // entry at or before it.
        var i: usize = 0;
        while (i < frag_offsets.len and frag_offsets[i] <= want.start) i += 1;
        var walk = true;
        if (i > 0) {
            // ATS reads the earliest fragment before seeking to a range
            // (`openReadStartHead` goes on to `openReadStartEarliest`;
            // only `openReadMain` handles `seek_to`), so a range read
            // needs it too.
            var arena_probe: std.heap.ArenaAllocator = .init(cache.gpa);
            defer arena_probe.deinit();
            const p = try cache.probe(arena_probe.allocator(), head.stripe, &key);
            if (p.hit(.earliest)) |e| {
                covered = frag_offsets[i - 1];
                earliest = .{ .index = 0, .key = key, .body_start = 0, .offset = e.offset, .approx_size = e.dir.approxSize(), .dir = e.dir, .mark = e.mark, .doc = e.doc, .data_len = e.doc.?.dataLen() };
            } else {
                try frags.append(arena, .{ .index = 0, .key = key, .body_start = 0, .stale_only = p.anyMatch(.fragment) != null });
                try problems.append(arena, try std.fmt.allocPrint(arena, "fragment 0 (key {f}) is missing, and ATS reads it before any range", .{key}));
                walk = false;
            }
        }
        for (0..i) |_| key = key.next();
        while (walk and covered < want.end) : (i += 1) {
            if (i == max_fragments) {
                try problems.append(arena, "over a million fragments; giving up");
                break;
            }
            if (i > 0) {
                if (i - 1 < frag_offsets.len and frag_offsets[i - 1] != covered)
                    try problems.append(arena, try std.fmt.allocPrint(arena, "fragment {d} starts at body offset {d}, but the alternate's table says {d}", .{ i, covered, frag_offsets[i - 1] }));
            }
            var f: Fragment = .{ .index = i, .key = key, .body_start = covered };
            var arena_probe: std.heap.ArenaAllocator = .init(cache.gpa);
            defer arena_probe.deinit();
            const p = try cache.probe(arena_probe.allocator(), head.stripe, &key);
            if (i > 0) if (p.corruptFirst(&key)) |_| {
                f.corrupt = true;
                try frags.append(arena, f);
                try problems.append(arena, try std.fmt.allocPrint(arena, "fragment {d} (key {f}): the first valid entry's Doc is corrupt; ATS's read fails there", .{ i, key }));
                break;
            };
            const found = p.hit(if (i == 0) .earliest else .fragment) orelse {
                f.stale_only = p.anyMatch(.fragment) != null;
                try frags.append(arena, f);
                try problems.append(arena, try std.fmt.allocPrint(arena, "fragment {d} (key {f}) is missing{s}", .{ i, key, if (f.stale_only) "; only a stale entry has it" else "" }));
                break;
            };
            const d = found.doc.?;
            f.offset = found.offset;
            f.approx_size = found.dir.approxSize();
            f.dir = found.dir;
            f.mark = found.mark;
            f.doc = d;
            f.data_len = d.dataLen();
            if (!d.first_key.eql(&head.key))
                try problems.append(arena, try std.fmt.allocPrint(arena, "fragment {d} names another object as its first_key ({f})", .{ i, d.first_key }));
            try frags.append(arena, f);
            covered += f.data_len;
            if (f.data_len == 0) {
                try problems.append(arena, try std.fmt.allocPrint(arena, "fragment {d} holds no data", .{i}));
                break;
            }
            key = key.next();
        }
    }
    if (earliest == null and frags.items.len != 0 and frags.items[0].index == 0 and !frags.items[0].in_head and frags.items[0].offset != null)
        earliest = frags.items[0];
    var read_fails_at: ?usize = null;
    if (earliest != null and frags.items.len != 0) {
        const last = frags.items[frags.items.len - 1];
        if (last.index > 0 and (last.offset == null or last.corrupt)) read_fails_at = last.index;
    }
    if (covered > size) try problems.append(arena, try std.fmt.allocPrint(arena, "the fragments hold {d} bytes, more than the object size {d}", .{ covered, size }));
    if (covered == size and alternate != null and frags.items.len != 0) {
        const last = frags.items[frags.items.len - 1].index;
        if (last != frag_offsets.len)
            try problems.append(arena, try std.fmt.allocPrint(arena, "{d} fragments, but the alternate lists {d} fragment offsets", .{ last + 1, frag_offsets.len }));
    }

    return .{
        .alternate = alternate,
        .object_size = size,
        .range = want,
        .fragments = frags.items,
        .covered = covered,
        .complete = covered >= want.end and problems.items.len == 0,
        .problems = problems.items,
        .earliest = earliest,
        .read_fails_at = read_fails_at,
    };
}

/// A pull source for the chain's range of the body: each `read` fills the
/// caller's buffer from the current fragment, so a transport reads as fast
/// as it can send (or, for HTTP/2, as far as its flow-control window
/// allows). Each fragment's Doc is checked again when reading reaches it.
///
/// On a stripe a writer changes (`cyclone-d --writable`) it reads as ATS's
/// reader does: `open` reads the earliest fragment whole and holds it in
/// the stripe's preservation table (`begin_read`), so that the writer
/// evacuates its fragments ahead of the space it overwrites; each later
/// fragment's entry is looked up again when reading reaches it
/// (`openReadMain` probes each key then), so that one evacuated since is
/// found where it went, and its Doc read whole before any of it is sent;
/// `close` releases the hold (`close_read`).
pub const BodyReader = struct {
    cache: *Cache,
    head: *const Head,
    chain: Chain,
    /// Index into `chain.fragments` of the fragment being read.
    frag: usize = 0,
    /// The next body offset to deliver.
    pos: u64,
    /// The current fragment's Doc has been checked.
    checked: bool = false,
    /// With a writer: the Doc read whole (allocated with `cache.gpa`), and
    /// which fragment of the chain it is (by `Fragment.index`).
    doc_buf: []u8 = &.{},
    doc_len: usize = 0,
    doc_index: ?usize = null,
    /// The earliest fragment's entry, held in the preservation table.
    held: ?dir_mod.Dir = null,
    /// `f.hit_evacuate`: at `close`, the vector and earliest fragment are
    /// forced into the preservation table, if the read was closed as ATS
    /// closes one with `closed > 0`.
    hit_evacuate: bool = false,
    /// A read began, and one failed: ATS's cache read is closed with an
    /// error (`EHTTP_ERROR`, `closed < 0`) when it fails
    /// (`tunnel_handler_cache_read`) or its client goes while it still
    /// produces (`chain_abort_all`); otherwise by `HttpCacheSM::close_read`
    /// (`closed > 0`), after the body or when none was sent.
    started: bool = false,
    failed: bool = false,
    /// With a store: called when a later fragment is gone where reading
    /// reaches it, as ATS's read then removes the earliest fragment's
    /// entry (`openReadReadDone`, "truncated .. clearing").
    on_truncated: ?Truncated = null,

    pub const Truncated = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, stripe: *Stripe, earliest: Fragment) void,
    };

    pub const Error = error{
        /// A fragment is missing (the chain was incomplete): reading
        /// reached it (`Chain.cutAt`).
        Incomplete,
        /// A fragment's Doc no longer matches the chain: the cache changed.
        FragmentChanged,
        Truncated,
    } || Io.File.ReadPositionalError;

    pub fn init(cache: *Cache, head: *const Head, c: Chain) BodyReader {
        return .{ .cache = cache, .head = head, .chain = c, .pos = c.range.start };
    }

    fn live(r: *const BodyReader) ?*Stripe.Live {
        return r.head.stripe.live;
    }

    /// With a writer: `openReadStartEarliest`'s read of the earliest
    /// fragment, checked again after it (`error.FragmentChanged` if the
    /// writer reached it), then `begin_read`. Nothing for a body in the
    /// head, or without a writer.
    pub fn open(r: *BodyReader) (Error || error{OutOfMemory})!void {
        const l = r.live() orelse return;
        const e = r.chain.earliest orelse return;
        try r.load(e, .earliest);
        l.lock.lockUncancelable(l.io);
        defer l.lock.unlock(l.io);
        const t = l.evac orelse return;
        if (!cache_mod.read_fault.unheld) {
            try t.acquire(e.dir.?, e.key);
            r.held = e.dir.?;
        }
        r.hit_evacuate = t.hitEvacuates(l.dir.header(), e.dir.?, r.chain.object_size);
    }

    /// Ends the read: `close_read` (the hold released) and the Doc buffer
    /// freed. Call once, after `open`, whatever happened.
    pub fn close(r: *BodyReader) void {
        if (r.live()) |l| if (r.held != null or r.hit_evacuate) {
            l.lock.lockUncancelable(l.io);
            defer l.lock.unlock(l.io);
            if (l.evac) |t| {
                // `openReadClose`: forced, for a read closed without an
                // error, while both entries are valid; then `close_read`.
                const closed_ok = !r.failed and (!r.started or r.pos >= r.chain.range.end);
                if (r.hit_evacuate and closed_ok) if (r.chain.earliest) |e| {
                    const h = l.dir.header();
                    const g = r.head.stripe.geometry;
                    const first = r.head.entry;
                    if (dir_mod.stillValidUnder(h, g, first.dir, first.mark) and dir_mod.stillValidUnder(h, g, e.dir.?, e.mark)) {
                        // ATS cannot fail here; a block not made is an
                        // object not evacuated.
                        t.forceHead(first.dir, first.dir.pinned()) catch {};
                        t.forceHead(e.dir.?, e.dir.?.pinned()) catch {};
                    }
                };
                if (r.held) |d| t.release(d);
            }
        };
        r.held = null;
        r.hit_evacuate = false;
        if (r.doc_buf.len != 0) r.cache.gpa.free(r.doc_buf);
        r.doc_buf = &.{};
        r.doc_index = null;
    }

    /// Reads fragment `f`'s Doc whole into `doc_buf` and checks it, as
    /// `handleReadDone` and `openReadReadDone` do: the entry still valid,
    /// the Doc's magic, key and data length as found.
    fn load(r: *BodyReader, f: Fragment, point: cache_mod.ReadFault.Point) (Error || error{OutOfMemory})!void {
        const d = f.doc.?;
        const n: usize = @intCast(d.len);
        if (n > max_fragment_len) return error.FragmentChanged;
        if (r.doc_buf.len < n) {
            if (r.doc_buf.len != 0) r.cache.gpa.free(r.doc_buf);
            r.doc_buf = &.{};
            r.doc_buf = try r.cache.gpa.alloc(u8, n);
        }
        r.doc_index = null;
        const io = r.cache.io;
        cache_mod.read_fault.at(io, point);
        const got = try r.head.stripe.span.file.readPositionalAll(io, r.doc_buf[0..n], f.offset.?);
        if (cache_mod.read_fault.checks(point) and !dir_mod.stillValid(r.head.stripe, f.dir.?, f.mark)) return error.FragmentChanged;
        if (got != n) return error.Truncated;
        const now = fmt_doc.Doc.decode(r.cache.config.hash_type, r.doc_buf[0..n]);
        if (cache_mod.read_fault.verifies(point) and (now.magic != fmt_doc.magic or !now.key.eql(&f.key) or now.dataLen() != f.data_len)) return error.FragmentChanged;
        r.doc_len = n;
        r.doc_index = f.index;
    }

    /// With a writer: fragment `f` (not the earliest) found again where
    /// reading reaches it, and read whole. When it is gone (or its first
    /// valid candidate corrupt), ATS's read probes once more and, finding
    /// nothing, fails and removes the earliest fragment's entry
    /// (`openReadReadDone`): `on_truncated`. The same when reading reaches
    /// a fragment the chain found gone already (`locateLive`).
    fn loadLater(r: *BodyReader, f: Fragment) (Error || error{OutOfMemory})!void {
        r.loadLaterOnce(f) catch |err| {
            if (err == error.FragmentChanged) r.truncatedIfGone(f);
            return err;
        };
    }

    fn truncatedIfGone(r: *BodyReader, f: Fragment) void {
        const t = r.on_truncated orelse return;
        const e = r.chain.earliest orelse return;
        var arena_probe: std.heap.ArenaAllocator = .init(r.cache.gpa);
        defer arena_probe.deinit();
        const p = r.cache.probe(arena_probe.allocator(), r.head.stripe, &f.key) catch return;
        if (p.corruptFirst(&f.key) == null and p.hit(.fragment) != null) return;
        t.call(t.ctx, r.head.stripe, e);
    }

    fn loadLaterOnce(r: *BodyReader, f: Fragment) (Error || error{OutOfMemory})!void {
        cache_mod.read_fault.at(r.cache.io, .fragment);
        var arena_probe: std.heap.ArenaAllocator = .init(r.cache.gpa);
        defer arena_probe.deinit();
        const p = r.cache.probe(arena_probe.allocator(), r.head.stripe, &f.key) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FragmentChanged,
        };
        if (p.corruptFirst(&f.key) != null) return error.FragmentChanged;
        const found = p.hit(.fragment) orelse return error.FragmentChanged;
        var now = f;
        now.offset = found.offset;
        now.dir = found.dir;
        now.mark = found.mark;
        now.doc = found.doc;
        if (found.doc.?.dataLen() != f.data_len) return error.FragmentChanged;
        try r.load(now, .body);
    }

    /// Bytes left in the range.
    pub fn remaining(r: *const BodyReader) u64 {
        return r.chain.range.end - r.pos;
    }

    /// Where the next bytes of the range are, without reading them.
    pub const Extent = union(enum) {
        /// In the head fragment `openHead` read.
        memory: []const u8,
        /// On the span, at `offset`.
        span: struct { file: Io.File, offset: u64, len: u64 },
    };

    /// The next bytes of the range, up to `max`, never across a fragment
    /// boundary, and moves past them without reading them; null at the
    /// end. A data fragment's Doc header is checked as `read` checks it,
    /// but bytes read from the span after this are not checked again:
    /// only for a span no writer changes (`cyclone-d` without
    /// `--writable`).
    pub fn next(r: *BodyReader, max: u64) Error!?Extent {
        if (r.pos >= r.chain.range.end or max == 0) return null;
        const at = try r.locate(max);
        r.pos += at.len;
        return at.extent();
    }

    /// Reads up to `dest.len` bytes of the range, never across a fragment
    /// boundary. Returns 0 at the end of the range.
    pub fn read(r: *BodyReader, dest: []u8) (Error || error{OutOfMemory})!usize {
        if (r.pos >= r.chain.range.end or dest.len == 0) return 0;
        r.started = true;
        errdefer r.failed = true;
        const at = try r.locateLive(dest.len);
        const n: usize = @intCast(at.len);
        switch (at.extent()) {
            .memory => |b| @memcpy(dest[0..n], b),
            .span => |e| {
                const io = r.cache.io;
                cache_mod.read_fault.at(io, .body);
                const got = try e.file.readPositionalAll(io, dest[0..n], e.offset);
                // Each read, as `handleReadDone` checks each: the writer
                // may have reached the fragment since it was found.
                const f = r.chain.fragments[r.frag];
                if (cache_mod.read_fault.checks(.body) and !dir_mod.stillValid(r.head.stripe, f.dir.?, f.mark)) return error.FragmentChanged;
                if (got != n) return error.Truncated;
            },
        }
        r.pos += n;
        return n;
    }

    const Located = struct {
        r: *BodyReader,
        /// Offset of the bytes on the span.
        offset: u64,
        len: u64,
        /// The bytes, when in memory (the head fragment, or a Doc read
        /// whole).
        memory: ?[]const u8,

        fn extent(l: Located) Extent {
            if (l.memory) |m| return .{ .memory = m };
            return .{ .span = .{ .file = l.r.head.stripe.span.file, .offset = l.offset, .len = l.len } };
        }
    };

    /// `locate`, but with a writer each data fragment's Doc is read whole
    /// first (the earliest by `open`, later ones found again) and its bytes
    /// given from memory.
    fn locateLive(r: *BodyReader, max: u64) (Error || error{OutOfMemory})!Located {
        if (r.live() == null) return r.locate(max);
        while (r.frag < r.chain.fragments.len) {
            const f = r.chain.fragments[r.frag];
            if (f.offset == null) {
                // A later fragment the chain found gone (`Chain.cutAt`;
                // its `data_len` is 0, so before the test below): ATS's
                // read probes for it when reading reaches it, and fails
                // there (`openReadReadDone`).
                if (f.index > 0 and r.pos >= f.body_start) r.truncatedIfGone(f);
                return error.Incomplete;
            }
            if (r.pos >= f.body_start + f.data_len) {
                r.frag += 1;
                continue;
            }
            if (f.in_head) return r.locate(max);
            if (r.pos < f.body_start) return error.Incomplete; // a gap
            if (r.doc_index != f.index) {
                if (f.index == 0) try r.load(f, .earliest) else try r.loadLater(f);
            }
            const end = @min(f.body_start + f.data_len, r.chain.range.end);
            const n = @min(max, end - r.pos);
            const start = f.doc.?.prefixLen() + (r.pos - f.body_start);
            return .{ .r = r, .offset = 0, .len = n, .memory = r.doc_buf[@intCast(start)..][0..@intCast(n)] };
        }
        return error.Incomplete;
    }

    /// The next bytes at `pos`, up to `max`, in the fragment `frag` is
    /// moved to; a data fragment's Doc header checked once.
    fn locate(r: *BodyReader, max: u64) Error!Located {
        while (r.frag < r.chain.fragments.len) {
            const f = r.chain.fragments[r.frag];
            if (r.pos >= f.body_start + f.data_len) {
                r.frag += 1;
                r.checked = false;
                continue;
            }
            const off = f.offset orelse return error.Incomplete;
            if (r.pos < f.body_start) return error.Incomplete; // a gap
            const end = @min(f.body_start + f.data_len, r.chain.range.end);
            const n = @min(max, end - r.pos);
            const within = r.pos - f.body_start;
            const start = f.doc.?.prefixLen() + within;
            // A head whose body `openHead` left on the span has its Doc
            // checked already.
            if (f.in_head and start + n <= r.head.fragment.len)
                return .{ .r = r, .offset = off + start, .len = n, .memory = r.head.fragment[@intCast(start)..][0..@intCast(n)] };
            if (!f.in_head and !r.checked) {
                const d = try doc_mod.readHeader(r.cache.io, r.head.stripe.span.file, r.cache.config.hash_type, off);
                if (d.magic != fmt_doc.magic or !d.key.eql(&f.key) or d.dataLen() != f.data_len) return error.FragmentChanged;
                r.checked = true;
            }
            return .{ .r = r, .offset = off + start, .len = n, .memory = null };
        }
        return error.Incomplete;
    }
};

/// Writes the chain's range of the body. Returns the number of bytes
/// written; less than the range's length when fragments are missing.
pub fn writeBody(cache: *Cache, head: *const Head, c: Chain, w: *Io.Writer) !u64 {
    var body: BodyReader = .init(cache, head, c);
    var written: u64 = 0;
    while (true) {
        const dest = try w.writableSliceGreedy(1);
        const n = body.read(dest) catch |err| switch (err) {
            error.Incomplete => return written,
            else => |e| return e,
        };
        if (n == 0) return written;
        w.advance(n);
        written += n;
    }
}

test "byte ranges resolve as RFC 9110 says" {
    const t = std.testing;
    const size = 1000;
    try t.expectEqual(ByteRange{ .start = 0, .end = 500 }, (try RangeSpec.parse("bytes=0-499")).resolve(size).?);
    try t.expectEqual(ByteRange{ .start = 500, .end = 1000 }, (try RangeSpec.parse("500-")).resolve(size).?);
    try t.expectEqual(ByteRange{ .start = 900, .end = 1000 }, (try RangeSpec.parse("-100")).resolve(size).?);
    try t.expectEqual(ByteRange{ .start = 0, .end = 1000 }, (try RangeSpec.parse("-5000")).resolve(size).?);
    try t.expectEqual(ByteRange{ .start = 990, .end = 1000 }, (try RangeSpec.parse("990-5000")).resolve(size).?);
    try t.expectEqual(@as(?ByteRange, null), (try RangeSpec.parse("1000-")).resolve(size));
    try t.expectEqual(@as(?ByteRange, null), (try RangeSpec.parse("-0")).resolve(size));
    try t.expectEqual(@as(?ByteRange, null), (try RangeSpec.parse("0-")).resolve(0));
    try t.expectError(error.BadRange, RangeSpec.parse("5-4"));
    try t.expectError(error.BadRange, RangeSpec.parse("1-2,5-6"));
    try t.expectError(error.BadRange, RangeSpec.parse("x-"));
    try t.expectError(error.BadRange, RangeSpec.parse("-"));
}

test "a chain is cut short only at a later fragment, its only fault" {
    const t = std.testing;
    const k: CacheKey = undefined;
    const frags = [_]Fragment{
        .{ .index = 0, .key = k, .body_start = 0, .offset = 4096, .data_len = 100 },
        .{ .index = 1, .key = k, .body_start = 100 },
    };
    var c: Chain = .{ .alternate = 0, .object_size = 300, .range = .{ .start = 0, .end = 300 }, .fragments = &frags, .covered = 100, .complete = false, .problems = &.{"fragment 1 is missing"}, .earliest = frags[0], .read_fails_at = 1 };
    try t.expectEqual(@as(?u64, 100), c.cutAt());
    // A range starting past the fragment's start: nothing before it sent.
    c.range.start = 150;
    try t.expectEqual(@as(?u64, 150), c.cutAt());
    c.range.start = 0;
    // Another fault too: not answered.
    c.problems = &.{ "fragment 1 names another object", "fragment 1 is missing" };
    try t.expectEqual(@as(?u64, null), c.cutAt());
    // The earliest fragment missing: ATS does not answer from the cache.
    c.problems = &.{"fragment 0 is missing"};
    c.read_fails_at = null;
    try t.expectEqual(@as(?u64, null), c.cutAt());
}
