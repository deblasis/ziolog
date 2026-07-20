# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/),
and this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Fixed

- Oversized records no longer report the whole format buffer as written.
  A record that overflowed used to hand the sink all 1024 buffer bytes
  regardless of how many were actually rendered, with no trailing
  newline, so the record after it got fused onto the same line and the
  json line was unparseable. Text records are now cut short and still
  end with a newline; json records fall back to a smaller but still
  valid object flagged with `"truncated":true`. The old code was also
  one std internal away from emitting stack bytes it never wrote,
  since the buffer was declared `undefined`.
- `msg` and `scope` are now escaped in json output. A message containing
  a quote, a backslash, or a control character used to produce a line
  that no JSON parser would accept.

## [0.1.0] - 2025-04-30

### Added

- Structured logging: `Logger.init`, `info`, `warn`, `err`, `debug`.
- Log levels: debug, info, warn, error.
- Scopes for contextual logging.
- JSON and text sink support.
- Comptime-flattened attributes via `.{}` pairs.
- `TimeSource` abstraction for testable timestamps.
- `Options` for min level, scope, sink, and time source.
- Doc comments on all public symbols.
- CI workflow (fmt, test) for Linux, Windows, macOS.
- AGENTS.md for LLM-assisted development.
- CONTRIBUTING.md and FUNDING.yml.
