//! Size-capped ZIP extraction. jGrants attachments are sometimes .zip files;
//! we only extract them when the caller opts in, and we refuse archives that
//! declare more entries/bytes than the caps, plus every entry's path is
//! validated by std.zip (no absolute paths, no ".." components).

const std = @import("std");

pub const Limits = struct {
    max_entries: usize = 200,
    max_total_bytes: u64 = 256 * 1024 * 1024,
    max_entry_bytes: u64 = 64 * 1024 * 1024,
};

pub const Stats = struct {
    entries: usize = 0,
    bytes: u64 = 0,
};

pub const Error = error{LimitExceeded};

pub fn extract(io: std.Io, zip_path: []const u8, dest: std.Io.Dir, limits: Limits) !Stats {
    var file = try std.Io.Dir.cwd().openFile(io, zip_path, .{});
    defer file.close(io);
    var rbuf: [64 * 1024]u8 = undefined;
    var fr = file.reader(io, &rbuf);

    var stats = Stats{};
    {
        var it = try std.zip.Iterator.init(&fr);
        while (try it.next()) |entry| {
            stats.entries += 1;
            if (stats.entries > limits.max_entries) return error.LimitExceeded;
            if (entry.uncompressed_size > limits.max_entry_bytes) return error.LimitExceeded;
            stats.bytes += entry.uncompressed_size;
            if (stats.bytes > limits.max_total_bytes) return error.LimitExceeded;
        }
    }

    var it = try std.zip.Iterator.init(&fr);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (try it.next()) |entry| {
        try entry.extract(&fr, .{}, &name_buf, dest);
    }
    return stats;
}
