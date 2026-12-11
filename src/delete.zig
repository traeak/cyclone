//! Deleting objects from a cache, as ATS's `Cache::remove` does
//! (`CacheVC::removeEvent` in CacheVC.cc): probe the key's bucket, and
//! remove the valid entry whose Doc has the key as its `first_key` (the
//! object's head). The object's other fragments keep their entries, as
//! after ATS's own remove: nothing can reach them without the head, and
//! the cyclone buffer reclaims them in time.
//!
//! ATS removes one entry per call. Here every valid head entry for the key
//! is removed, as repeating ATS's remove until it misses would. Entries ATS
//! no longer trusts (`dir_valid`) are left, as ATS leaves them to its next
//! probe or cleanup.
//!
//! Changes collect in a `Directory` per stripe; nothing is written until
//! the caller syncs them (see `dir_edit.zig`).

const std = @import("std");
const Io = std.Io;
const CacheKey = @import("key.zig").CacheKey;
const Cache = @import("cache.zig").Cache;
const Stripe = @import("stripe.zig").Stripe;
const dir_mod = @import("dir.zig");
const Directory = @import("dir_edit.zig").Directory;
const Probe = @import("cache.zig").Probe;

pub const Removed = struct {
    /// Entry index within the segment.
    index: u16,
    /// Byte offset in the span of the Doc it pointed at.
    offset: u64,
};

pub const Result = struct {
    span_index: usize,
    block_index: usize,
    removed: []const Removed,
    /// Entries for the key that ATS no longer trusts: left as they are.
    stale: usize,
};

pub const Deleter = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cache: *Cache,
    /// The directories changed so far, by stripe. Each is allocated on its
    /// own, so pointers to it stay valid as the map grows.
    dirs: std.AutoArrayHashMapUnmanaged(*Stripe, *Directory) = .empty,

    pub fn deinit(self: *Deleter) void {
        for (self.dirs.values()) |d| {
            d.deinit(self.gpa);
            self.gpa.destroy(d);
        }
        self.dirs.deinit(self.gpa);
        self.* = undefined;
    }

    /// Removes `key`'s head entries from its stripe's directory in memory.
    pub fn delete(self: *Deleter, arena: std.mem.Allocator, key: *const CacheKey) !Result {
        const ref = self.cache.home(key);
        const s = try self.cache.stripe(ref.span_index, ref.block_index);
        const probe = try self.cache.probe(arena, s, key);
        if (probe.chain_error != null) return error.CorruptChain;
        // The directory is read only when there is something to remove.
        const r = if (removable(probe)) try removeHeads(arena, try self.directory(s), probe) else Removal{ .stale = staleHeads(probe) };
        return .{ .span_index = ref.span_index, .block_index = ref.block_index, .removed = r.removed, .stale = r.stale };
    }

    /// The directory of `s` being changed, read from the span the first time.
    /// (`cyclone-d --writable` removes from its live directory instead:
    /// `Store.delete`.)
    pub fn directory(self: *Deleter, s: *Stripe) !*Directory {
        if (self.dirs.get(s)) |d| return d;
        // Not a directory sized with another avg_obj_size: written back,
        // it would clear every segment (`dir.geometryConfirmed`).
        if (try dir_mod.geometryConfirmed(self.gpa, self.io, s, self.cache.config.hash_type) == false) return error.GeometryMismatch;
        const d = try self.gpa.create(Directory);
        errdefer self.gpa.destroy(d);
        d.* = try Directory.read(self.gpa, self.io, s);
        errdefer d.deinit(self.gpa);
        if (d.cleared_segments != 0) std.debug.print("cyc: warning: stripe {s} {d}:{d}: cleared {d} of {d} directory segments with corrupt links or offsets, as ATS does when it loads them\n", .{ s.span.path, s.block.offset, s.block.len, d.cleared_segments, s.geometry.segments });
        try self.dirs.put(self.gpa, s, d);
        return d;
    }
};

pub const Removal = struct {
    removed: []const Removed = &.{},
    stale: usize = 0,
};

/// Removes from `d` every valid entry of `probe` whose Doc has the key as
/// its `first_key` (`CacheVC::removeEvent`: the Doc read, then
/// `Directory::remove` by the entry's offset). `probe` must be of `d`'s
/// directory as it is: nothing may change it in between.
pub fn removeHeads(arena: std.mem.Allocator, d: *Directory, probe: Probe) !Removal {
    var removed: std.ArrayList(Removed) = .empty;
    for (probe.candidates) |c| {
        if (c.verdict != .first_key or !c.valid) continue;
        if (try d.remove(probe.slot, c.dir.offset())) try removed.append(arena, .{ .index = c.index, .offset = c.offset });
    }
    return .{ .removed = removed.items, .stale = staleHeads(probe) };
}

fn removable(probe: Probe) bool {
    for (probe.candidates) |c| if (c.verdict == .first_key and c.valid) return true;
    return false;
}

/// Head entries for the key ATS no longer trusts (`dir_valid`): left.
fn staleHeads(probe: Probe) usize {
    var n: usize = 0;
    for (probe.candidates) |c| {
        if (c.verdict == .first_key and !c.valid) n += 1;
    }
    return n;
}
