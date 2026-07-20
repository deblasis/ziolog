# ziolog

Structured logging in three lines. Levels, scopes, JSON or text sinks, comptime-flattened key-value attrs, fan-out, pluggable time source for snapshot tests. Zero-alloc on the happy path.

`std.log` is correct and minimal: levels, scopes, format string. It is not structured: no key-value pairs, no JSON sink. Every production app rolls its own. ziolog is the small library that gives you the missing pieces and stays out of your way.

## Pitch

The diff is the pitch.

### Without ziolog

```zig
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var stderr_buf: [4096]u8 = undefined;
    var bw = std.Io.File.stderr().writer(init.io, &stderr_buf);
    const w = &bw.interface;

    // Get current wall-clock time and format as RFC3339 by hand.
    const ts = std.Io.Clock.Timestamp.now(init.io, .real);
    const total_ns: u64 = @intCast(ts.raw.nanoseconds);
    const total_s: u64 = total_ns / std.time.ns_per_s;
    const ms_part: u64 = (total_ns / std.time.ns_per_ms) % 1000;
    const seconds = std.time.epoch.EpochSeconds{ .secs = total_s };
    const day = seconds.getEpochDay();
    const ds = seconds.getDaySeconds();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();

    // Hand-roll a JSON line. Escape strings, watch the comma rules,
    // do not forget the trailing newline.
    try w.writeAll("{\"ts\":\"");
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        yd.year, md.month.numeric(), @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
        ms_part,
    });
    try w.writeAll("\",\"level\":\"info\",\"scope\":\"http\",\"msg\":\"request\"");
    try w.writeAll(",\"method\":\"GET\"");
    try w.writeAll(",\"path\":\"/users/42\"");
    try w.print(",\"status\":{d}", .{200});
    try w.print(",\"duration_ms\":{d}", .{12.4});
    try w.writeAll("}\n");
    try w.flush();

    _ = gpa;
}
```

### With ziolog

```zig
const std = @import("std");
const ziolog = @import("ziolog");

pub fn main(init: std.process.Init) !void {
    var l = try ziolog.Logger.init(init.gpa, init.io, .{ .sink = .stderr_json });
    defer l.deinit();
    var http = try l.scoped("http");
    defer http.deinit();

    http.info("request", .{
        .method = "GET",
        .path = "/users/42",
        .status = @as(u16, 200),
        .duration_ms = @as(f64, 12.4),
    });
}
```

Both produce:

```
{"ts":"2026-04-30T12:00:00.000Z","level":"info","scope":"http","msg":"request","method":"GET","path":"/users/42","status":200,"duration_ms":12.4}
```

## Install

There are no release tags yet, so fetch a branch or a commit:

```
zig fetch --save git+https://github.com/deblasis/ziolog#main
```

That writes the dependency and its hash into your `build.zig.zon`. Then, in `build.zig`:

```zig
const ziolog = b.dependency("ziolog", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("ziolog", ziolog.module("ziolog"));
```

## Quickstart

```zig
const std = @import("std");
const ziolog = @import("ziolog");

pub fn main(init: std.process.Init) !void {
    var l = try ziolog.Logger.init(init.gpa, init.io, .{
        .level = .info,
        .sink = .stderr_text,
    });
    defer l.deinit();

    l.info("started", .{ .port = @as(u16, 8080) });
    l.warn("slow query", .{ .duration_ms = @as(f64, 250.0) });
    l.err("boom", .{ .where = "handler" });
}
```

## API

### `Level`

```zig
pub const Level = enum(u3) { debug, info, warn, err };
```

Records below the logger's configured level are dropped before any formatting cost is paid.

### `Sink`

```zig
pub const Sink = union(enum) {
    stderr_text,
    stderr_json,
    file_text: std.Io.File,
    file_json: std.Io.File,
    fan_out: []const *const Sink,
};
```

`stderr_*` writes use `std.debug.lockStderr` so threaded loggers do not interleave. File sinks use streaming writes; the caller owns the file. `fan_out` writes to every child sink in turn (one nesting level only in v0.1).

### `Options`

```zig
pub const Options = struct {
    level: Level = .info,
    sink: Sink = .stderr_text,
    scope: []const u8 = "",
    time: ?TimeSource = null,
};
```

### `Logger`

```zig
pub fn init(gpa: std.mem.Allocator, io: std.Io, opts: Options) !Logger;
pub fn deinit(self: *Logger) void;
pub fn scoped(self: *const Logger, name: []const u8) !Logger;

pub fn debug(self: *const Logger, msg: []const u8, attrs: anytype) void;
pub fn info(self: *const Logger, msg: []const u8, attrs: anytype) void;
pub fn warn(self: *const Logger, msg: []const u8, attrs: anytype) void;
pub fn err(self: *const Logger, msg: []const u8, attrs: anytype) void;
pub fn log(self: *const Logger, lvl: Level, msg: []const u8, attrs: anytype) void;
```

`scoped` returns a child logger that prepends a scope to every record. Inherits sink, level, time, io, and gpa. Caller calls `deinit` on the child.

### Attrs

Pass an anonymous struct literal. Supported leaf types: integers, floats, booleans, `[]const u8`, enums (formatted as the tag name), optionals (recursive). Nested structs flatten to dotted keys: `.user.id = 42` becomes `"user.id": 42`. One-level slices/arrays of scalars render as JSON arrays. Pointers and other types are rejected at comptime.

### `TimeSource`

```zig
pub const TimeSource = struct {
    ctx: ?*anyopaque,
    nowFn: *const fn (?*anyopaque) i96,
    pub fn fixed(comptime ns: i96) TimeSource;
};
```

Default uses `std.Io.Clock.now(.real)`. Snapshot tests inject `TimeSource.fixed(ns)` for deterministic output.

## Examples

See `examples/server/main.zig`. Run with:

```
zig build run-example
```

## FAQ

**Why not route through `std.log`?**
`std.log` is a comptime-global mechanism: it picks one `logFn` for the entire build. ziolog is value-typed (one Logger per allocator, per scope). Routing through `std.log` would force a singleton and break composability with the rest of the zio-zig portfolio. A small bridge helper that installs a `std_options.logFn` over a ziolog Logger is a reasonable follow-up; it is not in v0.1.

**Why is `gpa` required if the happy path is zero-alloc?**
The Logger duplicates the scope string at init so the caller can free the original. Empty scopes do not allocate. Log calls themselves never allocate.

**Where is file rotation?**
Out of scope for v0.1. A `ziorotate` package or a third-party adapter is the right place.

**What about OpenTelemetry / OTLP?**
Out of scope. Tracing belongs in a future `ziotrace` package.

**Does `Logger.deinit` flush?**
Each log call flushes its own writer, so there is nothing to flush at deinit. `deinit` only frees the duped scope string. It does not close any file you passed.

**What happens to a record that does not fit?**
Each call formats into a 1024-byte stack buffer. A text record that does not fit is cut short and still ends with a newline. A json record that does not fit is re-rendered without its attrs, keeping the timestamp, level, scope, as much of the message as fits, and `"truncated":true`, so the line is still valid JSON. Either way one oversized record cannot run into the record after it.

**What if a sink write fails?**
Errors from the writer are swallowed. Logging must never abort the host program.

## Compatibility

- **Zig**: 0.16.0 (tracked in CI; earlier versions are not supported).
- **Platforms**: tested on Linux (x86_64), macOS (x86_64, aarch64), Windows (x86_64).
- **Breaking changes**: pinned to the Zig 0.16 stable release cycle. A major-version bump in Zig may require a major-version bump here.


## License

MIT. Copyright Alessandro De Blasis.
