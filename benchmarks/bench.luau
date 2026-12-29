--!strict
-- Benchmarks for Condere: struct validation, Roblox-type encode/decode,
-- JSON serialize/deserialize round-trips, atomic Store:Patch, and v1 -> v3
-- migration deserialization.
--
-- Usage:
--   lune run benchmarks/bench.luau
--   powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 lune run benchmarks/bench.luau --mode interpreted --rounds 11

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local roblox = require("@lune/roblox")
local serde = require("@lune/serde")

local mode = "interpreted"
local rounds = 7
local warmup = 2
local matchFilter: string? = nil

do
	local args = process.args
	local i = 1
	while i <= #args do
		local a = args[i]
		if a == "--mode" then
			i += 1
			mode = args[i]
		elseif a == "--rounds" then
			i += 1
			rounds = assert(tonumber(args[i]), "bad --rounds")
		elseif a == "--warmup" then
			i += 1
			warmup = assert(tonumber(args[i]), "bad --warmup")
		elseif a == "--match" then
			i += 1
			matchFilter = args[i]
		else
			error(`unknown arg: {a}`)
		end
		i += 1
	end
end

assert(mode == "interpreted" or mode == "native", `--mode must be interpreted or native, got {mode}`)
local isNative = mode == "native"

local function loadCondere(native: boolean): any
	local source = fs.readFile("src/init.luau")
	local env: { [string]: any } = {}
	for key, value in roblox :: any do
		env[key] = value
	end
	if not native then
		local chunk = luau.load(source, { debugName = "src/init.luau", environment = env, codegenEnabled = false })
		return chunk()
	end
	-- Lune silently disables codegen when `environment` is passed, so inject referenced globals as parameters.
	local names, values = {}, {}
	for name in env do
		if string.find(source, `%f[%w_]{name}%f[^%w_]`) then
			table.insert(names, name)
		end
	end
	table.sort(names)
	for index, name in names do
		values[index] = env[name]
	end
	local start = 1
	while string.sub(source, start, start + 2) == "--!" do
		start = (string.find(source, "\n", start, true) or #source) + 1
	end
	local wrapped = string.sub(source, 1, start - 1)
		.. `return function({table.concat(names, ", ")}) `
		.. string.sub(source, start)
		.. "\nend"
	return luau.load(wrapped, { debugName = "src/init.luau", codegenEnabled = true })()(table.unpack(values, 1, #names))
end

local Condere = loadCondere(isNative)
local S = Condere.S

local jsonCodec = {
	Encode = function(value: any): string
		return serde.encode("json", value)
	end,
	Decode = function(payload: string): any
		return serde.decode("json", payload)
	end,
}

-- 1. Flat struct schema & sample
local flatSchema = S.struct({
	volume = S.number({ min = 0, max = 1 }),
	fov = S.number({ integer = true, min = 50, max = 120 }),
	muted = S.boolean(),
	quality = S.literal("low", "medium", "high"),
	username = S.string({ minLength = 3, maxLength = 20, pattern = "^[%a%d_]+$" }),
	subtitle = S.optional(S.string({ maxLength = 64 })),
	gamma = S.default(S.number({ min = 0.5, max = 2.5 }), 1.0),
	vsync = S.default(S.boolean(), true),
})

local flatSample = {
	volume = 0.75,
	fov = 90,
	muted = false,
	quality = "high",
	username = "Player_01",
	subtitle = "Ready",
	gamma = 1.1,
	vsync = true,
}

-- 2. Nested config schema & sample
local nestedSchema = S.struct({
	audio = S.struct({
		master = S.number({ min = 0, max = 1 }),
		music = S.number({ min = 0, max = 1 }),
		sfx = S.number({ min = 0, max = 1 }),
		muted = S.boolean(),
	}, { strict = true }),
	graphics = S.struct({
		quality = S.literal("low", "medium", "high"),
		fov = S.number({ integer = true, min = 50, max = 120 }),
		shadows = S.boolean(),
	}, { strict = true }),
	profiles = S.array(S.struct({
		name = S.string({ minLength = 1, maxLength = 24 }),
		sensitivity = S.number({ min = 0.05, max = 10 }),
	})),
	volumes = S.record(S.number({ min = 0, max = 1 })),
}, { strict = true })

local nestedSample = {
	audio = { master = 0.8, music = 0.5, sfx = 0.9, muted = false },
	graphics = { quality = "high", fov = 85, shadows = true },
	profiles = {
		{ name = "Default", sensitivity = 1.0 },
		{ name = "Sniper", sensitivity = 0.4 },
		{ name = "Melee", sensitivity = 1.6 },
	},
	volumes = { voice = 0.7, ui = 0.4, ambient = 0.6 },
}

-- 3. Roblox-heavy schema & sample (all 7 Roblox datatypes)
local robloxSchema = S.struct({
	accent = S.color3(),
	hdrGlow = S.color3(),
	cursor = S.vector2(),
	spawn = S.vector3(),
	padding = S.udim(),
	windowSize = S.udim2(),
	damageRange = S.numberRange(),
	material = S.enum(roblox.Enum.Material),
	key = S.enum(roblox.Enum.KeyCode),
})

local robloxSample = {
	accent = roblox.Color3.new(0.1234567, 0.6543211, 0.9876543),
	hdrGlow = roblox.Color3.new(2.5, 0.5, 0.125),
	cursor = roblox.Vector2.new(-123.5, 987.25),
	spawn = roblox.Vector3.new(12.5, -40.25, 0.125),
	padding = roblox.UDim.new(0.125, -14),
	windowSize = roblox.UDim2.new(0.5, 48, 0.75, -24),
	damageRange = roblox.NumberRange.new(12.5, 99.75),
	material = roblox.Enum.Material.Neon,
	key = roblox.Enum.KeyCode.LeftShift,
}

local encOk, encodedRoblox = Condere.encode(robloxSchema, robloxSample)
assert(encOk, `pre-encode failed: {tostring(encodedRoblox)}`)

-- 4. Store & migration fixtures
local patchStore = Condere.newStore({
	schema = nestedSchema,
	defaults = nestedSample,
	json = jsonCodec,
})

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

local migStore = Condere.newStore({
	schema = v3Schema,
	version = 3,
	defaults = {
		audio = { volume = 0.5, muted = false },
		theme = {
			accent = roblox.Color3.new(1, 1, 1),
			material = roblox.Enum.Material.Plastic,
		},
	},
	migrations = {
		[2] = function(raw: any): any
			local rgb = raw.themeColor
			return {
				audio = { volume = raw.vol / 100 },
				themeColor = { __t = "Color3", r = rgb[1] / 255, g = rgb[2] / 255, b = rgb[3] / 255 },
			}
		end,
		[3] = function(raw: any): any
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

local v1JsonPayload = jsonCodec.Encode({
	v = 1,
	data = {
		vol = 80,
		themeColor = { 51, 153, 255 },
	},
})

type Workload = {
	name: string,
	iters: number,
	run: () -> (),
}

local workloads: { Workload } = {
	{
		name = "validate_flat_struct",
		iters = 10000,
		run = function()
			for _ = 1, 10000 do
				local ok = Condere.validate(flatSchema, flatSample)
				if not ok then
					error("unexpected validation failure")
				end
			end
		end,
	},
	{
		name = "validate_nested_config",
		iters = 5000,
		run = function()
			for _ = 1, 5000 do
				local ok = Condere.validate(nestedSchema, nestedSample)
				if not ok then
					error("unexpected validation failure")
				end
			end
		end,
	},
	{
		name = "encode_roblox_types",
		iters = 10000,
		run = function()
			for _ = 1, 10000 do
				local ok = Condere.encode(robloxSchema, robloxSample)
				if not ok then
					error("unexpected encode failure")
				end
			end
		end,
	},
	{
		name = "decode_roblox_types",
		iters = 10000,
		run = function()
			for _ = 1, 10000 do
				local ok = Condere.decode(robloxSchema, encodedRoblox)
				if not ok then
					error("unexpected decode failure")
				end
			end
		end,
	},
	{
		name = "roundtrip_encode_decode",
		iters = 5000,
		run = function()
			for _ = 1, 5000 do
				local ok1, enc = Condere.encode(robloxSchema, robloxSample)
				local ok2 = Condere.decode(robloxSchema, enc)
				if not (ok1 and ok2) then
					error("unexpected roundtrip failure")
				end
			end
		end,
	},
	{
		name = "serialize_deserialize_json",
		iters = 2000,
		run = function()
			for _ = 1, 2000 do
				local ok1, str = Condere.serialize(robloxSchema, robloxSample, 1, jsonCodec)
				local ok2 = Condere.deserialize(robloxSchema, str, { version = 1, json = jsonCodec })
				if not (ok1 and ok2) then
					error("unexpected serialize/deserialize failure")
				end
			end
		end,
	},
	{
		name = "store_patch_nested",
		iters = 5000,
		run = function()
			local patch = { audio = { sfx = 0.75 } }
			for _ = 1, 5000 do
				local ok = patchStore:Patch(patch)
				if not ok then
					error("unexpected patch failure")
				end
			end
		end,
	},
	{
		name = "store_migrate_v1_to_v3",
		iters = 2000,
		run = function()
			for _ = 1, 2000 do
				local ok = migStore:Deserialize(v1JsonPayload)
				if not ok then
					error("unexpected migration failure")
				end
			end
		end,
	},
}

local function median(samples: { number }): number
	table.sort(samples)
	local n = #samples
	local mid = n // 2
	if n % 2 == 1 then
		return samples[mid + 1]
	end
	return (samples[mid] + samples[mid + 1]) * 0.5
end

print(string.format("Condere %s benchmark (%s, %d rounds, %d warmup)", Condere.VERSION, mode, rounds, warmup))
print(string.format("%-28s %8s %10s %10s %12s", "workload", "iters", "median ms", "us/op", "ops/sec"))
print(string.rep("-", 74))

for _, w in workloads do
	if matchFilter ~= nil and string.find(w.name, matchFilter, 1, true) == nil then
		continue
	end
	for _ = 1, warmup do
		w.run()
	end
	local times = table.create(rounds)
	for r = 1, rounds do
		local t0 = os.clock()
		w.run()
		times[r] = (os.clock() - t0) * 1000
	end
	local medMs = median(times)
	local usPerOp = (medMs * 1000) / w.iters
	local opsPerSec = (w.iters / medMs) * 1000
	print(string.format("%-28s %8d %10.2f %10.2f %12.0f", w.name, w.iters, medMs, usPerOp, opsPerSec))
end
