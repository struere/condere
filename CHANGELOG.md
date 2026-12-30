# Changelog

All notable changes to Condere are documented here.

## 0.1.2 - 29 December 2026

- Struct results start as a copy of a prefilled table instead of growing field by field. Validating
  a flat struct of 8 fields is 1.28 times as fast native and 1.07 times interpreted, one of 20 fields 1.57
  and 1.19 times, and encoding or decoding Roblox types about 1.05 times (Apple M1, Lune 0.11.2, median of 3 processes).
  Structs with fewer than two required fields work as before and are up to 2% slower.

## 0.1.1 - 29 December 2026

- `UDim` and `UDim2` decoding returns an error for offsets outside the 32-bit integer range instead of passing them to the constructor. Fractional offsets still load.
- Decoding a Roblox datatype checks the value it built, so a component that overflows to infinity is an error.
- Versions must be at most `2^53 - 1`. A huge gap between versions no longer loops over every version, and version errors print large numbers correctly.
- `S.string({ pattern })` rejects a pattern that is malformed at its start when the schema is built. Lua only finds errors in parts of a pattern it reaches, so others still raise from `validate`. `Condere.deserialize` returns an error for non-table `options`.
- `Snapshot` works on a state that the caller made cyclic, and `Patch` ignores cyclic unknown fields.
- Moved `buildDefaults` error raising out of the helper into `newStore` and `Reset` so caller line numbers stay accurate even without `-O2` inlining.
- Shallow-cloned `base` in `mergeStructPatch` and skipped recursive `validateNode` re-dispatch in Roblox decoders (1.72× faster native and 1.54× faster interpreted on `store_patch_nested`; 1.10× faster interpreted on `decode_roblox`).
- Fixed `benchmarks/bench.luau` native loading (removed `environment` from `luau.load`) and the test watchdog, which kept each spec open for 5 s after it finished.

## 0.1.0 - 26 December 2026

Initial release of Condere, part of [Struere](https://github.com/struere).

### Highlights
- **Schemas:** `boolean`, `number`, `string`, `literal`, `optional`, `default`, `array`, `record`, `struct` and seven Roblox types, with path-annotated errors.
- **Codecs:** `Condere.encode` and `Condere.decode` turn Roblox types into JSON-safe tables and back at full precision.
- **JSON:** `Condere.serialize` and `Condere.deserialize` wrap data in a versioned envelope and run migrations in order, using `HttpService` or your own codec.
- **Stores:** `Condere.newStore` with `Set`, `Patch`, `Reset`, `Snapshot`, `Save`, `Load`, `Delete` and `List` over a pluggable storage adapter. A failed operation never changes the store.
