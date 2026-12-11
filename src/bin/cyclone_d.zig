//! cyclone-d: serves lookups and objects from an ATS cache over HTTP/1.1,
//! on unix domain sockets and TCP.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const cyclone = @import("cyclone");
const cli = cyclone.cli;
const Span = cyclone.Span;
const http_server = cyclone.http_server;
const posix = std.posix;
const linux = std.os.linux;

const usage =
    \\usage: cyclone-d --span PATH... (--unix PATH | --listen HOST:PORT)... [options]
    \\
    \\Serve lookups and objects from an ATS cache over HTTP/1.1. The cache must
    \\not be in use: nothing else may write the spans while this runs. With
    \\--writable, also store objects, written as ATS's own writer writes them.
    \\
    \\  GET /v1/key?url=U
    \\  GET /v1/lookup/KEY        or ?url=U
    \\  GET /v1/object/KEY        or ?url=U    [&alt=N] [&range=SPEC]
    \\  GET /v1/body/KEY          or ?url=U    [&alt=N]    (Range, If-Range)
    \\  GET /v1/stripes[/S:B]     [?stats=1]
    \\  GET /v1/dir[/S:B]         [?segment=N] [&docs=1] [&heads=1] [&valid=1]   (JSON lines)
    \\  PUT /v1/object?url=U      [&req-header=NAME:VALUE]...   (--writable)
    \\                            body: a whole HTTP/1.x response; stored as the
    \\                            cached response to a GET of U with those request
    \\                            fields. A URL cached already gets it as a new
    \\                            alternate, as ATS's writer adds one (see cyc-insert)
    \\
    \\KEY is a cache key in hex; U a cache-key URL, percent-encoded. Without alt,
    \\the alternate is chosen as ATS would for the request's own header fields.
    \\With --writable, a body read so chosen whose alternate has lost its first
    \\data fragment drops it from the object's vector, as ATS's read does, and
    \\chooses again (X-Cyclone-Dropped). A body whose later fragment is missing
    \\is sent up to it, then the connection closed, as ATS does (X-Cyclone-Cut).
    \\
    \\options:
    \\
++ cli.Common.help ++ cli.Common.recover_help ++
    \\  --volumes N,M,...   volumes of the host record, in order (as for cyc-lookup)
    \\  --unix PATH         listen on a unix domain socket; repeatable. A stale socket
    \\                      file at PATH is removed first
    \\  --listen HOST:PORT  listen on TCP; repeatable ([::1]:PORT for IPv6)
    \\  --max-connections N connections served at once (default 256); beyond that,
    \\                      accepting waits
    \\  --backlog N         connections the kernel holds waiting to be accepted, per
    \\                      listener (default and limit: net.core.somaxconn)
    \\  --record NAME=VALUE a records.yaml setting alternate selection follows (see
    \\                      cyc-doc --help)
    \\  --disk-directories  read directories from the spans for each lookup instead
    \\                      of loading them into memory at startup (memory: 10 bytes
    \\                      per directory entry, as ATS itself uses)
    \\  --shutdown-timeout S
    \\                      on SIGTERM or SIGINT, how long requests in flight may
    \\                      take to finish before their connections are cut (default
    \\                      10); a second signal stops at once
    \\  --access-log        log each request to stderr
    \\  --writable          store objects (PUT). At start, ATS's recovery is run on
    \\                      every stripe and the directories written back, as ATS
    \\                      does, and a stripe ATS would clear is cleared as ATS
    \\                      clears it. With --storage, the spans are first laid
    \\                      out to its volumes as ATS lays them out at start
    \\                      (volumes deleted and created, never resized; see
    \\                      cyc-init --update), and the stripes made cleared.
    \\                      Refused while another process has a span open, or
    \\                      where a directory looks sized with another
    \\                      --avg-obj-size. On SIGTERM or SIGINT the directories
    \\                      are written once requests end
    \\  --max-put BYTES     the longest PUT body taken (default 0: no limit but the
    \\                      stripe's; bodies are streamed to the span, not held)
    \\  --body-timeout S    a PUT body read waiting longer for the client drops
    \\                      the store (default 30; 0: never)
    \\  --permit-pinning 0|1
    \\                      with --writable: proxy.config.cache.permit.pinning of
    \\                      the ATS that runs on the cache. 1: pinned objects
    \\                      (cache.config pin-in-cache) in the space a store
    \\                      overwrites are evacuated ahead of it, as ATS does; 0:
    \\                      written over, as ATS does; not given: such a store is
    \\                      refused (409)
    \\  --force-sector-size N
    \\                      with --writable: proxy.config.cache.force_sector_size
    \\                      (default 0), for a stripe cleared at start
    \\  --hit-evacuate-percent N
    \\                      with --writable: proxy.config.cache.hit_evacuate_percent
    \\                      (default 0): a read of an object whose body starts
    \\                      within N% of the stripe ahead of the write position
    \\                      has the object evacuated ahead of the writes
    \\  --hit-evacuate-size-limit BYTES
    \\                      proxy.config.cache.hit_evacuate_size_limit (default 0:
    \\                      no limit): larger objects are not
    \\  --read-while-writer 0|1
    \\                      with --writable: proxy.config.cache.enable_read_while_writer
    \\                      (default 1): a GET of an object being stored follows
    \\                      the store once it has a fragment written; with 0, or
    \\                      before then, 404 busy
    \\  --read-while-writer-retries N
    \\                      proxy.config.cache.read_while_writer.max_retries
    \\                      (default 10): waits for that first fragment
    \\  --read-while-writer-delay MS
    \\                      proxy.config.cache.read_while_writer_retry.delay
    \\                      (default 50; doubled from the third wait)
    \\  --max-alts N        proxy.config.cache.limits.http.max_alts (default 5)
    \\  --alt-rewrite-max-size BYTES
    \\                      proxy.config.cache.alt_rewrite_max_size (default 4096)
    \\  --sync-interval S   with --writable, write the directories changed every S
    \\                      seconds, as ATS's proxy.config.cache.dir.sync_frequency
    \\                      (default 60; 0: only on stopping, or when needed)
    \\  --shm-prefix P      ATS shared-memory directory prefix to warn about
    \\                      (default ats)
    \\
;

const Listener = struct {
    name: []const u8,
    server: net.Server,
};

const Shared = struct {
    svc: *cyclone.service.Service,
    options: http_server.Options,
    max_connections: u32,
    /// Connections being served.
    active: std.atomic.Value(u32) = .init(0),
    /// Set on SIGTERM or SIGINT.
    stopping: std.atomic.Value(bool) = .init(false),
    /// Sockets of the connections being served, so a shutdown can wake
    /// them. A connection leaves this before its socket is closed, and the
    /// shutdown holds `mutex` while it acts, so it never touches a socket
    /// that was closed and reused.
    mutex: Io.Mutex = .init,
    conns: std.AutoArrayHashMapUnmanaged(net.Socket.Handle, void) = .empty,
    gpa: std.mem.Allocator,

    /// Shuts down every connection's socket in the `how` direction.
    fn shutdownConnections(shared: *Shared, io: Io, how: net.ShutdownHow) void {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        for (shared.conns.keys()) |h| socketShutdown(io, h, how);
    }
};

fn socketShutdown(io: Io, handle: net.Socket.Handle, how: net.ShutdownHow) void {
    const stream: net.Stream = .{ .socket = .{ .handle = handle, .address = .{ .ip4 = .loopback(0) } } };
    stream.shutdown(io, how) catch {};
}

/// `--writable --storage`: the layout ATS would make at start (the spans'
/// headers changed to storage.yaml and the directories of the stripes made
/// cleared, `layout.apply`), before the spans are opened.
fn layOut(arena: std.mem.Allocator, io: Io, common: *const cli.Common, c: cyclone.storage.Config, opts: cyclone.store.Options) !void {
    var buf: [1024]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &buf);
    const warn = &stderr.interface;
    var refusal: []const u8 = "";
    const now: i64 = if (opts.insert.now) |t| t else Io.Clock.real.now(io).toSeconds();
    const applied = cyclone.layout.apply(arena, io, common, try c.layoutVolumes(arena), opts.force_sector_size, now, warn, &refusal) catch |err| {
        warn.flush() catch {};
        switch (err) {
            error.Refused => cli.fatal("--storage: {s}; nothing written", .{refusal}),
            error.BadHeader => cli.fatal("--storage: a span header ATS would accept but that does not add up (num_volumes, num_diskvol_blks); nothing written", .{}),
            error.SpanTooSmall => cli.fatal("--storage: a span too small for a span header; nothing written", .{}),
            else => cli.fatal("--storage: laying out the spans: {s}", .{@errorName(err)}),
        }
    };
    var kept: usize = 0;
    for (applied.stripes) |p| {
        if (p.kept) {
            kept += 1;
            continue;
        }
        try warn.print("cyclone-d: layout: {s} {d}:{d} volume {d}: new, directory cleared\n", .{ common.spans.items[p.span].path, p.block.offset, p.block.len, p.block.number });
    }
    try warn.print("cyclone-d: layout: {d} of {d} stripe(s) kept, {d} span header(s) written\n", .{ kept, applied.stripes.len, applied.written });
    try warn.flush();
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    // SIGTERM and SIGINT are read from a signalfd, not handled: block them
    // before any task starts, so every thread inherits the mask.
    var signals = posix.sigemptyset();
    posix.sigaddset(&signals, .TERM);
    posix.sigaddset(&signals, .INT);
    posix.sigprocmask(posix.SIG.BLOCK, &signals, null);
    const signal_fd = posix.signalfd(-1, &signals, linux.SFD.CLOEXEC) catch |err|
        cli.fatal("cannot watch for signals: {s}", .{@errorName(err)});
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var common: cli.Common = .{};
    var volumes: ?[]const i32 = null;
    var unix_paths: std.ArrayList([]const u8) = .empty;
    var tcp: std.ArrayList([]const u8) = .empty;
    var select_config: cyclone.select.Config = .{};
    var options: http_server.Options = .{};
    var update: cyclone.insert.UpdateOptions = .{};
    var pinning: cyclone.insert.Pinning = .unknown;
    var hit_percent: u32 = 0;
    var force_sector_size: u32 = 0;
    var hit_size_limit: u64 = 0;
    var rww = true;
    var rww_retries: u32 = 10;
    var rww_delay: u32 = 50;
    var max_connections: u32 = 256;
    // Linux lowers a backlog beyond net.core.somaxconn to it.
    var backlog: u31 = std.math.maxInt(u31);
    var disk_directories = false;
    var shutdown_timeout: u32 = 10;
    var writable = false;
    var sync_interval: u32 = 60;
    var shm_prefix: []const u8 = "ats";

    var it: cli.ArgIterator = .init(args);
    while (it.next()) |arg| {
        if (cli.isHelp(arg)) {
            std.debug.print("{s}", .{usage});
            return;
        } else if (try common.parse(arena, arg, &it)) {
            continue;
        } else if (std.mem.eql(u8, arg, "--volumes")) {
            volumes = try cli.parseVolumes(arena, it.value(arg));
        } else if (std.mem.eql(u8, arg, "--unix")) {
            try unix_paths.append(arena, it.value(arg));
        } else if (std.mem.eql(u8, arg, "--listen")) {
            try tcp.append(arena, it.value(arg));
        } else if (std.mem.eql(u8, arg, "--max-connections")) {
            const text = it.value(arg);
            max_connections = std.fmt.parseInt(u32, text, 10) catch cli.fatal("bad --max-connections '{s}'", .{text});
            if (max_connections == 0) cli.fatal("--max-connections must be positive", .{});
        } else if (std.mem.eql(u8, arg, "--backlog")) {
            const text = it.value(arg);
            backlog = std.fmt.parseInt(u31, text, 10) catch cli.fatal("bad --backlog '{s}'", .{text});
            if (backlog == 0) cli.fatal("--backlog must be positive", .{});
        } else if (std.mem.eql(u8, arg, "--record")) {
            cli.parseRecord(&select_config, it.value(arg));
        } else if (std.mem.eql(u8, arg, "--shutdown-timeout")) {
            const text = it.value(arg);
            shutdown_timeout = std.fmt.parseInt(u32, text, 10) catch cli.fatal("bad --shutdown-timeout '{s}'", .{text});
        } else if (std.mem.eql(u8, arg, "--disk-directories")) {
            disk_directories = true;
        } else if (std.mem.eql(u8, arg, "--access-log")) {
            options.access_log = true;
        } else if (std.mem.eql(u8, arg, "--writable")) {
            writable = true;
        } else if (std.mem.eql(u8, arg, "--shm-prefix")) {
            shm_prefix = it.value(arg);
        } else if (std.mem.eql(u8, arg, "--sync-interval")) {
            const text = it.value(arg);
            sync_interval = std.fmt.parseInt(u32, text, 10) catch cli.fatal("bad --sync-interval '{s}'", .{text});
        } else if (std.mem.eql(u8, arg, "--permit-pinning")) {
            pinning = cli.parsePinning(it.value(arg));
        } else if (std.mem.eql(u8, arg, "--force-sector-size")) {
            const text = it.value(arg);
            force_sector_size = std.fmt.parseInt(u32, text, 10) catch cli.fatal("bad --force-sector-size '{s}'", .{text});
        } else if (std.mem.eql(u8, arg, "--hit-evacuate-percent")) {
            const text = it.value(arg);
            hit_percent = std.fmt.parseInt(u32, text, 10) catch cli.fatal("bad --hit-evacuate-percent '{s}'", .{text});
            if (hit_percent > 100) cli.fatal("bad --hit-evacuate-percent '{s}': at most 100", .{text});
        } else if (std.mem.eql(u8, arg, "--hit-evacuate-size-limit")) {
            const text = it.value(arg);
            hit_size_limit = std.fmt.parseInt(u64, text, 10) catch cli.fatal("bad --hit-evacuate-size-limit '{s}'", .{text});
        } else if (std.mem.eql(u8, arg, "--read-while-writer")) {
            const text = it.value(arg);
            if (std.mem.eql(u8, text, "1")) rww = true else if (std.mem.eql(u8, text, "0")) rww = false else cli.fatal("bad --read-while-writer '{s}': 0 or 1", .{text});
        } else if (std.mem.eql(u8, arg, "--read-while-writer-retries")) {
            const text = it.value(arg);
            rww_retries = std.fmt.parseInt(u32, text, 10) catch cli.fatal("bad --read-while-writer-retries '{s}'", .{text});
        } else if (std.mem.eql(u8, arg, "--read-while-writer-delay")) {
            const text = it.value(arg);
            rww_delay = std.fmt.parseInt(u32, text, 10) catch cli.fatal("bad --read-while-writer-delay '{s}'", .{text});
        } else if (std.mem.eql(u8, arg, "--max-alts")) {
            const text = it.value(arg);
            update.max_alts = std.fmt.parseInt(u32, text, 10) catch cli.fatal("bad --max-alts '{s}'", .{text});
        } else if (std.mem.eql(u8, arg, "--alt-rewrite-max-size")) {
            const text = it.value(arg);
            update.alt_rewrite_max_size = std.fmt.parseInt(u32, text, 10) catch cli.fatal("bad --alt-rewrite-max-size '{s}'", .{text});
        } else if (std.mem.eql(u8, arg, "--max-put")) {
            const text = it.value(arg);
            options.max_put = std.fmt.parseInt(u64, text, 10) catch cli.fatal("bad --max-put '{s}'", .{text});
        } else if (std.mem.eql(u8, arg, "--body-timeout")) {
            const text = it.value(arg);
            options.body_timeout = std.fmt.parseInt(u32, text, 10) catch cli.fatal("bad --body-timeout '{s}'", .{text});
        } else {
            cli.fatal("unknown argument '{s}'\n\n{s}", .{ arg, usage });
        }
    }
    if (common.spans.items.len == 0) cli.fatal("give every --span, in storage.yaml order\n\n{s}", .{usage});
    if (unix_paths.items.len == 0 and tcp.items.len == 0) cli.fatal("give at least one --unix PATH or --listen HOST:PORT", .{});
    var store_opts: cyclone.store.Options = .{ .update = update, .insert = .{ .pinning = pinning }, .hit_evacuate_percent = hit_percent, .force_sector_size = force_sector_size, .hit_evacuate_size_limit = hit_size_limit, .read_while_writer = rww, .read_while_writer_max_retries = rww_retries, .read_while_writer_delay_ms = rww_delay };
    if (writable) {
        if (common.recover) cli.fatal("--writable runs ATS's recovery itself; drop --recover", .{});
        if (disk_directories) cli.fatal("--writable keeps the directories in memory; drop --disk-directories", .{});
        if (common.hash_type != .md5) cli.fatal("--writable: only MD5 cache keys are supported", .{});
        // Only for the negative controls of the check scripts.
        if (init.environ_map.get("CYCLONE_INSERT_FAULT")) |f| {
            store_opts.insert.fault = std.meta.stringToEnum(cyclone.insert.Fault, f) orelse cli.fatal("CYCLONE_INSERT_FAULT: unknown fault '{s}'", .{f});
            std.debug.print("cyclone-d: warning: CYCLONE_INSERT_FAULT={s}: writing a broken cache on purpose\n", .{f});
        }
        try cyclone.offline.checkSafe(arena, io, common.spans.items, shm_prefix, "starting --writable", "writes");
        if (common.fragmentSizeVolume()) |v| cli.fatal("--storage: volume {d} sets fragment_size, which cyclone's writer does not port", .{v});
        // As ATS at start: the spans laid out to storage.yaml's volumes.
        if (common.storage) |c| try layOut(arena, io, &common, c, store_opts);
    }
    // For check 19 only: the writer waits after writing each buffer while
    // this file exists (insert.write_pause).
    if (init.environ_map.get("CYCLONE_WRITE_PAUSE")) |p| {
        cyclone.insert.write_pause = p;
        std.debug.print("cyclone-d: warning: CYCLONE_WRITE_PAUSE={s}: a test hook\n", .{p});
    }
    // For check 18 only: a sync waits, before writing its copy, while this
    // file exists (store.sync_pause).
    if (init.environ_map.get("CYCLONE_SYNC_PAUSE")) |p| {
        cyclone.store.sync_pause = p;
        std.debug.print("cyclone-d: warning: CYCLONE_SYNC_PAUSE={s}: a test hook\n", .{p});
    }
    // For checks 19 and 25 only: KIND[+KIND...][@POINT]:PATH, KIND pause,
    // unchecked, unverified or unheld (readers hold nothing for the writer
    // to evacuate), POINT body (the default), earliest, fragment, probe,
    // head or head_read (cache.read_fault).
    if (init.environ_map.get("CYCLONE_READ_FAULT")) |f| {
        const colon = std.mem.indexOfScalar(u8, f, ':') orelse cli.fatal("CYCLONE_READ_FAULT: want KIND[@POINT]:PATH", .{});
        const spec = f[0..colon];
        const at = std.mem.indexOfScalar(u8, spec, '@');
        const kinds = spec[0 .. at orelse spec.len];
        var fault: cyclone.cache.ReadFault = .{ .pause = f[colon + 1 ..] };
        var kind_it = std.mem.splitScalar(u8, kinds, '+');
        while (kind_it.next()) |kind| {
            if (std.mem.eql(u8, kind, "unchecked")) {
                fault.unchecked = true;
            } else if (std.mem.eql(u8, kind, "unverified")) {
                fault.unverified = true;
            } else if (std.mem.eql(u8, kind, "unheld")) {
                fault.unheld = true;
            } else if (!std.mem.eql(u8, kind, "pause")) cli.fatal("CYCLONE_READ_FAULT: unknown fault '{s}'", .{kind});
        }
        const point: cyclone.cache.ReadFault.Point = if (at) |i|
            std.meta.stringToEnum(cyclone.cache.ReadFault.Point, spec[i + 1 ..]) orelse cli.fatal("CYCLONE_READ_FAULT: unknown point '{s}'", .{spec[i + 1 ..]})
        else
            .body;
        fault.point = point;
        cyclone.cache.read_fault = fault;
        std.debug.print("cyclone-d: warning: CYCLONE_READ_FAULT={s}: a test hook\n", .{f});
    }

    const spans = try arena.alloc(Span, common.spans.items.len);
    for (common.spans.items, spans) |a, *sp| {
        sp.* = Span.open(gpa, io, a.path, .{ .seed = a.seed, .skip = a.skip }) catch |err|
            cli.fatal("{s}: cannot open the span: {s}", .{ a.path, @errorName(err) });
    }
    defer for (spans) |*sp| sp.close(gpa, io);
    var cache = cyclone.Cache.init(gpa, io, spans, common.cacheConfig(volumes)) catch |err| switch (err) {
        error.NoStripes => cli.fatal("no stripes{s}", .{if (volumes != null) " in the given --volumes" else ""}),
        else => return err,
    };
    defer cache.deinit();
    const unusable = try cache.openAll();
    var store: ?cyclone.store.Store = null;
    if (writable) {
        const t0 = Io.Clock.awake.now(io);
        store = cyclone.store.Store.open(gpa, io, &cache, store_opts) catch |err| cli.fatal("--writable: {s}", .{switch (err) {
            error.GeometryMismatch => if (common.storage != null) "a stripe's entries are not where their keys put them with this --avg-obj-size (see cyc-doc stripe); no directory written (the --storage layout was)" else "a stripe's entries are not where their keys put them with this --avg-obj-size (see cyc-doc stripe); nothing written",
            error.DirectoryNotFound => "a stripe has a directory header but no footer where --avg-obj-size puts it (see cyc-doc stripe); not cleared",
            else => @errorName(err),
        }});
        const ms = t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
        std.debug.print("cyclone-d: writable: {d} stripe(s) recovered and in memory in {d} ms\n", .{ store.?.owned.count(), ms });
    }
    defer if (store) |*st| st.deinit();
    if (!disk_directories and !writable) {
        const t0 = Io.Clock.awake.now(io);
        const bytes = cache.loadDirectories() catch |err| cli.fatal("cannot load the directories: {s}", .{@errorName(err)});
        const ms = t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
        std.debug.print("cyclone-d: directories in memory: {Bi:.1} in {d} ms\n", .{ bytes, ms });
    }
    if (!writable and unusable != 0) std.debug.print("cyclone-d: {d} stripe(s) have no usable directory (is --avg-obj-size right?); their objects will miss\n", .{unusable});

    var svc: cyclone.service.Service = .{ .cache = &cache, .select_config = select_config, .store = if (store) |*st| st else null };
    var shared: Shared = .{ .svc = &svc, .options = options, .max_connections = max_connections, .gpa = gpa };
    shared.options.stopping = &shared.stopping;
    defer shared.conns.deinit(gpa);

    var listeners: std.ArrayList(Listener) = .empty;
    defer for (listeners.items) |*l| l.server.deinit(io);
    for (unix_paths.items) |path| {
        removeStaleSocket(io, path);
        const addr = net.UnixAddress.init(path) catch cli.fatal("--unix {s}: path too long", .{path});
        const server = addr.listen(io, .{ .kernel_backlog = backlog }) catch |err| cli.fatal("--unix {s}: {s}", .{ path, @errorName(err) });
        try listeners.append(arena, .{ .name = path, .server = server });
    }
    for (tcp.items) |text| {
        const addr = parseHostPort(text) orelse cli.fatal("--listen wants HOST:PORT, got '{s}'", .{text});
        const server = addr.listen(io, .{ .kernel_backlog = backlog, .reuse_address = true }) catch |err| cli.fatal("--listen {s}: {s}", .{ text, @errorName(err) });
        try listeners.append(arena, .{ .name = text, .server = server });
    }
    for (listeners.items) |l| std.debug.print("cyclone-d: listening on {s}\n", .{l.name});

    // One accept loop per listener; this thread waits for a signal.
    var group: Io.Group = .init;
    for (listeners.items) |*l| {
        group.concurrent(io, acceptLoop, .{ &shared, io, l }) catch
            cli.fatal("cannot run {d} listeners at once", .{listeners.items.len});
    }

    if (store != null and sync_interval != 0) {
        group.concurrent(io, syncLoop, .{ &shared, io, &store.?, sync_interval }) catch
            cli.fatal("cannot run the directory sync task", .{});
    }

    var info: linux.signalfd_siginfo = undefined;
    const signal_file: Io.File = .{ .handle = signal_fd, .flags = .{ .nonblocking = false } };
    _ = signal_file.readStreaming(io, &.{std.mem.asBytes(&info)}) catch |err|
        cli.fatal("reading signals: {s}", .{@errorName(err)});
    // A second signal stops the process at once.
    posix.sigprocmask(posix.SIG.UNBLOCK, &signals, null);
    const name = if (info.signo == @backingInt(posix.SIG.TERM)) "SIGTERM" else "SIGINT";
    std.debug.print("cyclone-d: {s}: stopping; {d} connection(s) open\n", .{ name, shared.active.load(.monotonic) });

    // Stop accepting, and wake idle connections: with their receiving side
    // shut, a connection waiting for its next request sees the end, and one
    // in the middle of a request finishes it and then closes.
    shared.stopping.store(true, .release);
    for (listeners.items) |*l| socketShutdown(io, l.server.socket.handle, .recv);
    shared.shutdownConnections(io, .recv);

    const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(shutdown_timeout));
    while (shared.active.load(.monotonic) != 0 and Io.Clock.awake.now(io).compare(.lt, deadline)) {
        io.sleep(.fromMilliseconds(20), .awake) catch break;
    }
    const left = shared.active.load(.monotonic);
    if (left != 0) {
        std.debug.print("cyclone-d: {d} connection(s) still busy after {d} s; cutting them off\n", .{ left, shutdown_timeout });
        shared.shutdownConnections(io, .both);
        const cut = Io.Clock.awake.now(io).addDuration(.fromSeconds(2));
        while (shared.active.load(.monotonic) != 0 and Io.Clock.awake.now(io).compare(.lt, cut)) {
            io.sleep(.fromMilliseconds(20), .awake) catch break;
        }
    }
    for (unix_paths.items) |path| removeStaleSocket(io, path);
    if (shared.active.load(.monotonic) != 0) {
        std.debug.print("cyclone-d: connections did not end; exiting anyway\n", .{});
        std.process.exit(1);
    }
    group.await(io) catch {};
    if (store) |*st| {
        st.close() catch |err| {
            std.debug.print("cyclone-d: writing the directories: {s}; ATS's recovery will start from the last ones written\n", .{@errorName(err)});
            std.process.exit(1);
        };
        var failed: usize = 0;
        for (st.owned.values()) |o| if (o.failed != null) {
            failed += 1;
        };
        if (failed != 0) std.debug.print("cyclone-d: {d} stripe(s) failed a write; their directories were not written\n", .{failed});
        std.debug.print("cyclone-d: directories written\n", .{});
    }
    std.debug.print("cyclone-d: stopped\n", .{});
}

/// The periodic directory sync, until the server stops (`store.close`
/// then writes what is left).
fn syncLoop(shared: *Shared, io: Io, store: *cyclone.store.Store, interval: u32) void {
    while (true) {
        // Wake often enough to stop promptly.
        var waited: u64 = 0;
        while (waited < @as(u64, interval) * 1000) : (waited += 100) {
            if (shared.stopping.load(.acquire)) return;
            io.sleep(.fromMilliseconds(100), .awake) catch return;
        }
        const n = store.syncDirty() catch |err| {
            std.debug.print("cyclone-d: periodic directory sync: {s}; that stripe takes no more writes\n", .{@errorName(err)});
            continue;
        };
        if (n != 0) std.debug.print("cyclone-d: periodic sync: {d} directory(ies) written\n", .{n});
    }
}

fn acceptLoop(shared: *Shared, io: Io, l: *Listener) void {
    var conns: Io.Group = .init;
    defer conns.await(io) catch {};
    while (true) {
        const stream = l.server.accept(io) catch |err| {
            if (shared.stopping.load(.acquire)) return;
            switch (err) {
                error.Canceled => return,
                error.ConnectionAborted => continue,
                else => {
                    std.debug.print("cyclone-d: {s}: accept: {s}\n", .{ l.name, @errorName(err) });
                    // Out of descriptors and the like: back off a little.
                    io.sleep(.fromMilliseconds(100), .awake) catch return;
                    continue;
                },
            }
        };
        // Beyond the limit, or when no task can start, serve on this one:
        // accepting waits meanwhile.
        if (shared.active.fetchAdd(1, .monotonic) < shared.max_connections) {
            if (conns.concurrent(io, serveCounted, .{ shared, io, stream })) continue else |_| {}
        }
        serveCounted(shared, io, stream);
    }
}

fn serveCounted(shared: *Shared, io: Io, stream: net.Stream) void {
    defer _ = shared.active.fetchSub(1, .monotonic);
    const h = stream.socket.handle;
    {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        shared.conns.put(shared.gpa, h, {}) catch {};
        // Accepted as the shutdown began: answer one request at most.
        if (shared.stopping.load(.acquire)) socketShutdown(io, h, .recv);
    }
    http_server.serveConnection(shared.svc, io, stream, shared.options);
    {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        _ = shared.conns.swapRemove(h);
    }
    stream.close(io);
}

/// HOST:PORT, with [IPv6]:PORT.
fn parseHostPort(text: []const u8) ?net.IpAddress {
    const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return null;
    var host = text[0..colon];
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
    const port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return null;
    return net.IpAddress.parse(host, port) catch null;
}

/// Removes a unix socket left by an earlier run; anything else at the path
/// stays, and listening then fails.
fn removeStaleSocket(io: Io, path: []const u8) void {
    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{}) catch return;
    if (st.kind == .unix_domain_socket) cwd.deleteFile(io, path) catch {};
}
