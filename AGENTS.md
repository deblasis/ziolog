# AGENTS.md

Build and development instructions for AI coding agents working on this repository.

## What this is

ziolog: structured logging on top of `std.log`. JSON and text sinks, scoped loggers, level filtering, and a fan-out writer. Configure once at the boundary, then call `info`, `warn`, `err`, `debug` throughout.

## Build

Requires Zig 0.16.

```
zig build
```

## Test

```
zig build test --summary all
```

Unit tests in `src/*.zig`, integration tests in `tests/integration.zig`. Integration tests write to temp files and read them back to verify exact output format.

## Run example

```
zig build run-example
```

## Format check

```
zig fmt --check src tests examples bench build.zig
```

## Project layout

```
src/
  root.zig          public API (Logger.init, info, warn, err, debug, scoped, deinit)
  logger.zig        Logger struct, level filtering, sink dispatch
  sink.zig          Sink union (file_json, file_text, fan_out, noop)
  writer.zig        JSON and text formatting writers
  time.zig          time source abstraction (real, fixed for tests)
tests/
  integration.zig   snapshot tests for JSON, text, level filtering, scoped, fan-out
examples/
  server/main.zig   example HTTP server log with structured fields
bench/
  main.zig          formatting throughput benchmark
build.zig           build configuration
build.zig.zon       package manifest
```

## Key conventions

- Every public symbol has a doc comment.
- Errors are explicit and named. No anonymous error sets at API boundaries.
- Commits: author `Alessandro De Blasis <alex@deblasis.net>`, no AI co-author trailers.
- Code style follows Mitchell Hashimoto / Ghostty conventions.
