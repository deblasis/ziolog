//! Time helpers. Formats an i96 nanosecond unix timestamp as
//! RFC3339 (`YYYY-MM-DDTHH:MM:SS.sssZ`). Used by the formatters and
//! by the default time source. Tests inject a fixed value via
//! `types.TimeSource.fixed`.

const std = @import("std");
const epoch = std.time.epoch;

/// Write `ns` (nanoseconds since 1970-01-01T00:00:00Z) as an
/// RFC3339 string with millisecond precision and a trailing `Z`.
///
/// Negative inputs (pre-epoch) are clamped to zero. Logs emitted on
/// machines whose clock pre-dates the unix epoch deserve weird
/// timestamps, but we refuse to format negative seconds rather than
/// produce garbage.
pub fn formatRfc3339(ns: i96, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const ns_clamped: i96 = if (ns < 0) 0 else ns;
    const total_ns: u64 = @intCast(ns_clamped);
    const total_s: u64 = total_ns / std.time.ns_per_s;
    const ms_part: u64 = (total_ns / std.time.ns_per_ms) % 1000;

    const seconds = epoch.EpochSeconds{ .secs = total_s };
    const day = seconds.getEpochDay();
    const ds = seconds.getDaySeconds();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();

    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        yd.year,
        md.month.numeric(),
        @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
        ms_part,
    });
}

/// Default time source that reads `std.Io.Clock.now(.real)`. Stored
/// inside the Logger as a function pointer so the format hot path
/// is a single indirect call.
pub fn defaultNow(io: std.Io) i96 {
    const ts = std.Io.Clock.Timestamp.now(io, .real);
    return ts.raw.nanoseconds;
}

test "formatRfc3339 handles a known epoch" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    // 2024-10-27T05:33:20.000Z = 1730007200 seconds.
    try formatRfc3339(@as(i96, 1_730_007_200) * std.time.ns_per_s, &w);
    try std.testing.expectEqualStrings("2024-10-27T05:33:20.000Z", buf[0..w.end]);
}

test "formatRfc3339 includes milliseconds" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    // 1730007200.512s = 1730007200_512_000_000 ns.
    try formatRfc3339(1_730_007_200_512_000_000, &w);
    try std.testing.expectEqualStrings("2024-10-27T05:33:20.512Z", buf[0..w.end]);
}

test "formatRfc3339 clamps negative to epoch" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try formatRfc3339(-1, &w);
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", buf[0..w.end]);
}

test "formatRfc3339 leap year handling" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    // 2024-02-29T12:00:00Z = 1709208000 (verified via date -ud "@1709208000" -> Thu Feb 29 12:00:00 UTC 2024).
    try formatRfc3339(@as(i96, 1_709_208_000) * std.time.ns_per_s, &w);
    try std.testing.expectEqualStrings("2024-02-29T12:00:00.000Z", buf[0..w.end]);
}
