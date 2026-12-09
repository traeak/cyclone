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
    \\process has open, a URL already cached (unless --replace), an empty
    \\body, more than a stripe holds less 20 MB in one run, and overwriting a
    \\pinned object (ATS would evacuate it; this does not).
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
    \\                      a field of the stored request, after Host (repeatable)
    \\  --time SECONDS      request sent and response received times, Unix seconds
    \\                      (default: now)
    \\  --replace           remove a cached object for the URL first, as cyc-delete does
    \\  --checksum          write Doc checksums (proxy.config.cache.enable_checksum;
    \\                      not yet checked against an ATS that verifies them)
    \\  --target-fragment-size BYTES
    \\                      proxy.config.cache.target_fragment_size (default 1048576)
    \\  --targeted-cache-control NAME
    \\                      proxy.config.http.cache.targeted_cache_control_headers,
    \\                      in order (repeatable)
    \\  --earliest-key HEX  the first data fragment's key (default: random); only
    \\                      with one object, for comparing layouts with ATS's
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
    var shm_prefix: []const u8 = "ats";
    var when: ?i64 = null;
    var earliest: ?cyclone.CacheKey = null;
    var opts: insert.Options = .{};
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
        } else if (std.mem.eql(u8, arg, "--checksum")) {
            opts.checksum = true;
        } else if (std.mem.eql(u8, arg, "--shm-prefix")) {
            shm_prefix = it.value(arg);
        } else if (std.mem.eql(u8, arg, "--time")) {
            when = std.fmt.parseInt(i64, it.value(arg), 10) catch cli.fatal("--time: not a number", .{});
        } else if (std.mem.eql(u8, arg, "--target-fragment-size")) {
            opts.target_fragment_size = std.fmt.parseInt(u32, it.value(arg), 10) catch cli.fatal("--target-fragment-size: not a number", .{});
            if (opts.target_fragment_size <= 72 or opts.target_fragment_size > insert.agg_size)
                cli.fatal("--target-fragment-size: must be over 72 and at most {d}", .{insert.agg_size});
        } else if (std.mem.eql(u8, arg, "--targeted-cache-control")) {
            try targeted.append(arena, it.value(arg));
        } else if (std.mem.eql(u8, arg, "--earliest-key")) {
            earliest = cyclone.CacheKey.parseHex(.md5, it.value(arg)) catch cli.fatal("--earliest-key: not a 32-digit hex key", .{});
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
    if (earliest != null and positional.items.len != 2) cli.fatal("--earliest-key needs exactly one object", .{});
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
        const alt = buildAlternate(arena, io, in.url, in.path, req_fields.items, now) catch |err| cli.fatal("{s}: {s}", .{ in.path, switch (err) {
            error.NoHeaderEnd => "no empty line after the header fields",
            error.BadStatusLine => "not an HTTP/1.x status line",
            error.BadField => "a header field without a colon, or folded",
            error.Chunked => "chunked bodies are not supported; give the body as is",
            error.LengthMismatch => "Content-Length does not match the body",
            error.PathParams => "URLs with path parameters (;) are not supported",
            else => @errorName(err),
        } });
        const body = alt.body;
        const ek = earliest orelse insert.randomEarliestKey(io, in.key);
        in.plan = insert.plan(arena, in.key, ek, alt.alt, body, opts) catch |err| cli.fatal("{s}: {s}", .{ in.path, switch (err) {
            error.EmptyBody => "empty body: ATS does not cache an object without one",
            else => @errorName(err),
        } });
    }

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
    // leaves the cache as it was, an object already cached included.
    for (inputs) |*in| {
        const ref = cache.home(&in.key);
        in.stripe = try cache.stripe(ref.span_index, ref.block_index);
        in.refused = prepare(arena, &cache, &deleter, &writer, in, replace) catch |err| switch (err) {
            error.RunTooLong => "more than the stripe holds less 20 MB in this run (ATS's recovery would clear the run's start)",
            error.PinnedInRange => "a pinned object is in the space this would overwrite; ATS would evacuate it, and this does not",
            error.WouldOverwriteCopyInUse => "the stripe's next sync would overwrite the directory copy in use",
            error.FragmentTooLarge => "a Doc would not fit an aggregation write (4 MB)",
            error.NoUsableDirectory => "the stripe has no usable directory",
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
                error.SegmentFull => "the directory segment is full (ATS would purge entries)",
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
            try out.print("{s}: {d} docs, {d} bytes", .{ if (dry_run) "would insert" else "inserted", in.plan.pieces.len, bytes });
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
        if (d.deleted == 0 and d.inserted == 0 and d.cleaned == 0) continue;
        const si = spanIndex(spans, s.span);
        const target = d.syncTarget() catch cli.fatal("stripe {d}:{d}: the next sync would overwrite the copy in use", .{ si, s.block_index });
        const old = d.header().sync_serial;
        try out.print("stripe {d}:{d}\t", .{ si, s.block_index });
        if (writer.stripes.get(s)) |w| {
            try out.print("{d} docs in {d} writes, write_pos {d} -> {d}", .{ w.docs, w.flushes, w.first_write_pos, d.header().write_pos });
            if (w.wraps != 0) try out.print(" (wrapped; phase {d}, cycle {d})", .{ d.header().phase, d.header().cycle });
            try out.writeAll("\t");
        }
        try out.print("{d} entries inserted, {d} removed, {d} stale cleaned\tcopy {t} (serial {d}) -> copy {t} (serial {d})", .{
            d.inserted, d.deleted, d.cleaned, d.source, old, target, old +% 1,
        });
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
fn prepare(arena: std.mem.Allocator, cache: *cyclone.Cache, deleter: *cyclone.delete.Deleter, writer: *insert.Writer, in: *Input, replace: bool) !?[]const u8 {
    const s = in.stripe;
    if (s.chosen == null) return error.NoUsableDirectory;
    const probe = try cache.probe(arena, s, &in.key);
    if (probe.chain_error != null) return "the key's directory bucket is corrupt";
    // Any valid head entry counts, one ATS would not read yet included.
    for (probe.candidates) |c| if (c.valid and c.verdict == .first_key) {
        if (!replace) return "already cached (use --replace)";
        in.replacing = true;
    };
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

const Built = struct { alt: http.Alternate, body: []const u8 };

/// The alternate for a GET of `url_text` answered with the raw response in
/// file `path`, and the response's body.
fn buildAlternate(arena: std.mem.Allocator, io: Io, url_text: []const u8, path: []const u8, extra: []const http.Field, now: i64) !Built {
    const raw = try Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    const resp = try parseResponse(arena, raw);

    const u = cyclone.url.Url.parse(url_text) catch return error.BadUrl;
    if (u.hasPathParams()) return error.PathParams;
    const hu = try requestUrl(arena, url_text, u);
    var fields: std.ArrayList(http.Field) = .empty;
    const host = if (hu.port.len != 0) try std.fmt.allocPrint(arena, "{s}:{s}", .{ hu.host, hu.port }) else hu.host;
    try fields.append(arena, .{ .name = "Host", .value = host });
    try fields.appendSlice(arena, extra);

    return .{
        .alt = .{
            .magic = 0,
            .id = -1,
            .rid = -1,
            .object_key = .{ .hash_type = .md5 },
            .object_size = 0,
            .request_sent_time = now,
            .response_received_time = now,
            .frag_offsets = &.{},
            .request = .{
                .polarity = .request,
                .version_major = 1,
                .version_minor = 1,
                .method = "GET",
                .url = hu,
                .fields = fields.items,
            },
            .response = resp.header,
            .wks_identity = null,
            .marshal_len = 0,
        },
        .body = resp.body,
    };
}

/// The URL as ATS's parser keeps it in a request (`url_parse_http`): the
/// port as written, and whether `?`, `#` and a path were there at all.
fn requestUrl(arena: std.mem.Allocator, text: []const u8, u: cyclone.url.Url) !http.Url {
    const after_scheme = if (std.mem.indexOf(u8, text, "://")) |i| i + 3 else 0;
    const auth_end = std.mem.indexOfAnyPos(u8, text, after_scheme, "/?#") orelse text.len;
    const port_text: []const u8 = if (u.port != 0) try std.fmt.allocPrint(arena, "{d}", .{u.port}) else "";
    const hash_at = std.mem.indexOfScalarPos(u8, text, auth_end, '#');
    const before_hash = text[0 .. hash_at orelse text.len];
    return .{
        .scheme = u.scheme,
        .user = u.user,
        .password = u.password,
        .host = u.host,
        .port = port_text,
        .path = u.path,
        .query = u.query,
        .fragment = u.fragment,
        .has_query = std.mem.indexOfScalarPos(u8, before_hash, auth_end, '?') != null,
        .has_fragment = hash_at != null,
        .path_is_empty = auth_end < text.len and text[auth_end] != '/',
    };
}

const Response = struct { header: http.Header, body: []const u8 };

/// A raw HTTP/1.x response: status line, fields, empty line, body.
fn parseResponse(arena: std.mem.Allocator, raw: []const u8) !Response {
    const crlf = std.mem.indexOf(u8, raw, "\r\n\r\n");
    const lf = std.mem.indexOf(u8, raw, "\n\n");
    const head_end, const body_at = if (crlf != null and (lf == null or crlf.? < lf.?))
        .{ crlf.?, crlf.? + 4 }
    else if (lf) |i| .{ i, i + 2 } else return error.NoHeaderEnd;
    var lines = std.mem.splitScalar(u8, raw[0..head_end], '\n');
    const status_line = std.mem.trimEnd(u8, lines.first(), "\r");

    // HTTP/M.m SSS[ REASON]
    if (!std.mem.startsWith(u8, status_line, "HTTP/") or status_line.len < 12 or status_line[6] != '.' or status_line[8] != ' ')
        return error.BadStatusLine;
    const major = std.fmt.charToDigit(status_line[5], 10) catch return error.BadStatusLine;
    const minor = std.fmt.charToDigit(status_line[7], 10) catch return error.BadStatusLine;
    const status = std.fmt.parseInt(i16, status_line[9..12], 10) catch return error.BadStatusLine;
    const has_reason = status_line.len > 12;
    if (has_reason and status_line[12] != ' ') return error.BadStatusLine;
    const reason = if (has_reason) status_line[13..] else "";

    var fields: std.ArrayList(http.Field) = .empty;
    var content_length: ?u64 = null;
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return error.BadField;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadField;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) return error.Chunked;
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) content_length = std.fmt.parseInt(u64, value, 10) catch return error.LengthMismatch;
        try fields.append(arena, .{ .name = name, .value = value });
    }
    const body = raw[body_at..];
    if (content_length) |n| if (n != body.len) return error.LengthMismatch;
    return .{
        .header = .{
            .polarity = .response,
            .version_major = @intCast(major),
            .version_minor = @intCast(minor),
            .status = status,
            .reason = reason,
            .has_reason = has_reason,
            .fields = fields.items,
        },
        .body = body,
    };
}
