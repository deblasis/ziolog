//! The public Logger struct. Owns its scope buffer (duped from gpa),
//! holds the Io vtable for time and file sinks, dispatches log calls
//! to the configured sink in either text, json, or fan-out shape.
//!
//! The happy path (a level-passing log call) does zero heap
//! allocations: format renders into a 1024-byte stack buffer per
//! call, then writes those bytes to the sink. Records longer than
//! 1024 bytes after formatting are truncated; this keeps logging
//! cheap. A truncated text record still ends with a newline, and a
//! truncated json record is re-rendered as a smaller but still valid
//! object carrying `"truncated":true`, so a record that does not fit
//! can never run into the next one, and the length we report to the
//! sink only ever covers bytes we really wrote.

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
            text_len = self.formatText(lvl, ns, msg, attrs, &text_buf);
        }
        if (sink_mod.wantsShape(&self.sink, .json)) {
            json_len = self.formatJson(lvl, ns, msg, attrs, &json_buf);
        }

        sink_mod.writeShape(&self.sink, .text, text_buf[0..text_len], json_buf[0..json_len], self.io);
        sink_mod.writeShape(&self.sink, .json, text_buf[0..text_len], json_buf[0..json_len], self.io);
    }

    /// Render the text form of a record into `buf` and return how many
    /// bytes are valid. Never fails: a record that does not fit is cut
    /// short at the last byte we actually wrote. The line always ends
    /// with a newline, so the next record starts on its own line, and
    /// the returned length never covers bytes we did not write.
    fn formatText(
        self: *const Logger,
        lvl: Level,
        ns: i96,
        msg: []const u8,
        attrs: anytype,
        buf: []u8,
    ) usize {
        std.debug.assert(buf.len >= 1);
        // Hold one byte back for the newline.
        var w = std.Io.Writer.fixed(buf[0 .. buf.len - 1]);
        self.renderText(lvl, ns, msg, attrs, &w) catch {};
        const n = trimPartialUtf8(buf[0..w.end]);
        buf[n] = '\n';
        return n + 1;
    }

    fn renderText(
        self: *const Logger,
        lvl: Level,
        ns: i96,
        msg: []const u8,
        attrs: anytype,
        w: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try time_mod.formatRfc3339(ns, w);
        try w.writeByte(' ');
        try w.writeAll(lvl.upperName());
        try w.writeByte(' ');
        const scope = self.scope.slice();
        if (scope.len > 0) {
            try w.print("[{s}] ", .{scope});
        }
        try w.writeAll(msg);
        try attrs_mod.writeText(@TypeOf(attrs), attrs, w);
    }

    /// Render the json form of a record into `buf` and return how many
    /// bytes are valid. Never fails: a record that does not fit falls
    /// back to `formatJsonTruncated`, which still produces one valid
    /// newline-terminated object.
    fn formatJson(
        self: *const Logger,
        lvl: Level,
        ns: i96,
        msg: []const u8,
        attrs: anytype,
        buf: []u8,
    ) usize {
        std.debug.assert(buf.len >= 1);
        // Hold one byte back for the newline.
        var w = std.Io.Writer.fixed(buf[0 .. buf.len - 1]);
        self.renderJson(lvl, ns, msg, attrs, &w) catch
            return self.formatJsonTruncated(lvl, ns, msg, buf);
        buf[w.end] = '\n';
        return w.end + 1;
    }

    fn renderJson(
        self: *const Logger,
        lvl: Level,
        ns: i96,
        msg: []const u8,
        attrs: anytype,
        w: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try self.renderJsonHeader(lvl, ns, w);
        try w.writeAll(",\"msg\":");
        try attrs_mod.writeJsonString(msg, w);
        try attrs_mod.writeJson(@TypeOf(attrs), attrs, w);
        try w.writeAll("}");
    }

    /// Opening brace plus the fields every record carries: ts, level,
    /// and scope when there is one. Leaves the object open.
    fn renderJsonHeader(self: *const Logger, lvl: Level, ns: i96, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("{\"ts\":\"");
        try time_mod.formatRfc3339(ns, w);
        try w.print("\",\"level\":\"{s}\"", .{lvl.name()});
        const scope = self.scope.slice();
        if (scope.len > 0) {
            try w.writeAll(",\"scope\":");
            try attrs_mod.writeJsonString(scope, w);
        }
    }

    /// What we emit when the full json record does not fit. Drops the
    /// attrs, keeps ts, level, scope and as much of the message as
    /// still fits, and flags the record as truncated. Always valid
    /// JSON, always one line.
    fn formatJsonTruncated(self: *const Logger, lvl: Level, ns: i96, msg: []const u8, buf: []u8) usize {
        if (buf.len < json_trunc_tail.len + 1) return 0;
        // Reserve the tail and the newline up front so the object can
        // always be closed no matter where rendering stops.
        var w = std.Io.Writer.fixed(buf[0 .. buf.len - json_trunc_tail.len - 1]);
        self.renderJsonHeader(lvl, ns, &w) catch {
            // Not even ts and level fit. Emit the smallest legal record.
            @memcpy(buf[0..json_trunc_min.len], json_trunc_min);
            buf[json_trunc_min.len] = '\n';
            return json_trunc_min.len + 1;
        };
        const msg_key = ",\"msg\":";
        if (w.buffer.len - w.end >= msg_key.len + 2) {
            w.writeAll(msg_key) catch {};
            attrs_mod.writeJsonStringClipped(msg, &w);
        }
        var n = w.end;
        @memcpy(buf[n..][0..json_trunc_tail.len], json_trunc_tail);
        n += json_trunc_tail.len;
        buf[n] = '\n';
        return n + 1;
    }
};

/// Closes a truncated json record. Starts with a comma because the
/// header before it always wrote at least ts and level.
const json_trunc_tail = ",\"truncated\":true}";

/// Fallback for a buffer too small to hold even ts and level.
const json_trunc_min = "{\"truncated\":true}";

/// Return the length of `s` with any trailing partial UTF-8 sequence
/// cut off. A truncated record should not end in half a codepoint.
fn trimPartialUtf8(s: []const u8) usize {
    var i: usize = s.len;
    var back: usize = 0;
    while (i > 0 and back < 4) {
        i -= 1;
        back += 1;
        const c = s[i];
        if (c & 0xc0 == 0x80) continue; // continuation byte, keep walking back
        const need = std.unicode.utf8ByteSequenceLength(c) catch return i;
        if (need <= back) return s.len; // sequence is complete
        return i; // cut the incomplete sequence
    }
    return s.len;
}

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
    const n = l.formatJson(.info, @as(i96, 1_730_007_200) * std.time.ns_per_s, "request", .{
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
    const n = l.formatJson(.warn, @as(i96, 1_730_007_200) * std.time.ns_per_s, "slow", .{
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
    const n = l.formatText(.err, @as(i96, 1_730_007_200) * std.time.ns_per_s, "boom", .{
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
    const n = l.formatText(.info, @as(i96, 1_730_007_200) * std.time.ns_per_s, "ready", .{}, &buf);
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
    const n = l.formatJson(.info, 0, "evt", .{
        .user = .{ .id = @as(u32, 42), .name = "ada" },
    }, &buf);
    try T.expectEqualStrings(
        "{\"ts\":\"1970-01-01T00:00:00.000Z\",\"level\":\"info\",\"msg\":\"evt\",\"user.id\":42,\"user.name\":\"ada\"}\n",
        buf[0..n],
    );
}

// A record that overflows its buffer used to be reported as
// `buf.len` bytes long, which handed the sink the whole undefined
// buffer and dropped the trailing newline. These tests pre-fill the
// buffer with a poison byte so any byte we did not write shows up.

const POISON: u8 = 0xAA;

test "oversized text record is cut short, ends with a newline, leaks no poison" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .debug,
        .scope = "db",
        .time = TimeSource.fixed(0),
    });
    defer l.deinit();

    var buf: [256]u8 = @splat(POISON);
    const big = "x" ** 4096;
    const n = l.formatText(.info, 0, "huge", .{ .blob = big }, &buf);

    try T.expect(n <= buf.len);
    try T.expectEqual(@as(u8, '\n'), buf[n - 1]);
    try T.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, buf[0..n], POISON));
    // Exactly one line: nothing to fuse the next record onto.
    try T.expectEqual(@as(usize, 1), std.mem.count(u8, buf[0..n], "\n"));
    try T.expect(std.mem.startsWith(u8, buf[0..n], "1970-01-01T00:00:00.000Z INFO [db] huge"));
}

test "oversized json record stays valid json and says it was truncated" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .debug,
        .scope = "db",
        .time = TimeSource.fixed(0),
    });
    defer l.deinit();

    var buf: [256]u8 = @splat(POISON);
    const big = "x" ** 4096;
    const n = l.formatJson(.info, 0, "huge", .{ .blob = big }, &buf);

    try T.expect(n <= buf.len);
    try T.expectEqual(@as(u8, '\n'), buf[n - 1]);
    try T.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, buf[0..n], POISON));
    try T.expectEqual(@as(usize, 1), std.mem.count(u8, buf[0..n], "\n"));

    const parsed = try std.json.parseFromSlice(std.json.Value, T.allocator, buf[0 .. n - 1], .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try T.expectEqualStrings("info", obj.get("level").?.string);
    try T.expectEqualStrings("db", obj.get("scope").?.string);
    try T.expectEqualStrings("huge", obj.get("msg").?.string);
    try T.expect(obj.get("truncated").?.bool);
    try T.expect(obj.get("blob") == null);
}

test "json truncation clips an oversized message without splitting utf8" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .debug,
        .time = TimeSource.fixed(0),
    });
    defer l.deinit();

    // Every message byte needs escaping or is multi-byte, so the clip
    // lands in awkward places whatever the buffer size.
    const msg = "\u{00e9}\"\t" ** 512;
    var size: usize = 64;
    while (size <= 256) : (size += 1) {
        var buf: [256]u8 = @splat(POISON);
        const n = l.formatJson(.warn, 0, msg, .{}, buf[0..size]);
        try T.expect(n <= size);
        try T.expectEqual(@as(u8, '\n'), buf[n - 1]);
        try T.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, buf[0..n], POISON));
        const parsed = try std.json.parseFromSlice(std.json.Value, T.allocator, buf[0 .. n - 1], .{});
        defer parsed.deinit();
        try T.expect(parsed.value.object.get("truncated").?.bool);
        // At the smallest sizes there is no room for a message at all.
        if (parsed.value.object.get("msg")) |m| {
            try T.expect(std.unicode.utf8ValidateSlice(m.string));
        }
    }
}

test "text truncation does not split a utf8 sequence" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .debug,
        .time = TimeSource.fixed(0),
    });
    defer l.deinit();

    const msg = "\u{00e9}" ** 512;
    var size: usize = 32;
    while (size <= 128) : (size += 1) {
        var buf: [128]u8 = @splat(POISON);
        const n = l.formatText(.info, 0, msg, .{}, buf[0..size]);
        try T.expectEqual(@as(u8, '\n'), buf[n - 1]);
        try T.expect(std.unicode.utf8ValidateSlice(buf[0 .. n - 1]));
    }
}

test "json falls back to a minimal record when even the header will not fit" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .debug,
        .time = TimeSource.fixed(0),
    });
    defer l.deinit();

    var buf: [32]u8 = @splat(POISON);
    const n = l.formatJson(.info, 0, "hello", .{}, &buf);
    try T.expectEqualStrings("{\"truncated\":true}\n", buf[0..n]);

    // Below the minimal record we write nothing at all.
    var tiny: [8]u8 = @splat(POISON);
    try T.expectEqual(@as(usize, 0), l.formatJson(.info, 0, "hello", .{}, &tiny));
}

test "msg and scope with json metacharacters are escaped" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var l = try Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
        .level = .debug,
        .scope = "a\"b",
        .time = TimeSource.fixed(0),
    });
    defer l.deinit();

    var buf: [512]u8 = undefined;
    const n = l.formatJson(.info, 0, "say \"hi\"\n", .{}, &buf);
    try T.expectEqualStrings(
        "{\"ts\":\"1970-01-01T00:00:00.000Z\",\"level\":\"info\",\"scope\":\"a\\\"b\",\"msg\":\"say \\\"hi\\\"\\n\"}\n",
        buf[0..n],
    );

    const parsed = try std.json.parseFromSlice(std.json.Value, T.allocator, buf[0 .. n - 1], .{});
    defer parsed.deinit();
    try T.expectEqualStrings("say \"hi\"\n", parsed.value.object.get("msg").?.string);
}

test "trimPartialUtf8 keeps whole sequences and drops half ones" {
    try T.expectEqual(@as(usize, 3), trimPartialUtf8("abc"));
    try T.expectEqual(@as(usize, 0), trimPartialUtf8(""));
    // Two byte sequence, complete then cut in half.
    try T.expectEqual(@as(usize, 2), trimPartialUtf8("\u{00e9}"));
    try T.expectEqual(@as(usize, 0), trimPartialUtf8("\u{00e9}"[0..1]));
    // Four byte sequence cut after three bytes.
    try T.expectEqual(@as(usize, 0), trimPartialUtf8("\u{1f600}"[0..3]));
    try T.expectEqual(@as(usize, 4), trimPartialUtf8("\u{1f600}"));
    try T.expectEqual(@as(usize, 1), trimPartialUtf8("a" ++ "\u{1f600}"[0..2]));
}
