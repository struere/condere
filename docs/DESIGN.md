# Condere design

One dependency-free module, `src/init.luau`.

## Schemas

A schema is a frozen table with an integer tag. `validate`, `encode` and `decode`
are three recursive functions that branch on it. A schema is built after the
schemas it contains, so it cannot be cyclic, and recursion depth is bounded by the
schema instead of the input.

Struct fields are sorted when the schema is built, so they are always checked in
the same order and the first bad field reported does not vary.

Results start as a clone of `_blank`, which holds every required field, so they do not grow field
by field. Optional fields are left out: with twelve of them and one present, a full template was
10% slower interpreted and 26% native. A required field can still resolve to nil through a default,
so the placeholder is then removed.

## Errors

The path to the current value is kept in one reused array and only turned into a
string on failure, so valid data pays nothing for detailed error messages.

## Atomic updates

Validation never edits its input; it builds a new table. A store replaces its state
only after the whole result is valid, so there is nothing to roll back. `Patch`
merges into a copy and then validates all of it. This also keeps defaults separate:
each use of one builds fresh tables.

## Wire format

`encode` leaves booleans, numbers and strings as they are, and tags Roblox values
with `__t`:

| Type | Encoded |
| --- | --- |
| `Color3` | `{ __t = "Color3", r, g, b }` |
| `Vector2` | `{ __t = "Vector2", x, y }` |
| `Vector3` | `{ __t = "Vector3", x, y, z }` |
| `UDim` | `{ __t = "UDim", s, o }` |
| `UDim2` | `{ __t = "UDim2", xs, xo, ys, yo }` |
| `NumberRange` | `{ __t = "NumberRange", min, max }` |
| `EnumItem` | `{ __t = "EnumItem", enum, name }` |

The letters after the tag are named fields. Colors keep their components, not a
hex string, which would round to 8 bits and clip values above 1. Enum items are
stored by name.

`serialize` wraps this as `{ v = version, data = ... }`.

## Migrations

Loading runs migrations from the saved version up to the current one, then decodes.
They work on the encoded form because old data may not fit the current schema, and
the final decode checks the result. They run before anything reaches the store, so
a failure cannot damage it.

## Benchmarks

Measured with [benchmarks/bench.luau](../benchmarks/bench.luau) under Lune
`0.10.4` (interpreted, pinned to performance cores, median of 11 rounds), with Lune's JSON
codec standing in for `HttpService`:

| Benchmark | Per operation | Per second |
| --- | ---: | ---: |
| `validate_flat_struct` | 3.76 µs | 265,952 |
| `validate_nested_config` | 10.90 µs | 91,773 |
| `encode_roblox_types` | 14.63 µs | 68,344 |
| `decode_roblox_types` | 10.69 µs | 93,525 |
| `roundtrip_encode_decode` | 26.36 µs | 37,933 |
| `serialize_deserialize_json` | 87.09 µs | 11,482 |
| `store_patch_nested` | 19.93 µs | 50,176 |
| `store_migrate_v1_to_v3` | 10.31 µs | 96,965 |

## Native code and hardening pass (December 2026)

- **Benchmark and spec harness:** `benchmarks/bench.luau` now injects globals as
  parameters in native mode (passing `environment` to `luau.load` silently disables
  codegen in Lune). `tests/Harness/Gate.luau` polls for its
  deadline, because Lune 0.10.4 waits out a cancelled 5 s `task.delay` before exiting.
- **Codegen health:** `luau-compile` (`x64_ms` and `a64`, `-O2`) compiles all
  functions with 0 skipped functions, 0 regalloc errors, and 0 lowering errors.
  The three recursive dispatch closures are 33 KB (`validateNode`), 41 KB
  (`encodeNode`), and 55 KB (`decodeNode`) on `x64_ms`. Because native speedups on
  pure validation and Roblox/JSON workloads are modest (1.7–3.5× on idle paired
  runs), no `Native.check` gate was added to avoid flaky CI checks.
- **Paired 3-process speedup** (`build/munire-pass/start` vs current, same process,
  11 alternating rounds per process, medians of 3 processes, pinned P-cores):

| Workload | Native `start/curr` | Interpreted `start/curr` | Cause |
| --- | ---: | ---: | --- |
| `store_patch_nested` | **1.724×** (25.4 → 14.9 ms) | **1.543×** (75.5 → 48.9 ms) | `mergeStructPatch` shallow-clones `base` (`validateNode` rebuilds all tables) |
| `decode_roblox` | 1.013× (tie) | **1.096×** (164.4 → 149.5 ms) | Direct post-construction `isFinite` check instead of recursive `validateNode` |
| `roundtrip_enc_dec` | 1.011× (tie) | **1.035×** (143.1 → 135.4 ms) | Same |
| `validate_flat` / `validate_nested` / `encode_roblox` / `store_migrate_v1_v3` | 0.988–1.008× (tie) | 0.994–1.015× (tie) | Unchanged hot paths |

- **Rejected:** Cycle-safe `seen` tracking inside `mergeStructPatch` via `deepClone(base)`
  slowed `store_patch_nested` to **0.854×** natively (24.9 → 29.1 ms) due to per-node
  hash allocations; shallow-cloning `base` eliminated both the slowdown and the risk of
  cyclic patch stack overflows.
- **Deferred wire decision:** `decodeNode` for `EnumItem` continues to accept an omitted
  `enum` tag (`if enumTag ~= nil and ...`) to avoid an unrequested wire-format change.
