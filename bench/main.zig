//! Benchmark: time N JSON-formatted log records into a fixed buffer
//! sink. Forced to ReleaseFast in build.zig so a plain `zig build
//! bench` produces honest numbers.
//!
//! This is informational. Not run in CI.

const std = @import("std");
const builtin = @import("builtin");
const ziolog = @import("ziolog");

const N: usize = 100_000;

fn nowNanos() u64 {
    return switch (builtin.os.tag) {
        .windows => windowsNowNanos(),
        else => posixNowNanos(),
    };
}

fn windowsNowNanos() u64 {
    const w = std.os.windows;
    var qpc: w.LARGE_INTEGER = undefined;
    _ = w.ntdll.RtlQueryPerformanceCounter(&qpc);
    var qpf: w.LARGE_INTEGER = undefined;
    _ = w.ntdll.RtlQueryPerformanceFrequency(&qpf);
    const a: u64 = @bitCast(qpc);
    const b: u64 = @bitCast(qpf);
    return @divFloor(a * std.time.ns_per_s, b);
}

fn posixNowNanos() u64 {
    var ts: std.posix.timespec = undefined;
    std.posix.clock_gettime(.MONOTONIC, &ts) catch return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    _ = gpa;

    // Use a temp file as the sink so we exercise the full record
    // pipeline (format, sink dispatch, write). The bench measures
    // wall time, not just formatting.
    const tmp_path = "ziolog_bench.tmp";
    var dir = std.Io.Dir.cwd();
    var file = try dir.createFile(init.io, tmp_path, .{ .truncate = true });
    defer {
        file.close(init.io);
        dir.deleteFile(init.io, tmp_path) catch {};
    }

    var l = try ziolog.Logger.init(init.gpa, init.io, .{
        .level = .debug,
        .sink = .{ .file_json = file },
        .time = ziolog.TimeSource.fixed(0),
    });
    defer l.deinit();

    // Warmup.
    var i: usize = 0;
    while (i < 1_000) : (i += 1) {
        l.info("warmup", .{ .iter = i });
    }

    const start = nowNanos();
    i = 0;
    while (i < N) : (i += 1) {
        l.info("request", .{
            .method = "GET",
            .path = "/users/42",
            .status = @as(u16, 200),
            .duration_ms = @as(f64, 12.4),
        });
    }
    const elapsed = nowNanos() - start;
    const ns_per_op = elapsed / N;

    var buf: [256]u8 = undefined;
    var bw = std.Io.File.stdout().writer(init.io, &buf);
    const w = &bw.interface;
    try w.print("ziolog bench: N={d} total={d}ns ns_per_op={d}\n", .{ N, elapsed, ns_per_op });
    try w.flush();
}
