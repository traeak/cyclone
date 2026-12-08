//! Encoding alternates: the inverse of `http.zig`. Builds the bytes of an
//! `HTTPCacheAlt` and its two marshalled `HdrHeap`s from decoded headers,
//! so that ATS master's `HTTPInfo::unmarshal` reads back the same headers
//! with the same derived state as if ATS had parsed and stored them.
//!
//! The bytes are not what ATS itself would write. `HdrHeap::marshal`
//! copies a header's heaps as they are, dead objects and abandoned strings
//! included, so its output depends on the header's history. Here every heap
//! is compact: the header, `HTTPHdrImpl`, the `URLImpl` (requests),
//! `MIMEHdrImpl` with its inline field block, further field blocks, then
//! the strings.
//!
//! The alternate is written with magic `MARSHALED`, which carries no
//! well-known-string identity, so ATS's reader rebuilds every index into
//! its token table: the method and scheme indexes, each field's
//! `m_wks_idx`, presence bits and slot accelerators
//! (`recompute_alt_wks_indices` in HTTP.cc). What the reader does not
//! rebuild is computed here as ATS computes it when a header is parsed:
//! duplicate chains, the cooked Cache-Control and Pragma values, the
//! version, and the URL's port, type and empty-path flag.
//!
//! The fragment offset table is written in full (Docs of version 24.2 and
//! later).

const std = @import("std");
const http = @import("http.zig");

const L = http.layout;

/// Offsets beyond the decoder's, from the compiled structs
/// (`src/testdata/hdr_layout.txt`; a test checks them).
pub const layout = struct {
    pub const alt_unmarshal_len = 8;

    pub const heap_ronly_heaps = 3; // HDR_BUF_RONLY_HEAPS

    pub const http_method_wks_idx = 34;

    pub const mime_free_slot = 4;
    pub const mime_presence_bits = 8;
    pub const mime_slot_accelerators = 16;
    pub const mime_cooked = 32; // MIMECookedCacheControl, then MIMECookedPragma
    pub const mime_cooked_pragma = 32 + 20;
    pub const mime_fblock_list_tail = 56;

    pub const field_next_dup = 16;
    pub const field_wks_idx = 24;
    pub const field_readiness_shift = 28;
    pub const field_flags_shift = 30;
    pub const field_flags_dup_head = 1;
    pub const field_flags_cooked = 2;

    pub const url_scheme_wks_idx = 104;
    pub const url_port = 106;
    pub const url_clean_bit = 16;

    pub const obj_url = 2;
    pub const obj_http_header = 3;
    pub const obj_mime_header = 4;
    pub const obj_field_block = 5;

    pub const url_type_none = 0;
    pub const url_type_http = 1;
    pub const url_type_https = 2;
};

/// `MIME_COOKED_MASK_CC_*`: the Cache-Control directives ATS recognizes.
pub const cc = struct {
    pub const max_age: u32 = 1 << 0;
    pub const no_cache: u32 = 1 << 1;
    pub const no_store: u32 = 1 << 2;
    pub const no_transform: u32 = 1 << 3;
    pub const max_stale: u32 = 1 << 4;
    pub const min_fresh: u32 = 1 << 5;
    pub const only_if_cached: u32 = 1 << 6;
    pub const public: u32 = 1 << 7;
    pub const private: u32 = 1 << 8;
    pub const must_revalidate: u32 = 1 << 9;
    pub const proxy_revalidate: u32 = 1 << 10;
    pub const s_maxage: u32 = 1 << 11;
    pub const need_revalidate_once: u32 = 1 << 12;
};

/// The directive names and their masks (HdrToken.cc). Matched as ATS's
/// tokenizer does: whole token, ASCII case-insensitive.
const cc_tokens = [_]struct { []const u8, u32 }{
    .{ "max-age", cc.max_age },
    .{ "no-cache", cc.no_cache },
    .{ "no-store", cc.no_store },
    .{ "no-transform", cc.no_transform },
    .{ "max-stale", cc.max_stale },
    .{ "min-fresh", cc.min_fresh },
    .{ "only-if-cached", cc.only_if_cached },
    .{ "public", cc.public },
    .{ "private", cc.private },
    .{ "must-revalidate", cc.must_revalidate },
    .{ "proxy-revalidate", cc.proxy_revalidate },
    .{ "s-maxage", cc.s_maxage },
    .{ "need-revalidate-once", cc.need_revalidate_once },
};

/// `MIMECooked`: what ATS keeps of Cache-Control and Pragma.
pub const Cooked = struct {
    mask: u32 = 0,
    max_age: i32 = 0,
    s_maxage: i32 = 0,
    max_stale: i32 = 0,
    min_fresh: i32 = 0,
    pragma_no_cache: bool = false,
};

pub const Options = struct {
    /// `proxy.config.http.cache.targeted_cache_control_headers`: fields
    /// that take Cache-Control's place in the response when present, first
    /// match wins (e.g. "CDN-Cache-Control"). HttpSM cooks the server
    /// response with them; the request is cooked without.
    targeted_cache_control: []const []const u8 = &.{},
};

pub const Error = error{
    /// A string or the heap is longer than ATS's length fields hold.
    TooLong,
    /// A header that is neither request nor response.
    BadPolarity,
};

/// Bytes `encodeAlternate` writes for `alt`.
pub fn alternateLength(alt: *const http.Alternate) Error!usize {
    var n: usize = L.alt_size + fragTableLen(alt.frag_offsets.len);
    if (alt.request) |*h| n += try heapLength(h);
    if (alt.response) |*h| n += try heapLength(h);
    return n;
}

/// Encodes every alternate, one after another, as a head Doc's header
/// (`CacheHTTPInfoVector::marshal`).
pub fn encodeVector(gpa: std.mem.Allocator, alts: []const http.Alternate, opts: Options) (Error || error{OutOfMemory})![]u8 {
    var total: usize = 0;
    for (alts) |*a| total += try alternateLength(a);
    const buf = try gpa.alloc(u8, total);
    errdefer gpa.free(buf);
    var at: usize = 0;
    for (alts) |*a| at += try encodeAlternate(a, opts, buf[at..]);
    std.debug.assert(at == total);
    return buf;
}

/// Writes `alt` at the start of `out`, which must hold `alternateLength`
/// bytes; returns that length. Of `alt`, `magic`, `wks_identity` and
/// `marshal_len` are not used.
pub fn encodeAlternate(alt: *const http.Alternate, opts: Options, out: []u8) Error!usize {
    const len = try alternateLength(alt);
    std.debug.assert(out.len >= len);
    const b = out[0..len];
    @memset(b, 0);

    // HTTPInfo::marshal: the HTTPCacheAlt, with its pointers as offsets.
    wr(u32, b, L.alt_magic_at, http.alt_magic.marshaled);
    wr(i32, b, layout.alt_unmarshal_len, -1);
    wr(i32, b, L.alt_id, alt.id);
    wr(i32, b, L.alt_rid, alt.rid);
    @memcpy(b[L.alt_object_key..][0..16], alt.object_key.bytes[0..16]);
    wr(i64, b, L.alt_object_size, alt.object_size);
    wr(i64, b, L.alt_request_sent_time, alt.request_sent_time);
    wr(i64, b, L.alt_response_received_time, alt.response_received_time);

    const frags = alt.frag_offsets;
    wr(i32, b, L.alt_frag_offset_count, @intCast(frags.len));
    for (frags[0..@min(frags.len, L.n_integral_frag_offsets)], 0..) |f, i| wr(u64, b, L.alt_integral_frag_offsets + 8 * i, f);
    var at: usize = L.alt_size;
    if (frags.len > L.n_integral_frag_offsets) {
        wr(u64, b, L.alt_frag_offsets, at);
        for (frags, 0..) |f, i| wr(u64, b, at + 8 * i, f);
        at += fragTableLen(frags.len);
    }

    // The rest of each HTTPHdr (cached host, port, URL) stays zero, as in
    // a newly constructed one; only m_heap is read.
    if (alt.request) |*h| {
        wr(u64, b, L.alt_request_hdr, at);
        at += try encodeHeap(h, &.{}, b[at..]);
    }
    if (alt.response) |*h| {
        wr(u64, b, L.alt_response_hdr, at);
        at += try encodeHeap(h, opts.targeted_cache_control, b[at..]);
    }
    std.debug.assert(at == len);
    return len;
}

fn fragTableLen(count: usize) usize {
    return if (count > L.n_integral_frag_offsets) 8 * count else 0;
}

fn wr(comptime T: type, b: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], v, .little);
}

fn blockCount(fields: usize) usize {
    return @max(1, std.math.divCeil(usize, fields, L.slots_per_block) catch unreachable);
}

fn objectsLength(h: *const http.Header) usize {
    var n: usize = L.heap_hdr_size + L.http_size + L.mime_size + (blockCount(h.fields.len) - 1) * L.fblock_size;
    if (h.polarity == .request and h.url != null) n += L.url_size;
    return n;
}

fn stringsLength(h: *const http.Header) usize {
    var n: usize = 0;
    switch (h.polarity) {
        .request => {
            n += h.method.len;
            if (h.url) |u| inline for (url_parts) |p| {
                n += if (comptime std.mem.eql(u8, p, "port")) urlPort(&u).text.len else @field(u, p).len;
            };
        },
        else => n += h.reason.len,
    }
    for (h.fields) |f| n += f.name.len + f.value.len;
    return n;
}

fn heapLength(h: *const http.Header) Error!usize {
    if (h.polarity != .request and h.polarity != .response) return error.BadPolarity;
    const n = objectsLength(h) + stringsLength(h);
    // m_size is a u32 and m_heap_len an int; Doc lengths are u32 as well.
    if (n > std.math.maxInt(i32)) return error.TooLong;
    return std.mem.alignForward(usize, n, 8);
}

const url_parts = .{ "scheme", "user", "password", "host", "port", "path", "params", "query", "fragment" };

/// The string area of a heap being written: strings go one after another.
const Strings = struct {
    b: []u8,
    at: usize,

    /// Stores `s` and returns its offset in the heap; an empty string is
    /// a null pointer unless `present`.
    fn put(st: *Strings, s: []const u8, present: bool) u64 {
        if (s.len == 0 and !present) return 0;
        const off = st.at;
        @memcpy(st.b[off..][0..s.len], s);
        st.at += s.len;
        return off;
    }
};

fn objHeader(b: []u8, at: usize, obj_type: u8, len: usize) void {
    wr(u32, b, at, obj_type | @as(u32, @intCast(len)) << 8);
}

fn checkLen(comptime T: type, s: []const u8) Error!T {
    return std.math.cast(T, s.len) orelse error.TooLong;
}

/// `HdrHeap::marshal` of a compact heap holding `h`; returns its length.
fn encodeHeap(h: *const http.Header, targeted: []const []const u8, out: []u8) Error!usize {
    const len = try heapLength(h);
    const b = out[0..len];
    const objects = objectsLength(h);
    const strings_len = stringsLength(h);

    wr(u32, b, L.heap_magic, http.heap_magic_marshaled);
    wr(u64, b, L.heap_data_start, L.heap_hdr_size);
    wr(u32, b, L.heap_size, @intCast(objects));
    wr(u64, b, L.heap_ronly_start, objects);
    wr(i32, b, L.heap_ronly_len, @intCast(strings_len));
    var st: Strings = .{ .b = b, .at = objects };

    // HTTPHdrImpl
    var at: usize = L.heap_hdr_size;
    const hp = at;
    objHeader(b, hp, layout.obj_http_header, L.http_size);
    wr(i32, b, hp + L.http_polarity, @backingInt(h.polarity));
    b[hp + L.http_version] = h.version_major;
    b[hp + L.http_version + 1] = h.version_minor;
    at += L.http_size;
    switch (h.polarity) {
        .request => {
            wr(u64, b, hp + L.http_method, st.put(h.method, false));
            wr(u16, b, hp + L.http_method_len, try checkLen(u16, h.method));
            wr(i16, b, hp + layout.http_method_wks_idx, -1);
            if (h.url) |*u| {
                wr(u64, b, hp + L.http_url, at);
                try encodeUrl(u, b, at, &st);
                at += L.url_size;
            }
        },
        .response => {
            wr(u64, b, hp + L.http_reason, st.put(h.reason, h.has_reason));
            wr(u16, b, hp + L.http_reason_len, try checkLen(u16, h.reason));
            wr(i16, b, hp + L.http_status, h.status);
        },
        else => unreachable,
    }

    // MIMEHdrImpl, its inline field block, then the others.
    const mp = at;
    wr(u64, b, hp + L.http_fields, mp);
    objHeader(b, mp, layout.obj_mime_header, L.mime_size);
    wr(i32, b, mp + layout.mime_free_slot, -1); // MIME_FIELD_FREE_SLOT_NONE
    for (0..4) |i| wr(u32, b, mp + layout.mime_slot_accelerators + 4 * i, 0xffff_ffff);

    const n = h.fields.len;
    const blocks = blockCount(n);
    const blockAt = struct {
        fn f(mime: usize, i: usize) usize {
            return if (i == 0) mime + L.mime_first_fblock else mime + L.mime_size + (i - 1) * L.fblock_size;
        }
    }.f;
    const fieldAt = struct {
        fn f(mime: usize, i: usize) usize {
            return blockAt(mime, i / L.slots_per_block) + L.fblock_slots + (i % L.slots_per_block) * L.field_size;
        }
    }.f;
    wr(u64, b, mp + layout.mime_fblock_list_tail, blockAt(mp, blocks - 1));
    for (0..blocks) |i| {
        const bp = blockAt(mp, i);
        objHeader(b, bp, layout.obj_field_block, L.fblock_size);
        wr(u32, b, bp + L.fblock_freetop, @intCast(@min(L.slots_per_block, n - i * L.slots_per_block)));
        if (i + 1 < blocks) wr(u64, b, bp + L.fblock_next, blockAt(mp, i + 1));
    }

    // Duplicates are chained in slot order, the first one flagged as the
    // head (`mime_hdr_field_attach`).
    for (h.fields, 0..) |f, i| {
        const fp = fieldAt(mp, i);
        const head = firstNamed(h.fields[0..i], f.name) == null;
        var flags: u32 = if (head) layout.field_flags_dup_head else 0;
        // `mime_field_name_set`: Cache-Control and Pragma are cooked.
        if (std.ascii.eqlIgnoreCase(f.name, "Cache-Control") or std.ascii.eqlIgnoreCase(f.name, "Pragma"))
            flags |= layout.field_flags_cooked;
        if (firstNamed(h.fields[i + 1 ..], f.name)) |j| wr(u64, b, fp + layout.field_next_dup, fieldAt(mp, i + 1 + j));

        wr(u64, b, fp + L.field_name, st.put(f.name, false));
        // A parsed field's value is never null, even when empty.
        wr(u64, b, fp + L.field_value, st.put(f.value, true));
        wr(i16, b, fp + layout.field_wks_idx, -1);
        wr(u16, b, fp + L.field_len_name, try checkLen(u16, f.name));
        const len_value = std.math.cast(u24, f.value.len) orelse return error.TooLong;
        wr(u32, b, fp + L.field_bits, len_value | @as(u32, L.readiness_live) << layout.field_readiness_shift | flags << layout.field_flags_shift);
    }

    const c = cook(h.fields, if (h.polarity == .response) targeted else &.{});
    const cp = mp + layout.mime_cooked;
    wr(u32, b, cp, c.mask);
    wr(i32, b, cp + 4, c.max_age);
    wr(i32, b, cp + 8, c.s_maxage);
    wr(i32, b, cp + 12, c.max_stale);
    wr(i32, b, cp + 16, c.min_fresh);
    b[mp + layout.mime_cooked_pragma] = @intFromBool(c.pragma_no_cache);

    std.debug.assert(st.at == objects + strings_len);
    return len;
}

/// `URLImpl::set_port`: the number is the port's leading digits; beyond
/// 65535 the port is dropped altogether.
fn urlPort(u: *const http.Url) struct { number: u16, text: []const u8 } {
    var port: u32 = 0;
    for (u.port) |ch| {
        if (!std.ascii.isDigit(ch)) break;
        port = port * 10 + (ch - '0');
        if (port > 65535) return .{ .number = 0, .text = "" };
    }
    return .{ .number = @intCast(port), .text = u.port };
}

fn encodeUrl(u: *const http.Url, b: []u8, at: usize, st: *Strings) Error!void {
    objHeader(b, at, layout.obj_url, L.url_size);
    const port = urlPort(u);
    inline for (url_parts, 0..) |name, i| {
        const s = if (comptime std.mem.eql(u8, name, "port")) port.text else @field(u, name);
        const present = if (comptime std.mem.eql(u8, name, "query"))
            u.has_query
        else if (comptime std.mem.eql(u8, name, "fragment"))
            u.has_fragment
        else
            false;
        wr(u16, b, at + L.url_len + 2 * i, try checkLen(u16, s));
        wr(u64, b, at + L.url_ptr + 8 * i, st.put(s, present));
    }
    wr(i16, b, at + layout.url_scheme_wks_idx, -1);
    wr(u16, b, at + layout.url_port, port.number);
    // `URLImpl::set_scheme`: https and wss (any case, as well-known
    // strings) and exactly "https+unix" are HTTPS; any other scheme HTTP.
    const url_type: u32 = if (u.scheme.len == 0)
        layout.url_type_none
    else if (std.ascii.eqlIgnoreCase(u.scheme, "https") or std.ascii.eqlIgnoreCase(u.scheme, "wss") or std.mem.eql(u8, u.scheme, "https+unix"))
        layout.url_type_https
    else
        layout.url_type_http;
    // m_clean: no printed string is stored, as after any set (`url_called_set`).
    wr(u32, b, at + L.url_bits, url_type | 1 << layout.url_clean_bit | @as(u32, @intFromBool(u.path_is_empty)) << L.url_path_is_empty_bit);
}

/// Index of the first field named `name` (ASCII case-insensitive, as ATS
/// compares field names).
fn firstNamed(fields: []const http.Field, name: []const u8) ?usize {
    for (fields, 0..) |f, i| if (std.ascii.eqlIgnoreCase(f.name, name)) return i;
    return null;
}

/// `HdrCsvIter` over a field and its duplicates: comma-separated values,
/// trimmed of spaces and tabs, a leading and a trailing double quote
/// dropped, commas inside quotes kept, empty values skipped.
const CsvIter = struct {
    fields: []const http.Field,
    /// The field being read and the part of its value not yet read.
    cur: ?usize,
    value: []const u8,

    fn init(fields: []const http.Field, head: usize) CsvIter {
        return .{ .fields = fields, .cur = head, .value = fields[head].value };
    }

    fn next(it: *CsvIter) ?[]const u8 {
        while (it.cur) |f| {
            while (it.value.len != 0) {
                const v = it.value;
                var in_quote = false;
                var idx: usize = 0;
                while (idx < v.len) {
                    idx = std.mem.indexOfAnyPos(u8, v, idx, "\",") orelse v.len;
                    if (idx == v.len) break;
                    if (v[idx] == '"') {
                        // A quoted pair only inside a quoted string.
                        if (!in_quote) {
                            in_quote = true;
                        } else if (v[idx - 1] != '\\') {
                            in_quote = false;
                        }
                        idx += 1;
                    } else if (in_quote) {
                        idx += 1;
                    } else break;
                }
                // TextView::take_prefix also drops the separator.
                var item = std.mem.trim(u8, v[0..idx], " \t");
                it.value = v[@min(idx + 1, v.len)..];
                if (item.len != 0 and item[0] == '"') item = item[1..];
                if (item.len != 0 and item[item.len - 1] == '"') item = item[0 .. item.len - 1];
                if (item.len != 0) return item;
            }
            const rest = it.fields[f + 1 ..];
            it.cur = if (firstNamed(rest, it.fields[f].name)) |j| f + 1 + j else null;
            if (it.cur) |n| it.value = it.fields[n].value;
        }
        return null;
    }
};

/// `ParseRules::is_token`: ASCII, not a control character, not a tspecial.
fn isToken(ch: u8) bool {
    return ch > 31 and ch < 127 and std.mem.indexOfScalar(u8, "()<>@,;:\\\"/[]?={} \t", ch) == null;
}

/// `mime_parse_integer` from `at`: skips to the first digit or '-', then
/// reads an int32 as `std::from_chars` does (clamped when out of range).
/// `end` is where reading stopped, also when it fails.
fn parseInteger(s: []const u8, at: usize) struct { ok: bool, value: i32, end: usize } {
    var i = at;
    while (i < s.len and s[i] != 0 and !std.ascii.isDigit(s[i]) and s[i] != '-') i += 1;
    if (i == s.len or s[i] == 0) return .{ .ok = false, .value = 0, .end = i };
    const neg = s[i] == '-';
    var j = i + @intFromBool(neg);
    const digits = j;
    var v: i64 = 0;
    var overflow = false;
    while (j < s.len and std.ascii.isDigit(s[j])) : (j += 1) {
        if (!overflow) {
            v = v * 10 + (s[j] - '0');
            if (v > @as(i64, std.math.maxInt(i32)) + 1) overflow = true;
        }
    }
    // No digits: from_chars leaves the value alone (0) and the position at
    // the start.
    if (j == digits) return .{ .ok = true, .value = 0, .end = i };
    if (neg) v = -v;
    if (overflow or v > std.math.maxInt(i32) or v < std.math.minInt(i32))
        return .{ .ok = true, .value = if (neg) std.math.minInt(i32) else std.math.maxInt(i32), .end = j };
    return .{ .ok = true, .value = @intCast(v), .end = j };
}

/// `MIMEHdrImpl::recompute_cooked_stuff` (MIME.cc) over a whole header:
/// the Cache-Control directives (or the first targeted header present
/// instead), and Pragma: no-cache. A directive's argument (`token` or
/// quoted-string, as in `private="Set-Cookie"`) is skipped. Quirks kept:
/// an element with anything else after its directive is dropped, though a
/// value it set stays, and no-cache, no-store and private named anywhere
/// in it are kept; a malformed value clears the directive's bit even if
/// an earlier one set it; a valueless max-stale means any age.
pub fn cook(fields: []const http.Field, targeted: []const []const u8) Cooked {
    var c: Cooked = .{};

    var head: ?usize = null;
    for (targeted) |t| {
        head = firstNamed(fields, t);
        if (head != null) break;
    }
    if (head == null) head = firstNamed(fields, "Cache-Control");
    if (head) |h| cookCacheControl(&c, fields, h);

    if (firstNamed(fields, "Pragma")) |h| {
        const has_dups = firstNamed(fields[h + 1 ..], fields[h].name) != null;
        if (!has_dups and std.ascii.eqlIgnoreCase(fields[h].value, "no-cache")) {
            c.pragma_no_cache = true;
        } else {
            var it: CsvIter = .init(fields, h);
            while (it.next()) |item| {
                var e: usize = 0;
                while (e < item.len and isToken(item[e])) e += 1;
                if (std.ascii.eqlIgnoreCase(item[0..e], "no-cache")) c.pragma_no_cache = true;
            }
        }
    }
    return c;
}

fn cookCacheControl(c: *Cooked, fields: []const http.Field, h: usize) void {
    // Fast paths, for a single field only.
    if (firstNamed(fields[h + 1 ..], fields[h].name) == null) {
        const v = fields[h].value;
        if (std.ascii.eqlIgnoreCase(v, "public")) {
            c.mask |= cc.public;
            return;
        }
        if (std.ascii.eqlIgnoreCase(v, "private,no-cache")) {
            c.mask |= cc.private | cc.no_cache;
            return;
        }
    }

    var it: CsvIter = .init(fields, h);
    while (it.next()) |s| {
        var at: usize = 0;
        while (at < s.len and isToken(s[at])) at += 1;
        // A token ATS does not know (or knows with no Cache-Control mask)
        // sets nothing.
        const mask = for (cc_tokens) |t| {
            if (std.ascii.eqlIgnoreCase(s[0..at], t[0])) break t[1];
        } else 0;
        c.mask |= mask;
        // The bits this value set, to take back if it has trailing junk.
        var value_mask = mask;

        if (mask & (cc.max_age | cc.s_maxage | cc.max_stale | cc.min_fresh) != 0) {
            // No whitespace around '=' (RFC 7230 3.2.3).
            if (at < s.len and s[at] == '=') {
                at += 1;
                const valid = at < s.len and (std.ascii.isDigit(s[at]) or s[at] == '-');
                if (valid) {
                    const r = parseInteger(s, at - 1);
                    at = r.end;
                    if (r.ok) {
                        switch (mask) {
                            cc.max_age => c.max_age = r.value,
                            cc.min_fresh => c.min_fresh = r.value,
                            cc.max_stale => c.max_stale = r.value,
                            cc.s_maxage => c.s_maxage = r.value,
                            else => unreachable,
                        }
                    } else if (mask == cc.max_stale) {
                        c.max_stale = std.math.maxInt(i32);
                    }
                } else {
                    value_mask = 0;
                    c.mask &= ~mask;
                }
            } else if (mask == cc.max_stale) {
                // A valueless max-stale allows any staleness (RFC 9111 5.2.1.2).
                c.max_stale = std.math.maxInt(i32);
            } else {
                value_mask = 0;
                c.mask &= ~mask;
            }
        } else {
            // Field names of a qualified private or no-cache, or an
            // extension's argument.
            at = skipArgument(s, at);
        }

        while (at < s.len and (s[at] == ' ' or s[at] == '\t')) at += 1;
        if (at < s.len) {
            c.mask &= ~value_mask;
            c.mask |= restrictiveIn(s);
        }
    }
}

/// `skip_cc_argument` (MIME.cc): past an optional `=` and a token or
/// quoted-string (RFC 9111 5.2). The CSV iterator has dropped a closing
/// quote at the end of the element, so a missing one is accepted.
fn skipArgument(s: []const u8, start: usize) usize {
    var at = start;
    if (at >= s.len or s[at] != '=') return at;
    at += 1;
    if (at < s.len and s[at] == '"') {
        at += 1;
        while (at < s.len and s[at] != '"') : (at += 1) {
            if (s[at] == '\\' and at + 1 < s.len) at += 1;
        }
        if (at < s.len) at += 1;
    } else {
        while (at < s.len and isToken(s[at])) at += 1;
    }
    return at;
}

/// `restrictive_cc_directives_in` (MIME.cc): the no-cache, no-store and
/// private bits of every token anywhere in a malformed element.
fn restrictiveIn(s: []const u8) u32 {
    var mask: u32 = 0;
    var at: usize = 0;
    while (at < s.len) {
        if (!isToken(s[at])) {
            at += 1;
            continue;
        }
        const start = at;
        while (at < s.len and isToken(s[at])) at += 1;
        for (cc_tokens) |t| {
            if (std.ascii.eqlIgnoreCase(s[start..at], t[0])) mask |= t[1] & (cc.no_cache | cc.no_store | cc.private);
        }
    }
    return mask;
}

const testing = std.testing;

test "layout matches the ATS build (src/testdata/hdr_layout.txt)" {
    const want = .{
        .{ "field HTTPCacheAlt.m_unmarshal_len", layout.alt_unmarshal_len },
        .{ "field HTTPCacheAlt.m_ext_buffer", L.alt_size - 8 },
        .{ "const CacheAltMagic::MARSHALED", http.alt_magic.marshaled },
        .{ "const HdrBufMagic::MARSHALED", http.heap_magic_marshaled },
        .{ "const HDR_BUF_RONLY_HEAPS", layout.heap_ronly_heaps },
        .{ "field HdrHeap.m_read_write_heap", 48 },
        .{ "field HdrHeap.m_lost_string_space", 128 },
        .{ "const HdrHeapObjType::URL", layout.obj_url },
        .{ "const HdrHeapObjType::HTTP_HEADER", layout.obj_http_header },
        .{ "const HdrHeapObjType::MIME_HEADER", layout.obj_mime_header },
        .{ "const HdrHeapObjType::FIELD_BLOCK", layout.obj_field_block },
        .{ "const HTTPType::REQUEST", @backingInt(http.Polarity.request) },
        .{ "const HTTPType::RESPONSE", @backingInt(http.Polarity.response) },
        .{ "field HTTPHdrImpl.u.req.m_method_wks_idx", layout.http_method_wks_idx },
        .{ "field MIMEHdrImpl.m_free_slot", layout.mime_free_slot },
        .{ "field MIMEHdrImpl.m_presence_bits", layout.mime_presence_bits },
        .{ "field MIMEHdrImpl.m_slot_accelerators", layout.mime_slot_accelerators },
        .{ "field MIMEHdrImpl.m_cooked_stuff", layout.mime_cooked },
        .{ "field MIMEHdrImpl.m_fblock_list_tail", layout.mime_fblock_list_tail },
        .{ "const MIME_FIELD_FREE_SLOT_NONE", -1 },
        .{ "field MIMECooked.m_pragma", layout.mime_cooked_pragma - layout.mime_cooked },
        .{ "field MIMECookedCacheControl.m_mask", 0 },
        .{ "field MIMECookedCacheControl.m_secs_max_age", 4 },
        .{ "field MIMECookedCacheControl.m_secs_s_maxage", 8 },
        .{ "field MIMECookedCacheControl.m_secs_max_stale", 12 },
        .{ "field MIMECookedCacheControl.m_secs_min_fresh", 16 },
        .{ "field MIMEField.m_next_dup", layout.field_next_dup },
        .{ "field MIMEField.m_wks_idx", layout.field_wks_idx },
        .{ "bits MIMEField.m_flags", "28 30 2" },
        .{ "bits MIMEField.m_n_v_raw_printable", "28 24 1" },
        .{ "const MIME_FIELD_SLOT_FLAGS_DUP_HEAD", layout.field_flags_dup_head },
        .{ "const MIME_FIELD_SLOT_FLAGS_COOKED", layout.field_flags_cooked },
        .{ "field URLImpl.m_len_printed_string", L.url_len + 2 * 9 },
        .{ "field URLImpl.m_ptr_printed_string", L.url_ptr + 8 * 9 },
        .{ "field URLImpl.m_scheme_wks_idx", layout.url_scheme_wks_idx },
        .{ "field URLImpl.m_port", layout.url_port },
        .{ "field URLImpl.m_url_type", L.url_bits },
        .{ "field URLImpl.m_type_code", L.url_bits + 1 },
        .{ "bits URLImpl.m_clean", "108 16 1" },
        .{ "const URLType::HTTP", layout.url_type_http },
        .{ "const URLType::HTTPS", layout.url_type_https },
    };
    const text = @embedFile("../testdata/hdr_layout.txt");
    inline for (want) |w| {
        var found = false;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, w[0] ++ " ")) continue;
            found = true;
            const rest = line[w[0].len + 1 ..];
            if (@typeInfo(@TypeOf(w[1])) == .pointer) {
                try testing.expectEqualStrings(w[1], rest);
            } else {
                var it = std.mem.splitScalar(u8, rest, ' ');
                const got = try std.fmt.parseInt(i64, it.next().?, 10);
                testing.expectEqual(@as(i64, w[1]), got) catch |err| {
                    std.debug.print("{s}\n", .{w[0]});
                    return err;
                };
            }
        }
        if (!found) {
            std.debug.print("missing from hdr_layout.txt: {s}\n", .{w[0]});
            return error.TestUnexpectedResult;
        }
    }
}

const alt_spec = @import("../alt_spec.zig");

/// Prints what ATS's dump in marshalq.cc prints, read from the encoded
/// bytes independently of the encoder, less what only ATS can produce:
/// its well-known-string indexes (`= wks`), and printing and copying the
/// header (`= print`, `= copy`).
fn testDump(w: *std.Io.Writer, b: []const u8) !void {
    const rd = struct {
        fn f(comptime T: type, bytes: []const u8, at: usize) T {
            return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
        }
    }.f;
    try w.print("alt {d} {d} ", .{ rd(i32, b, L.alt_id), rd(i32, b, L.alt_rid) });
    for (b[L.alt_object_key..][0..16]) |x| try w.print("{X:0>2}", .{x});
    try w.print(" {d} {d} {d}", .{ rd(i64, b, L.alt_object_size), rd(i64, b, L.alt_request_sent_time), rd(i64, b, L.alt_response_received_time) });
    const count: usize = @intCast(rd(i32, b, L.alt_frag_offset_count));
    const table = if (count > L.n_integral_frag_offsets) rd(u64, b, L.alt_frag_offsets) else L.alt_integral_frag_offsets;
    for (0..count) |i| try w.print(" {d}", .{rd(u64, b, table + 8 * i)});
    try w.writeByte('\n');

    for ([_]usize{ L.alt_request_hdr, L.alt_response_hdr }) |at| {
        const heap_at = rd(u64, b, at);
        if (heap_at == 0) continue;
        const h = b[heap_at..];
        const str = struct {
            fn f(heap: []const u8, ptr: u64, len: usize) ?[]const u8 {
                return if (ptr == 0) null else heap[ptr..][0..len];
            }
        }.f;
        const hp = rd(u64, h, L.heap_data_start);
        const polarity = rd(i32, h, hp + L.http_polarity);
        try w.print("{s} polarity {d} version {d}.{d}\n", .{ if (polarity == 1) "req" else "resp", polarity, h[hp + L.http_version], h[hp + L.http_version + 1] });
        if (polarity == 1) {
            try w.writeAll("method ");
            try alt_spec.writeQuoted(w, str(h, rd(u64, h, hp + L.http_method), rd(u16, h, hp + L.http_method_len)));
            try w.writeByte('\n');
            const u = rd(u64, h, hp + L.http_url);
            if (u != 0) {
                try w.writeAll("url");
                for (0..9) |i| {
                    try w.writeByte(' ');
                    try alt_spec.writeQuoted(w, str(h, rd(u64, h, u + L.url_ptr + 8 * i), rd(u16, h, u + L.url_len + 2 * i)));
                }
                const bits = rd(u32, h, u + L.url_bits);
                try w.print(" port {d} type {d} typecode {d} clean {d} empty {d}\n", .{ rd(u16, h, u + layout.url_port), bits & 0xff, (bits >> 8) & 0xff, (bits >> 16) & 1, (bits >> 17) & 1 });
            }
        } else {
            try w.print("status {d} ", .{rd(i16, h, hp + L.http_status)});
            try alt_spec.writeQuoted(w, str(h, rd(u64, h, hp + L.http_reason), rd(u16, h, hp + L.http_reason_len)));
            try w.writeByte('\n');
        }

        const mp = rd(u64, h, hp + L.http_fields);
        const cp = mp + layout.mime_cooked;
        const mask = rd(u32, h, cp);
        // printf's %#x
        if (mask == 0) try w.writeAll("cooked 0") else try w.print("cooked 0x{x}", .{mask});
        try w.print(" {d} {d} {d} {d} {d}\n", .{ rd(i32, h, cp + 4), rd(i32, h, cp + 8), rd(i32, h, cp + 12), rd(i32, h, cp + 16), h[mp + layout.mime_cooked_pragma] });

        const tail = rd(u64, h, mp + layout.mime_fblock_list_tail);
        var blocks: [64]u64 = undefined;
        var n_blocks: usize = 0;
        var bp: u64 = mp + L.mime_first_fblock;
        while (bp != 0) : (bp = rd(u64, h, bp + L.fblock_next)) {
            blocks[n_blocks] = bp;
            n_blocks += 1;
        }
        for (blocks[0..n_blocks], 0..) |blk, bi| {
            const freetop = rd(u32, h, blk + L.fblock_freetop);
            try w.print("block {d} freetop {d}{s}\n", .{ bi, freetop, if (blk == tail) " tail" else "" });
            for (0..freetop) |s| {
                const fp = blk + L.fblock_slots + s * L.field_size;
                const bits = rd(u32, h, fp + L.field_bits);
                if ((bits >> 28) & 3 != L.readiness_live) {
                    try w.print("slot {d}.{d} readiness {d}\n", .{ bi, s, (bits >> 28) & 3 });
                    continue;
                }
                try w.print("field {d}.{d} ", .{ bi, s });
                try alt_spec.writeQuoted(w, str(h, rd(u64, h, fp + L.field_name), rd(u16, h, fp + L.field_len_name)));
                try w.writeByte(' ');
                try alt_spec.writeQuoted(w, str(h, rd(u64, h, fp + L.field_value), bits & 0xffffff));
                try w.print(" flags {d} next ", .{bits >> 30});
                const next = rd(u64, h, fp + layout.field_next_dup);
                if (next == 0) {
                    try w.writeAll("-\n");
                } else for (blocks[0..n_blocks], 0..) |nb, nbi| {
                    if (next >= nb + L.fblock_slots and next < nb + L.fblock_size)
                        try w.print("{d}.{d}\n", .{ nbi, (next - nb - L.fblock_slots) / L.field_size });
                }
            }
        }
    }
}

test "encoded alternates read back as ATS reads its own (src/testdata/marshal_golden.txt)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = try alt_spec.parse(a, @embedFile("../testdata/marshal_golden.txt"));
    var checked: usize = 0;
    for (cases) |c| {
        if (c.skip != null) continue;
        const bytes = try a.alloc(u8, try alternateLength(&c.alt));
        try testing.expectEqual(bytes.len, try encodeAlternate(&c.alt, .{ .targeted_cache_control = c.targeted }, bytes));

        // cyclone's decoder reads back the input.
        const back = try http.decodeAlternate(a, bytes, .md5, true);
        try testing.expectEqual(bytes.len, back.marshal_len);
        try testing.expectEqualDeep(c.alt.request, back.request);
        try testing.expectEqualDeep(c.alt.response, back.response);
        try testing.expectEqualSlices(u64, c.alt.frag_offsets, back.frag_offsets);

        var out: std.Io.Writer.Allocating = .init(a);
        try testDump(&out.writer, bytes);
        var want: std.ArrayList(u8) = .empty;
        for (c.dump) |line| {
            if (std.mem.startsWith(u8, line, "wks ") or std.mem.startsWith(u8, line, "print ") or std.mem.startsWith(u8, line, "copy ")) continue;
            try want.appendSlice(a, line);
            try want.append(a, '\n');
        }
        testing.expectEqualStrings(want.items, out.written()) catch |err| {
            std.debug.print("case {s}\n", .{c.name});
            return err;
        };
        checked += 1;
    }
    try testing.expect(checked > 200);
}

test "cooked values" {
    const f = struct {
        fn c(fields: []const http.Field) Cooked {
            return cook(fields, &.{});
        }
    }.c;
    try testing.expectEqual(Cooked{ .mask = cc.public }, f(&.{.{ .name = "cache-control", .value = "Public" }}));
    // Trailing junk drops the directive but keeps its value.
    try testing.expectEqual(Cooked{ .max_age = 60 }, f(&.{.{ .name = "Cache-Control", .value = "max-age=60 x" }}));
    // A later malformed max-age clears the bit an earlier one set.
    try testing.expectEqual(Cooked{ .max_age = 1 }, f(&.{ .{ .name = "Cache-Control", .value = "max-age=1" }, .{ .name = "Cache-Control", .value = "max-age=x" } }));
    try testing.expectEqual(Cooked{ .mask = cc.max_stale, .max_stale = std.math.maxInt(i32) }, f(&.{.{ .name = "Cache-Control", .value = "max-stale" }}));
    try testing.expectEqual(Cooked{ .mask = cc.no_cache | cc.public }, f(&.{.{ .name = "Cache-Control", .value = "no-cache=\"a,b\", public, no-cache" }}));
    try testing.expectEqual(Cooked{ .pragma_no_cache = true }, f(&.{ .{ .name = "Pragma", .value = "x" }, .{ .name = "pragma", .value = "No-Cache" } }));
    // Qualified directives and extension arguments are skipped (#13912).
    try testing.expectEqual(Cooked{ .mask = cc.private | cc.max_age, .max_age = 600 }, f(&.{.{ .name = "Cache-Control", .value = "private=\"X-User-Token\", max-age=600, ext=\"a\\\"b\"" }}));
    try testing.expectEqual(Cooked{ .mask = cc.public }, f(&.{.{ .name = "Cache-Control", .value = "public=1" }}));
    // A malformed element keeps the restrictive directives it names (#13913),
    // but not the others.
    try testing.expectEqual(Cooked{ .mask = cc.private, .max_age = 600 }, f(&.{.{ .name = "Cache-Control", .value = "max-age=600; private" }}));
    try testing.expectEqual(Cooked{ .mask = cc.no_cache | cc.no_store }, f(&.{.{ .name = "Cache-Control", .value = "no-store;no-cache;must-revalidate" }}));
    // A targeted header replaces Cache-Control when present.
    const fields: []const http.Field = &.{ .{ .name = "Cache-Control", .value = "max-age=10" }, .{ .name = "CDN-Cache-Control", .value = "s-maxage=30" } };
    try testing.expectEqual(Cooked{ .mask = cc.s_maxage, .s_maxage = 30 }, cook(fields, &.{ "Akamai-Cache-Control", "CDN-Cache-Control" }));
}

test "fixture vectors re-encode to what they decode to" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ @embedFile("../testdata/vector_vary.bin"), @embedFile("../testdata/vector_large.bin"), @embedFile("../testdata/vector_huge.bin") }) |v| {
        const alts = try http.decodeVector(a, v, .md5, true);
        const bytes = try encodeVector(a, alts, .{});
        const again = try http.decodeVector(a, bytes, .md5, true);
        try testing.expectEqual(alts.len, again.len);
        for (alts, again) |x, y| {
            try testing.expectEqual(http.alt_magic.marshaled, y.magic);
            try testing.expectEqual(null, y.wks_identity);
            try testing.expectEqual(x.object_key, y.object_key);
            try testing.expectEqualSlices(u64, x.frag_offsets, y.frag_offsets);
            try testing.expectEqualDeep(x.request, y.request);
            try testing.expectEqualDeep(x.response, y.response);
        }
    }
}
