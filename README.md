# Condere

*Condere*, Latin "to store, to preserve". Strictly validated configuration for
Roblox and Luau: schemas, lossless JSON for Roblox types, and versioned
migrations.

Part of [Struere](https://github.com/struere). For schemas over the network, see
[Celer](https://github.com/struere/celer).

Release: [v0.1.1](https://github.com/struere/condere/releases/tag/v0.1.1) · [Documentation & live demo](https://struere.github.io/condere/)

## Quick start

### A settings store

```lua
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Condere = require(ReplicatedStorage.Condere)
local S = Condere.S

local settings = Condere.newStore({
	version = 2,
	prefix = "settings/",
	schema = S.struct({
		theme = S.literal("Light", "Dark"),
		accent = S.color3(),
		toggleKey = S.enum(Enum.KeyCode),
		audio = S.struct({
			volume = S.number({ min = 0, max = 1 }),
			muted = S.default(S.boolean(), false),
		}),
	}),
	defaults = {
		theme = "Dark",
		accent = Color3.fromRGB(96, 165, 250),
		toggleKey = Enum.KeyCode.RightShift,
		audio = { volume = 0.8, muted = false },
	},
	migrations = {
		-- Runs on data saved as version 1.
		[2] = function(raw)
			raw.audio = { volume = raw.volume }
			raw.volume = nil
			return raw
		end,
	},
})

settings:Patch({ audio = { volume = 0.5 } }) -- other fields are kept
settings:Save()

local ok, err = settings:Patch({ audio = { volume = 1.5 } })
print(ok, err) --> false  audio.volume: expected number <= 1, got 1.5
```

Stores keep data in memory unless you pass a `storage` adapter:

```lua
local storage = {
	Read = function(key: string): string?
		return dataStore:GetAsync(key)
	end,
	Write = function(key: string, value: string)
		dataStore:SetAsync(key, value)
	end,
}
```

### Codecs on their own

```lua
local waypoint = S.struct({ position = S.vector3(), label = S.optional(S.string({ maxLength = 32 })) })

local ok, json = Condere.serialize(waypoint, { position = Vector3.new(1, 2, 3) })
local ok2, value = Condere.deserialize(waypoint, json)
print(value.position) --> 1, 2, 3
```

## Why Condere

- **Errors you can act on.** Failures name the exact path, such as
  `audio.volume: expected number <= 1, got 1.5`, and are returned, not thrown.
- **Lossless Roblox types.** `Color3`, `Vector2`, `Vector3`, `UDim`, `UDim2`,
  `NumberRange` and `EnumItem` survive JSON at full precision, including colors
  brighter than 1.
- **Nothing half-applied.** A failed `Set`, `Patch`, `Load` or migration leaves
  the store as it was.
- **Strict by default.** NaN, infinities, sparse arrays and mixed-key tables are
  rejected.
- **Defaults that do not alias.** Every store and decoded value gets its own
  tables.
- **Versioned.** Saves carry a version. Migrations run in order, and data from a
  newer version is refused.

## Install

Download `Condere.rbxm` from [the latest release](https://github.com/struere/condere/releases/latest),
or build it yourself with the tools pinned in `rokit.toml`:

```sh
rokit install
lune run tools/verify.luau   # checks everything, then writes both models to build/
```

This produces:
- `build/Condere.rbxm`: minified, with `--!native` and the Luau types kept.
- `build/Condere-source.rbxm`: readable source.

Put it in `ReplicatedStorage` (or anywhere both sides can require it) under the
name `Condere`.

## Documentation

- [docs/API.md](docs/API.md) — schemas, codecs, stores, adapters and exported types.
- [docs/DESIGN.md](docs/DESIGN.md) — validation engine, wire format, migrations and benchmarks.
- [CHANGELOG.md](CHANGELOG.md) — release history.

## Development

The tools are pinned in `rokit.toml` (`rokit install`). Run the same release
gate CI runs:

```sh
lune run tools/verify.luau
```

### Benchmarks

Pinned to performance cores on Windows:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 lune run benchmarks/bench.luau --mode interpreted --rounds 11
```

### Documentation site

Built with Astro Starlight from the Markdown docs in this repository:

```sh
cd tools/site
npm ci
npm run dev      # live preview
npm run build    # sync docs, build, check links
```

## Licence

MIT. See [LICENSE](LICENSE).
