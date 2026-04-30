# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/),
and this project adheres to [Semantic Versioning](https://semver.org/).

## [0.1.0] - 2025-04-30

### Added

- Structured logging: `Logger.init`, `info`, `warn`, `err`, `debug`.
- Log levels: debug, info, warn, error, silent.
- Scopes for contextual logging.
- JSON and text sink support.
- Comptime-flattened attributes via `.{}` pairs.
- `TimeSource` abstraction for testable timestamps.
- `Options` for min level, scope filter, custom sinks.
- Doc comments on all public symbols.
- CI workflow (fmt, test) for Linux, Windows, macOS.
- AGENTS.md for LLM-assisted development.
- CONTRIBUTING.md and FUNDING.yml.
