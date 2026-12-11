//! cyc-insert: write objects into a cache, laid out as ATS's own writer
//! leaves them.

const std = @import("std");
const Io = std.Io;
const cyclone = @import("cyclone");
const cli = cyclone.cli;
const http = cyclone.format.http;
const insert = cyclone.insert;

const usage =
    \\usage: cyc-insert --span PATH... [options] URL RESPONSE_FILE [URL RESPONSE_FILE]...
    \\
    \\Write each RESPONSE_FILE into an ATS cache as the cached response for a
    \\GET of URL, as ATS's own writer would: the body in data fragments (or
    \\with the headers, if it is small), at the stripe's write position, and
    \\the object's entries in the stripe's directory.
    \\
    \\URL is the cache-key URL, as ATS has it after remap (as for cyc-key).
    \\RESPONSE_FILE is a raw HTTP/1.x response: status line, header fields, an
    \\empty line, and the body (all of the rest of the file). A Content-Length
    \\field must match the body; chunked responses are refused. The stored
    \\request is "GET URL HTTP/1.1" with a Host field from the URL, then the
    \\--request-header fields.
    \\
    \\ATS MUST NOT BE RUNNING. This writes to the spans: Docs at each stripe's
    \\write position, over the oldest objects as ATS does (wrapping to the
    \\stripe's start at its end), then the stripe's directory to its other
    \\copy with the next sync serial, as ATS's shutdown sync does. Objects
    \\overwritten are lost, as in ATS. It refuses to write a span another
    \\process has open, and more than a stripe holds less 20 MB in one run. A
    \\directory segment found full is purged as ATS purges it: every tenth
    \\head entry goes, and those objects are lost.
    \\
    \\Pinned objects (cache.config pin-in-cache) in the space written are
    \\evacuated ahead of the write as ATS evacuates them when its
    \\proxy.config.cache.permit.pinning is 1, and written over when it is 0:
    \\say which with --permit-pinning. Without it, a write that would reach a
    \\pinned object is refused.
    \\
    \\A URL cached already gets a new alternate, as ATS's writer adds one:
    \\replacing the alternate the stored request selects (as after ATS
    \\revalidates it), or else added at the end, alternate 0 evicted first
    \\when there are --max-alts already. The other alternates stay as they
    \\are. --replace instead removes the cached object first.
    \\
    \\With --headers-only, each RESPONSE_FILE is a response head alone (status
    \\line, fields, empty line): new headers for the alternate of a cached URL
    \\the stored request selects, as ATS writes them after a revalidation
    \\answered 304. Its body stays as cached; only a new head Doc is written.
    \\The head given is stored as is: merging the 304's fields into the cached
    \\response, as ATS's HttpTransact does, is the caller's. Refused: a URL not
    \\cached, a request that selects no alternate, and headers saying the body
    \\is empty (Content-Length 0, or 204), which ATS writes another way.
    \\
    \\Output is one line per object:
    \\  KEY  STRIPE  inserted: DOCS docs, BYTES bytes  URL
    \\then one line per stripe written.
    \\
    \\options:
    \\
++ cli.Common.help ++
    \\  --volumes N,M,...   volumes of the host record, in order (as for cyc-lookup)
    \\  --request-header 'NAME: VALUE'
    \\                      a field of the stored request, after Host (repeatable);
    \\                      Accept-Encoding is normalized as ATS's normalize_ae 1
    \\                      does (gzip if accepted, else none)
    \\  --time SECONDS      request sent and response received times, Unix seconds
    \\                      (default: now)
    \\  --response-time SECONDS
    \\                      the response received time, when not --time's
    \\  --replace           remove a cached object for the URL first, as cyc-delete does
    \\  --headers-only      new headers for a cached alternate (see above)
    \\  --max-alts N        proxy.config.cache.limits.http.max_alts (default 5)
    \\  --alt-rewrite-max-size BYTES
    \\                      proxy.config.cache.alt_rewrite_max_size (default 4096)
    \\  --checksum          write Doc checksums (proxy.config.cache.enable_checksum;
    \\                      not yet checked against an ATS that verifies them)
    \\  --target-fragment-size BYTES
    \\                      proxy.config.cache.target_fragment_size (default 1048576)
    \\  --targeted-cache-control NAME
    \\                      proxy.config.http.cache.targeted_cache_control_headers,
    \\                      in order (repeatable)
    \\  --earliest-key HEX  the first data fragment's key (default: random); only
    \\                      with one object, for comparing layouts with ATS's
    \\  --head-key HEX      with --headers-only: the key of a head Doc written as the
    \\                      vector alone (the earliest key is the one after it, or,
    \\                      for an empty object, this one); only with one object,
    \\                      for comparing layouts with ATS's
    \\  --permit-pinning 0|1
    \\                      proxy.config.cache.permit.pinning of the ATS that runs
    \\                      on the cache (see above)
    \\  --dry-run           show what would be written; write nothing
    \\  --shm-prefix NAME   proxy.config.cache.shm.name_prefix, to look for ATS's
    \\                      shared-memory directories (default: ats)
    \\
    \\Exit status: 0 when every object was written, 1 when any was refused, 2 on
    \\a usage error or when nothing could be written.
    \\
;

const Input = struct {
    url: []const u8,
    path: []const u8,
    key: cyclone.CacheKey = undefined,
    alt: http.Alternate = undefined,
    body: []const u8 = undefined,
    earliest: cyclone.CacheKey = undefined,
    plan: insert.Plan = undefined,
    refused: ?[]const u8 = null,
    /// Cached already, and to be removed first (--replace).
    replacing: bool = false,
    stripe: *cyclone.Stripe = undefined,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var common: cli.Common = .{};
    var volumes: ?[]const i32 = null;
    var dry_run = false;
    var replace = false;
    var headers_only = false;
    var shm_prefix: []const u8 = "ats";
    var when: ?i64 = null;
    var response_time: ?i64 = null;
    var earliest: ?cyclone.CacheKey = null;
    var head_key: ?cyclone.CacheKey = null;
    var opts: insert.Options = .{};
    var update: insert.UpdateOptions = .{};
    var req_fields: std.ArrayList(http.Field) = .empty;
    var targeted: std.ArrayList([]const u8) = .empty;
    var positional: std.ArrayList([]const u8) = .empty;

    var it: cli.ArgIterator = .init(args);
    while (it.next()) |arg| {
        if (cli.isHelp(arg)) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (try common.parse(arena, arg, &it)) {
            continue;
        } else if (std.mem.eql(u8, arg, "--volumes")) {
            volumes = try cli.parseVolumes(arena, it.value(arg));
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--replace")) {
            replace = true;
        } else if (std.mem.eql(u8, arg, "--headers-only")) {
            headers_only = true;
        } else if (std.mem.eql(u8, arg, "--max-alts")) {
            update.max_alts = std.fmt.parseInt(u32, it.value(arg), 10) catch cli.fatal("--max-alts: not a number", .{});
        } else if (std.mem.eql(u8, arg, "--alt-rewrite-max-size")) {
            update.alt_rewrite_max_size = std.fmt.parseInt(u32, it.value(arg), 10) catch cli.fatal("--alt-rewrite-max-size: not a number", .{});
        } else if (std.mem.eql(u8, arg, "--checksum")) {
            opts.checksum = true;
        } else if (std.mem.eql(u8, arg, "--permit-pinning")) {
            opts.pinning = cli.parsePinning(it.value(arg));
        } else if (std.mem.eql(u8, arg, "--shm-prefix")) {
            shm_prefix = it.value(arg);
        } else if (std.mem.eql(u8, arg, "--time")) {
            when = std.fmt.parseInt(i64, it.value(arg), 10) catch cli.fatal("--time: not a number", .{});
        } else if (std.mem.eql(u8, arg, "--response-time")) {
            response_time = std.fmt.parseInt(i64, it.value(arg), 10) catch cli.fatal("--response-time: not a number", .{});
        } else if (std.mem.eql(u8, arg, "--target-fragment-size")) {
            opts.target_fragment_size = std.fmt.parseInt(u32, it.value(arg), 10) catch cli.fatal("--target-fragment-size: not a number", .{});
            if (opts.target_fragment_size <= 72 or opts.target_fragment_size > insert.agg_size)
                cli.fatal("--target-fragment-size: must be over 72 and at most {d}", .{insert.agg_size});
        } else if (std.mem.eql(u8, arg, "--targeted-cache-control")) {
            try targeted.append(arena, it.value(arg));
        } else if (std.mem.eql(u8, arg, "--earliest-key")) {
            if (earliest != null or head_key != null) cli.fatal("--earliest-key and --head-key: one or the other", .{});
            earliest = cyclone.CacheKey.parseHex(.md5, it.value(arg)) catch cli.fatal("--earliest-key: not a 32-digit hex key", .{});
        } else if (std.mem.eql(u8, arg, "--head-key")) {
            if (earliest != null or head_key != null) cli.fatal("--earliest-key and --head-key: one or the other", .{});
            head_key = cyclone.CacheKey.parseHex(.md5, it.value(arg)) catch cli.fatal("--head-key: not a 32-digit hex key", .{});
        } else if (std.mem.eql(u8, arg, "--request-header")) {
            const text = it.value(arg);
            const colon = std.mem.indexOfScalar(u8, text, ':') orelse cli.fatal("--request-header: expected 'NAME: VALUE'", .{});
            try req_fields.append(arena, .{ .name = std.mem.trim(u8, text[0..colon], " \t"), .value = std.mem.trim(u8, text[colon + 1 ..], " \t") });
        } else if (std.mem.startsWith(u8, arg, "--")) {
            cli.fatal("unknown option '{s}'\n\n{s}", .{ arg, usage });
        } else {
            try positional.append(arena, arg);
        }
    }
    if (common.spans.items.len == 0) cli.fatal("no --span given\n\n{s}", .{usage});
    if (positional.items.len == 0 or positional.items.len % 2 != 0) cli.fatal("expected URL RESPONSE_FILE pairs\n\n{s}", .{usage});
    if (common.hash_type != .md5) cli.fatal("only MD5 cache keys are supported: the alternate layout of FIPS builds is unverified", .{});
    if ((earliest != null or head_key != null) and positional.items.len != 2) cli.fatal("--earliest-key and --head-key need exactly one object", .{});
    if (headers_only and replace) cli.fatal("--headers-only and --replace: an update needs the cached object", .{});
    opts.marshal.targeted_cache_control = targeted.items;
    // Only for the negative controls of tools/fixture/check-insert.sh.
    if (init.environ_map.get("CYCLONE_INSERT_FAULT")) |f| {
        opts.fault = std.meta.stringToEnum(insert.Fault, f) orelse cli.fatal("CYCLONE_INSERT_FAULT: unknown fault '{s}'", .{f});
        std.debug.print("cyc: warning: CYCLONE_INSERT_FAULT={s}: writing a broken cache on purpose\n", .{f});
    }
    const now = when orelse Io.Clock.real.now(io).toSeconds();

    // Plan every object before touching anything.
    const inputs = try arena.alloc(Input, positional.items.len / 2);
    for (inputs, 0..) |*in, i| {
        in.* = .{ .url = positional.items[2 * i], .path = positional.items[2 * i + 1] };
        in.key = cyclone.url.cacheKey(in.url, .md5, .{}) catch cli.fatal("{s}: not a URL that parses", .{in.url});
        for (inputs[0..i]) |*prev| if (prev.key.eql(&in.key)) cli.fatal("{s}: the same cache key as {s}", .{ in.url, prev.url });
        const raw = Io.Dir.cwd().readFileAlloc(io, in.path, arena, .unlimited) catch |err| cli.fatal("{s}: {s}", .{ in.path, @errorName(err) });
        const parsed = if (headers_only)
            cyclone.response.alternateForHead(arena, in.url, raw, req_fields.items, now)
        else
            cyclone.response.alternateFor(arena, in.url, raw, req_fields.items, now);
        const alt = parsed catch |err| cli.fatal("{s}: {s}", .{ in.path, switch (err) {
            error.NoHeaderEnd => "no empty line after the header fields",
            error.BadStatusLine => "not an HTTP/1.x status line",
            error.BadField => "a header field without a colon, or folded",
            error.Chunked => "chunked bodies are not supported; give the body as is",
            error.LengthMismatch => "Content-Length does not match the body",
            error.PathParams => "URLs with path parameters (;) are not supported",
            error.BodyGiven => "--headers-only: bytes after the response head",
            else => @errorName(err),
        } });
        in.alt = alt.alt;
        if (response_time) |t| in.alt.response_received_time = t;
        in.body = alt.body;
        // `update_document_key`: a head Doc with no data is keyed with the
        // key before the write's earliest key, unless the object is empty
        // (`allow_empty_doc`), when it is keyed with the earliest key.
        in.earliest = if (head_key) |k|
            (if (insert.emptyObject(in.alt)) k else k.next())
        else
            earliest orelse insert.randomEarliestKey(io, in.key);
    }

    if (common.fragmentSizeVolume()) |v| cli.fatal("--storage: volume {d} sets fragment_size, which cyclone's writer does not port", .{v});
    if (!dry_run) try cyclone.offline.checkSafe(arena, io, common.spans.items, shm_prefix, "inserting", "insertions");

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
    var writer: insert.Writer = .{ .gpa = gpa, .io = io, .opts = opts };
    defer writer.deinit();

    var out_buf: [8192]u8 = undefined;
    var out_file: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_file.interface;

    // Everything is checked before anything changes: a refused object
    // leaves the cache as it was.
    for (inputs) |*in| {
        const ref = cache.home(&in.key);
        in.stripe = try cache.stripe(ref.span_index, ref.block_index);
        in.refused = prepare(arena, &cache, &deleter, &writer, in, replace, headers_only, opts, .{ .update = update, .now = now }) catch |err| switch (err) {
            error.BadVector => "the cached object's head Doc has no alternates that decode (ATS fails such a write)",
            error.NotCached => "not cached: new headers need the cached object (ATS fails such an update)",
            error.NoAlternate => "the stored request selects none of the cached alternates",
            error.EmptyObject => "new headers saying the body is empty (Content-Length 0, or 204) for an alternate that has one; ATS would empty it, which is not checked against ATS, so not done",
            error.RunTooLong => "more than the stripe holds less 20 MB in this run (ATS's recovery would clear the run's start)",
            error.PinnedInRange => "a pinned object is in the space this would overwrite; say whether ATS permits pinning (--permit-pinning 1: evacuate it, as ATS does; 0: write over it, as ATS does)",
            error.WouldOverwriteCopyInUse => "the stripe's next sync would overwrite the directory copy in use",
            error.FragmentTooLarge => "a Doc would not fit an aggregation write (4 MB)",
            error.NoUsableDirectory => "the stripe has no usable directory",
            error.GeometryMismatch => "the stripe's entries are not where their keys put them with this --avg-obj-size (see cyc-doc stripe): not written",
            else => return err,
        };
    }
    // From here on a failure is fatal. The removals first, while every Doc
    // they read is still on disk; then the Docs, which no directory points
    // at until the end.
    if (!dry_run) {
        for (inputs) |*in| if (in.refused == null and in.replacing) {
            const r = deleter.delete(arena, &in.key) catch |err| cli.fatal("{s}: removing the cached object: {s}; nothing was written", .{ in.url, @errorName(err) });
            if (r.removed.len == 0) cli.fatal("{s}: the cached object could not be removed; nothing was written", .{in.url});
        };
        for (inputs) |*in| if (in.refused == null) {
            add(&writer, &deleter, in.stripe, in) catch |err| cli.fatal("{s}: {s}; {s}", .{ in.url, switch (err) {
                error.SegmentFull => "the directory segment is full of entries none of which is a head (ATS would purge none, and retry for ever)",
                error.CorruptChain, error.CorruptFreelist => "the directory segment is corrupt",
                else => @errorName(err),
            }, cut_short });
        };
    }

    var failed = false;
    for (inputs) |*in| {
        const si = spanIndex(spans, in.stripe.span);
        try out.print("{f}\t{d}:{d}\t", .{ in.key, si, in.stripe.block_index });
        if (in.refused) |why| {
            failed = true;
            try out.print("refused: {s}", .{why});
        } else {
            var bytes: u64 = 0;
            for (in.plan.pieces) |p| bytes += p.bytes.len;
            const verb = if (headers_only)
                (if (dry_run) "would update headers" else "headers updated")
            else if (dry_run) "would insert" else "inserted";
            try out.print("{s}: {d} docs, {d} bytes", .{ verb, in.plan.pieces.len, bytes });
            if (in.plan.update) |u| {
                try out.print(", alternate {d} of {d}", .{ u.index, u.count });
                if (u.replaced) |r| try out.print(" (replacing {d})", .{r});
                if (u.evicted) try out.writeAll(" (alternate 0 evicted)");
                if (u.moved) try out.writeAll(", resident body refiled");
                if (u.rewritten) try out.writeAll(", resident body rewritten");
            }
        }
        try out.print("\t{s}\n", .{in.url});
    }
    if (dry_run) {
        try out.flush();
        if (failed) std.process.exit(1);
        return;
    }

    // Docs on the device first, then the directories that point at them.
    writer.finish() catch |err| cli.fatal("writing Docs: {s}; {s}", .{ @errorName(err), cut_short });

    if (opts.fault == .no_directory or opts.fault == .long_run_no_directory) {
        try out.flush();
        return;
    }

    const dirs = deleter.dirs.values();
    const stripes = deleter.dirs.keys();
    for (dirs, stripes) |d, s| {
        if (d.deleted == 0 and d.inserted == 0 and d.overwritten == 0 and d.cleaned == 0) continue;
        const si = spanIndex(spans, s.span);
        const target = d.syncTarget() catch cli.fatal("stripe {d}:{d}: the next sync would overwrite the copy in use", .{ si, s.block_index });
        const old = d.header().sync_serial;
        try out.print("stripe {d}:{d}\t", .{ si, s.block_index });
        if (writer.stripes.get(s)) |w| {
            try out.print("{d} docs in {d} writes, write_pos {d} -> {d}", .{ w.docs, w.flushes, w.first_write_pos, d.header().write_pos });
            if (w.wraps != 0) try out.print(" (wrapped; phase {d}, cycle {d})", .{ d.header().phase, d.header().cycle });
            if (w.evac) |t| try cli.printEvacuation(out, t.stats);
            try out.writeAll("\t");
        }
        try out.print("{d} entries inserted, {d} overwritten, {d} removed, {d} stale cleaned", .{ d.inserted, d.overwritten, d.deleted, d.cleaned });
        if (d.purges != 0) try out.print(", {d} heads purged from full segments ({d} times)", .{ d.purged, d.purges });
        try out.print("\tcopy {t} (serial {d}) -> copy {t} (serial {d})", .{ d.source, old, target, old +% 1 });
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

/// What a failure after the Docs began to be written leaves: no directory
/// was written, so ATS starts from the old one, and its recovery clears the
/// entries in the space the Docs took (`handle_recover_from_data`), as after
/// an ATS crash. Objects whose Docs were overwritten there are lost.
const cut_short = "no directory was written: ATS starts from the old one, and its recovery drops the entries in the space the Docs took, so objects overwritten there are lost, as after an ATS crash";

/// Why an object is refused, or null, changing nothing: whether its URL is
/// cached (and so to be replaced, with `replace`), and whether its Docs fit
/// (`Writer.reserve`, which records them when they do).
fn prepare(arena: std.mem.Allocator, cache: *cyclone.Cache, deleter: *cyclone.delete.Deleter, writer: *insert.Writer, in: *Input, replace: bool, headers_only: bool, opts: insert.Options, so: insert.StoreOptions) !?[]const u8 {
    const s = in.stripe;
    if (s.chosen == null) return error.NoUsableDirectory;
    const probe = try cache.probe(arena, s, &in.key);
    if (probe.chain_error != null) return "the key's directory bucket is corrupt";
    if (replace) {
        // Any valid head entry counts, one ATS would not read yet included.
        for (probe.candidates) |c| if (c.valid and c.verdict == .first_key) {
            in.replacing = true;
        };
        in.plan = try insert.plan(arena, in.key, in.earliest, try insert.normalizeRequest(arena, in.alt, so.select), in.body, opts);
    } else if (headers_only) {
        in.plan = try insert.planHeaders(arena, cache, s, probe, in.key, in.earliest, in.alt, opts, so);
    } else {
        in.plan = try insert.planStore(arena, cache, s, probe, in.key, in.earliest, in.alt, in.body, opts, so);
    }
    try writer.reserve(s, try deleter.directory(s), in.plan.pieces);
    return null;
}

fn add(writer: *insert.Writer, deleter: *cyclone.delete.Deleter, s: *cyclone.Stripe, in: *const Input) !void {
    const d = try deleter.directory(s);
    const w = try writer.begin(s, d);
    for (in.plan.pieces) |p| try writer.add(w, p);
}

fn spanIndex(spans: []const cyclone.Span, span: *const cyclone.Span) usize {
    for (spans, 0..) |*s, i| if (s == span) return i;
    unreachable;
}
