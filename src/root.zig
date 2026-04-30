//! ziolog: structured logging in three lines.
//!
//! Replace `std.log` plus a hand-rolled JSON formatter with a
//! single value-typed Logger. Levels, scopes, JSON or text sinks,
//! comptime-flattened key-value attrs, fan-out, and a pluggable
//! time source for snapshot tests. Zero-alloc on the happy path.
//!
//! Example:
//!
//!     var dbg: std.heap.DebugAllocator(.{}) = .init;
//!     defer _ = dbg.deinit();
//!
//!     var l = try ziolog.Logger.init(dbg.allocator(), init.io, .{
//!         .level = .info,
//!         .sink = .stderr_json,
//!     });
//!     defer l.deinit();
//!
//!     l.info("request", .{
//!         .method = "GET",
//!         .path = "/users/42",
//!         .status = 200,
//!         .duration_ms = 12.4,
//!     });
//!
//! Yields:
//!
//!     {"ts":"2026-04-29T12:00:00.000Z","level":"info","msg":"request","method":"GET","path":"/users/42","status":200,"duration_ms":12.4}

const std = @import("std");

const types = @import("types.zig");
const logger_mod = @import("logger.zig");
const sink_mod = @import("sink.zig");
const time_mod = @import("time.zig");
const attrs_mod = @import("attrs.zig");

/// Severity of a log record. Records below the logger's configured
/// level are dropped without formatting cost.
pub const Level = types.Level;

/// Sink: where formatted records go. See `types.Sink`.
pub const Sink = types.Sink;

/// Logger constructor options. All fields default sensibly.
pub const Options = types.Options;

/// Pluggable time source. Use the default (wall clock via `Io`) in
/// production, inject `TimeSource.fixed(ns)` in snapshot tests.
pub const TimeSource = types.TimeSource;

/// The logger. Construct with `Logger.init`, free with `Logger.deinit`.
/// Cheap to clone with `scoped`.
pub const Logger = logger_mod.Logger;

test {
    _ = types;
    _ = time_mod;
    _ = attrs_mod;
    _ = sink_mod;
    _ = logger_mod;
}
