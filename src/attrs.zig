//! Comptime walker that flattens an anonymous-struct attrs literal
//! into a writer in either JSON or `key=value` text form.
//!
//! Supported leaf types: integers, floats, booleans, `[]const u8`,
//! enums, optionals (recursive), nested structs (flatten with dotted
//! keys), one-level slices/arrays of leaf scalars.
//!
//! Pointers, error sets, function types, and nested fan-outs of
//! slices-of-structs are rejected at comptime by `assertAttrSpec`.

const std = @import("std");

/// Validate `T` against the supported attr leaf set. Compile error
/// on rejection. Run inside a `comptime { ... }` block by callers
/// that want a clean error site, otherwise this triggers naturally
/// when the writer functions are instantiated.
pub fn assertAttrSpec(comptime T: type) void {
    comptime {
        const info = @typeInfo(T);
        switch (info) {
            .@"struct" => |s| {
                for (s.fields) |f| {
                    assertLeafSpec(f.type);
                }
            },
            else => @compileError("ziolog: attrs must be a struct literal, got " ++ @typeName(T)),
        }
    }
}

fn assertLeafSpec(comptime T: type) void {
    comptime {
        const info = @typeInfo(T);
        switch (info) {
            .int, .comptime_int, .float, .comptime_float, .bool, .@"enum" => {},
            .optional => |o| assertLeafSpec(o.child),
            .@"struct" => |s| {
                for (s.fields) |f| assertLeafSpec(f.type);
            },
            .pointer => |p| {
                if (p.size == .slice and p.child == u8) {
                    // []const u8 is a string; ok.
                    return;
                }
                if (p.size == .slice) {
                    // Slice of leaves (one level).
                    const child_info = @typeInfo(p.child);
                    switch (child_info) {
                        .int, .comptime_int, .float, .comptime_float, .bool => return,
                        else => @compileError("ziolog: attr slice element type unsupported: " ++ @typeName(p.child)),
                    }
                }
                if (p.size == .one) {
                    // String literals come in as `*const [N:0]u8`.
                    // Treat any single-item pointer to a u8 array as
                    // a string. Other pointer-to-one types are
                    // rejected so users do not pass `*Foo` by accident.
                    const child_info = @typeInfo(p.child);
                    if (child_info == .array and child_info.array.child == u8) return;
                    @compileError("ziolog: attr pointer types unsupported: " ++ @typeName(T));
                }
                @compileError("ziolog: attr pointer types unsupported: " ++ @typeName(T));
            },
            .array => |a| {
                if (a.child == u8) return;
                const child_info = @typeInfo(a.child);
                switch (child_info) {
                    .int, .comptime_int, .float, .comptime_float, .bool => return,
                    else => @compileError("ziolog: attr array element type unsupported: " ++ @typeName(a.child)),
                }
            },
            .null, .void => @compileError("ziolog: attr cannot be null/void at top level (use ?T)"),
            else => @compileError("ziolog: attr type unsupported: " ++ @typeName(T)),
        }
    }
}

/// Write attrs in JSON form, prepending a `,` before each pair so the
/// caller's outer object can already have written its own keys.
pub fn writeJson(comptime T: type, attrs: T, w: *std.Io.Writer) std.Io.Writer.Error!void {
    comptime assertAttrSpec(T);
    const info = @typeInfo(T).@"struct";
    inline for (info.fields) |f| {
        try writeJsonField(f.name, @field(attrs, f.name), w);
    }
}

fn writeJsonField(comptime path: []const u8, value: anytype, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |s| {
            inline for (s.fields) |f| {
                try writeJsonField(path ++ "." ++ f.name, @field(value, f.name), w);
            }
        },
        .optional => {
            if (value) |inner| {
                try writeJsonField(path, inner, w);
            } else {
                try w.print(",\"{s}\":null", .{path});
            }
        },
        else => {
            try w.print(",\"{s}\":", .{path});
            try writeJsonScalar(value, w);
        },
    }
}

fn writeJsonScalar(value: anytype, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    const info = @typeInfo(T);
    switch (info) {
        .int, .comptime_int => try w.print("{d}", .{value}),
        .float, .comptime_float => try w.print("{d}", .{value}),
        .bool => try w.writeAll(if (value) "true" else "false"),
        .@"enum" => {
            try w.writeByte('"');
            try w.writeAll(@tagName(value));
            try w.writeByte('"');
        },
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) {
                try writeJsonString(value, w);
            } else if (p.size == .slice) {
                try writeJsonScalarSlice(value, w);
            } else if (p.size == .one) {
                // *const [N:0]u8 (string literal) or *const [N]u8.
                const child_info = @typeInfo(p.child);
                if (child_info == .array and child_info.array.child == u8) {
                    try writeJsonString(@as([]const u8, value), w);
                } else {
                    @compileError("ziolog: writeJsonScalar pointer-to-one unsupported");
                }
            } else {
                @compileError("ziolog: writeJsonScalar pointer unsupported");
            }
        },
        .array => |a| {
            if (a.child == u8) {
                try writeJsonString(&value, w);
            } else {
                try writeJsonScalarSlice(&value, w);
            }
        },
        else => @compileError("ziolog: writeJsonScalar: " ++ @typeName(T)),
    }
}

/// Escape one byte the way JSON wants it. Returns a slice that is
/// either a literal or a view into `scratch`, so use it before the
/// next call.
fn escapeByte(c: u8, scratch: *[6]u8) []const u8 {
    return switch (c) {
        '"' => "\\\"",
        '\\' => "\\\\",
        '\n' => "\\n",
        '\r' => "\\r",
        '\t' => "\\t",
        0...0x08, 0x0b, 0x0c, 0x0e...0x1f => std.fmt.bufPrint(scratch, "\\u{x:0>4}", .{c}) catch unreachable,
        else => blk: {
            scratch[0] = c;
            break :blk scratch[0..1];
        },
    };
}

/// Write `s` as a quoted, escaped JSON string.
pub fn writeJsonString(s: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeByte('"');
    var scratch: [6]u8 = undefined;
    for (s) |c| try w.writeAll(escapeByte(c, &scratch));
    try w.writeByte('"');
}

/// Write `s` as a quoted, escaped JSON string, dropping whatever does
/// not fit in the writer's remaining space. Never fails, always closes
/// the quote, and never cuts a UTF-8 sequence or an escape in half, so
/// the result is still valid JSON. Used by the fallback record the
/// logger emits when a line overflows its buffer.
pub fn writeJsonStringClipped(s: []const u8, w: *std.Io.Writer) void {
    if (w.buffer.len - w.end < 2) return;
    w.writeByte('"') catch return;
    var scratch: [6]u8 = undefined;
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = @min(std.unicode.utf8ByteSequenceLength(s[i]) catch 1, s.len - i);
        var need: usize = 0;
        for (s[i..][0..seq_len]) |c| need += escapeByte(c, &scratch).len;
        // Keep one byte back for the closing quote.
        if (w.end + need + 1 > w.buffer.len) break;
        for (s[i..][0..seq_len]) |c| w.writeAll(escapeByte(c, &scratch)) catch break;
        i += seq_len;
    }
    w.writeByte('"') catch {};
}

fn writeJsonScalarSlice(slice: anytype, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeByte('[');
    for (slice, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonScalar(item, w);
    }
    try w.writeByte(']');
}

/// Write attrs in `k=v k=v` text form. Each pair is preceded by a
/// space so the caller's prefix already ends without one.
pub fn writeText(comptime T: type, attrs: T, w: *std.Io.Writer) std.Io.Writer.Error!void {
    comptime assertAttrSpec(T);
    const info = @typeInfo(T).@"struct";
    inline for (info.fields) |f| {
        try writeTextField(f.name, @field(attrs, f.name), w);
    }
}

fn writeTextField(comptime path: []const u8, value: anytype, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |s| {
            inline for (s.fields) |f| {
                try writeTextField(path ++ "." ++ f.name, @field(value, f.name), w);
            }
        },
        .optional => {
            if (value) |inner| {
                try writeTextField(path, inner, w);
            } else {
                try w.print(" {s}=null", .{path});
            }
        },
        else => {
            try w.print(" {s}=", .{path});
            try writeTextScalar(value, w);
        },
    }
}

fn writeTextScalar(value: anytype, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    const info = @typeInfo(T);
    switch (info) {
        .int, .comptime_int => try w.print("{d}", .{value}),
        .float, .comptime_float => try w.print("{d}", .{value}),
        .bool => try w.writeAll(if (value) "true" else "false"),
        .@"enum" => try w.writeAll(@tagName(value)),
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) {
                try writeTextString(value, w);
            } else if (p.size == .slice) {
                try writeTextScalarSlice(value, w);
            } else if (p.size == .one) {
                const child_info = @typeInfo(p.child);
                if (child_info == .array and child_info.array.child == u8) {
                    try writeTextString(@as([]const u8, value), w);
                } else {
                    @compileError("ziolog: writeTextScalar pointer-to-one unsupported");
                }
            } else {
                @compileError("ziolog: writeTextScalar pointer unsupported");
            }
        },
        .array => |a| {
            if (a.child == u8) {
                try writeTextString(&value, w);
            } else {
                try writeTextScalarSlice(&value, w);
            }
        },
        else => @compileError("ziolog: writeTextScalar: " ++ @typeName(T)),
    }
}

fn writeTextString(s: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    // Quote if the string contains spaces, quotes, or backslashes.
    var needs_quote = false;
    for (s) |c| {
        if (c == ' ' or c == '"' or c == '\\' or c == '\n' or c == '\r' or c == '\t') {
            needs_quote = true;
            break;
        }
    }
    if (!needs_quote) {
        try w.writeAll(s);
        return;
    }
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

fn writeTextScalarSlice(slice: anytype, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeByte('[');
    for (slice, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try writeTextScalar(item, w);
    }
    try w.writeByte(']');
}

// ---------- tests ----------

const Test = std.testing;

test "writeJson: empty struct" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJson(@TypeOf(.{}), .{}, &w);
    try Test.expectEqualStrings("", buf[0..w.end]);
}

test "writeJson: basic int+string+bool" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJson(@TypeOf(.{ .a = @as(u32, 42), .b = "x", .c = true }), .{ .a = @as(u32, 42), .b = "x", .c = true }, &w);
    try Test.expectEqualStrings(",\"a\":42,\"b\":\"x\",\"c\":true", buf[0..w.end]);
}

test "writeJson: float and enum" {
    const Lvl = enum { low, high };
    const v = .{ .ratio = @as(f64, 0.5), .lvl = Lvl.high };
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJson(@TypeOf(v), v, &w);
    try Test.expectEqualStrings(",\"ratio\":0.5,\"lvl\":\"high\"", buf[0..w.end]);
}

test "writeJson: optional present and absent" {
    const v_present = .{ .x = @as(?u8, 7) };
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJson(@TypeOf(v_present), v_present, &w);
    try Test.expectEqualStrings(",\"x\":7", buf[0..w.end]);

    const v_absent = .{ .x = @as(?u8, null) };
    var buf2: [64]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&buf2);
    try writeJson(@TypeOf(v_absent), v_absent, &w2);
    try Test.expectEqualStrings(",\"x\":null", buf2[0..w2.end]);
}

test "writeJson: nested struct flattens with dot" {
    const v = .{ .user = .{ .id = @as(u32, 42), .name = "ada" } };
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJson(@TypeOf(v), v, &w);
    try Test.expectEqualStrings(",\"user.id\":42,\"user.name\":\"ada\"", buf[0..w.end]);
}

test "writeJson: deeply nested struct" {
    const v = .{ .a = .{ .b = .{ .c = @as(u32, 9) } } };
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJson(@TypeOf(v), v, &w);
    try Test.expectEqualStrings(",\"a.b.c\":9", buf[0..w.end]);
}

test "writeJson: string escapes" {
    const v = .{ .s = "a\"b\nc" };
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJson(@TypeOf(v), v, &w);
    try Test.expectEqualStrings(",\"s\":\"a\\\"b\\nc\"", buf[0..w.end]);
}

test "writeJson: slice of int" {
    const xs: []const u32 = &.{ 1, 2, 3 };
    const v = .{ .nums = xs };
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJson(@TypeOf(v), v, &w);
    try Test.expectEqualStrings(",\"nums\":[1,2,3]", buf[0..w.end]);
}

test "writeText: basic" {
    const v = .{ .a = @as(u32, 42), .b = "x", .c = true };
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeText(@TypeOf(v), v, &w);
    try Test.expectEqualStrings(" a=42 b=x c=true", buf[0..w.end]);
}

test "writeText: string with space gets quoted" {
    const v = .{ .s = "hello world" };
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeText(@TypeOf(v), v, &w);
    try Test.expectEqualStrings(" s=\"hello world\"", buf[0..w.end]);
}

test "writeText: nested flattens" {
    const v = .{ .user = .{ .id = @as(u32, 1) } };
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeText(@TypeOf(v), v, &w);
    try Test.expectEqualStrings(" user.id=1", buf[0..w.end]);
}

test "writeText: optional null and present" {
    const v_present = .{ .x = @as(?u8, 7) };
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeText(@TypeOf(v_present), v_present, &w);
    try Test.expectEqualStrings(" x=7", buf[0..w.end]);

    const v_absent = .{ .x = @as(?u8, null) };
    var buf2: [64]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&buf2);
    try writeText(@TypeOf(v_absent), v_absent, &w2);
    try Test.expectEqualStrings(" x=null", buf2[0..w2.end]);
}
