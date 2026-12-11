//! storage.yaml, read as ATS master reads it (`StorageParser::parse_content`
//! in src/config/storage.cc, then `Store::read_config`): its spans, in
//! order, and its volumes. Only the YAML form: ATS reads a file whose name
//! does not end in ".yaml" as the legacy storage.config, which is not
//! ported.

const std = @import("std");
const yaml = @import("yaml.zig");
const init = @import("init.zig");

/// `StorageSpanEntry`.
pub const Span = struct {
    name: []const u8,
    path: []const u8,
    /// `hash_seed`: the text that seeds the span's stripe hashes in place
    /// of its path.
    hash_seed: ?[]const u8 = null,
    /// `size` in bytes, 0 if not given.
    size: u64 = 0,
};

/// `StorageVolumeEntry`: what lays the volume out (`volume`) and the rest
/// of its settings.
pub const Volume = struct {
    volume: init.Volume,
    ram_cache: bool = true,
    ram_cache_size: i64 = -1,
    ram_cache_cutoff: i64 = -1,
    /// -1: proxy.config.cache.min_average_object_size.
    avg_obj_size: i64 = -1,
    /// -1: proxy.config.cache.target_fragment_size.
    fragment_size: i64 = -1,
};

pub const Config = struct {
    spans: []const Span = &.{},
    volumes: []const Volume = &.{},
    /// ATS's notes (unknown keys): it reads the file all the same.
    notes: []const []const u8 = &.{},

    /// The volumes as `init.layOut` takes them.
    pub fn layoutVolumes(c: Config, arena: std.mem.Allocator) ![]init.Volume {
        const out = try arena.alloc(init.Volume, c.volumes.len);
        for (c.volumes, out) |v, *o| o.* = v.volume;
        return out;
    }
};

pub const Error = error{Invalid} || std.mem.Allocator.Error;

/// `StorageParser::parse_content`. On `error.Invalid`, `msg` holds ATS's
/// reason (ATS then fails to load storage.yaml and runs without a cache).
pub fn parse(arena: std.mem.Allocator, text: []const u8, msg: *[]const u8) Error!Config {
    var diag: yaml.Diag = .{};
    const root = yaml.parse(arena, text, &diag) catch |err| switch (err) {
        error.Syntax => return invalid(arena, msg, "YAML parse error at line {d}: {s}", .{ diag.line, diag.msg }),
        else => |e| return e,
    };
    var p: Parser = .{ .arena = arena, .msg = msg };
    return p.config(root);
}

/// `StorageParser::parse`: the file's text, parsed.
pub fn load(arena: std.mem.Allocator, io: std.Io, path: []const u8, msg: *[]const u8) (Error || error{NotYaml})!Config {
    if (!std.mem.endsWith(u8, path, ".yaml")) return error.NotYaml;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch |err|
        return invalid(arena, msg, "Cannot open storage configuration \"{s}\" - {s}", .{ path, @errorName(err) });
    return parse(arena, text, msg);
}

fn invalid(arena: std.mem.Allocator, msg: *[]const u8, comptime f: []const u8, args: anytype) Error {
    msg.* = try std.fmt.allocPrint(arena, f, args);
    return error.Invalid;
}

const max_volume_idx = 255;

const Parser = struct {
    arena: std.mem.Allocator,
    msg: *[]const u8,
    notes: std.ArrayList([]const u8) = .empty,

    fn fail(p: *Parser, comptime f: []const u8, args: anytype) Error {
        return invalid(p.arena, p.msg, f, args);
    }

    fn config(p: *Parser, root: yaml.Node) Error!Config {
        if (root == .null) return .{};
        const cache = root.get("cache") orelse return p.fail("expected a top-level 'cache' node in storage.yaml", .{});
        try p.validate(cache, &.{ "spans", "volumes" });

        var spans: std.ArrayList(Span) = .empty;
        if (cache.get("spans")) |n| {
            if (n != .seq) return p.fail("expected sequence for 'cache.spans'", .{});
            for (n.seq) |s| {
                try p.validate(s, &.{ "name", "path", "size", "hash_seed" });
                try spans.append(p.arena, try p.span(s));
            }
        }

        var volumes: std.ArrayList(Volume) = .empty;
        if (cache.get("volumes")) |n| {
            if (n != .seq) return p.fail("expected sequence for 'cache.volumes'", .{});
            var total_percent: i32 = 0;
            for (n.seq) |v| {
                try p.validate(v, &.{ "id", "scheme", "size", "ram_cache", "ram_cache_size", "ram_cache_cutoff", "avg_obj_size", "fragment_size", "spans" });
                if (v.get("spans")) |refs| if (refs == .seq) for (refs.seq) |r| try p.validate(r, &.{ "use", "size" });
                const vol = try p.volume(v);
                for (volumes.items) |o| if (o.volume.number == vol.volume.number)
                    return p.fail("duplicate volume id {d} at line {d}", .{ vol.volume.number, v.line() });
                if (vol.volume.size == .percent) {
                    total_percent += vol.volume.size.percent;
                    if (total_percent > 100) return p.fail("total volume size exceeds 100%", .{});
                }
                try volumes.append(p.arena, vol);
            }
        }
        return .{ .spans = spans.items, .volumes = volumes.items, .notes = p.notes.items };
    }

    /// `validate_map`: a note for each unknown key; not a mapping is an
    /// error.
    fn validate(p: *Parser, n: yaml.Node, comptime keys: []const []const u8) Error!void {
        if (n != .map) return p.fail("expected a map node at line {d}", .{n.line()});
        for (n.map, 0..) |pair, i| {
            const known = inline for (keys) |k| {
                if (std.mem.eql(u8, pair.key, k)) break true;
            } else false;
            if (known) continue;
            const seen = for (n.map[0..i]) |o| {
                if (std.mem.eql(u8, o.key, pair.key)) break true;
            } else false;
            if (!seen) try p.notes.append(p.arena, try std.fmt.allocPrint(p.arena, "ignoring unknown key '{s}' at line {d}", .{ pair.key, pair.line }));
        }
    }

    /// `as<std::string>()` of a scalar.
    fn string(p: *Parser, n: yaml.Node, what: []const u8) Error![]const u8 {
        return switch (n) {
            .scalar => |s| s.text,
            else => p.fail("bad '{s}' at line {d}: not a scalar", .{ what, n.line() }),
        };
    }

    /// `convert<StorageSpanEntry>::decode`.
    fn span(p: *Parser, n: yaml.Node) Error!Span {
        var s: Span = .{
            .name = try p.string(n.get("name") orelse return p.fail("missing 'name' argument in cache.spans[] at line {d}", .{n.line()}), "name"),
            .path = try p.string(n.get("path") orelse return p.fail("missing 'path' argument in cache.spans[] at line {d}", .{n.line()}), "path"),
        };
        if (n.get("size")) |v| {
            const text = try p.string(v, "size");
            const bytes = parseByteSize(text) orelse return p.fail("invalid 'size' value in cache.spans[]: {s}", .{text});
            s.size = @intCast(bytes);
        }
        if (n.get("hash_seed")) |v| s.hash_seed = try p.string(v, "hash_seed");
        return s;
    }

    /// `convert<StorageVolumeEntry>::decode`.
    fn volume(p: *Parser, n: yaml.Node) Error!Volume {
        const id_node = n.get("id") orelse return p.fail("missing 'id' argument in cache.volumes[] at line {d}", .{n.line()});
        const id_text = try p.string(id_node, "id");
        const id = yamlInt(id_text) orelse return p.fail("bad 'id' at line {d}: {s}", .{ id_node.line(), id_text });
        if (id < 1 or id > max_volume_idx) return p.fail("volume id out of range [1, 255]: {s}", .{id_text});
        var v: Volume = .{ .volume = .{ .number = @intCast(id), .size = .empty } };
        if (n.get("scheme")) |s| {
            const text = try p.string(s, "scheme");
            if (!std.mem.eql(u8, text, "http")) return p.fail("unsupported scheme '{s}' in cache.volumes[]", .{text});
        }
        if (n.get("size")) |s| v.volume.size = try p.size(s);
        if (n.get("ram_cache")) |s| {
            const text = try p.string(s, "ram_cache");
            v.ram_cache = yamlBool(text) orelse return p.fail("bad 'ram_cache' at line {d}: {s}", .{ s.line(), text });
        }
        inline for (.{ "ram_cache_size", "ram_cache_cutoff", "avg_obj_size", "fragment_size" }) |key| {
            if (n.get(key)) |s| {
                const text = try p.string(s, key);
                const b = parseByteSize(text) orelse return p.fail("invalid '" ++ key ++ "' value: {s}", .{text});
                @field(v, key) = switch (comptime std.mem.eql(u8, key, "avg_obj_size") or std.mem.eql(u8, key, "fragment_size")) {
                    // static_cast<int>
                    true => @as(i32, @truncate(b)),
                    false => b,
                };
            }
        }
        if (n.get("spans")) |s| {
            if (s != .seq) return p.fail("expected sequence for 'spans' in cache.volumes[] at line {d}", .{n.line()});
            const refs = try p.arena.alloc(init.SpanUse, s.seq.len);
            for (s.seq, refs) |r, *u| {
                const use = r.get("use") orelse return p.fail("missing 'use' argument in cache.volumes[].spans[] at line {d}", .{r.line()});
                u.* = .{ .use = try p.string(use, "use") };
                if (r.get("size")) |z| u.size = try p.size(z);
            }
            v.volume.spans = refs;
        }
        return v;
    }

    /// `parse_size_string`: `N%` (to 100) or bytes, kept in MB. An
    /// absolute size of 0 MB is no size (`Size::is_empty`).
    fn size(p: *Parser, n: yaml.Node) Error!init.Size {
        const text = try p.string(n, "size");
        if (text.len == 0 or !std.ascii.isDigit(text[0])) return p.fail("invalid size value: {s}", .{text});
        if (text[text.len - 1] == '%') {
            // std::stoi: the leading digits.
            const digits = leadingDigits(text);
            const pc = std.fmt.parseInt(i32, digits, 10) catch return p.fail("invalid size value: {s}", .{text});
            if (pc > 100) return p.fail("invalid size value: {s}", .{text});
            return .{ .percent = pc };
        }
        const bytes = parseByteSize(text) orelse return p.fail("invalid size value: {s}", .{text});
        const mb = @divTrunc(@divTrunc(bytes, 1024), 1024);
        return if (mb == 0) .empty else .{ .mb = mb };
    }
};

fn leadingDigits(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    return s[0..i];
}

/// `parse_byte_size`: a digit first, then `ink_atoi64`: decimal (or `0x`
/// hex) digits, one K, M, G or T multiplying by 2^10 to 2^40, and whatever
/// follows ignored.
pub fn parseByteSize(s: []const u8) ?i64 {
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return null;
    var num: i64 = 0;
    var i: usize = 0;
    if (s.len > 1 and s[0] == '0' and s[1] == 'x') {
        i = 2;
        while (i < s.len and std.ascii.isHex(s[i])) : (i += 1)
            num = (num << 4) +% (std.fmt.charToDigit(s[i], 16) catch unreachable);
        return num;
    }
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) num = num *% 10 +% (s[i] - '0');
    if (i < s.len) num = switch (s[i]) {
        'K' => num *% (1 << 10),
        'M' => num *% (1 << 20),
        'G' => num *% (1 << 30),
        'T' => num *% (1 << 40),
        else => num,
    };
    return num;
}

/// yaml-cpp's `as<int>` (`YAML_DEFINE_CONVERT_STREAMABLE`): `stream >>
/// int` with the base unset, as strtol's base 0 (0x or 0X hex, a leading
/// 0 octal: `010` is 8), its sign optional, the whole scalar read and the
/// value an int.
fn yamlInt(s: []const u8) ?i32 {
    var t = s;
    var neg = false;
    if (t.len > 0 and (t[0] == '-' or t[0] == '+')) {
        neg = t[0] == '-';
        t = t[1..];
    }
    if (t.len == 0) return null;
    const base: u8, const digits = if (t.len > 2 and t[0] == '0' and (t[1] == 'x' or t[1] == 'X'))
        .{ 16, t[2..] }
    else if (t.len > 1 and t[0] == '0')
        .{ 8, t[1..] }
    else
        .{ 10, t };
    for (digits) |c| _ = std.fmt.charToDigit(c, base) catch return null;
    const n = std.fmt.parseInt(i64, digits, base) catch return null;
    return std.math.cast(i32, if (neg) -n else n);
}

/// yaml-cpp's `as<bool>`: y, yes, true, on and their negatives, in lower
/// case, capitalized or upper case.
fn yamlBool(s: []const u8) ?bool {
    const names = [_]struct { []const u8, bool }{
        .{ "y", true },    .{ "n", false },     .{ "yes", true }, .{ "no", false },
        .{ "true", true }, .{ "false", false }, .{ "on", true },  .{ "off", false },
    };
    for (names) |e| {
        const name, const val = e;
        if (std.mem.eql(u8, s, name)) return val;
        if (s.len == name.len and std.ascii.toUpper(s[0]) == s[0] and std.ascii.eqlIgnoreCase(s, name)) {
            // "True" or "TRUE", not "tRUE".
            const rest_upper = for (s[1..]) |c| {
                if (std.ascii.isLower(c)) break false;
            } else true;
            const rest_lower = for (s[1..]) |c| {
                if (std.ascii.isUpper(c)) break false;
            } else true;
            if (rest_upper or rest_lower) return val;
        }
    }
    return null;
}

// ATS's own tests of StorageParser (src/config/unit_tests/test_storage.cc).

const spans_only_yaml =
    \\cache:
    \\  spans:
    \\    - name: span-1
    \\      path: /var/cache/span1
    \\      size: 10G
    \\    - name: span-2
    \\      path: /var/cache/span2
    \\      hash_seed: myseed
    \\
;

fn testParse(arena: std.mem.Allocator, text: []const u8) Error!Config {
    var msg: []const u8 = "";
    return parse(arena, text, &msg);
}

test "ATS: spans-only config" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const c = try testParse(arena_state.allocator(), spans_only_yaml);
    try std.testing.expectEqual(2, c.spans.len);
    try std.testing.expectEqual(0, c.volumes.len);
    try std.testing.expectEqualStrings("span-1", c.spans[0].name);
    try std.testing.expectEqualStrings("/var/cache/span1", c.spans[0].path);
    try std.testing.expectEqual(10 << 30, c.spans[0].size);
    try std.testing.expect(c.spans[0].hash_seed == null);
    try std.testing.expectEqualStrings("span-2", c.spans[1].name);
    try std.testing.expectEqualStrings("myseed", c.spans[1].hash_seed.?);
}

test "ATS: volumes config" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const c = try testParse(arena_state.allocator(),
        \\cache:
        \\  spans:
        \\    - name: span-1
        \\      path: /dev/sdb
        \\  volumes:
        \\    - id: 1
        \\      scheme: http
        \\      size: 60%
        \\    - id: 2
        \\      size: 40%
        \\
    );
    try std.testing.expectEqual(2, c.volumes.len);
    try std.testing.expectEqual(1, c.volumes[0].volume.number);
    try std.testing.expectEqual(init.Size{ .percent = 60 }, c.volumes[0].volume.size);
    try std.testing.expect(c.volumes[0].ram_cache);
    try std.testing.expectEqual(2, c.volumes[1].volume.number);
    try std.testing.expectEqual(init.Size{ .percent = 40 }, c.volumes[1].volume.size);
}

test "ATS: full spans and volumes config" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const c = try testParse(arena_state.allocator(),
        \\cache:
        \\  spans:
        \\    - name: span-1
        \\      path: /dev/sdb
        \\    - name: span-2
        \\      path: /dev/sdc
        \\      hash_seed: abc123
        \\  volumes:
        \\    - id: 1
        \\      scheme: http
        \\      size: 50%
        \\      ram_cache: true
        \\      ram_cache_size: 1G
        \\      ram_cache_cutoff: 256K
        \\      avg_obj_size: 8K
        \\      fragment_size: 512K
        \\    - id: 2
        \\      spans:
        \\        - use: span-1
        \\          size: 75%
        \\        - use: span-2
        \\
    );
    try std.testing.expectEqual(2, c.spans.len);
    try std.testing.expectEqualStrings("abc123", c.spans[1].hash_seed.?);
    const v1 = c.volumes[0];
    try std.testing.expectEqual(init.Size{ .percent = 50 }, v1.volume.size);
    try std.testing.expect(v1.ram_cache);
    try std.testing.expectEqual(1 << 30, v1.ram_cache_size);
    try std.testing.expectEqual(256 << 10, v1.ram_cache_cutoff);
    try std.testing.expectEqual(8 << 10, v1.avg_obj_size);
    try std.testing.expectEqual(512 << 10, v1.fragment_size);
    const v2 = c.volumes[1].volume;
    try std.testing.expectEqual(2, v2.number);
    try std.testing.expectEqual(2, v2.spans.len);
    try std.testing.expectEqualStrings("span-1", v2.spans[0].use);
    try std.testing.expectEqual(init.Size{ .percent = 75 }, v2.spans[0].size);
    try std.testing.expectEqualStrings("span-2", v2.spans[1].use);
    try std.testing.expectEqual(init.Size.empty, v2.spans[1].size);
}

test "ATS: errors (duplicate id, over 100%, no cache key, bad YAML) and notes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.Invalid, testParse(arena,
        \\cache:
        \\  spans:
        \\    - name: span-1
        \\      path: /dev/sdb
        \\  volumes:
        \\    - id: 1
        \\    - id: 1
        \\
    ));
    try std.testing.expectError(error.Invalid, testParse(arena,
        \\cache:
        \\  spans:
        \\    - name: span-1
        \\      path: /dev/sdb
        \\  volumes:
        \\    - id: 1
        \\      size: 70%
        \\    - id: 2
        \\      size: 40%
        \\
    ));
    try std.testing.expectError(error.Invalid, testParse(arena, "spans:\n  - name: x\n    path: /tmp\n"));
    try std.testing.expectError(error.Invalid, testParse(arena, "cache: [not: valid: yaml"));
    const c = try testParse(arena,
        \\cache:
        \\  spans:
        \\    - name: span-1
        \\      path: /dev/sdb
        \\      unknown_key: value
        \\
    );
    try std.testing.expectEqual(1, c.spans.len);
    try std.testing.expectEqual(1, c.notes.len);
    try std.testing.expectEqual(0, (try testParse(arena, "")).spans.len);
}

test "sizes as ATS reads them" {
    try std.testing.expectEqual(10 << 30, parseByteSize("10G").?);
    try std.testing.expectEqual(100 << 20, parseByteSize("100Mx").?);
    try std.testing.expectEqual(5, parseByteSize("5k").?);
    try std.testing.expectEqual(null, parseByteSize("M1"));
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = try testParse(arena,
        \\cache:
        \\  volumes:
        \\    - id: 1
        \\      size: 100K
        \\    - id: 2
        \\      size: 384M
        \\    - id: 3
        \\      size: 0%
        \\
    );
    try std.testing.expectEqual(init.Size.empty, c.volumes[0].volume.size);
    try std.testing.expectEqual(init.Size{ .mb = 384 }, c.volumes[1].volume.size);
    try std.testing.expectEqual(init.Size{ .percent = 0 }, c.volumes[2].volume.size);
    try std.testing.expectError(error.Invalid, testParse(arena, "cache:\n  volumes:\n    - id: 1\n      size: 101%\n"));
    try std.testing.expectError(error.Invalid, testParse(arena, "cache:\n  volumes:\n    - id: 256\n"));
    try std.testing.expectError(error.Invalid, testParse(arena, "cache:\n  volumes:\n    - id: 1x\n"));
    try std.testing.expectEqual(8, (try testParse(arena, "cache:\n  volumes:\n    - id: 010\n")).volumes[0].volume.number);
    try std.testing.expectEqual(16, (try testParse(arena, "cache:\n  volumes:\n    - id: 0x10\n")).volumes[0].volume.number);
    try std.testing.expectError(error.Invalid, testParse(arena, "cache:\n  volumes:\n    - id: 09\n"));
    try std.testing.expectError(error.Invalid, testParse(arena, "cache:\n  volumes:\n    - id: 0o7\n"));
    try std.testing.expectError(error.Invalid, testParse(arena, "cache:\n  volumes:\n    - id: 1\n      scheme: none\n"));
    try std.testing.expect(yamlBool("Yes").?);
    try std.testing.expect(!yamlBool("OFF").?);
    try std.testing.expectEqual(null, yamlBool("oN"));
}
