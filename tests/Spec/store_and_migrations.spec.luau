--!strict
-- Versioned Config Store: Get/Set/Patch/Reset/Snapshot, atomic failure
-- preservation, sequential multi-step migrations (v1 -> v2 -> v3), corrupt
-- JSON recovery, built-in memory storage, and pluggable StorageAdapters.

local roblox = require("@lune/roblox")
local serde = require("@lune/serde")

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()

local jsonCodec = {
	Encode = function(value: any): string
		return serde.encode("json", value)
	end,
	Decode = function(payload: string): any
		return serde.decode("json", payload)
	end,
}

local function load(): any
	return Loader.new():require("src/init.luau")
end

local function expectErr(ok: boolean, res: any, substring: string, label: string)
	assert(not ok, `{label}: expected failure, got success ({tostring(res)})`)
	assert(type(res) == "string", `{label}: expected string error, got {typeof(res)}`)
	assert(string.find(res, substring, 1, true) ~= nil, `{label}: expected "{substring}" in "{res}"`)
end

-- 1. Core store lifecycle: Get, Set, Patch (atomic on failure!), Snapshot, Reset.
do
	local Condere = load()
	local S = Condere.S

	local schema = S.struct({
		audio = S.struct({
			master = S.number({ min = 0, max = 1 }),
			sfx = S.number({ min = 0, max = 1 }),
		}, { strict = true }),
		graphics = S.struct({
			quality = S.literal("low", "medium", "high"),
			accent = S.color3(),
		}),
		tags = S.array(S.string()),
	}, { strict = true })

	local defaultCalls = 0
	local store = Condere.newStore({
		schema = schema,
		defaults = function()
			defaultCalls += 1
			return {
				audio = { master = 0.8, sfx = 0.6 },
				graphics = { quality = "medium", accent = roblox.Color3.new(0.2, 0.5, 1) },
				tags = { "default" },
			}
		end,
		json = jsonCodec,
	})

	assert(defaultCalls == 1, "defaults factory called on init")
	assert(store:Get().audio.master == 0.8, "initial Get matches defaults")

	-- Snapshot returns deep copy isolated from store state
	local snap = store:Snapshot()
	snap.audio.master = 0.1
	table.insert(snap.tags, "mutated")
	assert(store:Get().audio.master == 0.8, "mutating snapshot does not affect store")
	assert(#store:Get().tags == 1, "mutating snapshot array does not affect store")

	-- Valid Set commits cleanly
	local okSet, errSet = store:Set({
		audio = { master = 0.5, sfx = 0.4 },
		graphics = { quality = "high", accent = roblox.Color3.new(1, 0.25, 0) },
		tags = { "pro" },
	})
	assert(okSet and errSet == nil, `valid Set failed: {tostring(errSet)}`)
	assert(store:Get().audio.master == 0.5 and store:Get().graphics.quality == "high", "Set committed")

	-- Atomic failed Set leaves previous state completely untouched!
	local okBadSet, errBadSet = store:Set({
		audio = { master = 2.0, sfx = 0.4 },
		graphics = { quality = "high", accent = roblox.Color3.new(1, 0.25, 0) },
		tags = { "broken" },
	})
	expectErr(okBadSet, errBadSet, "audio.master: expected number <= 1, got 2", "failed Set error")
	assert(store:Get().audio.master == 0.5, "failed Set preserved audio.master")
	assert(store:Get().tags[1] == "pro", "failed Set preserved tags")

	-- Valid nested Patch merges nested structs and replaces arrays atomically
	local okPatch, errPatch = store:Patch({
		audio = { sfx = 0.9 },
		tags = { "patched-1", "patched-2" },
	})
	assert(okPatch and errPatch == nil, `valid Patch failed: {tostring(errPatch)}`)
	assert(store:Get().audio.master == 0.5, "Patch preserved untouched sibling field")
	assert(store:Get().audio.sfx == 0.9, "Patch updated targeted nested field")
	assert(#store:Get().tags == 2 and store:Get().tags[2] == "patched-2", "Patch replaced array")

	-- Atomic failed Patch (out-of-range nested field) leaves previous state untouched!
	local okBadPatch1, errBadPatch1 = store:Patch({
		audio = { master = -0.5 },
		graphics = { quality = "low" },
	})
	expectErr(okBadPatch1, errBadPatch1, "audio.master: expected number >= 0", "failed Patch bounds")
	assert(store:Get().audio.master == 0.5, "failed Patch preserved master")
	assert(store:Get().graphics.quality == "high", "failed Patch preserved graphics.quality")

	-- Atomic failed Patch (unknown key on strict struct) leaves previous state untouched!
	local okBadPatch2, errBadPatch2 = store:Patch({
		audio = { nope = true },
	})
	expectErr(okBadPatch2, errBadPatch2, "audio.nope: unknown field", "failed Patch strict unknown key")
	assert(store:Get().audio.sfx == 0.9, "failed strict Patch preserved sfx")

	-- Reset restores fresh defaults
	local resetState = store:Reset()
	assert(defaultCalls == 2, "Reset invoked defaults factory")
	assert(resetState.audio.master == 0.8 and resetState.graphics.quality == "medium", "Reset restored defaults")
end

-- 2. Sequential multi-step migrations (v1 -> v2 -> v3) + Roblox types + corrupt JSON recovery.
do
	local Condere = load()
	local S = Condere.S

	-- v1 shape: { vol = 0..100, themeColor = { 0..255, 0..255, 0..255 } }
	-- v2 shape: { audio = { volume = 0..1 }, themeColor = { __t = "Color3", ... } }
	-- v3 shape: { audio = { volume = 0..1, muted = bool }, theme = { accent = Color3, material = Enum.Material } }
	local v3Schema = S.struct({
		audio = S.struct({
			volume = S.number({ min = 0, max = 1 }),
			muted = S.default(S.boolean(), false),
		}),
		theme = S.struct({
			accent = S.color3(),
			material = S.default(S.enum(roblox.Enum.Material), roblox.Enum.Material.Plastic),
		}),
	})

	local migrationLog: { number } = {}
	local store = Condere.newStore({
		schema = v3Schema,
		version = 3,
		defaults = function()
			return {
				audio = { volume = 0.5, muted = false },
				theme = {
					accent = roblox.Color3.new(1, 1, 1),
					material = roblox.Enum.Material.Plastic,
				},
			}
		end,
		migrations = {
			[2] = function(raw: any): any
				table.insert(migrationLog, 2)
				local rgb = raw.themeColor or { 255, 128, 0 }
				return {
					audio = { volume = (raw.vol or 50) / 100 },
					themeColor = {
						__t = "Color3",
						r = rgb[1] / 255,
						g = rgb[2] / 255,
						b = rgb[3] / 255,
					},
				}
			end,
			[3] = function(raw: any): any
				table.insert(migrationLog, 3)
				return {
					audio = raw.audio,
					theme = {
						accent = raw.themeColor,
						material = { __t = "EnumItem", enum = "Material", name = "Neon" },
					},
				}
			end,
		},
		json = jsonCodec,
	})

	-- Simulate a persisted v1 JSON payload
	local v1Json = jsonCodec.Encode({
		v = 1,
		data = {
			vol = 75,
			themeColor = { 51, 102, 204 },
		},
	})

	local okMig, errMig = store:Deserialize(v1Json)
	assert(okMig and errMig == nil, `v1->v3 migration failed: {tostring(errMig)}`)
	assert(#migrationLog == 2 and migrationLog[1] == 2 and migrationLog[2] == 3, "ran migrations [2] then [3] in order")

	local cfg = store:Get()
	assert(cfg.audio.volume == 0.75, "v1 vol migrated to 0.75")
	assert(cfg.audio.muted == false, "v3 default filled after migration")
	assert(typeof(cfg.theme.accent) == "Color3", "v2 Color3 decoded")
	assert(math.abs(cfg.theme.accent.R - 51 / 255) < 1e-5, "migrated Color3 R")
	assert(math.abs(cfg.theme.accent.G - 102 / 255) < 1e-5, "migrated Color3 G")
	assert(math.abs(cfg.theme.accent.B - 204 / 255) < 1e-5, "migrated Color3 B")
	assert(cfg.theme.material == roblox.Enum.Material.Neon, "v3 Enum.Material decoded")

	-- Corrupt JSON recovery: state stays completely untouched!
	local okCorrupt, errCorrupt = store:Deserialize("{not valid json!!!")
	expectErr(okCorrupt, errCorrupt, "invalid JSON", "corrupt JSON rejected")
	assert(store:Get().audio.volume == 0.75 and store:Get().theme.material == roblox.Enum.Material.Neon, "corrupt JSON preserved state")

	-- Future version (v4 > current v3) rejected safely without mutating state
	local futureJson = jsonCodec.Encode({ v = 4, data = {} })
	local okFuture, errFuture = store:Deserialize(futureJson)
	expectErr(okFuture, errFuture, "saved version 4 is newer than current version 3", "future version rejected")
	assert(store:Get().audio.volume == 0.75, "future version preserved state")

	-- Throwing migration handled cleanly without mutating state
	local failingStore = Condere.newStore({
		schema = S.struct({ x = S.number() }),
		version = 2,
		defaults = { x = 10 },
		migrations = {
			[2] = function()
				error("boom in migration")
			end,
		},
		json = jsonCodec,
	})
	local okBoom, errBoom = failingStore:Deserialize(jsonCodec.Encode({ v = 1, data = { x = 1 } }))
	expectErr(okBoom, errBoom, "migration to v2 failed", "throwing migration caught")
	assert(failingStore:Get().x == 10, "throwing migration preserved state")

	-- Migration returning nil caught cleanly
	local nilMigStore = Condere.newStore({
		schema = S.struct({ x = S.number() }),
		version = 2,
		defaults = { x = 10 },
		migrations = {
			[2] = function()
				return nil
			end,
		},
		json = jsonCodec,
	})
	local okNilM, errNilM = nilMigStore:Deserialize(jsonCodec.Encode({ v = 1, data = { x = 1 } }))
	expectErr(okNilM, errNilM, "migration to v2 returned nil", "nil migration caught")
	assert(nilMigStore:Get().x == 10, "nil migration preserved state")
end

-- 3. Built-in in-memory storage fallback + prefix + Save/Load/Delete/List.
do
	local Condere = load()
	local S = Condere.S

	local store = Condere.newStore({
		schema = S.struct({
			slotLabel = S.string(),
			score = S.number({ integer = true, min = 0 }),
		}),
		defaults = { slotLabel = "init", score = 0 },
		prefix = "cfg:",
		version = 2,
		json = jsonCodec,
	})

	assert(#store:List() == 0, "empty store lists 0 slots")

	assert((store:Set({ slotLabel = "first", score = 100 })) == true)
	assert((store:Save()) == true, "Save default slot")

	assert((store:Set({ slotLabel = "second", score = 250 })) == true)
	assert((store:Save("profile_b")) == true, "Save named slot")

	local slots = store:List()
	assert(#slots == 2 and slots[1] == "default" and slots[2] == "profile_b", "List strips prefix and sorts")

	-- Load default slot back
	local okLoad, errLoad = store:Load()
	assert(okLoad and errLoad == nil, `Load default failed: {tostring(errLoad)}`)
	assert(store:Get().slotLabel == "first" and store:Get().score == 100, "Load restored default slot")

	-- Missing slot fails cleanly without mutating state
	local okMissing, errMissing = store:Load("does_not_exist")
	expectErr(okMissing, errMissing, "slot not found", "missing slot error")
	assert(store:Get().slotLabel == "first", "missing slot preserved state")

	-- Delete slot
	local okDel, errDel = store:Delete("profile_b")
	assert(okDel and errDel == nil, `Delete failed: {tostring(errDel)}`)
	local remaining = store:List()
	assert(#remaining == 1 and remaining[1] == "default", "Delete removed slot")
end

-- 4. Pluggable custom StorageAdapter (prefix forwarding, optional Delete/List, error handling).
do
	local Condere = load()
	local S = Condere.S

	local backing: { [string]: string } = {}
	local ops: { string } = {}
	local customAdapter = {
		Read = function(key: string): string?
			table.insert(ops, "R:" .. key)
			return backing[key]
		end,
		Write = function(key: string, value: string)
			table.insert(ops, "W:" .. key)
			backing[key] = value
		end,
		Delete = function(key: string)
			table.insert(ops, "D:" .. key)
			backing[key] = nil
		end,
		List = function(prefix: string): { string }
			table.insert(ops, "L:" .. prefix)
			local out = {}
			for k in backing do
				if string.sub(k, 1, #prefix) == prefix then
					table.insert(out, k)
				end
			end
			table.sort(out)
			return out
		end,
	}

	local store = Condere.newStore({
		schema = S.struct({ enabled = S.boolean() }),
		defaults = { enabled = true },
		prefix = "user_42/",
		storage = customAdapter,
		json = jsonCodec,
	})

	assert((store:Set({ enabled = false })) == true)
	assert((store:Save("settings")) == true)
	assert(backing["user_42/settings"] ~= nil, "prefixed key written to custom adapter")

	-- Corrupt persisted data in backing storage: Load fails atomically!
	backing["user_42/corrupt"] = "<<<broken>>>"
	local okBadLoad, errBadLoad = store:Load("corrupt")
	expectErr(okBadLoad, errBadLoad, "invalid JSON", "corrupt persisted slot rejected")
	assert(store:Get().enabled == false, "corrupt Load preserved state")

	-- Reset, then Load valid slot from custom adapter
	store:Reset()
	assert(store:Get().enabled == true)
	assert((store:Load("settings")) == true)
	assert(store:Get().enabled == false, "Load from custom adapter restored state")

	local listed = store:List()
	assert(#listed == 2 and listed[1] == "corrupt" and listed[2] == "settings", "custom adapter List")
	assert((store:Delete("corrupt")) == true)
	assert(backing["user_42/corrupt"] == nil, "custom adapter Delete")

	-- Minimal adapter (Read + Write only, no Delete / List)
	local minimalBacking: { [string]: string } = {}
	local minStore = Condere.newStore({
		schema = S.struct({ n = S.number() }),
		defaults = { n = 1 },
		storage = {
			Read = function(key: string): string?
				return minimalBacking[key]
			end,
			Write = function(key: string, value: string)
				minimalBacking[key] = value
			end,
		},
		json = jsonCodec,
	})
	assert((minStore:Save("a")) == true)
	local okNoDel, errNoDel = minStore:Delete("a")
	expectErr(okNoDel, errNoDel, "does not implement Delete", "minimal adapter Delete error")
	assert(#minStore:List() == 0, "minimal adapter List returns empty table")

	-- Throwing adapter errors are caught cleanly
	local throwingStore = Condere.newStore({
		schema = S.struct({ n = S.number() }),
		defaults = { n = 7 },
		storage = {
			Read = function(_key: string): string?
				error("datastore offline")
			end,
			Write = function(_key: string, _value: string)
				error("quota exceeded")
			end,
		},
		json = jsonCodec,
	})
	local okW, errW = throwingStore:Save("x")
	expectErr(okW, errW, "quota exceeded", "throwing Write caught")
	local okR, errR = throwingStore:Load("x")
	expectErr(okR, errR, "datastore offline", "throwing Read caught")
	assert(throwingStore:Get().n == 7, "throwing Read preserved state")

	-- Invalid defaults fail fast at newStore()
	local badDefaultsOk = pcall(Condere.newStore, {
		schema = S.struct({ n = S.number({ min = 10 }) }),
		defaults = { n = 2 },
	})
	assert(not badDefaultsOk, "newStore rejects invalid defaults immediately")
end

finished()
print("store_and_migrations.spec: all store and migration tests passed")
