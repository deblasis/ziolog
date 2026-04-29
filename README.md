# ziolog

Structured logging on top of `std.log`. Scopes, levels, JSON sink, key-value attrs, zero-alloc happy path.

> Status: scaffolding. The library is not yet implemented.

## What it will do

`std.log` is correct and minimal: levels, scopes, format string. It is not structured: no key-value pairs, no JSON sink, no per-scope filtering. ziolog adds the missing pieces while routing through `std.log` so existing user-installed log functions keep working. Comptime field flattening turns nested attrs into dotted keys.

## Status

- [ ] Brainstorm and lock API
- [ ] Plan
- [ ] TDD implementation
- [ ] Functional example
- [ ] CI on Linux, Windows, macOS
- [ ] v0.1.0 release

## License

MIT. Copyright Alessandro De Blasis.
