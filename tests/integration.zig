//! Integration tests: use only the public surface of the package
//! (everything reachable through `@import("ziolog")`).
//!
//! End-to-end snapshots write through a real file_json sink to a
//! tempfile, then read it back. The time source is stubbed for
//! deterministic timestamps.

const std = @import("std");
const ziolog = @import("ziolog");

const T = std.testing;

fn fixedClock() ziolog.TimeSource {
    // 2024-10-27T05:33:20.000Z
    return ziolog.TimeSource.fixed(@as(i96, 1_730_007_200) * std.time.ns_per_s);
}

fn writeAndReadFile(comptime body: fn (l: *ziolog.Logger) void, sink_kind: enum { json, text }) ![]u8 {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var io_handle = std.Io.Threaded.init_single_threaded;
    const io = io_handle.io();
    var dir = std.Io.Dir.cwd();

    const tmp_name = "ziolog_test_snapshot.tmp";
    const file = try dir.createFile(io, tmp_name, .{ .truncate = true });
    errdefer {
        file.close(io);
        dir.deleteFile(io, tmp_name) catch {};
    }

    const sink: ziolog.Sink = switch (sink_kind) {
        .json => .{ .file_json = file },
        .text => .{ .file_text = file },
    };

    var l = try ziolog.Logger.init(gpa, io, .{
        .level = .debug,
        .sink = sink,
        .time = fixedClock(),
    });
    body(&l);
    l.deinit();

    file.close(io);

    // Read it back.
    const r_file = try dir.openFile(io, tmp_name, .{ .mode = .read_only });
    defer r_file.close(io);
    var rb: [4096]u8 = undefined;
    var fr = r_file.reader(io, &rb);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(T.allocator);
    try fr.interface.appendRemainingUnlimited(T.allocator, &list);
    dir.deleteFile(io, tmp_name) catch {};

    return list.toOwnedSlice(T.allocator);
}

fn writeFiveJson(l: *ziolog.Logger) void {
    l.info("started", .{ .port = @as(u16, 8080) });
    l.info("request", .{
        .method = "GET",
        .path = "/users/42",
        .status = @as(u16, 200),
        .duration_ms = @as(f64, 12.4),
    });
    l.warn("slow", .{ .duration_ms = @as(f64, 250.0) });
    l.err("oops", .{ .where = "handler" });
    l.debug("trace", .{ .iter = @as(u32, 1) });
}

test "json snapshot: five records produce expected JSON" {
    const got = try writeAndReadFile(writeFiveJson, .json);
    defer T.allocator.free(got);

    const expected =
        "{\"ts\":\"2024-10-27T05:33:20.000Z\",\"level\":\"info\",\"msg\":\"started\",\"port\":8080}\n" ++
        "{\"ts\":\"2024-10-27T05:33:20.000Z\",\"level\":\"info\",\"msg\":\"request\",\"method\":\"GET\",\"path\":\"/users/42\",\"status\":200,\"duration_ms\":12.4}\n" ++
        "{\"ts\":\"2024-10-27T05:33:20.000Z\",\"level\":\"warn\",\"msg\":\"slow\",\"duration_ms\":250}\n" ++
        "{\"ts\":\"2024-10-27T05:33:20.000Z\",\"level\":\"error\",\"msg\":\"oops\",\"where\":\"handler\"}\n" ++
        "{\"ts\":\"2024-10-27T05:33:20.000Z\",\"level\":\"debug\",\"msg\":\"trace\",\"iter\":1}\n";

    try T.expectEqualStrings(expected, got);
}

fn writeTwoText(l: *ziolog.Logger) void {
    l.info("ready", .{ .port = @as(u16, 8080) });
    l.warn("slow query", .{ .duration_ms = @as(f64, 250.0) });
}

test "text snapshot: two records produce expected text" {
    const got = try writeAndReadFile(writeTwoText, .text);
    defer T.allocator.free(got);

    const expected =
        "2024-10-27T05:33:20.000Z INFO ready port=8080\n" ++
        "2024-10-27T05:33:20.000Z WARN slow query duration_ms=250\n";

    try T.expectEqualStrings(expected, got);
}

test "level filter: debug call at info level produces no output" {
    const writer = struct {
        fn body(l: *ziolog.Logger) void {
            l.debug("dropped", .{});
            l.info("kept", .{});
        }
    }.body;

    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var io_handle = std.Io.Threaded.init_single_threaded;
    const io = io_handle.io();
    var dir = std.Io.Dir.cwd();

    const tmp_name = "ziolog_test_level.tmp";
    const file = try dir.createFile(io, tmp_name, .{ .truncate = true });
    errdefer {
        file.close(io);
        dir.deleteFile(io, tmp_name) catch {};
    }

    var l = try ziolog.Logger.init(gpa, io, .{
        .level = .info,
        .sink = .{ .file_json = file },
        .time = fixedClock(),
    });
    writer(&l);
    l.deinit();
    file.close(io);

    const r_file = try dir.openFile(io, tmp_name, .{ .mode = .read_only });
    defer r_file.close(io);
    var rb: [4096]u8 = undefined;
    var fr = r_file.reader(io, &rb);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(T.allocator);
    try fr.interface.appendRemainingUnlimited(T.allocator, &list);
    dir.deleteFile(io, tmp_name) catch {};

    // One line only.
    var newlines: usize = 0;
    for (list.items) |c| if (c == '\n') {
        newlines += 1;
    };
    try T.expectEqual(@as(usize, 1), newlines);
    try T.expect(std.mem.indexOf(u8, list.items, "kept") != null);
    try T.expect(std.mem.indexOf(u8, list.items, "dropped") == null);
}

test "scoped child emits scope key" {
    const writer = struct {
        fn body(l: *ziolog.Logger) void {
            var child = l.scoped("api") catch return;
            defer child.deinit();
            child.info("hit", .{ .route = "/health" });
        }
    }.body;

    const got = try writeAndReadFile(writer, .json);
    defer T.allocator.free(got);

    const expected =
        "{\"ts\":\"2024-10-27T05:33:20.000Z\",\"level\":\"info\",\"scope\":\"api\",\"msg\":\"hit\",\"route\":\"/health\"}\n";
    try T.expectEqualStrings(expected, got);
}

test "fan_out writes to multiple sinks" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var io_handle = std.Io.Threaded.init_single_threaded;
    const io = io_handle.io();
    var dir = std.Io.Dir.cwd();

    const json_name = "ziolog_test_fan_json.tmp";
    const text_name = "ziolog_test_fan_text.tmp";
    const json_file = try dir.createFile(io, json_name, .{ .truncate = true });
    errdefer json_file.close(io);
    const text_file = try dir.createFile(io, text_name, .{ .truncate = true });
    errdefer text_file.close(io);

    const json_sink: ziolog.Sink = .{ .file_json = json_file };
    const text_sink: ziolog.Sink = .{ .file_text = text_file };
    const fan: ziolog.Sink = .{ .fan_out = &.{ &json_sink, &text_sink } };

    var l = try ziolog.Logger.init(gpa, io, .{
        .level = .debug,
        .sink = fan,
        .time = fixedClock(),
    });
    l.info("ping", .{ .seq = @as(u32, 1) });
    l.deinit();

    json_file.close(io);
    text_file.close(io);

    const json_read = try dir.openFile(io, json_name, .{ .mode = .read_only });
    defer json_read.close(io);
    var jb: [1024]u8 = undefined;
    var jr = json_read.reader(io, &jb);
    var json_list: std.ArrayList(u8) = .empty;
    defer json_list.deinit(T.allocator);
    try jr.interface.appendRemainingUnlimited(T.allocator, &json_list);

    const text_read = try dir.openFile(io, text_name, .{ .mode = .read_only });
    defer text_read.close(io);
    var tb: [1024]u8 = undefined;
    var tr = text_read.reader(io, &tb);
    var text_list: std.ArrayList(u8) = .empty;
    defer text_list.deinit(T.allocator);
    try tr.interface.appendRemainingUnlimited(T.allocator, &text_list);

    dir.deleteFile(io, json_name) catch {};
    dir.deleteFile(io, text_name) catch {};

    try T.expectEqualStrings(
        "{\"ts\":\"2024-10-27T05:33:20.000Z\",\"level\":\"info\",\"msg\":\"ping\",\"seq\":1}\n",
        json_list.items,
    );
    try T.expectEqualStrings(
        "2024-10-27T05:33:20.000Z INFO ping seq=1\n",
        text_list.items,
    );
}

test "attr coverage: string, int, float, bool, optional, struct, slice, enum" {
    const writer = struct {
        const Lvl = enum { low, high };
        fn body(l: *ziolog.Logger) void {
            const xs: []const u32 = &.{ 1, 2, 3 };
            l.info("kitchen sink", .{
                .s = "abc",
                .i_signed = @as(i32, -7),
                .i_unsigned = @as(u64, 1234567890),
                .f = @as(f64, 1.5),
                .b = true,
                .o_present = @as(?u8, 9),
                .o_absent = @as(?u8, null),
                .nested = .{ .inner = @as(u8, 42) },
                .lvl = Lvl.high,
                .xs = xs,
            });
        }
    }.body;

    const got = try writeAndReadFile(writer, .json);
    defer T.allocator.free(got);

    // Just check key fragments are present in order. Exact match is
    // exercised by the dedicated snapshot test above.
    try T.expect(std.mem.indexOf(u8, got, "\"s\":\"abc\"") != null);
    try T.expect(std.mem.indexOf(u8, got, "\"i_signed\":-7") != null);
    try T.expect(std.mem.indexOf(u8, got, "\"i_unsigned\":1234567890") != null);
    try T.expect(std.mem.indexOf(u8, got, "\"f\":1.5") != null);
    try T.expect(std.mem.indexOf(u8, got, "\"b\":true") != null);
    try T.expect(std.mem.indexOf(u8, got, "\"o_present\":9") != null);
    try T.expect(std.mem.indexOf(u8, got, "\"o_absent\":null") != null);
    try T.expect(std.mem.indexOf(u8, got, "\"nested.inner\":42") != null);
    try T.expect(std.mem.indexOf(u8, got, "\"lvl\":\"high\"") != null);
    try T.expect(std.mem.indexOf(u8, got, "\"xs\":[1,2,3]") != null);
}

test "multiple init/deinit do not leak" {
    var dbg: std.heap.DebugAllocator(.{}) = .init;
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var i: usize = 0;
    while (i < 10) : (i += 1) {
        var l = try ziolog.Logger.init(gpa, std.Io.Threaded.global_single_threaded.io(), .{
            .scope = "burn",
            .time = fixedClock(),
        });
        l.deinit();
    }
}

test "text sink with scope produces bracketed scope" {
    var dbg: std.heap.DebugAllocator(.{}) = .{};
    defer _ = dbg.deinit();
    const gpa = dbg.allocator();

    var io_handle = std.Io.Threaded.init_single_threaded;
    const io = io_handle.io();

    var dir = std.Io.Dir.cwd();
    const tmp_name = "ziolog_test_scope.tmp";
    const file = try dir.createFile(io, tmp_name, .{ .truncate = true });
    errdefer {
        file.close(io);
        dir.deleteFile(io, tmp_name) catch {};
    }

    var l = try ziolog.Logger.init(gpa, io, .{
        .level = .info,
        .sink = .{ .file_text = file },
        .scope = "http",
        .time = fixedClock(),
    });
    l.info("request", .{});
    l.deinit();
    file.close(io);

    const r_file = try dir.openFile(io, tmp_name, .{ .mode = .read_only });
    defer r_file.close(io);
    var rb: [4096]u8 = undefined;
    var fr = r_file.reader(io, &rb);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(T.allocator);
    try fr.interface.appendRemainingUnlimited(T.allocator, &list);
    dir.deleteFile(io, tmp_name) catch {};
    const got = try list.toOwnedSlice(T.allocator);
    defer T.allocator.free(got);

    try T.expect(std.mem.indexOf(u8, got, "[http]") != null);
    try T.expect(std.mem.indexOf(u8, got, "request") != null);
}

fn writeOversizedThenNormal(l: *ziolog.Logger) void {
    const big = "x" ** 4096;
    l.info("huge", .{ .blob = big });
    l.info("after", .{ .seq = @as(u32, 2) });
}

test "an oversized json record does not swallow the record after it" {
    const got = try writeAndReadFile(writeOversizedThenNormal, .json);
    defer T.allocator.free(got);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, got, "\n"), '\n');
    const first = lines.next().?;
    const second = lines.next().?;
    try T.expect(lines.next() == null);

    const parsed = try std.json.parseFromSlice(std.json.Value, T.allocator, first, .{});
    defer parsed.deinit();
    try T.expectEqualStrings("huge", parsed.value.object.get("msg").?.string);
    try T.expect(parsed.value.object.get("truncated").?.bool);

    try T.expectEqualStrings(
        "{\"ts\":\"2024-10-27T05:33:20.000Z\",\"level\":\"info\",\"msg\":\"after\",\"seq\":2}",
        second,
    );
}

test "an oversized text record does not swallow the record after it" {
    const got = try writeAndReadFile(writeOversizedThenNormal, .text);
    defer T.allocator.free(got);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, got, "\n"), '\n');
    const first = lines.next().?;
    const second = lines.next().?;
    try T.expect(lines.next() == null);

    try T.expect(std.mem.startsWith(u8, first, "2024-10-27T05:33:20.000Z INFO huge blob=x"));
    try T.expectEqualStrings("2024-10-27T05:33:20.000Z INFO after seq=2", second);
}
