//! Command line helpers shared by the cyc-* tools.

const std = @import("std");
const HashType = @import("hash.zig").HashType;
const cache = @import("cache.zig");
const url = @import("url.zig");
const CacheKey = @import("key.zig").CacheKey;
const select = @import("select.zig");
const default_avg_obj_size = @import("format/stripe.zig").default_avg_obj_size;
const storage = @import("storage.zig");

/// `--permit-pinning 0|1`: proxy.config.cache.permit.pinning of the ATS
/// that runs on the cache, for the tools that write.
pub fn parsePinning(text: []const u8) @import("insert.zig").Pinning {
    if (std.mem.eql(u8, text, "0")) return .off;
    if (std.mem.eql(u8, text, "1")) return .on;
    fatal("--permit-pinning: 0 or 1, as proxy.config.cache.permit.pinning, not '{s}'", .{text});
}

/// What evacuation did on a stripe, for the writing tools' stripe lines.
pub fn printEvacuation(out: *std.Io.Writer, st: @import("evacuate.zig").Stats) !void {
    try out.print("; pinned: {d} evacuated", .{st.evacuated});
    if (st.expired != 0) try out.print(", {d} expired (written over)", .{st.expired});
    if (st.fixed_up != 0) try out.print(", {d} earliest fragments refiled", .{st.fixed_up});
    if (st.dropped != 0) try out.print(", {d} lost (no vector)", .{st.dropped});
    if (st.skipped != 0) try out.print(", {d} skipped", .{st.skipped});
}

/// Walks argv one option at a time.
pub const ArgIterator = struct {
    args: []const [:0]const u8,
    index: usize = 1,

    pub fn init(args: []const [:0]const u8) ArgIterator {
        return .{ .args = args };
    }

    pub fn next(self: *ArgIterator) ?[:0]const u8 {
        if (self.index >= self.args.len) return null;
        defer self.index += 1;
        return self.args[self.index];
    }

    /// The value that follows `flag`; exits with a usage error when missing.
    pub fn value(self: *ArgIterator, flag: []const u8) [:0]const u8 {
        return self.next() orelse fatal("{s} needs a value", .{flag});
    }
};

/// One `--span` and the options that follow it.
pub const SpanArg = struct {
    path: []const u8,
    /// `--seed`: storage.yaml `hash_seed`, or the path as ATS was configured
    /// with it, when that differs from `path`.
    seed: ?[]const u8 = null,
    /// `--skip`: byte offset of the span header, when not found by probing.
    skip: ?u64 = null,
    /// storage.yaml `name`, with `--storage`.
    name: ?[]const u8 = null,
    /// storage.yaml `size` in bytes, with `--storage`.
    size: ?u64 = null,
};

/// Options every tool accepts.
pub const Common = struct {
    hash_type: HashType = .default,
    /// Spans in the order ATS was configured with them.
    spans: std.ArrayList(SpanArg) = .empty,
    /// `--avg-obj-size N`: proxy.config.cache.min_average_object_size.
    avg_obj_size: u32 = default_avg_obj_size,
    /// `--avg-obj-size VOL=N`: storage.yaml per-volume avg_obj_size.
    volume_avg_obj_size: std.ArrayList(cache.Config.VolumeSize) = .empty,
    /// `--recover`: read as a restarted ATS would.
    recover: bool = false,
    /// `--storage FILE`: the storage.yaml read, its spans in `spans`.
    storage: ?storage.Config = null,

    pub const hash_help =
        \\  --hash md5|sha256   cache key hash; ATS does not record it on disk (default: md5)
        \\
    ;
    pub const span_help =
        \\  --storage FILE      ATS's storage.yaml, read as ATS reads it: its spans (path,
        \\                      hash_seed) and volumes' avg_obj_size, in place of --span
        \\  --span PATH         cache span, repeatable, in storage.yaml order
        \\    --seed TEXT       name ATS hashed for this span: storage.yaml hash_seed, or
        \\                      the configured path if PATH differs (default: PATH)
        \\    --skip BYTES      span header offset (default: probe from 8192)
        \\  --avg-obj-size [VOL=]N
        \\                      average object size that sized the stripe directories:
        \\                      records.yaml min_average_object_size, or a storage.yaml
        \\                      volume's avg_obj_size with VOL= (default: 8000)
        \\
    ;
    pub const help = hash_help ++ span_help;
    /// For the tools that only read.
    pub const recover_help =
        \\  --recover           read as ATS would after starting on the spans: each stripe's
        \\                      directory changed in memory as ATS's startup recovery
        \\                      changes it (it drops entries in the space written since
        \\                      the directory was last saved); the spans are not written
        \\
    ;

    /// Handles `arg` if it is a common option. Returns false otherwise.
    pub fn parse(self: *Common, gpa: std.mem.Allocator, arg: []const u8, it: *ArgIterator) !bool {
        if (std.mem.eql(u8, arg, "--hash")) {
            const name = it.value(arg);
            self.hash_type = HashType.parse(name) orelse fatal("unknown hash type '{s}'", .{name});
        } else if (std.mem.eql(u8, arg, "--span")) {
            if (self.storage != null) fatal("--span: the spans are --storage's", .{});
            try self.spans.append(gpa, .{ .path = it.value(arg) });
        } else if (std.mem.eql(u8, arg, "--storage")) {
            try self.loadStorage(gpa, it.value(arg));
        } else if (std.mem.eql(u8, arg, "--seed")) {
            self.lastSpan(arg).seed = it.value(arg);
        } else if (std.mem.eql(u8, arg, "--skip")) {
            const text = it.value(arg);
            self.lastSpan(arg).skip = std.fmt.parseInt(u64, text, 0) catch fatal("bad --skip '{s}'", .{text});
        } else if (std.mem.eql(u8, arg, "--recover")) {
            self.recover = true;
        } else if (std.mem.eql(u8, arg, "--avg-obj-size")) {
            const text = it.value(arg);
            if (std.mem.indexOfScalar(u8, text, '=')) |eq| {
                if (self.storage != null) fatal("--avg-obj-size VOL=N: the volumes' are --storage's", .{});
                const vol = std.fmt.parseInt(i32, text[0..eq], 10) catch fatal("bad volume in --avg-obj-size '{s}'", .{text});
                try self.volume_avg_obj_size.append(gpa, .{ .volume = vol, .size = parseAvg(text[eq + 1 ..]) });
            } else {
                self.avg_obj_size = parseAvg(text);
            }
        } else {
            return false;
        }
        return true;
    }

    /// The avg_obj_size that sized stripes of `volume`.
    pub fn avgObjSize(self: *const Common, volume: i32) u32 {
        return self.cacheConfig(null).avgObjSize(volume);
    }

    /// The options as a `Cache` takes them.
    pub fn cacheConfig(self: *const Common, volumes: ?[]const i32) cache.Config {
        return .{
            .hash_type = self.hash_type,
            .avg_obj_size = self.avg_obj_size,
            .volume_avg_obj_size = self.volume_avg_obj_size.items,
            .volumes = volumes,
            .recover = self.recover,
        };
    }

    fn parseAvg(text: []const u8) u32 {
        const n = std.fmt.parseInt(u32, text, 10) catch fatal("bad --avg-obj-size '{s}'", .{text});
        if (n == 0) fatal("--avg-obj-size must be positive", .{});
        return n;
    }

    /// `Store::read_config`: the spans of storage.yaml in its order, each
    /// named and seeded as ATS names and seeds it, and the volumes' own
    /// avg_obj_size.
    fn loadStorage(self: *Common, gpa: std.mem.Allocator, path: []const u8) !void {
        if (self.storage != null) fatal("--storage given twice", .{});
        if (self.spans.items.len != 0) fatal("--storage: the spans are storage.yaml's; no --span", .{});
        if (self.volume_avg_obj_size.items.len != 0) fatal("--storage: the volumes' avg_obj_size are storage.yaml's; no --avg-obj-size VOL=N", .{});
        var msg: []const u8 = "";
        const io = std.Io.Threaded.global_single_threaded.io();
        const c = storage.load(gpa, io, path, &msg) catch |err| switch (err) {
            error.NotYaml => fatal("--storage {s}: ATS reads a name not ending in .yaml as the legacy storage.config, which is not ported", .{path}),
            error.Invalid => fatal("--storage: failed to load {s}: {s} (ATS runs without a cache)", .{ path, msg }),
            else => |e| return e,
        };
        for (c.notes) |n| std.debug.print("cyc: note: {s}: {s}\n", .{ path, n });
        if (c.spans.len == 0) fatal("--storage {s}: no spans", .{path});
        for (c.spans) |s| {
            // Layout::relative: ATS resolves a relative path against its
            // install prefix, which cyclone does not know.
            if (!std.fs.path.isAbsolute(s.path)) fatal("--storage: span '{s}' has the relative path '{s}', which ATS resolves against its install prefix: give it absolute", .{ s.name, s.path });
            try self.spans.append(gpa, .{ .path = s.path, .seed = s.hash_seed, .name = s.name, .size = if (s.size > 0) s.size else null });
        }
        for (c.volumes) |v| if (v.avg_obj_size > 0)
            try self.volume_avg_obj_size.append(gpa, .{ .volume = v.volume.number, .size = @intCast(v.avg_obj_size) });
        self.storage = c;
    }

    /// The volumes of `--storage` that set `fragment_size`, which the
    /// writing tools do not port: the first, or null.
    pub fn fragmentSizeVolume(self: *const Common) ?i32 {
        const c = self.storage orelse return null;
        for (c.volumes) |v| if (v.fragment_size > 0) return v.volume.number;
        return null;
    }

    fn lastSpan(self: *Common, flag: []const u8) *SpanArg {
        if (self.storage != null) fatal("{s}: the spans are --storage's", .{flag});
        if (self.spans.items.len == 0) fatal("{s} must follow a --span", .{flag});
        return &self.spans.items[self.spans.items.len - 1];
    }
};

/// `--record NAME=VALUE`: a records.yaml setting that changes alternate
/// selection.
pub fn parseRecord(cfg: *select.Config, text: []const u8) void {
    const eq = std.mem.indexOfScalar(u8, text, '=') orelse fatal("--record wants NAME=VALUE, got '{s}'", .{text});
    const name = text[0..eq];
    const value = text[eq + 1 ..];
    if (std.mem.eql(u8, name, "proxy.config.http.global_user_agent_header")) {
        cfg.global_user_agent_header = value.len != 0;
        return;
    }
    const n = std.fmt.parseInt(u8, value, 10) catch fatal("--record {s}: bad value '{s}'", .{ name, value });
    const ignore = .{
        .{ "proxy.config.http.cache.ignore_accept_mismatch", "ignore_accept_mismatch" },
        .{ "proxy.config.http.cache.ignore_accept_charset_mismatch", "ignore_accept_charset_mismatch" },
        .{ "proxy.config.http.cache.ignore_accept_encoding_mismatch", "ignore_accept_encoding_mismatch" },
        .{ "proxy.config.http.cache.ignore_accept_language_mismatch", "ignore_accept_language_mismatch" },
    };
    inline for (ignore) |r| if (std.mem.eql(u8, name, r[0])) {
        if (n > 2) fatal("--record {s}: want 0, 1 or 2", .{name});
        @field(cfg, r[1]) = @intCast(n);
        return;
    };
    if (std.mem.eql(u8, name, "proxy.config.http.normalize_ae")) {
        if (n > 5) fatal("--record {s}: want 0 to 5", .{name});
        cfg.normalize_ae = @intCast(n);
        return;
    }
    fatal("--record: '{s}' does not change alternate selection", .{name});
}

/// Prints `cyc: <message>` to stderr and exits with status 2.
/// A cache key given as hex (as cyc-key prints it), or else a URL to make
/// one from.
pub fn parseKeyOrUrl(hash_type: HashType, text: []const u8) error{BadUrl}!CacheKey {
    if (text.len == hash_type.keyLen() * 2) {
        if (CacheKey.parseHex(hash_type, text)) |k| return k else |_| {}
    }
    return url.cacheKey(text, hash_type, .{}) catch error.BadUrl;
}

/// `--volumes N,M,...`.
pub fn parseVolumes(arena: std.mem.Allocator, text: []const u8) ![]const i32 {
    var list: std.ArrayList(i32) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |p| {
        const v = std.fmt.parseInt(i32, std.mem.trim(u8, p, " "), 10) catch fatal("bad --volumes '{s}'", .{text});
        try list.append(arena, v);
    }
    return list.items;
}

pub fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("cyc: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

pub fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

test ArgIterator {
    const argv = [_][:0]const u8{ "cyc-key", "--hash", "sha256", "--span", "a.db", "--seed", "/dev/sdb", "--skip", "0x4000", "--span", "b.db", "--avg-obj-size", "16000", "--avg-obj-size", "2=4096" };
    var it: ArgIterator = .init(&argv);
    var common: Common = .{};
    defer common.spans.deinit(std.testing.allocator);
    while (it.next()) |arg| {
        try std.testing.expect(try common.parse(std.testing.allocator, arg, &it));
    }
    try std.testing.expectEqual(HashType.sha256, common.hash_type);
    try std.testing.expectEqualStrings("a.db", common.spans.items[0].path);
    try std.testing.expectEqualStrings("/dev/sdb", common.spans.items[0].seed.?);
    try std.testing.expectEqual(0x4000, common.spans.items[0].skip.?);
    try std.testing.expectEqual(null, common.spans.items[1].seed);
    try std.testing.expectEqual(16000, common.avgObjSize(1));
    try std.testing.expectEqual(4096, common.avgObjSize(2));
    common.volume_avg_obj_size.deinit(std.testing.allocator);
}
