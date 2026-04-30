//! Public type surface: Level, Sink, Options, TimeSource. No logic
//! lives here. Imported from `root.zig` and from the internal modules
//! that consume them.

const std = @import("std");

/// Severity. Records below the logger's threshold are dropped without
/// formatting cost.
pub const Level = enum(u3) {
    debug,
    info,
    warn,
    err,

    /// Lowercase tag name. Stable, intended for log records.
    pub fn name(l: Level) []const u8 {
        return switch (l) {
            .debug => "debug",
            .info => "info",
            .warn => "warn",
            .err => "error",
        };
    }

    /// Uppercase tag name. Used by the text formatter.
    pub fn upperName(l: Level) []const u8 {
        return switch (l) {
            .debug => "DEBUG",
            .info => "INFO",
            .warn => "WARN",
            .err => "ERROR",
        };
    }
};

/// Where formatted records go.
///
/// `stderr_text` and `stderr_json` write through `std.debug.lockStderr`
/// so they interleave safely across threads. `file_text` and
/// `file_json` write to a `std.Io.File` the caller owns; the logger
/// never closes it. `fan_out` writes the record to every child sink
/// in turn (one nesting level only).
pub const Sink = union(enum) {
    stderr_text,
    stderr_json,
    file_text: std.Io.File,
    file_json: std.Io.File,
    fan_out: []const *const Sink,
};

/// Pluggable time source. The default uses `std.Io.Clock.now(.real)`
/// at log time. Tests inject a fixed nanosecond value for snapshot
/// stability.
pub const TimeSource = struct {
    ctx: ?*anyopaque,
    nowFn: *const fn (?*anyopaque) i96,

    /// Build a stub time source that always returns `ns` nanoseconds
    /// since the unix epoch. Convenience for snapshot tests.
    pub fn fixed(comptime ns: i96) TimeSource {
        const Closure = struct {
            fn f(_: ?*anyopaque) i96 {
                return ns;
            }
        };
        return .{ .ctx = null, .nowFn = Closure.f };
    }
};

/// Logger configuration. All fields default. Pass to `Logger.init`.
pub const Options = struct {
    /// Records below this level are dropped.
    level: Level = .info,
    /// Where records go. Defaults to plain stderr text.
    sink: Sink = .stderr_text,
    /// Scope name for this logger. Empty means root.
    scope: []const u8 = "",
    /// Custom time source. `null` means wall-clock via the `Io`
    /// passed to `Logger.init`.
    time: ?TimeSource = null,
};

test "Level.name covers every variant" {
    try std.testing.expectEqualStrings("debug", Level.debug.name());
    try std.testing.expectEqualStrings("info", Level.info.name());
    try std.testing.expectEqualStrings("warn", Level.warn.name());
    try std.testing.expectEqualStrings("error", Level.err.name());
}

test "Level.upperName covers every variant" {
    try std.testing.expectEqualStrings("DEBUG", Level.debug.upperName());
    try std.testing.expectEqualStrings("INFO", Level.info.upperName());
    try std.testing.expectEqualStrings("WARN", Level.warn.upperName());
    try std.testing.expectEqualStrings("ERROR", Level.err.upperName());
}

test "TimeSource.fixed returns the configured nanos" {
    const ts = TimeSource.fixed(1_730_000_000_000_000_000);
    try std.testing.expectEqual(@as(i96, 1_730_000_000_000_000_000), ts.nowFn(ts.ctx));
}

test "Options defaults are sane" {
    const o: Options = .{};
    try std.testing.expectEqual(Level.info, o.level);
    try std.testing.expectEqualStrings("", o.scope);
    try std.testing.expect(o.time == null);
}
