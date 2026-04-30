//! Sink dispatch. The Logger calls `writeRecord` per call with the
//! already-rendered text and json forms of the record (or just one,
//! depending on what each child sink wants).
//!
//! Stderr sinks lock stderr per record so threaded loggers do not
//! interleave. File sinks write directly; the caller owns the file.
//! Fan-out is one nesting level (no nested fan-outs).

const std = @import("std");
const types = @import("types.zig");

const Sink = types.Sink;

/// Format selector. Avoids re-rendering when the caller already
/// produced both shapes for a fan-out parent.
pub const Shape = enum { text, json };

/// Write `bytes` to whichever underlying writer `sink` resolves to.
/// `bytes` must already include the trailing newline. Errors from
/// the writer are swallowed to keep logging non-fatal: the host
/// program never aborts because stderr is closed.
pub fn writeShape(sink: *const Sink, shape: Shape, text_bytes: []const u8, json_bytes: []const u8, io: std.Io) void {
    switch (sink.*) {
        .stderr_text => {
            if (shape != .text) return;
            writeToStderr(text_bytes);
        },
        .stderr_json => {
            if (shape != .json) return;
            writeToStderr(json_bytes);
        },
        .file_text => |file| {
            if (shape != .text) return;
            writeToFile(file, text_bytes, io);
        },
        .file_json => |file| {
            if (shape != .json) return;
            writeToFile(file, json_bytes, io);
        },
        .fan_out => |children| {
            for (children) |child| {
                writeShape(child, shape, text_bytes, json_bytes, io);
            }
        },
    }
}

/// Returns true if any sink in the tree consumes shape `s`. Lets the
/// Logger skip rendering text or json when no sink would accept it.
pub fn wantsShape(sink: *const Sink, s: Shape) bool {
    return switch (sink.*) {
        .stderr_text, .file_text => s == .text,
        .stderr_json, .file_json => s == .json,
        .fan_out => |children| blk: {
            for (children) |child| {
                if (wantsShape(child, s)) break :blk true;
            }
            break :blk false;
        },
    };
}

fn writeToStderr(bytes: []const u8) void {
    var buf: [256]u8 = undefined;
    const ls = std.debug.lockStderr(&buf);
    defer std.debug.unlockStderr();
    const w = &ls.file_writer.interface;
    w.writeAll(bytes) catch return;
    w.flush() catch return;
}

fn writeToFile(file: std.Io.File, bytes: []const u8, io: std.Io) void {
    // Use streaming mode so writes append at the OS file pointer.
    // Positional writers start at pos=0, which would overwrite each
    // record on top of the previous one.
    var fbuf: [256]u8 = undefined;
    var fw = file.writerStreaming(io, &fbuf);
    const w = &fw.interface;
    w.writeAll(bytes) catch return;
    w.flush() catch return;
}

// ---------- tests ----------

const T = std.testing;

test "wantsShape: stderr_text wants only text" {
    const s: Sink = .stderr_text;
    try T.expect(wantsShape(&s, .text));
    try T.expect(!wantsShape(&s, .json));
}

test "wantsShape: stderr_json wants only json" {
    const s: Sink = .stderr_json;
    try T.expect(!wantsShape(&s, .text));
    try T.expect(wantsShape(&s, .json));
}

test "wantsShape: fan_out includes both" {
    const a: Sink = .stderr_text;
    const b: Sink = .stderr_json;
    const fan: Sink = .{ .fan_out = &.{ &a, &b } };
    try T.expect(wantsShape(&fan, .text));
    try T.expect(wantsShape(&fan, .json));
}
