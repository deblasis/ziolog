//! The public Logger struct. Owns its scope buffer (duped from gpa),
//! holds the Io vtable for time and file sinks, dispatches log calls
//! to the configured sink in either text, json, or fan-out shape.
//!
//! The happy path (a level-passing log call) does zero heap
//! allocations: format renders into a 1024-byte stack buffer per
//! call, then writes those bytes to the sink. Records longer than
//! 1024 bytes after formatting are silently truncated; this is
//! consistent with `std.log` and keeps logging cheap.

const std = @import("std");
const types = @import("types.zig");
const time_mod = @import("time.zig");
const attrs_mod = @import("attrs.zig");
const sink_mod = @import("sink.zig");

const Level = types.Level;
const Sink = types.Sink;
const Options = types.Options;
const TimeSource = types.TimeSource;

const RECORD_BUFFER_BYTES: usize = 1024;

/// Owned scope string handle so the logger can free what it duped.
/// Empty scopes do not allocate.
const ScopeHandle = struct {
    bytes: ?[]u8,

    fn empty() ScopeHandle {
        return .{ .bytes = null };
    }

    fn dup(gpa: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error!ScopeHandle {
        if (s.len == 0) return empty();
        const copy = try gpa.alloc(u8, s.len);
        @memcpy(copy, s);
        return .{ .bytes = copy };
    }

    fn slice(self: ScopeHandle) []const u8 {
        if (self.bytes) |b| return b;
        return "";
    }

    fn free(self: ScopeHandle, gpa: std.mem.Allocator) void {
        if (self.bytes) |b| gpa.free(b);
    }
};

/// A structured logger. One per logical scope or sink configuration.
/// Cheap to construct; heap-allocates only when the scope is non-empty.
pub const Logger = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    level: Level,
    sink: Sink,
    scope: ScopeHandle,
    time: ?TimeSource,

    /// Build a logger. `gpa` is used only for the scope dup (and for
    /// future-proofing). `io` is used for wall-clock time and for
    /// file sinks. `opts.scope` is duped into gpa-owned storage.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, opts: Options) std.mem.Allocator.Error!Logger {
        const scope = try ScopeHandle.dup(gpa, opts.scope);
        return .{
            .gpa = gpa,
            .io = io,
            .level = opts.level,
            .sink = opts.sink,
            .scope = scope,
            .time = opts.time,
        };
    }

    /// Free the scope handle. Does not close any file sink the user
    /// passed.
    pub fn deinit(self: *Logger) void {
        self.scope.free(self.gpa);
        self.* = undefined;
    }

    /// Build a child logger that inherits sink, level, time, io,
    /// and gpa, but installs `name` as its scope.
    pub fn scoped(self: *const Logger, name: []const u8) std.mem.Allocator.Error!Logger {
        const scope = try ScopeHandle.dup(self.gpa, name);
        return .{
            .gpa = self.gpa,
            .io = self.io,
            .level = self.level,
            .sink = self.sink,
            .scope = scope,
            .time = self.time,
        };
    }

    /// Log at debug level. See `log` for attrs shape.
    pub fn debug(self: *const Logger, msg: []const u8, attrs: anytype) void {
        self.log(.debug, msg, attrs);
    }
    /// Log at info level.
    pub fn info(self: *const Logger, msg: []const u8, attrs: anytype) void {
        self.log(.info, msg, attrs);
    }
    /// Log at warn level.
    pub fn warn(self: *const Logger, msg: []const u8, attrs: anytype) void {
        self.log(.warn, msg, attrs);
    }
    /// Log at error level.
    pub fn err(self: *const Logger, msg: []const u8, attrs: anytype) void {
        self.log(.err, msg, attrs);
    }

    /// Emit a record at `lvl`. Below the logger's threshold, returns
    /// without allocating or formatting. Sink errors are swallowed.
    pub fn log(self: *const Logger, lvl: Level, msg: []const u8, attrs: anytype) void {
        if (@intFromEnum(lvl) < @intFromEnum(self.level)) return;

        const ns = if (self.time) |t| t.nowFn(t.ctx) else time_mod.defaultNow(self.io);

        var text_buf: [RECORD_BUFFER_BYTES]u8 = undefined;
        var json_buf: [RECORD_BUFFER_BYTES]u8 = undefined;
        var text_len: usize = 0;
        var json_len: usize = 0;

        if (sink_mod.wantsShape(&self.sink, .text)) {
            text_len = self.formatText(lvl, ns, msg, attrs, &text_buf) catch text_buf.len;
        }
        if (sink_mod.wantsShape(&self.sink, .json)) {
            json_len = self.formatJson(lvl, ns, msg, attrs, &json_buf) catch json_buf.len;
        }

        sink_mod.writeShape(&self.sink, .text, text_buf[0..text_len], json_buf[0..json_len], self.io);
        sink_mod.writeShape(&self.sink, .json, text_buf[0..text_len], json_buf[0..json_len], self.io);
    }

    fn formatText(
        self: *const Logger,
        lvl: Level,
        ns: i96,
        msg: []const u8,
        attrs: anytype,
        buf: []u8,
    ) std.Io.Writer.Error!usize {
        var w = std.Io.Writer.fixed(buf);
        try time_mod.formatRfc3339(ns, &w);
        try w.writeByte(' ');
        try w.writeAll(lvl.upperName());
        try w.writeByte(' ');
        const scope = self.scope.slice();
        if (scope.len > 0) {
            try w.print("[{s}] ", .{scope});
        }
        try w.writeAll(msg);
        try attrs_mod.writeText(@TypeOf(attrs), attrs, &w);
        try w.writeByte('\n');
        return w.end;
    }

    fn formatJson(
        self: *const Logger,
        lvl: Level,
        ns: i96,
        msg: []const u8,
        attrs: anytype,
        buf: []u8,
    ) std.Io.Writer.Error!usize {
        var w = std.Io.Writer.fixed(buf);
        try w.writeAll("{\"ts\":\"");
        try time_mod.formatRfc3339(ns, &w);
        try w.print("\",\"level\":\"{s}\"", .{lvl.name()});
        const scope = self.scope.slice();
        if (scope.len > 0) {
            try w.print(",\"scope\":\"{s}\"", .{scope});
        }
        try w.print(",\"msg\":\"{s}\"", .{msg});
        try attrs_mod.writeJson(@TypeOf(attrs), attrs, &w);
        try w.writeAll("}\n");
        return w.end;
    }
};

// ---------- tests ----------

const T = std.testing;

// A buffered sink for tests: captures bytes into an ArrayList. Keeps
// the production Sink enum clean while letting us assert on output
// shape. We implement this by using `file_text`/`file_json` against
// a tempfile in the integration suite. For unit-level shape checks
// we call `formatText` and `formatJson` directly via reflection.

test "log below level is dropped" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    const fixed = TimeSource.fixed(0);
    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .warn,
        .sink = .stderr_text,
        .time = fixed,
    });
    defer l.deinit();

    // Below threshold: should be a no-op. We cannot capture stderr
    // here easily, so this just exercises the early return branch.
    l.debug("dropped", .{});
    l.info("dropped", .{});
}

test "scoped child duplicates and deinits cleanly" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var root = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .scope = "root",
        .time = TimeSource.fixed(0),
    });
    defer root.deinit();

    var child = try root.scoped("child");
    defer child.deinit();

    try T.expectEqualStrings("root", root.scope.slice());
    try T.expectEqualStrings("child", child.scope.slice());
}

test "empty scope does not allocate" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{ .scope = "" });
    defer l.deinit();
    try T.expectEqual(@as(?[]u8, null), l.scope.bytes);
}

test "formatJson basic shape with stub time and no scope" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .debug,
        .time = TimeSource.fixed(@as(i96, 1_730_007_200) * std.time.ns_per_s),
    });
    defer l.deinit();

    var buf: [512]u8 = undefined;
    const n = try l.formatJson(.info, @as(i96, 1_730_007_200) * std.time.ns_per_s, "request", .{
        .method = "GET",
        .status = @as(u32, 200),
    }, &buf);
    try T.expectEqualStrings(
        "{\"ts\":\"2024-10-27T05:33:20.000Z\",\"level\":\"info\",\"msg\":\"request\",\"method\":\"GET\",\"status\":200}\n",
        buf[0..n],
    );
}

test "formatJson includes scope key when scope set" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .debug,
        .scope = "http",
        .time = TimeSource.fixed(@as(i96, 1_730_007_200) * std.time.ns_per_s),
    });
    defer l.deinit();

    var buf: [512]u8 = undefined;
    const n = try l.formatJson(.warn, @as(i96, 1_730_007_200) * std.time.ns_per_s, "slow", .{
        .duration_ms = @as(f64, 12.4),
    }, &buf);
    try T.expectEqualStrings(
        "{\"ts\":\"2024-10-27T05:33:20.000Z\",\"level\":\"warn\",\"scope\":\"http\",\"msg\":\"slow\",\"duration_ms\":12.4}\n",
        buf[0..n],
    );
}

test "formatText basic shape" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .debug,
        .scope = "db",
        .time = TimeSource.fixed(@as(i96, 1_730_007_200) * std.time.ns_per_s),
    });
    defer l.deinit();

    var buf: [512]u8 = undefined;
    const n = try l.formatText(.err, @as(i96, 1_730_007_200) * std.time.ns_per_s, "boom", .{
        .code = @as(u32, 42),
    }, &buf);
    try T.expectEqualStrings(
        "2024-10-27T05:33:20.000Z ERROR [db] boom code=42\n",
        buf[0..n],
    );
}

test "formatText omits brackets when scope empty" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .debug,
        .time = TimeSource.fixed(@as(i96, 1_730_007_200) * std.time.ns_per_s),
    });
    defer l.deinit();

    var buf: [512]u8 = undefined;
    const n = try l.formatText(.info, @as(i96, 1_730_007_200) * std.time.ns_per_s, "ready", .{}, &buf);
    try T.expectEqualStrings(
        "2024-10-27T05:33:20.000Z INFO ready\n",
        buf[0..n],
    );
}

test "formatJson nested struct flattens" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .debug,
        .time = TimeSource.fixed(0),
    });
    defer l.deinit();

    var buf: [512]u8 = undefined;
    const n = try l.formatJson(.info, 0, "evt", .{
        .user = .{ .id = @as(u32, 42), .name = "ada" },
    }, &buf);
    try T.expectEqualStrings(
        "{\"ts\":\"1970-01-01T00:00:00.000Z\",\"level\":\"info\",\"msg\":\"evt\",\"user.id\":42,\"user.name\":\"ada\"}\n",
        buf[0..n],
    );
}
