--!strict
-- Lossless Roblox-type JSON codecs: Color3, Vector2, Vector3, UDim, UDim2,
-- NumberRange, and EnumItem. Verifies exact float precision round-trips,
-- HDR Color3 support, invalid payload rejection, and JSON serialization.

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

local function load(withMockHttp: boolean?): any
	if withMockHttp then
		local fakeHttp = {
			JSONEncode = function(_self: any, value: any): string
				return serde.encode("json", value)
			end,
			JSONDecode = function(_self: any, payload: string): any
				return serde.decode("json", payload)
			end,
		}
		local fakeGame = {
			GetService = function(_self: any, name: string): any
				if name == "HttpService" then
					return fakeHttp
				end
				error(`unexpected service {name}`)
			end,
		}
		return Loader.new({ game = fakeGame }):require("src/init.luau")
	end
	return Loader.new():require("src/init.luau")
end

local function expectErr(ok: boolean, res: any, substring: string, label: string)
	assert(not ok, `{label}: expected failure, got success ({tostring(res)})`)
	assert(type(res) == "string", `{label}: expected string error, got {typeof(res)}`)
	assert(string.find(res, substring, 1, true) ~= nil, `{label}: expected "{substring}" in "{res}"`)
end

-- 1. Full precision round-trip for every Roblox datatype (encode -> JSON -> decode).
do
	local Condere = load()
	local S = Condere.S

	local schema = S.struct({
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

	-- Sub-8-bit float values that would lose precision under hex #RRGGBB encoding!
	local original = {
		accent = roblox.Color3.new(0.1234567, 0.6543211, 0.9876543),
		hdrGlow = roblox.Color3.new(2.75, 0.001953125, 4.125),
		cursor = roblox.Vector2.new(-123.45675, 987.65425),
		spawn = roblox.Vector3.new(12.345678, -98.76543, 0.0001220703125),
		padding = roblox.UDim.new(0.125, -14),
		windowSize = roblox.UDim2.new(0.33333334, 48, 0.6666667, -24),
		damageRange = roblox.NumberRange.new(12.375, 99.875),
		material = roblox.Enum.Material.Neon,
		key = roblox.Enum.KeyCode.LeftShift,
	}

	-- validate accepts live Roblox values
	local vOk, validated = Condere.validate(schema, original)
	assert(vOk, `validate failed: {tostring(validated)}`)
	assert(validated.accent == original.accent, "validated Color3 matches")

	-- encode converts to pure JSON-safe tagged tables
	local eOk, encoded = Condere.encode(schema, original)
	assert(eOk, `encode failed: {tostring(encoded)}`)
	assert(type(encoded.accent) == "table" and encoded.accent.__t == "Color3", "Color3 tagged")
	assert(encoded.accent.r == original.accent.R, "Color3 R exact")
	assert(encoded.accent.g == original.accent.G, "Color3 G exact")
	assert(encoded.accent.b == original.accent.B, "Color3 B exact")
	assert(encoded.hdrGlow.r == original.hdrGlow.R, "HDR Color3 R > 1 preserved")
	assert(encoded.cursor.__t == "Vector2", "Vector2 tagged")
	assert(encoded.spawn.__t == "Vector3", "Vector3 tagged")
	assert(encoded.padding.__t == "UDim", "UDim tagged")
	assert(encoded.windowSize.__t == "UDim2", "UDim2 tagged")
	assert(encoded.damageRange.__t == "NumberRange", "NumberRange tagged")
	assert(encoded.material.__t == "EnumItem" and encoded.material.name == "Neon", "EnumItem tagged")
	assert(encoded.material.enum == "Material", `Enum name is Material, got {tostring(encoded.material.enum)}`)

	-- Full JSON serialize -> deserialize round-trip
	local sOk, jsonStr = Condere.serialize(schema, original, 1, jsonCodec)
	assert(sOk and type(jsonStr) == "string", `serialize failed: {tostring(jsonStr)}`)

	local dOk, decoded = Condere.deserialize(schema, jsonStr, { version = 1, json = jsonCodec })
	assert(dOk, `deserialize failed: {tostring(decoded)}`)

	-- Exact bit-for-bit equality (float32 Roblox datatypes preserved without 8-bit quantization)
	assert(decoded.accent.R == original.accent.R, "Color3 R bit-exact")
	assert(decoded.accent.G == original.accent.G, "Color3 G bit-exact")
	assert(decoded.accent.B == original.accent.B, "Color3 B bit-exact")
	assert(decoded.hdrGlow.R == original.hdrGlow.R, "HDR Color3 R bit-exact")
	assert(decoded.hdrGlow.G == original.hdrGlow.G, "HDR Color3 G bit-exact")
	assert(decoded.hdrGlow.B == original.hdrGlow.B, "HDR Color3 B bit-exact")
	assert(decoded.cursor.X == original.cursor.X and decoded.cursor.Y == original.cursor.Y, "Vector2 bit-exact")
	assert(
		decoded.spawn.X == original.spawn.X
			and decoded.spawn.Y == original.spawn.Y
			and decoded.spawn.Z == original.spawn.Z,
		"Vector3 bit-exact"
	)
	assert(
		decoded.padding.Scale == original.padding.Scale and decoded.padding.Offset == original.padding.Offset,
		"UDim bit-exact"
	)
	assert(
		decoded.windowSize.X.Scale == original.windowSize.X.Scale
			and decoded.windowSize.X.Offset == original.windowSize.X.Offset
			and decoded.windowSize.Y.Scale == original.windowSize.Y.Scale
			and decoded.windowSize.Y.Offset == original.windowSize.Y.Offset,
		"UDim2 bit-exact"
	)
	assert(
		decoded.damageRange.Min == original.damageRange.Min
			and decoded.damageRange.Max == original.damageRange.Max,
		"NumberRange bit-exact"
	)
	assert(decoded.material == roblox.Enum.Material.Neon, "Enum.Material round-trip")
	assert(decoded.key == roblox.Enum.KeyCode.LeftShift, "Enum.KeyCode round-trip")
end

-- 2. Default Roblox values inside structs decode and encode cleanly.
do
	local Condere = load()
	local S = Condere.S

	local themeSchema = S.struct({
		primary = S.default(S.color3(), roblox.Color3.new(0.25, 0.5, 0.75)),
		material = S.default(S.enum(roblox.Enum.Material), roblox.Enum.Material.SmoothPlastic),
	})

	local dOk, decoded = Condere.decode(themeSchema, {})
	assert(dOk, `decode with Roblox defaults failed: {tostring(decoded)}`)
	assert(typeof(decoded.primary) == "Color3" and decoded.primary.G == 0.5, "default Color3 filled on decode")
	assert(decoded.material == roblox.Enum.Material.SmoothPlastic, "default Enum filled on decode")

	local eOk, encoded = Condere.encode(themeSchema, {})
	assert(eOk, `encode with Roblox defaults failed: {tostring(encoded)}`)
	assert(encoded.primary.__t == "Color3" and encoded.primary.g == 0.5, "default Color3 encoded")
	assert(encoded.material.__t == "EnumItem" and encoded.material.name == "SmoothPlastic", "default Enum encoded")
end

-- 3. Rejection of wrong types, malformed tags, NaN/Inf components, bad NumberRange, wrong Enum.
do
	local Condere = load()
	local S = Condere.S

	-- validate strictly rejects tagged tables (must be live Roblox values)
	local okVTag, errVTag = Condere.validate(S.color3(), { __t = "Color3", r = 1, g = 0, b = 0 })
	expectErr(okVTag, errVTag, "expected Color3", "validate rejects tagged table")

	-- decode rejects wrong __t tag
	local okWrongTag, errWrongTag = Condere.decode(S.color3(), { __t = "Vector3", x = 1, y = 2, z = 3 })
	expectErr(okWrongTag, errWrongTag, "expected encoded Color3", "decode rejects wrong __t")

	-- decode rejects missing __t
	local okNoTag, errNoTag = Condere.decode(S.vector2(), { x = 1, y = 2 })
	expectErr(okNoTag, errNoTag, "expected encoded Vector2", "decode rejects missing __t")

	-- decode rejects NaN / Inf components
	local okInfC3, errInfC3 = Condere.decode(S.color3(), { __t = "Color3", r = math.huge, g = 0, b = 0 })
	expectErr(okInfC3, errInfC3, "finite", "decode rejects +inf Color3")

	local okNaNV3, errNaNV3 = Condere.decode(S.vector3(), { __t = "Vector3", x = 0 / 0, y = 0, z = 0 })
	expectErr(okNaNV3, errNaNV3, "finite", "decode rejects NaN Vector3")

	-- validate & encode reject NaN / Inf inside live Vector3
	local badVec = roblox.Vector3.new(math.huge, 0, 0)
	local okLiveInf, errLiveInf = Condere.validate(S.vector3(), badVec)
	expectErr(okLiveInf, errLiveInf, "finite", "validate rejects live inf Vector3")
	local okEncInf, errEncInf = Condere.encode(S.vector3(), badVec)
	expectErr(okEncInf, errEncInf, "finite", "encode rejects live inf Vector3")

	-- NumberRange min > max rejected cleanly on decode (no crash)
	local okRange, errRange = Condere.decode(S.numberRange(), { __t = "NumberRange", min = 10, max = 5 })
	expectErr(okRange, errRange, "min <= max", "decode rejects inverted NumberRange")

	-- Enum validation rejects item from a different Enum
	local matSchema = S.enum(roblox.Enum.Material)
	local okWrongEnum, errWrongEnum = Condere.validate(matSchema, roblox.Enum.KeyCode.A)
	expectErr(okWrongEnum, errWrongEnum, "expected Enum.Material", "validate rejects wrong Enum")

	local okEncWrongEnum, errEncWrongEnum = Condere.encode(matSchema, roblox.Enum.KeyCode.A)
	expectErr(okEncWrongEnum, errEncWrongEnum, "expected Enum.Material", "encode rejects wrong Enum")

	local okDecWrongEnum, errDecWrongEnum =
		Condere.decode(matSchema, { __t = "EnumItem", enum = "KeyCode", name = "A" })
	expectErr(okDecWrongEnum, errDecWrongEnum, "expected Enum.Material, got Enum.KeyCode", "decode rejects mismatched enum tag")

	local okDecUnknownItem, errDecUnknownItem =
		Condere.decode(matSchema, { __t = "EnumItem", enum = "Material", name = "Unobtanium" })
	expectErr(okDecUnknownItem, errDecUnknownItem, 'unknown Enum.Material item "Unobtanium"', "decode rejects unknown enum item")
end

-- 4. Default HttpService integration (mocked game:GetService("HttpService")) and graceful missing codec.
do
	local CondereHttp = load(true)
	local S = CondereHttp.S
	local schema = S.struct({ color = S.color3(), pos = S.vector2() })
	local sample = { color = roblox.Color3.new(0.2, 0.4, 0.6), pos = roblox.Vector2.new(3, 4) }

	local okS, jsonStr = CondereHttp.serialize(schema, sample)
	assert(okS, `HttpService serialize failed: {tostring(jsonStr)}`)
	local okD, back = CondereHttp.deserialize(schema, jsonStr)
	assert(okD, `HttpService deserialize failed: {tostring(back)}`)
	assert(back.color == sample.color and back.pos == sample.pos, "HttpService round-trip matches")

	-- Without HttpService or custom json codec, returns clean error instead of throwing
	local CondereNoHttp = load(false)
	local okNoS, errNoS = CondereNoHttp.serialize(CondereNoHttp.S.number(), 1)
	expectErr(okNoS, errNoS, "no json codec", "missing codec on serialize")
	local okNoD, errNoD = CondereNoHttp.deserialize(CondereNoHttp.S.number(), "1")
	expectErr(okNoD, errNoD, "no json codec", "missing codec on deserialize")
end

-- A finite JSON double can overflow when stored in a Roblox component.
do
	local C = load()
	local S = C.S
	for _, case in {
		{ S.vector3(), { __t = "Vector3", x = 1e50, y = 0, z = 0 } },
		{ S.vector2(), { __t = "Vector2", x = -1e50, y = 0 } },
		{ S.color3(), { __t = "Color3", r = 1e50, g = 0, b = 0 } },
		{ S.udim(), { __t = "UDim", s = 1e50, o = 0 } },
		{ S.udim2(), { __t = "UDim2", xs = 0, xo = 0, ys = 1e50, yo = 0 } },
		{ S.numberRange(), { __t = "NumberRange", min = 0, max = 1e50 } },
	} do
		local ok, err = C.decode(case[1], case[2])
		expectErr(ok, err, "finite", case[2].__t)
	end
	local store = C.newStore({ schema = S.vector3(), defaults = roblox.Vector3.new(), json = jsonCodec })
	local before = store:Get()
	assert(not store:Deserialize('{"v":1,"data":{"__t":"Vector3","x":1e50,"y":0,"z":0}}'))
	assert(store:Get() == before and store:Save())
end

finished()
print("roblox_codecs.spec: all Roblox codec tests passed")
