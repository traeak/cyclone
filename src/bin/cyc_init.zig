//! cyc-init: create a cache on new spans, or clear one, as ATS does.

const std = @import("std");
const Io = std.Io;
const cyclone = @import("cyclone");
const cli = cyclone.cli;
const init_ = cyclone.init;
const span_fmt = cyclone.format.span;
const stripe_fmt = cyclone.format.stripe;

const usage =
    \\usage: cyc-init --span PATH [--size BYTES] [--name NAME]...
    \\                [--volume ID[=SIZE] [--use NAME[=SIZE]]...]... [options]
    \\       cyc-init --clear --span PATH... [options]
    \\       cyc-init --update --span PATH... [--volume ...]... [options]
    \\
    \\Lay out a cache on spans and clear it, as ATS does when it clears a span:
    \\a span whose header it does not accept (a new one: "disk header
    \\different ... clearing the disk"), and every span with
    \\`traffic_server -C clear`. Each span gets a header listing its stripes,
    \\the volumes of storage.yaml laid out as ATS lays them out on cleared
    \\spans, and each stripe an empty directory. ATS started on the spans
    \\afterwards uses them as they are.
    \\
    \\Give the spans and volumes as storage.yaml lists them, in its order:
    \\  --span PATH         a span: a file that exists or a block device, its
    \\                      size the span's
    \\    --size BYTES      storage.yaml size, if smaller than the span
    \\                      (K, M, G, T: powers of 1024)
    \\    --skip BYTES      span header offset (default 8192, or past a device's
    \\                      alignment offset, as ATS)
    \\    --name NAME       storage.yaml name, which --use names (default: PATH)
    \\  --volume ID[=SIZE]  a volume: SIZE is N% or BYTES (K, M, G, T); without
    \\                      it, the volume shares what the others leave. Without
    \\                      any --volume, one volume 0 fills every span.
    \\    --use NAME[=SIZE] an entry of the volume's spans: (use, size). A span
    \\                      used at 100% (or the only entry for it, without
    \\                      SIZE) is the volume's alone. As in ATS, a span
    \\                      used at less than 100% gives the volume nothing,
    \\                      and BYTES give it that size taken from every span.
    \\  --avg-obj-size [VOL=]N
    \\                      proxy.config.cache.min_average_object_size, or a
    \\                      volume's avg_obj_size: what sizes the directories
    \\                      (default 8000)
    \\
    \\A span that already has a span header is refused unless --replace is
    \\given: its objects would be lost. With --replace, its layout is made anew
    \\from the options, as `traffic_server -C clear` does.
    \\
    \\With --update, the spans' layout is changed to the options as ATS
    \\changes it when it starts with a storage.yaml that changed: volumes no
    \\longer given are deleted (their space freed), volumes not on the spans
    \\yet are created in the space free, and volumes there already are kept
    \\as they are, whatever their size now (ATS never grows or shrinks one);
    \\a span whose header ATS would not accept (a new span, or one whose size
    \\changed) is cleared first. Only the span headers are written: ATS, and
    \\cyclone-d --writable, clear a new stripe's directory when they start, as
    \\they clear any they cannot use.
    \\
    \\With --clear, the spans keep their layout (span headers unchanged) and
    \\only each stripe's directory is cleared: what `traffic_server -C clear`
    \\does when storage.yaml has not changed. --volume and --size do not apply.
    \\
    \\Each directory is cleared as ATS clears it: copy A written whole and
    \\copy B's header block, nothing else. The content area is not touched;
    \\the objects in it are no longer reachable.
    \\
    \\ATS MUST NOT BE RUNNING. It refuses spans another process has open.
    \\A device's size and sector size come from the kernel (BLKGETSIZE64,
    \\BLKSSZGET, BLKALIGNOFF), a file's from the file and its file system, as
    \\ATS takes them.
    \\
    \\other options:
    \\  --dry-run           show the layout; write nothing
    \\  --replace           lay out spans that already have a header (see above)
    \\  --shm-prefix NAME   proxy.config.cache.shm.name_prefix (default: ats)
    \\  --force-sector-size N
    \\                      proxy.config.cache.force_sector_size (default 0)
    \\
    \\Output: one line per stripe: PATH  OFFSET:BLOCKS  volume N  cleared
    \\(with --update: kept, or new)
    \\Exit status: 0 when every span was written, 2 on a usage error or when
    \\ATS would create no volumes (nothing is written then).
    \\
;

const SpanOpt = struct {
    arg: cli.SpanArg,
    size: ?u64 = null,
};

pub fn main(process: std.process.Init) !void {
    const gpa = process.gpa;
    const io = process.io;
    const arena = process.arena.allocator();
    const args = try process.minimal.args.toSlice(arena);

    var common: cli.Common = .{};
    var sizes: std.ArrayList(?u64) = .empty;
    var names: std.ArrayList(?[]const u8) = .empty;
    var uses: std.ArrayList(std.ArrayList(init_.SpanUse)) = .empty;
    var volumes: std.ArrayList(init_.Volume) = .empty;
    var clear = false;
    var replace = false;
    var update = false;
    var dry_run = false;
    var shm_prefix: []const u8 = "ats";
    var force_sector_size: u32 = 0;

    var it: cli.ArgIterator = .init(args);
    while (it.next()) |arg| {
        if (cli.isHelp(arg)) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (std.mem.eql(u8, arg, "--recover")) {
            cli.fatal("--recover does not apply to cyc-init", .{});
        } else if (try common.parse(arena, arg, &it)) {
            while (sizes.items.len < common.spans.items.len) try sizes.append(arena, null);
            while (names.items.len < common.spans.items.len) try names.append(arena, null);
        } else if (std.mem.eql(u8, arg, "--size")) {
            if (sizes.items.len == 0) cli.fatal("--size must follow a --span", .{});
            sizes.items[sizes.items.len - 1] = parseBytes(it.value(arg)) orelse cli.fatal("bad --size", .{});
        } else if (std.mem.eql(u8, arg, "--name")) {
            if (names.items.len == 0) cli.fatal("--name must follow a --span", .{});
            names.items[names.items.len - 1] = it.value(arg);
        } else if (std.mem.eql(u8, arg, "--volume")) {
            const v = parseVolume(it.value(arg));
            for (volumes.items) |o| if (o.number == v.number) cli.fatal("--volume: duplicate volume id {d}", .{v.number});
            try volumes.append(arena, v);
            try uses.append(arena, .empty);
        } else if (std.mem.eql(u8, arg, "--use")) {
            if (uses.items.len == 0) cli.fatal("--use must follow a --volume", .{});
            try uses.items[uses.items.len - 1].append(arena, parseUse(it.value(arg)));
        } else if (std.mem.eql(u8, arg, "--clear")) {
            clear = true;
        } else if (std.mem.eql(u8, arg, "--replace")) {
            replace = true;
        } else if (std.mem.eql(u8, arg, "--update")) {
            update = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--shm-prefix")) {
            shm_prefix = it.value(arg);
        } else if (std.mem.eql(u8, arg, "--force-sector-size")) {
            force_sector_size = std.fmt.parseInt(u32, it.value(arg), 10) catch cli.fatal("bad --force-sector-size", .{});
        } else {
            cli.fatal("unknown argument '{s}'\n\n{s}", .{ arg, usage });
        }
    }
    const spans = common.spans.items;
    if (spans.len == 0) cli.fatal("no --span given\n\n{s}", .{usage});
    if (clear and (volumes.items.len != 0 or replace or update)) cli.fatal("--clear keeps the layout: no --volume, --replace or --update", .{});
    if (update and replace) cli.fatal("--update keeps what ATS keeps, --replace nothing: not both", .{});
    for (volumes.items, uses.items) |*v, u| v.spans = u.items;
    // A name a --use gives that no span has: ATS ignores the entry.
    for (volumes.items) |v| for (v.spans) |u| {
        const known = for (spans, names.items) |s, n| {
            if (std.mem.eql(u8, n orelse s.path, u.use)) break true;
        } else false;
        if (!known) std.debug.print("cyc-init: note: volume {d} uses '{s}', which no span is named (ATS ignores it)\n", .{ v.number, u.use });
    };
    if (clear) for (sizes.items) |s| if (s != null) cli.fatal("--clear keeps the layout: no --size", .{});

    if (!dry_run) try cyclone.offline.checkSafe(arena, io, spans, shm_prefix, "laying out or clearing them", "spans");

    var stdout_buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout.interface;
    var stderr_buf: [1024]u8 = undefined;
    var stderr = Io.File.stderr().writer(io, &stderr_buf);
    const warn = &stderr.interface;

    // Every file is opened and checked before anything is written.
    const files = try arena.alloc(Io.File, spans.len);
    const sector = try arena.alloc(u32, spans.len);
    const geo = try arena.alloc(cyclone.span.Geometry, spans.len);
    for (spans, files, sector, geo) |s, *f, *sec, *g| {
        f.* = Io.Dir.cwd().openFile(io, s.path, .{ .mode = if (dry_run) .read_only else .read_write }) catch |err|
            cli.fatal("{s}: {s}", .{ s.path, @errorName(err) });
        // Span::init: a file's size and f_bsize, a device's geometry.
        g.* = cyclone.span.geometry(io, f.*) catch |err|
            cli.fatal("{s}: {s}", .{ s.path, switch (err) {
                error.NoDeviceGeometry => "cannot read the device's size or sector size (ATS refuses it too)",
                error.UnsupportedSpanType => "neither a regular file nor a device",
                else => @errorName(err),
            } });
        sec.* = cyclone.span.sectorSize(g.hw_sector_size, force_sector_size);
    }
    defer for (files) |f| f.close(io);

    const now = Io.Clock.real.now(io).toSeconds();
    var stripes: std.ArrayList(Planned) = .empty;
    var headers: std.ArrayList(Header) = .empty;

    if (clear) {
        for (spans, sector, 0..) |s, sec, si| {
            var sp = cyclone.Span.open(gpa, io, s.path, .{ .skip = s.skip }) catch |err|
                cli.fatal("{s}: {s}: no span header to keep (lay it out without --clear)", .{ s.path, @errorName(err) });
            defer sp.close(gpa, io);
            for (sp.blocks) |b| {
                if (b.free) continue;
                try stripes.append(arena, .{ .span = si, .block = b, .sector = sec });
            }
        }
    } else {
        const disks = try arena.alloc(init_.Disk, spans.len);
        // With --update, each span's stripes before, if ATS keeps its header.
        const before = try arena.alloc([]const span_fmt.StripeBlock, spans.len);
        for (spans, files, sizes.items, names.items, geo, disks, before) |s, f, want, name, g, *d, *b| {
            const size = if (want) |w| @min(w, g.size) else g.size;
            const skip = s.skip orelse cyclone.span.defaultSkip(g.alignment);
            const blocks = size / span_fmt.store_block_size;
            b.* = &.{};
            if (update) {
                // CacheDisk::open reads the header, header_len bytes.
                const len = init_.Disk.headerLenOf(arena, blocks, skip) catch
                    cli.fatal("{s}: too small for a span", .{s.path});
                const bytes = try arena.alloc(u8, len);
                @memset(bytes, 0);
                _ = try f.readPositionalAll(io, bytes, skip);
                d.* = init_.Disk.open(arena, blocks, skip, bytes) catch |err| switch (err) {
                    error.BadHeader => cli.fatal("{s}: a span header ATS would accept but that does not add up (num_volumes, num_diskvol_blks); not changed", .{s.path}),
                    error.SpanTooSmall => cli.fatal("{s}: too small for a span", .{s.path}),
                    else => return err,
                };
                if (d.cleared) {
                    try warn.print("WARNING: disk header different for disk {s}: clearing the disk\n", .{s.path});
                } else b.* = try arena.dupe(span_fmt.StripeBlock, d.stripeBlocks());
            } else {
                var magic: [4]u8 = undefined;
                if (try f.readPositionalAll(io, &magic, skip) == 4 and
                    std.mem.readInt(u32, &magic, .little) == span_fmt.disk_header_magic and !replace)
                    cli.fatal("{s} has a span header: its cache would be lost. Use --replace to lay it out anew, --update to change it as ATS does, or --clear to keep its layout", .{s.path});
                d.* = init_.Disk.init(arena, blocks, skip) catch
                    cli.fatal("{s}: too small for a span", .{s.path});
            }
            d.name = name orelse s.path;
        }
        init_.layOut(arena, disks, volumes.items, warn) catch |err| {
            warn.flush() catch {};
            switch (err) {
                error.OverHundredPercent, error.NotEnoughSpace => cli.fatal("ATS would create no volumes; nothing written", .{}),
                error.NotPorted => cli.fatal("a span used whole by a volume got no stripe; what ATS does then is not ported; nothing written", .{}),
                error.AtsCrashes => cli.fatal("ATS master would write these span headers and then crash at every start (or use another volume's stripes); nothing written", .{}),
                else => return err,
            }
        };
        try warn.flush();
        for (disks, sector, before, 0..) |d, sec, old, si| {
            const raw = try arena.alloc(u8, d.header_len);
            d.encodeHeader(raw);
            try headers.append(arena, .{ .span = si, .skip = d.skip, .raw = raw });
            for (d.stripeBlocks()) |b| {
                if (b.free) continue;
                const kept = for (old) |o| {
                    if (!o.free and o.offset == b.offset and o.len == b.len and o.number == b.number) break true;
                } else false;
                try stripes.append(arena, .{ .span = si, .block = b, .sector = sec, .kept = kept });
            }
        }
        for (disks) |d| if (d.header.num_used == 0)
            try warn.print("cyc-init: note: a span has no stripe (ATS logs no volume on it)\n", .{});
    }

    // As ATS: the span header (clearDisk, then CacheDisk::sync), then each
    // stripe's directory (clear_dir_aio).
    if (!dry_run) for (headers.items) |h| try files[h.span].writePositionalAll(io, h.raw, h.skip);
    for (stripes.items) |p| {
        if (update) {
            // Only headers: the directories are ATS's at its start.
            try out.print("{s}\t{d}:{d}\tvolume {d}\t{s}\n", .{ spans[p.span].path, p.block.offset, p.block.len, p.block.number, if (p.kept) "kept" else "new" });
            continue;
        }
        const g = stripe_fmt.Geometry.compute(p.block.offset, p.block.byteLen(), common.avgObjSize(p.block.number));
        if (!dry_run) {
            const raw = try gpa.alloc(u8, g.dirLen());
            defer gpa.free(raw);
            init_.clearDirectory(raw, g, p.sector, now);
            const f = files[p.span];
            try f.writePositionalAll(io, raw, g.copyOffset(.a));
            try f.writePositionalAll(io, raw[0..init_.copyBHeaderLen(g)], g.copyOffset(.b));
        }
        try out.print("{s}\t{d}:{d}\tvolume {d}\t{s}\n", .{ spans[p.span].path, p.block.offset, p.block.len, p.block.number, if (dry_run) "would clear" else "cleared" });
    }
    if (!dry_run) for (files) |f| try f.sync(io);
    try out.flush();
}

const Planned = struct { span: usize, block: span_fmt.StripeBlock, sector: u32, kept: bool = false };
const Header = struct { span: usize, skip: u64, raw: []const u8 };

/// `ink_atoi64`'s suffixes, as storage.yaml sizes use them.
fn parseBytes(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    const shift: u6 = switch (text[text.len - 1]) {
        'K' => 10,
        'M' => 20,
        'G' => 30,
        'T' => 40,
        else => 0,
    };
    const digits = if (shift == 0) text else text[0 .. text.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    return n << shift;
}

/// `--use NAME[=SIZE]`: a `spans:` entry, its size as a volume's.
fn parseUse(text: []const u8) init_.SpanUse {
    const eq = std.mem.lastIndexOfScalar(u8, text, '=') orelse return .{ .use = text };
    if (eq == 0) cli.fatal("--use: no span name in '{s}'", .{text});
    return .{ .use = text[0..eq], .size = parseSize(text[eq + 1 ..], "--use") };
}

fn parseSize(size_text: []const u8, what: []const u8) init_.Size {
    if (std.mem.endsWith(u8, size_text, "%")) {
        const pc = std.fmt.parseInt(i32, size_text[0 .. size_text.len - 1], 10) catch cli.fatal("{s}: bad size '{s}'", .{ what, size_text });
        if (pc < 0 or pc > 100) cli.fatal("{s}: a percentage is 0 to 100", .{what});
        return .{ .percent = pc };
    }
    const bytes = parseBytes(size_text) orelse cli.fatal("{s}: bad size '{s}'", .{ what, size_text });
    return .{ .mb = @intCast(bytes / 1024 / 1024) };
}

fn parseVolume(text: []const u8) init_.Volume {
    const eq = std.mem.indexOfScalar(u8, text, '=');
    const id_text = if (eq) |e| text[0..e] else text;
    const number = std.fmt.parseInt(i32, id_text, 10) catch cli.fatal("--volume: bad id '{s}'", .{id_text});
    if (number < 1 or number > 255) cli.fatal("--volume: ids are 1 to 255", .{});
    const size_text = if (eq) |e| text[e + 1 ..] else return .{ .number = number, .size = .empty };
    return .{ .number = number, .size = parseSize(size_text, "--volume") };
}
