//! Writing to spans offline, shared by cyc-delete and cyc-insert: the
//! checks before writing, and writing a directory copy back and reading it
//! again.

const std = @import("std");
const Io = std.Io;
const cli = @import("cli.zig");
const guard = @import("guard.zig");
const Stripe = @import("stripe.zig").Stripe;
const Directory = @import("dir_edit.zig").Directory;
const stripe_fmt = @import("format/stripe.zig");

/// Refuses to go on while another process has a span open, and warns about
/// ATS shared-memory directories, which a restart would use instead of the
/// directory written here.
pub fn checkSafe(arena: std.mem.Allocator, io: Io, spans: []const cli.SpanArg, shm_prefix: []const u8, doing: []const u8, changes: []const u8) !void {
    var unreadable: usize = 0;
    for (spans) |s| {
        const o = guard.openers(arena, io, s.path) catch |err|
            cli.fatal("{s}: cannot check which processes have it open: {s}", .{ s.path, @errorName(err) });
        if (o.found.len != 0) {
            for (o.found) |p| std.debug.print("cyc: {s} is open in process {d} ({s})\n", .{ s.path, p.pid, p.name });
            cli.fatal("stop ATS (and anything else using the spans) before {s}", .{doing});
        }
        unreadable = @max(unreadable, o.unreadable);
    }
    if (unreadable != 0)
        std.debug.print("cyc: note: could not see the open files of {d} processes (other users'); run as root to check them too\n", .{unreadable});
    const shm = try guard.shmSegments(arena, io, shm_prefix);
    if (shm.len != 0) {
        std.debug.print("cyc: warning: /dev/shm has {d} ATS shared-memory segment(s) ({s}-*). With\n" ++
            "     proxy.config.cache.shm.enabled, ATS restarts from those instead of the\n" ++
            "     directory on disk, and these {s} would be undone. Remove them\n" ++
            "     before starting ATS.\n", .{ shm.len, shm_prefix, changes });
    }
}

pub fn writeCopy(io: Io, path: []const u8, d: *const Directory, target: stripe_fmt.Copy) !void {
    const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    try d.write(io, file, target);
}

/// Opens the stripe again from disk: ATS must now choose the copy written,
/// and it must hold exactly what was meant to be written.
pub fn verify(gpa: std.mem.Allocator, io: Io, s: *const Stripe, d: *const Directory, target: stripe_fmt.Copy) !void {
    var again = try Stripe.open(gpa, io, s.span, s.block_index, s.avg_obj_size);
    defer again.close(gpa);
    if (again.chosen != target) return error.OtherCopyChosen;
    var back = try Directory.read(gpa, io, &again);
    defer back.deinit(gpa);
    if (!std.mem.eql(u8, back.raw, d.raw)) return error.ContentDiffers;
}
