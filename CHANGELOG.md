# Changelog

All notable changes to Condere are documented here.

## 0.1.0 - 26 December 2026

Initial release of Condere, part of [Struere](https://github.com/struere).

### Highlights
- **Schemas:** `boolean`, `number`, `string`, `literal`, `optional`, `default`, `array`, `record`, `struct` and seven Roblox types, with path-annotated errors.
- **Codecs:** `Condere.encode` and `Condere.decode` turn Roblox types into JSON-safe tables and back at full precision.
- **JSON:** `Condere.serialize` and `Condere.deserialize` wrap data in a versioned envelope and run migrations in order, using `HttpService` or your own codec.
- **Stores:** `Condere.newStore` with `Set`, `Patch`, `Reset`, `Snapshot`, `Save`, `Load`, `Delete` and `List` over a pluggable storage adapter. A failed operation never changes the store.
