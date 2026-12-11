//! Reading an object while `cyclone-d --writable` still stores it: ATS's
//! read while writer. `openReadFromWriter` attaches a read to a writer
//! that has written its first fragment; the read then goes as any other
//! from the writer's earliest key (`openReadStartEarliest`, `begin_read`),
//! and each later fragment it does not find yet is waited for while the
//! writer is still on it (`openReadMain`: `VC_SCHED_WRITER_RETRY`, every
//! 50 ms). The body's length comes from the writer (`vio.nbytes`), the
//! fragments' from their Docs: nothing else of the object is filed yet.
//!
//! The store's side (which writer, whether it is still writing, its
//! buffer written for the read) is behind `Hook`, implemented by
//! `store.zig`.

const std = @import("std");
const Io = std.Io;
const cache_mod = @import("cache.zig");
const Cache = cache_mod.Cache;
const Stripe = @import("stripe.zig").Stripe;
const CacheKey = @import("key.zig").CacheKey;
const dir_mod = @import("dir.zig");
const fmt_doc = @import("format/doc.zig");
const ByteRange = @import("object.zig").ByteRange;

/// What became of a fragment the read did not find.
pub const Wait = enum {
    /// The writer had added it: its buffer is written now, so it is filed.
    ready,
    /// The writer is still on it; waited for (`VC_SCHED_WRITER_RETRY`).
    retry,
    /// The store is over, or failed: the fragment will not come.
    gone,
};

pub const Hook = struct {
    ctx: *anyopaque,
    /// Fragment `index` of the store `owner` of `first_key` in `stripe`
    /// was not found.
    wait: *const fn (ctx: *anyopaque, stripe: *Stripe, first_key: CacheKey, owner: u64, index: u32) Wait,
};

/// The most a Doc can be: `AGG_SIZE`.
const max_doc_len = 4 * 1024 * 1024;

pub const Reader = struct {
    cache: *Cache,
    stripe: *Stripe,
    hook: Hook,
    /// The URL key, and the store being followed.
    first_key: CacheKey,
    owner: u64,
    /// The writer's length for the body (`vio.nbytes`), and the part of
    /// it to send.
    body_len: u64,
    range: ByteRange,
    /// The fragment to load next, or loaded: key and index.
    key: CacheKey,
    index: u32 = 0,
    /// The body offset of the next byte to send or skip.
    pos: u64 = 0,
    /// The loaded Doc (allocated with `cache.gpa`), its data, and the body
    /// offset of that data's first byte.
    doc_buf: []u8 = &.{},
    data: []const u8 = &.{},
    data_start: u64 = 0,
    /// The earliest fragment's entry, held in the preservation table, and
    /// when it was found (to test it again at `close`).
    held: ?dir_mod.Dir = null,
    held_mark: dir_mod.Mark = .{ .cycle = 0 },
    /// The last fragment `fetch` found: its lap.
    mark: dir_mod.Mark = .{ .cycle = 0 },
    /// `f.hit_evacuate`, from the earliest fragment (`openReadStartEarliest`
    /// on this path too), the size the writer's `vio.nbytes`.
    hit_evacuate: bool = false,
    /// As `object.BodyReader`'s: whether ATS would close the read with
    /// `closed > 0`.
    started: bool = false,
    failed: bool = false,

    pub const Error = error{
        /// The store ended without the fragment: cut off or failed.
        Incomplete,
        /// A fragment's Doc does not match: the cache changed.
        FragmentChanged,
        Truncated,
        OutOfMemory,
    } || Io.File.ReadPositionalError;

    pub fn init(cache: *Cache, stripe: *Stripe, hook: Hook, first_key: CacheKey, owner: u64, earliest: CacheKey, body_len: u64, range: ByteRange) Reader {
        return .{ .cache = cache, .stripe = stripe, .hook = hook, .first_key = first_key, .owner = owner, .body_len = body_len, .range = range, .key = earliest };
    }

    /// `openReadStartEarliest` from the writer's earliest key: its Doc read
    /// whole, then `begin_read`, and whether the read hit-evacuates
    /// (`within_hit_evacuate_window`, the size limit against the writer's
    /// length).
    pub fn open(r: *Reader) Error!void {
        const d = try r.fetch();
        const l = r.stripe.live orelse return;
        l.lock.lockUncancelable(l.io);
        defer l.lock.unlock(l.io);
        const t = l.evac orelse return;
        try t.acquire(d, r.key);
        r.held = d;
        r.held_mark = r.mark;
        r.hit_evacuate = t.hitEvacuates(l.dir.header(), d, r.body_len);
    }

    /// `openReadClose`, then `close_read`: the hold released, the Doc
    /// buffer freed.
    ///
    /// Hit evacuation as ATS's read from a writer does it: that read never
    /// sets `first_dir` (`Cache::open_read` goes to `Lwriter` before
    /// `c->first_dir = result`), so it is the cleared `Dir` every new
    /// CacheVC has (`Dir()`, `dir_clear`). `openReadClose` forces it and
    /// the earliest fragment only while `dir_valid(&first_dir)`, which for
    /// offset 0, phase 0 holds in phase 0 (`vol_in_phase_valid`: -1 below
    /// any write position) and never in phase 1 (`vol_out_of_phase_valid`).
    /// So in phase 0 the earliest fragment is forced, and never the
    /// vector; in phase 1 nothing is. The block forced for the cleared
    /// `Dir` is left out: at offset 0 `evac_range` (from offset 1) never
    /// takes it, so it is never done and never freed, and nothing finds
    /// it.
    pub fn close(r: *Reader) void {
        if (r.held) |d| if (r.stripe.live) |l| {
            l.lock.lockUncancelable(l.io);
            defer l.lock.unlock(l.io);
            if (l.evac) |t| {
                const closed_ok = !r.failed and (!r.started or r.pos >= r.range.end);
                const h = l.dir.header();
                if (r.hit_evacuate and closed_ok and h.phase == 0 and dir_mod.stillValidUnder(h, r.stripe.geometry, d, r.held_mark)) {
                    // ATS cannot fail here; a block not made is an
                    // object not evacuated.
                    t.forceHead(d, d.pinned()) catch {};
                }
                t.release(d);
            }
        };
        r.held = null;
        r.hit_evacuate = false;
        if (r.doc_buf.len != 0) r.cache.gpa.free(r.doc_buf);
        r.doc_buf = &.{};
    }

    /// Reads up to `dest.len` bytes of the range, never across a fragment;
    /// 0 at its end. A range not at the start is reached by reading the
    /// body from its start, as ATS's range transform reads a body from a
    /// writer (`is_pread_capable` false).
    pub fn read(r: *Reader, dest: []u8) Error!usize {
        if (r.pos >= r.range.end or dest.len == 0) return 0;
        r.started = true;
        errdefer r.failed = true;
        while (true) {
            const end = r.data_start + r.data.len;
            if (r.pos >= end) {
                r.key = r.key.next();
                r.index += 1;
                r.data_start = end;
                _ = try r.fetch();
                continue;
            }
            if (r.pos < r.range.start) {
                r.pos = @min(r.range.start, end);
                continue;
            }
            const n: usize = @intCast(@min(dest.len, end - r.pos, r.range.end - r.pos));
            const from: usize = @intCast(r.pos - r.data_start);
            @memcpy(dest[0..n], r.data[from..][0..n]);
            r.pos += n;
            return n;
        }
    }

    /// Finds fragment `index` (`key`), waiting for the writer while it is
    /// not filed, and reads its Doc whole, checked after the read as
    /// `handleReadDone` and `openReadReadDone` check it. Returns its entry.
    fn fetch(r: *Reader) Error!dir_mod.Dir {
        var stalls: u32 = 0;
        var last = false;
        while (true) {
            cache_mod.read_fault.at(r.cache.io, if (r.index == 0) .earliest else .fragment);
            var arena: std.heap.ArenaAllocator = .init(r.cache.gpa);
            defer arena.deinit();
            const p = r.cache.probe(arena.allocator(), r.stripe, &r.key) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.FragmentChanged,
            };
            if (p.hit(if (r.index == 0) .earliest else .fragment)) |c| {
                try r.load(c);
                r.mark = c.mark;
                return c.dir;
            }
            switch (r.hook.wait(r.hook.ctx, r.stripe, r.first_key, r.owner, r.index)) {
                .retry => {},
                // Written for this read, yet not found: something else
                // took it.
                .ready => {
                    stalls += 1;
                    if (stalls > 1) return error.FragmentChanged;
                },
                // The store may have filed it and ended since the probe
                // (ATS probes and tests `writer_done` under one lock):
                // looked for once more.
                .gone => {
                    if (last) return error.Incomplete;
                    last = true;
                },
            }
        }
    }

    fn load(r: *Reader, c: cache_mod.Candidate) Error!void {
        const d = c.doc.?;
        const n: usize = @intCast(d.len);
        if (n > max_doc_len) return error.FragmentChanged;
        if (r.doc_buf.len < n) {
            if (r.doc_buf.len != 0) r.cache.gpa.free(r.doc_buf);
            r.doc_buf = &.{};
            r.doc_buf = try r.cache.gpa.alloc(u8, n);
        }
        r.data = &.{};
        const io = r.cache.io;
        const got = try r.stripe.span.file.readPositionalAll(io, r.doc_buf[0..n], c.offset);
        if (cache_mod.read_fault.checks(.body) and !dir_mod.stillValid(r.stripe, c.dir, c.mark)) return error.FragmentChanged;
        if (got != n) return error.Truncated;
        const now = fmt_doc.Doc.decode(r.cache.config.hash_type, r.doc_buf[0..n]);
        const len = now.dataLen();
        // `total_len` is not the body's in a data fragment: the bytes the
        // writer had then.
        if (now.magic != fmt_doc.magic or !now.key.eql(&r.key) or len == 0 or
            r.data_start + len > r.body_len or now.prefixLen() + len > n) return error.FragmentChanged;
        const start: usize = @intCast(now.prefixLen());
        r.data = r.doc_buf[start..][0..@intCast(len)];
    }
};
