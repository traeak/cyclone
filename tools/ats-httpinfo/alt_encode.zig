//! Writes alternates with cyclone's encoder (src/format/marshal.zig) for
//! marshalq.cc to unmarshal with ATS. Built by `zig build dev`; run by
//! build.sh.
//!
//!   alt-encode golden < marshal_golden.txt
//!       encodes each case's input; prints `case NAME` and `hex BYTES`.
//!   alt-encode reencode [--orig] < DOCS
//!       DOCS lines are `SPAN_PATH OFFSET` (head Docs, as for altdump.cc);
//!       decodes every alternate in each Doc's header and prints it
//!       re-encoded, or with --orig as it is on disk, each as
//!       `case FILE OFFSET alt I` and `hex BYTES`.

const std = @import("std");
const Io = std.Io;
const cyclone = @import("cyclone");
const http = cyclone.format.http;
const marshal = cyclone.format.marshal;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const mode = if (args.len > 1) args[1] else "";
    const orig = args.len > 2 and std.mem.eql(u8, args[2], "--orig");

    var in_buf: [64 * 1024]u8 = undefined;
    var in_file: Io.File.Reader = .init(.stdin(), io, &in_buf);
    const input = try in_file.interface.allocRemaining(arena, .unlimited);
    var out_buf: [64 * 1024]u8 = undefined;
    var out_file: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &out_file.interface;

    if (std.mem.eql(u8, mode, "golden")) {
        for (try cyclone.alt_spec.parse(arena, input)) |c| {
            if (c.skip != null) continue;
            const bytes = try arena.alloc(u8, try marshal.alternateLength(&c.alt));
            _ = try marshal.encodeAlternate(&c.alt, .{ .targeted_cache_control = c.targeted }, bytes);
            try out.print("case {s}\nhex {x}\n", .{ c.name, bytes });
        }
    } else if (std.mem.eql(u8, mode, "reencode")) {
        var lines = std.mem.tokenizeScalar(u8, input, '\n');
        while (lines.next()) |line| {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const path = words.next() orelse continue;
            const offset = try std.fmt.parseInt(u64, words.next() orelse return error.BadInput, 10);
            const file = try Io.Dir.cwd().openFile(io, path, .{});
            defer file.close(io);
            // The non-FIPS Doc: hlen at 48, the header at 72.
            var doc: [72]u8 = undefined;
            _ = try file.readPositionalAll(io, &doc, offset);
            const hlen = std.mem.readInt(u32, doc[48..52], .little);
            const hdr = try arena.alloc(u8, hlen);
            _ = try file.readPositionalAll(io, hdr, offset + 72);
            const alts = try http.decodeVector(arena, hdr, .md5, true);
            var at: usize = 0;
            for (alts, 0..) |*a, i| {
                const bytes = if (orig) hdr[at..][0..a.marshal_len] else blk: {
                    const b = try arena.alloc(u8, try marshal.alternateLength(a));
                    _ = try marshal.encodeAlternate(a, .{}, b);
                    break :blk b;
                };
                at += a.marshal_len;
                try out.print("case {s} {d} alt {d}\nhex {x}\n", .{ std.fs.path.basename(path), offset, i, bytes });
            }
        }
    } else {
        std.debug.print("usage: alt-encode golden | reencode [--orig]\n", .{});
        std.process.exit(2);
    }
    try out.flush();
}
