//! cyc-delete: remove objects from a cache, as ATS's own remove does.

const std = @import("std");
const Io = std.Io;
const cyclone = @import("cyclone");
const cli = cyclone.cli;
const Directory = cyclone.dir_edit.Directory;
const http = cyclone.format.http;
const insert = cyclone.insert;

const usage =
    \\usage: cyc-delete --span PATH... [options] KEY|URL...
    \\       cyc-delete --span PATH... [options] -        (keys or URLs from stdin)
    \\
    \\Remove objects from an ATS cache, as ATS's own remove does: each object's
    \\head entry (the one whose Doc has the key as first_key) is deleted from
    \\its stripe's directory. The object's data stays on disk, unreachable,
    \\until the cyclone buffer overwrites it.
    \\
    \\ATS MUST NOT BE RUNNING. This writes to the spans: each stripe with
    \\deletions gets its directory written to its other copy with the next sync
    \\serial, as ATS's shutdown sync does, so the copy in use stays intact until
    \\the new one is complete. It refuses to write a span another process has
    \\open.
    \\
    \\Output is one line per input:
    \\  KEY  STRIPE  removed N|not-found|error: ...  [URL]
    \\then one line per stripe written.
    \\
    \\With --alternate, each input is a cache-key URL, and only the alternate
    \\that a GET with the --request-header fields selects is deleted, as ATS
    \\deletes the one it read when a revalidation's answer may not be cached:
    \\the alternate leaves the vector, and a new head Doc with the rest is
    \\written at the write position (a resident body of another alternate
    \\carried along, as after a header-only update). Deleting the last one
    \\removes the head entry and writes nothing. Refused: a URL not cached, a
    \\request that selects no alternate. Output then:
    \\  KEY  STRIPE  alternate I deleted: N left[, ...]|... URL
    \\
    \\With --read, each input is a cache-key URL, and what ATS's read of it
    \\does when the alternate the request selects has lost its first data
    \\fragment is done: the alternate leaves the vector, and a new head Doc
    \\with the rest is written (openReadStartEarliest's \"rewrite the
    \\vector\"). Nothing is evicted and no body copied into it; when the old
    \\head Doc's total_len is above 0, its entry is copied to its own key.
    \\Dropping the last one removes the head entry and writes nothing. ATS
    \\then selects again from what is left, and reads from the start, which
    \\may drop another: run it again for that. Output then:
    \\  KEY  STRIPE  alternate I dropped: N left[, ...]|alternate I whole: nothing written|... URL
    \\
    \\A head Doc written with --alternate or --read may overwrite pinned
    \\objects (cache.config pin-in-cache): with --permit-pinning 1 they are
    \\evacuated ahead of the write, as ATS evacuates them when its
    \\proxy.config.cache.permit.pinning is 1; with 0 they are written over, as
    \\ATS's are. Without it, a write that would reach one is refused.
    \\
    \\options:
    \\
++ cli.Common.help ++
    \\  --volumes N,M,...   volumes of the host record, in order (as for cyc-lookup)
    \\  --dry-run           show what would be removed and written; write nothing
    \\  --shm-prefix NAME   proxy.config.cache.shm.name_prefix, to look for ATS's
    \\                      shared-memory directories (default: ats)
    \\  --alternate         delete one alternate (see above)
    \\  --read              drop the alternate a read finds without its first
    \\                      fragment (see above)
    \\  --request-header 'NAME: VALUE'
    \\                      with --alternate or --read: a field of the request
    \\                      that selects it (repeatable)
    \\  --time T            with --alternate or --read: the time (Unix seconds)
    \\                      selection ages alternates at (default: now)
    \\  --max-alts N        proxy.config.cache.limits.http.max_alts (default 5)
    \\  --alt-rewrite-max-size N
    \\                      proxy.config.cache.alt_rewrite_max_size (default 4096)
    \\  --permit-pinning 0|1
    \\                      with --alternate or --read: proxy.config.cache.permit.pinning
    \\                      of the ATS that runs on the cache (see above)
    \\  --head-key KEY      with --alternate or --read and one URL: the new head
    \\                      Doc's key (default: random, as ATS's)
    \\
    \\Exit status: 0 when every input was handled (removed or not found), 1 when
    \\any failed, 2 on a usage error or when nothing could be written.
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var common: cli.Common = .{};
    var volumes: ?[]const i32 = null;
    var dry_run = false;
    var pinning: insert.Pinning = .unknown;
    var shm_prefix: []const u8 = "ats";
    var inputs: std.ArrayList([]const u8) = .empty;
    var alternate = false;
    var req_fields: std.ArrayList(http.Field) = .empty;
    var when: ?i64 = null;
    var update: insert.UpdateOptions = .{};
    var read = false;
    var head_key: ?cyclone.CacheKey = null;

    var it: cli.ArgIterator = .init(args);
    var from_stdin = false;
    while (it.next()) |arg| {
        if (cli.isHelp(arg)) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (try common.parse(arena, arg, &it)) {
            continue;
        } else if (std.mem.eql(u8, arg, "--volumes")) {
            volumes = try cli.parseVolumes(arena, it.value(arg));
        } else if (std.mem.eql(u8, arg, "--permit-pinning")) {
            pinning = cli.parsePinning(it.value(arg));
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--shm-prefix")) {
            shm_prefix = it.value(arg);
        } else if (std.mem.eql(u8, arg, "--alternate")) {
            alternate = true;
        } else if (std.mem.eql(u8, arg, "--read")) {
            read = true;
        } else if (std.mem.eql(u8, arg, "--request-header")) {
            const text = it.value(arg);
            const colon = std.mem.indexOfScalar(u8, text, ':') orelse cli.fatal("--request-header: expected 'NAME: VALUE'", .{});
            try req_fields.append(arena, .{ .name = std.mem.trim(u8, text[0..colon], " \t"), .value = std.mem.trim(u8, text[colon + 1 ..], " \t") });
        } else if (std.mem.eql(u8, arg, "--time")) {
            when = std.fmt.parseInt(i64, it.value(arg), 10) catch cli.fatal("--time: not a number", .{});
        } else if (std.mem.eql(u8, arg, "--max-alts")) {
            update.max_alts = std.fmt.parseInt(u32, it.value(arg), 10) catch cli.fatal("--max-alts: not a number", .{});
        } else if (std.mem.eql(u8, arg, "--alt-rewrite-max-size")) {
            update.alt_rewrite_max_size = std.fmt.parseInt(u32, it.value(arg), 10) catch cli.fatal("--alt-rewrite-max-size: not a number", .{});
        } else if (std.mem.eql(u8, arg, "--head-key")) {
            head_key = cyclone.CacheKey.parseHex(.md5, it.value(arg)) catch cli.fatal("--head-key: not a 32-digit hex key", .{});
        } else if (std.mem.eql(u8, arg, "-")) {
            from_stdin = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            cli.fatal("unknown option '{s}'\n\n{s}", .{ arg, usage });
        } else {
            try inputs.append(arena, arg);
        }
    }
    if (common.spans.items.len == 0) cli.fatal("no --span given\n\n{s}", .{usage});
    if (inputs.items.len == 0 and !from_stdin) cli.fatal("nothing to delete\n\n{s}", .{usage});
    if (from_stdin) {
        var in_buf: [16 * 1024]u8 = undefined;
        var in_file: Io.File.Reader = .init(.stdin(), io, &in_buf);
        while (try in_file.interface.takeDelimiter('\n')) |line| {
            const text = std.mem.trim(u8, line, " \t\r");
            if (text.len != 0) try inputs.append(arena, try arena.dupe(u8, text));
        }
    }

    if (alternate and read) cli.fatal("--alternate and --read: give one", .{});
    if (!alternate and !read and (req_fields.items.len != 0 or when != null or head_key != null))
        cli.fatal("--request-header, --time and --head-key are for --alternate and --read", .{});
    if (head_key != null and (from_stdin or inputs.items.len != 1)) cli.fatal("--head-key needs exactly one URL", .{});
    if ((alternate or read) and common.hash_type != .md5) cli.fatal("--alternate, --read: only MD5 cache keys are supported", .{});

    var out_buf: [8192]u8 = undefined;
    var out_file: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_file.interface;

    if (!dry_run) try cyclone.offline.checkSafe(arena, io, common.spans.items, shm_prefix, "deleting", "deletions");

    const spans = try arena.alloc(cyclone.Span, common.spans.items.len);
    for (common.spans.items, spans) |arg, *s| {
        s.* = cyclone.Span.open(gpa, io, arg.path, .{ .seed = arg.seed, .skip = arg.skip }) catch |err|
            cli.fatal("{s}: {s}", .{ arg.path, @errorName(err) });
    }
    defer for (spans) |*s| s.close(gpa, io);
    // Writing starts from the directory on disk, as ATS will.
    if (common.recover) cli.fatal("--recover is for the tools that only read", .{});
    var cache = cyclone.Cache.init(gpa, io, spans, common.cacheConfig(volumes)) catch |err| switch (err) {
        error.NoStripes => cli.fatal("no stripes{s}", .{if (volumes != null) " in the given --volumes" else ""}),
        else => return err,
    };
    defer cache.deinit();

    var deleter: cyclone.delete.Deleter = .{ .gpa = gpa, .io = io, .cache = &cache };
    defer deleter.deinit();

    if (alternate or read) {
        var fault: insert.Fault = .none;
        // Only for the negative controls of tools/fixture/check-revalidate.sh.
        if (init.environ_map.get("CYCLONE_INSERT_FAULT")) |f| {
            fault = std.meta.stringToEnum(insert.Fault, f) orelse cli.fatal("CYCLONE_INSERT_FAULT: unknown fault '{s}'", .{f});
            std.debug.print("cyc: warning: CYCLONE_INSERT_FAULT={s}: writing a broken cache on purpose\n", .{f});
        }
        const so: insert.StoreOptions = .{ .update = update, .now = when orelse Io.Clock.real.now(io).toSeconds() };
        const failed = try deleteAlternates(gpa, io, arena, &cache, &deleter, spans, inputs.items, req_fields.items, head_key, read, .{ .fault = fault, .pinning = pinning }, so, dry_run, out);
        try out.flush();
        if (failed) std.process.exit(1);
        return;
    }

    var failed = false;
    for (inputs.items) |text| {
        const key = cli.parseKeyOrUrl(common.hash_type, text) catch {
            try out.print("-\t-\terror: not a key, and not a URL that parses\t{s}\n", .{text});
            failed = true;
            continue;
        };
        const r = deleter.delete(arena, &key) catch |err| {
            const ref = cache.home(&key);
            try out.print("{f}\t{d}:{d}\terror: {s}", .{ key, ref.span_index, ref.block_index, switch (err) {
                error.NoUsableDirectory => "the stripe has no usable directory",
                error.GeometryMismatch => "the stripe's entries are not where their keys put them with this --avg-obj-size (see cyc-doc stripe): not written",
                error.CorruptChain => "the key's directory bucket is corrupt; nothing removed",
                else => @errorName(err),
            } });
            try printUrl(out, &key, text);
            failed = true;
            continue;
        };
        try out.print("{f}\t{d}:{d}\t", .{ key, r.span_index, r.block_index });
        if (r.removed.len == 0) try out.writeAll("not-found") else try out.print("removed {d}", .{r.removed.len});
        if (r.stale != 0) try out.print(" ({d} stale left)", .{r.stale});
        try printUrl(out, &key, text);
    }

    // Every stripe's target copy is checked before anything is written.
    const dirs = deleter.dirs.values();
    const stripes = deleter.dirs.keys();
    const targets = try arena.alloc(cyclone.format.stripe.Copy, dirs.len);
    for (dirs, stripes, targets) |d, s, *t| {
        if (d.deleted == 0) continue;
        t.* = d.syncTarget() catch cli.fatal("stripe {d}:{d}: copy {t} is in use with sync serial {d}, so the next sync would overwrite it; not writing anything", .{
            spanIndex(spans, s.span), s.block_index, d.source, d.header().sync_serial,
        });
    }

    for (dirs, stripes, targets) |d, s, target| {
        if (d.deleted == 0) continue;
        const si = spanIndex(spans, s.span);
        const old = d.header().sync_serial;
        try out.print("stripe {d}:{d}\t{d} entries removed\tcopy {t} (serial {d}) -> copy {t} (serial {d})", .{
            si, s.block_index, d.deleted, d.source, old, target, old +% 1,
        });
        if (dry_run) {
            try out.writeAll("\tdry run: not written\n");
            continue;
        }
        try out.flush();
        d.prepareSync();
        cyclone.offline.writeCopy(io, s.span.path, d, target) catch |err|
            cli.fatal("\n{s}: writing the directory: {s}; copy {t} is still intact", .{ s.span.path, @errorName(err), d.source });
        cyclone.offline.verify(gpa, io, s, d, target) catch |err|
            cli.fatal("\n{s}: the directory written does not read back: {s}", .{ s.span.path, @errorName(err) });
        try out.writeAll("\twritten\n");
    }
    try out.flush();
    if (failed) std.process.exit(1);
}

/// `--alternate`: every URL's alternate planned first (a refusal changes
/// nothing), then the head entries removed and the new heads written, then
/// the directories. Returns whether any URL was refused.
/// --alternate, or with `read` --read.
fn deleteAlternates(gpa: std.mem.Allocator, io: Io, arena: std.mem.Allocator, cache: *cyclone.Cache, deleter: *cyclone.delete.Deleter, spans: []const cyclone.Span, urls: []const []const u8, extra: []const http.Field, head_key: ?cyclone.CacheKey, read: bool, opts: insert.Options, so: insert.StoreOptions, dry_run: bool, out: *Io.Writer) !bool {
    var writer: insert.Writer = .{ .gpa = gpa, .io = io, .opts = opts };
    defer writer.deinit();
    const Planned = struct { key: cyclone.CacheKey, stripe: *cyclone.Stripe, plan: ?insert.Plan, selected: usize, refused: ?[]const u8 };
    const planned = try arena.alloc(Planned, urls.len);
    for (urls, planned, 0..) |text, *p, i| {
        const key = cyclone.url.cacheKey(text, .md5, .{}) catch cli.fatal("{s}: not a URL that parses", .{text});
        for (planned[0..i]) |prev| if (prev.key.eql(&key)) cli.fatal("{s}: given twice", .{text});
        const ref = cache.home(&key);
        const s = try cache.stripe(ref.span_index, ref.block_index);
        p.* = .{ .key = key, .stripe = s, .plan = null, .selected = 0, .refused = null };
        // `update_document_key`: a vector written alone after a write is
        // keyed with the key before the write's earliest key; after a read,
        // at random.
        const hk = head_key orelse if (read) insert.randomHeadKey(io, key) else insert.randomEarliestKey(io, key).prev();
        p.refused = planOne(arena, cache, deleter, &writer, s, key, text, extra, hk, read, opts, so, p) catch |err| switch (err) {
            error.NotCached => "not cached",
            error.NoAlternate => "the request selects none of the cached alternates",
            error.BadVector => "the cached object's head Doc has no alternates that decode (ATS fails such a write)",
            error.RunTooLong => "more than the stripe holds less 20 MB in this run (ATS's recovery would clear the run's start)",
            error.PinnedInRange => "a pinned object is in the space this would overwrite; say whether ATS permits pinning (--permit-pinning 1: evacuate it, as ATS does; 0: write over it, as ATS does)",
            error.WouldOverwriteCopyInUse => "the stripe's next sync would overwrite the directory copy in use",
            error.NoUsableDirectory => "the stripe has no usable directory",
            error.GeometryMismatch => "the stripe's entries are not where their keys put them with this --avg-obj-size (see cyc-doc stripe): not written",
            error.CorruptChain => "the key's directory bucket is corrupt",
            else => return err,
        };
    }
    var failed = false;
    for (urls, planned) |text, p| {
        try out.print("{f}\t{d}:{d}\t", .{ p.key, spanIndex(spans, p.stripe.span), p.stripe.block_index });
        if (p.refused) |why| {
            failed = true;
            try out.print("refused: {s}\t{s}\n", .{ why, text });
            continue;
        }
        const plan = p.plan orelse {
            try out.print("alternate {d} whole: nothing written\t{s}\n", .{ p.selected, text });
            continue;
        };
        const u = plan.update.?;
        const verb = if (read) (if (dry_run) "would be dropped" else "dropped") else if (dry_run) "would be deleted" else "deleted";
        try out.print("alternate {d} {s}: {d} left", .{ u.replaced.?, verb, u.count });
        if (plan.remove_head != null) try out.writeAll(", head entry removed");
        if (u.evicted) try out.writeAll(" (alternate 0 evicted)");
        if (u.moved) try out.writeAll(if (read) ", old head refiled" else ", resident body refiled");
        if (u.rewritten) try out.writeAll(", resident body rewritten");
        try out.print("\t{s}\n", .{text});
    }
    if (dry_run) return failed;

    for (planned) |p| if (p.plan) |plan| {
        const d = try deleter.directory(p.stripe);
        if (plan.remove_head) |e| {
            const g = p.stripe.geometry;
            _ = d.remove(cyclone.format.dir.Slot.of(&p.key, g.segments, g.buckets), e.offset()) catch cli.fatal("the directory segment is corrupt; nothing was written", .{});
        } else {
            const w = try writer.begin(p.stripe, d);
            for (plan.pieces) |piece| try writer.add(w, piece);
        }
    };
    writer.finish() catch |err| cli.fatal("writing Docs: {s}; no directory was written, so ATS starts from the old one", .{@errorName(err)});

    const dirs = deleter.dirs.values();
    const stripes = deleter.dirs.keys();
    for (dirs, stripes) |d, s| {
        if (d.deleted == 0 and d.inserted == 0 and d.overwritten == 0 and d.cleaned == 0) continue;
        const si = spanIndex(spans, s.span);
        const target = d.syncTarget() catch cli.fatal("stripe {d}:{d}: the next sync would overwrite the copy in use", .{ si, s.block_index });
        const old = d.header().sync_serial;
        try out.print("stripe {d}:{d}\t{d} entries inserted, {d} overwritten, {d} removed, {d} stale cleaned", .{ si, s.block_index, d.inserted, d.overwritten, d.deleted, d.cleaned });
        if (writer.stripes.get(s)) |w| if (w.evac) |t| try cli.printEvacuation(out, t.stats);
        try out.print("\tcopy {t} (serial {d}) -> copy {t} (serial {d})", .{ d.source, old, target, old +% 1 });
        try out.flush();
        d.prepareSync();
        cyclone.offline.writeCopy(io, s.span.path, d, target) catch |err|
            cli.fatal("\n{s}: writing the directory: {s}; copy {t} is still intact", .{ s.span.path, @errorName(err), d.source });
        cyclone.offline.verify(gpa, io, s, d, target) catch |err|
            cli.fatal("\n{s}: the directory written does not read back: {s}", .{ s.span.path, @errorName(err) });
        try out.writeAll("\twritten\n");
    }
    return failed;
}

fn planOne(arena: std.mem.Allocator, cache: *cyclone.Cache, deleter: *cyclone.delete.Deleter, writer: *insert.Writer, s: *cyclone.Stripe, key: cyclone.CacheKey, text: []const u8, extra: []const http.Field, head_key: cyclone.CacheKey, read: bool, opts: insert.Options, so: insert.StoreOptions, p: anytype) !?[]const u8 {
    if (s.chosen == null) return error.NoUsableDirectory;
    const probe = try cache.probe(arena, s, &key);
    if (probe.chain_error != null) return error.CorruptChain;
    const request = try cyclone.response.requestFields(arena, text, extra);
    if (read) {
        const r = try insert.planReadRewriteSelected(arena, cache, s, probe, key, head_key, request, opts, so);
        p.selected = r.selected;
        const plan = r.plan orelse return null;
        if (plan.pieces.len != 0) try writer.reserve(s, try deleter.directory(s), plan.pieces);
        p.plan = plan;
        return null;
    }
    const plan = try insert.planAltDeleteSelected(arena, cache, s, probe, key, head_key.next(), request, opts, so);
    if (plan.pieces.len != 0) try writer.reserve(s, try deleter.directory(s), plan.pieces);
    p.plan = plan;
    return null;
}

fn printUrl(out: *Io.Writer, key: *const cyclone.CacheKey, text: []const u8) !void {
    var buf: [128]u8 = undefined;
    const hex = std.fmt.bufPrint(&buf, "{f}", .{key.*}) catch "";
    if (!std.mem.eql(u8, hex, text)) try out.print("\t{s}", .{text});
    try out.writeByte('\n');
}

fn spanIndex(spans: []const cyclone.Span, span: *const cyclone.Span) usize {
    for (spans, 0..) |*s, i| if (s == span) return i;
    unreachable;
}
