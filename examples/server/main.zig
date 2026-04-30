//! examples/server: a tiny HTTP-shaped logger demo. Emits five
//! records on five different shapes (info x3, warn, err) to stderr
//! in JSON form, then exits 0. CI calls this with no args via
//! `zig build run-example` so the example never bit-rots.

const std = @import("std");
const ziolog = @import("ziolog");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;

    var l = try ziolog.Logger.init(gpa, init.io, .{
        .level = .info,
        .sink = .stderr_json,
    });
    defer l.deinit();

    var http = try l.scoped("http");
    defer http.deinit();

    var db = try l.scoped("db");
    defer db.deinit();

    l.info("server starting", .{ .port = @as(u16, 8080) });

    http.info("request", .{
        .method = "GET",
        .path = "/users/42",
        .status = @as(u16, 200),
        .duration_ms = @as(f64, 12.4),
    });

    http.info("request", .{
        .method = "POST",
        .path = "/login",
        .status = @as(u16, 401),
        .duration_ms = @as(f64, 4.1),
    });

    db.warn("slow query", .{
        .query = "select 1",
        .duration_ms = @as(f64, 250.0),
    });

    l.err("unhandled exception", .{
        .err = "out_of_memory",
        .where = "request_handler",
    });

    return 0;
}
