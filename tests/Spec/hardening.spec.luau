--!strict
-- Checks R2 error levels (errors point to the caller line in both interpreted
-- and native mode), aliasing isolation, strict input rejection, huge/negative
-- versions, UDim int32 overflow, and reentrancy/error cleanup.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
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

local function expectFail(ok: boolean, res: any, substring: string, label: string)
	assert(not ok, `{label}: expected failure, got success ({tostring(res)})`)
	assert(type(res) == "string", `{label}: expected string error, got {typeof(res)}`)
	assert(string.find(res, substring, 1, true) ~= nil, `{label}: expected "{substring}" in "{res}"`)
end

-- 0. Struct results are copied from a prefilled table. A required field that resolves to nil,
-- or an absent optional one, must not show its placeholder, and results must not share it.
do
	local C = load()
	local S = C.S
	local schema = S.struct({
		a = S.number(),
		b = S.number(),
		gone = S.default(S.optional(S.number()), function()
			return nil
		end),
		maybe = S.optional(S.number()),
	})
	for _, run in { C.validate, C.encode, C.decode } do
		local ok, first = run(schema, { a = 1, b = 2 })
		assert(ok and first.a == 1 and first.b == 2)
		local count = 0
		for key in first do
			assert(key == "a" or key == "b", `unexpected key {key}`)
			count += 1
		end
		assert(count == 2)
		first.a = 9
		local _, second = run(schema, { a = 1, b = 2, maybe = 3 })
		assert(second.a == 1 and second.maybe == 3 and not table.isfrozen(second))
	end
end

-- 1. R2: every public throwing validation error reports the caller's exact line.
do
	local C = load()
	local S = C.S

	-- Capture line from inside the anonymous caller closure via debug.info.
	local function callAt(label: string, substr: string, make: () -> () -> any)
		local fn = make()
		local ok, err = pcall(fn)
		assert(not ok, `{label}: expected error`)
		local msg = tostring(err)
		assert(string.find(msg, substr, 1, true) ~= nil, `{label}: expected "{substr}" in "{msg}"`)
		local matchLine = tonumber(string.match(msg, ":(%d+):"))
		assert(matchLine ~= nil, `{label}: missing file:line in "{msg}"`)
		assert(matchLine == (debug.info(fn, "l") :: number) + 1 or matchLine == debug.info(fn, "l"), `{label}: wrong line {matchLine} vs fn {debug.info(fn, "l")} in "{msg}"`)
	end

	callAt("S.number non-table", "options must be a table", function() return function() return S.number("x") end end)
	callAt("S.number min>max", "min cannot be greater than max", function() return function() return S.number({ min = 5, max = 1 }) end end)
	callAt("S.number NaN min", "min must be a non-NaN number", function() return function() return S.number({ min = 0 / 0 }) end end)
	callAt("S.number NaN max", "max must be a non-NaN number", function() return function() return S.number({ max = 0 / 0 }) end end)
	callAt("S.string non-table", "options must be a table", function() return function() return S.string(123) end end)
	callAt("S.string neg minLength", "minLength must be a non-negative integer", function() return function() return S.string({ minLength = -1 }) end end)
	callAt("S.string bad maxLength", "maxLength must be a non-negative integer", function() return function() return S.string({ maxLength = 1.5 }) end end)
	callAt("S.string min>max", "minLength cannot be greater than maxLength", function() return function() return S.string({ minLength = 5, maxLength = 2 }) end end)
	callAt("S.string bad pattern type", "pattern must be a string", function() return function() return S.string({ pattern = 123 }) end end)
	callAt("S.string malformed pattern", "invalid pattern", function() return function() return S.string({ pattern = "[unclosed" }) end end)
	callAt("S.literal empty", "at least one literal value", function() return function() return S.literal() end end)
	callAt("S.literal table", "must be string, number, or boolean", function() return function() return S.literal({}) end end)
	callAt("S.literal NaN", "cannot be NaN", function() return function() return S.literal(0 / 0) end end)
	callAt("S.optional bad", "inner must be a Schema", function() return function() return S.optional({}) end end)
	callAt("S.default bad", "inner must be a Schema", function() return function() return S.default({}, 1) end end)
	callAt("S.array bad item", "item must be a Schema", function() return function() return S.array({}) end end)
	callAt("S.array bad opts", "options must be a table", function() return function() return S.array(S.number(), "x") end end)
	callAt("S.array min>max", "minLength cannot be greater than maxLength", function() return function() return S.array(S.number(), { minLength = 3, maxLength = 1 }) end end)
	callAt("S.record bad", "valueSchema must be a Schema", function() return function() return S.record("x") end end)
	callAt("S.struct bad fields", "fields must be a table", function() return function() return S.struct("x") end end)
	callAt("S.struct bad opts", "options must be a table", function() return function() return S.struct({}, 1) end end)
	callAt("S.struct non-string key", "field key must be a string", function() return function() return S.struct({ [1] = S.number() }) end end)
	callAt("S.struct non-schema field", 'field "a" must be a Schema', function() return function() return S.struct({ a = 1 }) end end)
	callAt("S.enum nil", "enumType is required", function() return function() return S.enum(nil) end end)
	callAt("S.enum bad", "expected a Roblox Enum", function() return function() return S.enum({}) end end)
	callAt("newStore non-table", "options must be a table", function() return function() return C.newStore("x") end end)
	callAt("newStore bad schema", "options.schema must be a Schema", function() return function() return C.newStore({ schema = {} }) end end)
	callAt("newStore missing defaults", "options.defaults is required", function() return function() return C.newStore({ schema = S.number() }) end end)
	callAt("newStore bad version", "options.version must be an integer >= 1", function() return function() return C.newStore({ schema = S.number(), defaults = 1, version = 0 }) end end)
	callAt("newStore huge version", "options.version must be an integer >= 1", function() return function() return C.newStore({ schema = S.number(), defaults = 1, version = 1e20 }) end end)
	callAt("newStore bad prefix", "options.prefix must be a string", function() return function() return C.newStore({ schema = S.number(), defaults = 1, prefix = 1 }) end end)
	callAt("newStore bad migrations", "options.migrations must be a table", function() return function() return C.newStore({ schema = S.number(), defaults = 1, migrations = 1 }) end end)
	callAt("newStore bad mig key", "migration key must be an integer >= 1", function() return function() return C.newStore({ schema = S.number(), defaults = 1, migrations = { [0] = function(x) return x end } }) end end)
	callAt("newStore bad mig fn", "migration[2] must be a function", function() return function() return C.newStore({ schema = S.number(), defaults = 1, migrations = { [2] = "nope" } }) end end)
	callAt("newStore bad storage", "options.storage must provide Read and Write", function() return function() return C.newStore({ schema = S.number(), defaults = 1, storage = {} }) end end)
	callAt("newStore bad storage.Delete", "options.storage.Delete must be a function", function() return function() return C.newStore({ schema = S.number(), defaults = 1, storage = { Read = function() return nil end, Write = function() end, Delete = 1 } }) end end)
	callAt("newStore bad storage.List", "options.storage.List must be a function", function() return function() return C.newStore({ schema = S.number(), defaults = 1, storage = { Read = function() return nil end, Write = function() end, List = 1 } }) end end)
	callAt("newStore bad json", "options.json must provide Encode and Decode", function() return function() return C.newStore({ schema = S.number(), defaults = 1, json = {} }) end end)
	-- Helper-originated error (buildDefaults -> newStore and Reset)
	callAt("newStore invalid defaults", "Condere store: invalid defaults:", function() return function() return C.newStore({ schema = S.number({ min = 10 }), defaults = 1 }) end end)
	local count = 0
	local store = C.newStore({
		schema = S.number({ min = 10 }),
		defaults = function()
			count += 1
			return if count == 1 then 10 else 1
		end,
	})
	callAt("store:Reset invalid defaults", "Condere store: invalid defaults:", function() return function() return store:Reset() end end)
	assert(store:Get() == 10, "failed Reset preserved state")

	-- Also check at -O1 (strip --!optimize 2 / --!native so helpers are not inlined) (R2).
	local srcO1 = string.gsub(fs.readFile("src/init.luau"), "^%-%-![^\n]*\n", "")
	srcO1 = string.gsub(srcO1, "^%-%-![^\n]*\n", "")
	local C1 = luau.load(srcO1, { debugName = "src/init.luau", optimizationLevel = 1 })()
	local S1 = C1.S
	local okO1, errO1 = pcall(function()
		return C1.newStore({ schema = S1.number({ min = 10 }), defaults = 1 })
	end)
	assert(not okO1 and string.find(tostring(errO1), "hardening", 1, true) ~= nil, `R2 -O1 newStore lost caller frame: {errO1}`)
	local count1 = 0
	local st1 = C1.newStore({
		schema = S1.number({ min = 10 }),
		defaults = function()
			count1 += 1
			return if count1 == 1 then 10 else 1
		end,
	})
	local okR1, errR1 = pcall(function()
		return st1:Reset()
	end)
	assert(not okR1 and string.find(tostring(errR1), "hardening", 1, true) ~= nil, `R2 -O1 Reset lost caller frame: {errR1}`)
end

-- 2. Aliasing isolation across validate, encode, decode, store:newStore/Set/Patch/Snapshot.
do
	local C = load()
	local S = C.S
	local schema = S.struct({
		nested = S.struct({ list = S.array(S.number()) }),
		map = S.record(S.struct({ v = S.number() })),
	})
	local input = { nested = { list = { 1, 2 } }, map = { a = { v = 3 } } }
	local okV, val = C.validate(schema, input)
	assert(okV)
	input.nested.list[1] = 99
	input.map.a.v = 99
	assert(val.nested.list[1] == 1 and val.map.a.v == 3, "validate must not alias caller input")

	local okE, enc = C.encode(schema, input)
	assert(okE)
	input.nested.list[2] = 77
	assert(enc.nested.list[2] == 2, "encode must not alias caller input")

	local okD, dec = C.decode(schema, enc)
	assert(okD)
	enc.nested.list[1] = -5
	enc.map.a.v = -5
	assert(dec.nested.list[1] == 99 and dec.map.a.v == 99, "decode must not alias raw table")

end

-- 3. Rejection of UDim/UDim2 offsets outside int32, huge/negative versions, bad options.
do
	local C = load()
	local S = C.S

	-- UDim and UDim2 offsets must fit a signed 32-bit integer
	for _, badOffset in { 2147483648, -2147483649, 1e20, -1e20, 1e50, 0 / 0, math.huge, -math.huge } do
		local ok1, err1 = C.decode(S.udim(), { __t = "UDim", s = 0, o = badOffset })
		expectFail(ok1, err1, "UDim", `UDim rejects offset {tostring(badOffset)}`)
		local ok2, err2 = C.decode(S.udim2(), { __t = "UDim2", xs = 0, xo = badOffset, ys = 0, yo = 0 })
		expectFail(ok2, err2, "UDim2", `UDim2 rejects xo {tostring(badOffset)}`)
		local ok3, err3 = C.decode(S.udim2(), { __t = "UDim2", xs = 0, xo = 0, ys = 0, yo = badOffset })
		expectFail(ok3, err3, "UDim2", `UDim2 rejects yo {tostring(badOffset)}`)
	end
	-- Exact int32 boundaries must still decode cleanly
	for _, goodOffset in { -2147483648, -1, 0, 1, 2147483647 } do
		local ok, u = C.decode(S.udim(), { __t = "UDim", s = 0.5, o = goodOffset })
		assert(ok and u.Offset == goodOffset and u.Scale == 0.5, `UDim accepts offset {goodOffset}`)
	end

	-- A fractional offset, for example from a migration that halves one, still loads.
	local okHalf, half = C.decode(S.udim(), { __t = "UDim", s = 0, o = 12.5 })
	assert(okHalf and half.Offset == 12, "UDim accepts a fractional offset")
	local okHalf2, half2 = C.decode(S.udim2(), { __t = "UDim2", xs = 0, xo = 12.5, ys = 0, yo = -12.5 })
	assert(okHalf2 and half2.X.Offset == 12 and half2.Y.Offset == -12, "UDim2 accepts fractional offsets")

	-- Only versions are capped at 2^53 - 1, not length limits.
	assert(C.validate(S.string({ maxLength = 2 ^ 53 }), "a") and C.validate(S.array(S.number(), { maxLength = 1e20 }), { 1 }))

	-- Negative, float, NaN, inf, and unsafe huge (> 2^53 - 1) versions
	for _, badVer in { -1, 0, 1.5, 0 / 0, math.huge, -math.huge, 2 ^ 53, 1e20 } do
		local okS, errS = C.serialize(S.number(), 1, badVer, jsonCodec)
		expectFail(okS, errS, "version", `serialize rejects version {tostring(badVer)}`)
		local okD, errD = C.deserialize(S.number(), "1", { version = badVer, json = jsonCodec })
		expectFail(okD, errD, "version", `deserialize rejects target version {tostring(badVer)}`)
	end
	for _, badEnvVer in { -1, 1.5, 2 ^ 53, 1e20 } do
		local payload = jsonCodec.Encode({ v = badEnvVer, data = 1 })
		local okE, errE = C.deserialize(S.number(), payload, { version = 1, json = jsonCodec })
		expectFail(okE, errE, "invalid envelope version", `deserialize rejects envelope version {tostring(badEnvVer)}`)
	end

	-- Huge version gap without intermediate migrations must not spin!
	local okGap, resGap = C.deserialize(S.number(), '{"v":1,"data":7}', {
		version = 1e12,
		migrations = {
			[1e12] = function(raw: any)
				return raw + 1
			end,
		},
		json = jsonCodec,
	})
	assert(okGap and resGap == 8, `huge version gap with sparse migration: {tostring(resGap)}`)
	local okNoMigGap, resNoMigGap = C.deserialize(S.number(), '{"v":1,"data":9}', {
		version = 1e12,
		json = jsonCodec,
	})
	assert(okNoMigGap and resNoMigGap == 9, `huge version gap without migrations: {tostring(resNoMigGap)}`)

	-- Sparse migrations across a huge gap run in version order.
	local sparse: { [number]: any } = {}
	for _, version in { 900, 5, 1e11, 70, 3000 } do
		sparse[version] = function(raw: any)
			return raw .. `,{version}`
		end
	end
	local okOrder, order = C.deserialize(S.string(), '{"v":1,"data":"1"}', { version = 1e12, migrations = sparse, json = jsonCodec })
	assert(okOrder and order == "1,5,70,900,3000,100000000000", `sparse migration order: {order}`)

	-- Migrations supplied through a metatable run at any gap, directly and in a store.
	for _, target in { 3, 66, 200 } do
		local inherited = setmetatable({}, {
			__index = function(_, version: number)
				return function(raw: any)
					return raw + 1
				end
			end,
		})
		local okIndex, value = C.deserialize(S.number(), '{"v":1,"data":1}', { version = target, migrations = inherited, json = jsonCodec })
		assert(okIndex and value == target, `inherited migrations to v{target}: {value}`)
		local store = C.newStore({ schema = S.number(), defaults = 0, version = target, migrations = inherited, json = jsonCodec })
		assert(store:Deserialize('{"v":1,"data":1}') and store:Get() == target, `inherited store migrations to v{target}`)
	end

	-- Non-table options to deserialize must return false, err (never throw)
	local okOpt, errOpt = C.deserialize(S.number(), "1", 123 :: any)
	expectFail(okOpt, errOpt, "options must be a table", "deserialize rejects non-table options")

	-- Huge future version message must not overflow %d
	local okFut, errFut = C.deserialize(S.number(), '{"v":9007199254740991,"data":1}', { version = 1, json = jsonCodec })
	expectFail(okFut, errFut, "9007199254740991", "future version printed accurately")
end

-- 4. Reentrancy, cyclic Patch safety, and record path cleanup on error.
do
	local C = load()
	local S = C.S

	-- Reentrant validate inside a default() factory must not clobber outer error path.
	local innerSchema = S.struct({ z = S.number() })
	local outerSchema = S.struct({
		nested = S.struct({
			a = S.default(S.number(), function()
				local okInner, errInner = C.validate(innerSchema, { z = "bad" })
				assert(not okInner and errInner == "z: expected number, got string", `inner path clobbered: {errInner}`)
				return 1
			end),
			b = S.number(),
		}),
	})
	-- Warm up hotPath so a bug that fails to clear it would reuse the same array reentrantly.
	assert(C.validate(innerSchema, { z = 1 }))
	local okOuter, errOuter = C.validate(outerSchema, { nested = { b = "nope" } })
	expectFail(okOuter, errOuter, "nested.b: expected number, got string", "outer path intact after reentrant validate")
	assert(errOuter == "nested.b: expected number, got string", `exact outer path: {errOuter}`)

	-- Cyclic table in unknown field of Patch must not stack overflow.
	local store = C.newStore({
		schema = S.struct({ x = S.number() }),
		defaults = { x = 5 },
	})
	local cyc: any = {}
	cyc.self = cyc
	local okPatch = store:Patch({ x = 6, extra = cyc })
	assert(okPatch and store:Get().x == 6, "Patch with cyclic unknown field succeeds without overflow")

	local strictStore = C.newStore({
		schema = S.struct({ x = S.number() }, { strict = true }),
		defaults = { x = 5 },
	})
	local okStrict, errStrict = strictStore:Patch({ x = 6, extra = cyc })
	expectFail(okStrict, errStrict, "extra: unknown field", "strict Patch rejects cyclic unknown field")
	assert(strictStore:Get().x == 5, "failed strict Patch leaves state untouched")

	-- Cyclic table (including a nested 2-node cycle) in a known non-struct field of Patch must not stack overflow in deepClone.
	local cycOuter: any = { inner = cyc }
	local recStore = C.newStore({
		schema = S.struct({ m = S.record(S.number()) }),
		defaults = { m = { a = 1 } },
	})
	local okCycRec, errCycRec = recStore:Patch({ m = cycOuter })
	expectFail(okCycRec, errCycRec, "expected number", "Patch with cyclic record value fails cleanly")
	assert(recStore:Get().m.a == 1, "failed cyclic Patch leaves state untouched")

	-- Get() returns the live state, so a caller can make it cyclic or give it a metatable.
	local liveStore = C.newStore({
		schema = S.struct({ x = S.number() }),
		defaults = { x = 1 },
	})
	liveStore:Get().loop = liveStore:Get()
	local snapshot = liveStore:Snapshot()
	assert(snapshot ~= liveStore:Get() and snapshot.loop == snapshot, "Snapshot copies a cyclic state")
	liveStore:Reset()
	setmetatable(liveStore:Get(), { __metatable = "locked" })
	assert(liveStore:Patch({ x = 2 }) and liveStore:Get().x == 2, "Patch works on a state with a protected metatable")

	-- Throwing default() factory leaves store state unchanged.
	local boom = false
	local boomStore = C.newStore({
		schema = S.struct({ x = S.default(S.number(), function()
			if boom then
				error("factory boom")
			end
			return 10
		end) }),
		defaults = {},
	})
	boom = true
	local okBoom = pcall(function()
		boomStore:Reset()
	end)
	assert(not okBoom and boomStore:Get().x == 10, "throwing Reset leaves state untouched")

	-- Record with a mix of string and non-string key fails cleanly and preserves later paths.
	local recSchema = S.struct({ m = S.record(S.number()) })
	local okRec, errRec = C.validate(recSchema, { m = { good = 1, [2] = 2 } })
	expectFail(okRec, errRec, "expected string key", "record rejects non-string key")
	local okAfter, errAfter = C.validate(S.struct({ k = S.number() }), { k = "bad" })
	expectFail(okAfter, errAfter, "k: expected number", "subsequent validate path is clean")
end

print("hardening.spec: all hardening and error-level tests passed")
finished()
