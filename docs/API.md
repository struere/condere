# Condere API

- [Module](#module)
- [Schemas](#schemas)
- [Validating, encoding & decoding](#validating-encoding--decoding)
- [JSON & versions](#json--versions)
- [Stores](#stores)
- [Storage adapters](#storage-adapters)
- [Exported types](#exported-types)

## Module

| Member | Meaning |
| --- | --- |
| `Condere.VERSION` | Version string (e.g. `"0.1.2"`). |
| `Condere.Schema`, `Condere.S` | [Schema](#schemas) builders. Both names are the same table. |
| `Condere.isSchema(value)` | Whether `value` is a Condere schema. |
| `Condere.validate(schema, value)` | Checks a live value. |
| `Condere.encode(schema, value)` / `decode(schema, raw)` | Converts to and from JSON-safe tables. |
| `Condere.serialize(schema, value, version?, json?)` / `deserialize(schema, json, options?)` | Converts to and from a JSON string. |
| `Condere.newStore(options)` | Creates a versioned [store](#stores). |

Builders and `newStore` raise an error when misused. Everything that handles data
returns `ok, result`, where `result` is an error message if `ok` is false.

## Schemas

| Builder | Accepts |
| --- | --- |
| `S.boolean()` | `true` or `false`. |
| `S.number({ min?, max?, integer?, finite? })` | A number, never NaN. Infinity needs `finite = false`. |
| `S.string({ minLength?, maxLength?, pattern? })` | A string. Lengths are in bytes; `pattern` is a Luau pattern, so anchor it with `^` and `$` to match the whole string. A pattern that is malformed at its start is rejected when the schema is built; Luau finds later mistakes only when a value reaches them, and `validate` then throws. |
| `S.literal(...)` | One of the listed strings, numbers or booleans. |
| `S.optional(inner)` | `nil`, or `inner`. |
| `S.default(inner, value)` | `inner`. A missing value becomes `value`, or its result if `value` is a function. |
| `S.array(item, { minLength?, maxLength? })` | A dense array. |
| `S.record(value)` | A table with string keys. |
| `S.struct(fields, { strict? })` | A table with the named fields. |
| `S.color3()`, `S.vector2()`, `S.vector3()`, `S.udim()`, `S.udim2()`, `S.numberRange()` | That Roblox type with finite components. |
| `S.enum(enumType)` | An item of that enum, e.g. `S.enum(Enum.KeyCode)`. |

Unknown struct fields are dropped from the result. With `strict = true` they are
an error.

JSON has no infinity, so do not serialize values that rely on `finite = false`.

## Validating, encoding & decoding

- `validate(schema, value)` returns a new table with defaults filled in. The input
  is never changed or shared.
- `encode(schema, value)` validates and returns plain tables. Roblox values become
  tagged tables; see [the format](DESIGN.md#wire-format).
- `decode(schema, raw)` reverses `encode`. It also accepts live Roblox values.

```lua
local ok, result = Condere.validate(S.array(S.number()), { 1, 2, "three" })
print(ok, result) --> false  [3]: expected number, got string
```

## JSON & versions

### `Condere.serialize(schema, value, version?, json?): (boolean, string)`

Encodes `value` and wraps it as `{"v": version, "data": ...}`. `version` defaults
to `1`. `json` is an optional `{ Encode, Decode }` pair; without it Condere uses
`HttpService`.

### `Condere.deserialize(schema, json, options?): (boolean, T | string)`

| Option | Meaning |
| --- | --- |
| `version` | The current version. Without it, no migrations run. |
| `migrations` | `{ [n]: (raw) -> raw }`. Entry `n` upgrades data from version `n - 1` to `n`. |
| `json` | Custom `{ Encode, Decode }`. |

- Migrations get the encoded form, before Roblox values are rebuilt, so a `Color3`
  is still a tagged table. They may change and return the same table. Returning
  `nil` or throwing fails the call.
- A version with no migration is passed over.
- Data saved by a newer version is refused.
- JSON without the envelope is treated as version 1. Unwrapped data that itself has
  both a `v` and a `data` field would be mistaken for an envelope.

## Stores

### `Condere.newStore(options): Store`

| Option | Meaning |
| --- | --- |
| `schema` | The schema of the whole state. |
| `defaults` | Initial state, or a function returning it. Must pass the schema. |
| `version`, `migrations`, `json` | As above. `version` defaults to `1`. |
| `prefix` | Put before every slot name to form the storage key. |
| `storage` | A [storage adapter](#storage-adapters). Default: in memory, private to the store. |

| Method | Meaning |
| --- | --- |
| `store:Get()` | The current state. This is the live table, so treat it as read-only. |
| `store:Snapshot()` | A deep copy you may change. |
| `store:Set(value)` | Validates and replaces the state. |
| `store:Patch(partial)` | Merges into the state, struct by struct. Arrays and records are replaced whole. Cannot clear an optional field; use `Set` for that. |
| `store:Reset()` | Restores and returns the defaults. |
| `store:Serialize()` / `store:Deserialize(json)` | To and from a JSON string. |
| `store:Save(slot?)` / `store:Load(slot?)` | Through storage. `slot` defaults to `"default"`. |
| `store:Delete(slot?)` | Removes a slot, if the adapter can. |
| `store:List()` | Slot names, if the adapter can list; otherwise `{}`. Also `{}` if listing fails. |

`Set`, `Patch`, `Deserialize`, `Save`, `Load` and `Delete` return `ok, err`. When
one fails, the state is unchanged.

## Storage adapters

```lua
type StorageAdapter = {
	Read: (key: string) -> string?, -- nil when there is no such key
	Write: (key: string, value: string) -> (),
	Delete: ((key: string) -> ())?,
	List: ((prefix: string) -> { string })?, -- full keys, prefix included
}
```

Adapter functions may yield. If `Read`, `Write` or `Delete` throws, the store
returns `false` and the error.

## Exported types

`Schema<T>`, `NumberOptions`, `StringOptions`, `ArrayOptions`, `StructOptions`,
`LiteralValue`, `SchemaBuilders`, `JsonCodec`, `StorageAdapter`, `Migration`,
`DeserializeOptions`, `StoreOptions<T>`, `Store<T>` and `Condere`.

`S.struct` returns `Schema<any>`, because Luau cannot derive a table type from its
fields. Annotate the store for a typed state:

```lua
local store: Condere.Store<Settings> = Condere.newStore({ schema = schema, defaults = defaults })
```
