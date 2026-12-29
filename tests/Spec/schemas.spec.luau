--!strict
-- Schema builders, validation constraints, default non-aliasing, sparse array
-- rejection, strict/non-strict structs, and structured path-annotated errors.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()

local function load(): any
	return Loader.new():require("src/init.luau")
end

local function expectErr(ok: boolean, res: any, substring: string, label: string)
	assert(not ok, `{label}: expected failure, got success ({tostring(res)})`)
	assert(type(res) == "string", `{label}: expected string error, got {typeof(res)}`)
	assert(string.find(res, substring, 1, true) ~= nil, `{label}: expected "{substring}" in "{res}"`)
end

-- 1. Module metadata and Condere.Schema / Condere.S alias.
do
	local Condere = load()
	assert(type(Condere.VERSION) == "string" and #Condere.VERSION > 0, "VERSION present")
	assert(Condere.Schema == Condere.S, "Schema and S are aliases")
	assert(Condere.isSchema(Condere.S.boolean()), "isSchema true for schema")
	assert(not Condere.isSchema({}), "isSchema false for plain table")
	assert(not Condere.isSchema(nil), "isSchema false for nil")
end

-- 2. boolean()
do
	local Condere = load()
	local S = Condere.S
	local schema = S.boolean()

	local ok1, v1 = Condere.validate(schema, true)
	assert(ok1 and v1 == true, "boolean accepts true")
	local ok2, v2 = Condere.validate(schema, false)
	assert(ok2 and v2 == false, "boolean accepts false")

	for _, bad in { nil, 0, 1, "true", {} } do
		local ok, err = Condere.validate(schema, bad)
		expectErr(ok, err, "expected boolean", `boolean rejects {typeof(bad)}`)
	end
end

-- 3. number(opts?) — NaN/Inf rejection by default, finite=false, integer, min/max.
do
	local Condere = load()
	local S = Condere.S

	local num = S.number()
	local ok, val = Condere.validate(num, 3.14159)
	assert(ok and val == 3.14159, "number accepts float")
	local ok0, val0 = Condere.validate(num, 0)
	assert(ok0 and val0 == 0, "number accepts 0")
	local okNeg, valNeg = Condere.validate(num, -42.5)
	assert(okNeg and valNeg == -42.5, "number accepts negative")

	-- Rejects NaN, +inf, -inf by default
	local okNaN, errNaN = Condere.validate(num, 0 / 0)
	expectErr(okNaN, errNaN, "NaN", "number rejects NaN")
	local okInf, errInf = Condere.validate(num, math.huge)
	expectErr(okInf, errInf, "finite", "number rejects +inf")
	local okNInf, errNInf = Condere.validate(num, -math.huge)
	expectErr(okNInf, errNInf, "finite", "number rejects -inf")
	local okStr, errStr = Condere.validate(num, "123")
	expectErr(okStr, errStr, "expected number", "number rejects string")

	-- finite = false allows +/-inf, still rejects NaN
	local allowInf = S.number({ finite = false })
	local okPInf, vPInf = Condere.validate(allowInf, math.huge)
	assert(okPInf and vPInf == math.huge, "finite=false accepts +inf")
	local okMInf, vMInf = Condere.validate(allowInf, -math.huge)
	assert(okMInf and vMInf == -math.huge, "finite=false accepts -inf")
	local okStillNaN, errStillNaN = Condere.validate(allowInf, 0 / 0)
	expectErr(okStillNaN, errStillNaN, "NaN", "finite=false still rejects NaN")

	-- Bounds + integer
	local bounded = S.number({ min = 0, max = 1 })
	assert((Condere.validate(bounded, 0)) == true, "min inclusive")
	assert((Condere.validate(bounded, 1)) == true, "max inclusive")
	local okLow, errLow = Condere.validate(bounded, -0.01)
	expectErr(okLow, errLow, "expected number >= 0, got -0.01", "min error")
	local okHigh, errHigh = Condere.validate(bounded, 1.5)
	expectErr(okHigh, errHigh, "expected number <= 1, got 1.5", "max error")

	local intSchema = S.number({ integer = true, min = 1, max = 100 })
	local okI, vI = Condere.validate(intSchema, 42)
	assert(okI and vI == 42, "integer accepts int")
	local okF, errF = Condere.validate(intSchema, 42.5)
	expectErr(okF, errF, "expected integer", "integer rejects float")

	-- Invalid builder options raise immediately
	assert(not pcall(S.number, { min = 10, max = 5 }), "min > max rejected at construction")
	assert(not pcall(S.number, { min = 0 / 0 }), "NaN min rejected at construction")
end

-- 4. string(opts?) — minLength, maxLength, pattern.
do
	local Condere = load()
	local S = Condere.S

	local username = S.string({ minLength = 3, maxLength = 12, pattern = "^[%a%d_]+$" })
	local ok, val = Condere.validate(username, "Player_01")
	assert(ok and val == "Player_01", "valid string passes")

	local okShort, errShort = Condere.validate(username, "ab")
	expectErr(okShort, errShort, "expected string length >= 3, got 2", "minLength")

	local okLong, errLong = Condere.validate(username, "TooLongUsernameHere")
	expectErr(okLong, errLong, "expected string length <= 12, got 19", "maxLength")

	local okPat, errPat = Condere.validate(username, "bad-name!")
	expectErr(okPat, errPat, "matching pattern", "pattern mismatch")

	local okType, errType = Condere.validate(username, 42)
	expectErr(okType, errType, "expected string", "non-string")

	assert(not pcall(S.string, { minLength = 5, maxLength = 2 }), "minLength > maxLength rejected")
	assert(not pcall(S.string, { minLength = -1 }), "negative minLength rejected")
end

-- 5. literal(...values)
do
	local Condere = load()
	local S = Condere.S

	local quality = S.literal("low", "medium", "high")
	assert((Condere.validate(quality, "medium")) == true, "literal accepts valid string")
	local okBad, errBad = Condere.validate(quality, "ultra")
	expectErr(okBad, errBad, 'expected one of "low", "medium", "high", got "ultra"', "literal error")

	local mixed = S.literal("auto", 60, true)
	assert((Condere.validate(mixed, "auto")) == true, "mixed literal accepts string")
	assert((Condere.validate(mixed, 60)) == true, "mixed literal accepts number")
	assert((Condere.validate(mixed, true)) == true, "mixed literal accepts boolean")
	assert((Condere.validate(mixed, false)) == false, "mixed literal rejects false")
	assert((Condere.validate(mixed, nil)) == false, "mixed literal rejects nil")

	assert(not pcall(S.literal), "empty literal rejected")
	assert(not pcall(S.literal, {}), "table literal rejected")
	assert(not pcall(S.literal, 0 / 0), "NaN literal rejected")
end

-- 6. optional() and default() (value + factory non-aliasing)
do
	local Condere = load()
	local S = Condere.S

	local opt = S.optional(S.number({ min = 0 }))
	local okNil, vNil = Condere.validate(opt, nil)
	assert(okNil and vNil == nil, "optional accepts nil")
	local okNum, vNum = Condere.validate(opt, 5)
	assert(okNum and vNum == 5, "optional accepts inner value")
	local okBad, errBad = Condere.validate(opt, -1)
	expectErr(okBad, errBad, "expected number >= 0", "optional still validates non-nil")

	-- Default with static value
	local defNum = S.default(S.number({ min = 0, max = 1 }), 0.75)
	local okD1, vD1 = Condere.validate(defNum, nil)
	assert(okD1 and vD1 == 0.75, "default fills nil")
	local okD2, vD2 = Condere.validate(defNum, 0.2)
	assert(okD2 and vD2 == 0.2, "default preserves provided value")

	-- Default with factory function prevents table aliasing
	local factoryCalls = 0
	local defFactory = S.default(S.array(S.string()), function()
		factoryCalls += 1
		return { "default-tag" }
	end)
	local okA, arrA = Condere.validate(defFactory, nil)
	local okB, arrB = Condere.validate(defFactory, nil)
	assert(okA and okB and factoryCalls == 2, "factory called per fill")
	assert(arrA ~= arrB, "factory returns distinct tables")
	table.insert(arrA, "mutated")
	assert(#arrB == 1 and arrB[1] == "default-tag", "mutating one fill does not affect another")

	-- Default with static table value ALSO does not alias because validate clones tables!
	local template = { "a", "b" }
	local defStaticTbl = S.default(S.array(S.string()), template)
	local okS1, s1 = Condere.validate(defStaticTbl, nil)
	local okS2, s2 = Condere.validate(defStaticTbl, nil)
	assert(okS1 and okS2 and s1 ~= template and s1 ~= s2, "static table default is never aliased")
	s1[1] = "changed"
	assert(template[1] == "a" and s2[1] == "a", "template and sibling stay clean")
end

-- 7. array(item, opts?) — dense check, sparse/non-array rejection, length bounds.
do
	local Condere = load()
	local S = Condere.S

	local scores = S.array(S.number({ integer = true, min = 0 }), { minLength = 1, maxLength = 3 })
	local input = { 10, 20, 30 }
	local ok, out = Condere.validate(scores, input)
	assert(ok and #out == 3 and out[2] == 20 and out ~= input, "dense array validates and clones")

	-- Length bounds
	local okEmpty, errEmpty = Condere.validate(scores, {})
	expectErr(okEmpty, errEmpty, "expected array length >= 1, got 0", "array minLength")
	local okTooMany, errTooMany = Condere.validate(scores, { 1, 2, 3, 4 })
	expectErr(okTooMany, errTooMany, "expected array length <= 3, got 4", "array maxLength")

	-- Sparse table with hole
	local sparse: any = { [1] = 10, [3] = 30 }
	local okSp, errSp = Condere.validate(scores, sparse)
	expectErr(okSp, errSp, "dense array", "array rejects sparse [1],[3]")

	local sparse4: any = { 10, 20, 30, 40 }
	sparse4[2] = nil
	local okSp4, errSp4 = Condere.validate(S.array(S.number()), sparse4)
	expectErr(okSp4, errSp4, "dense array", "array rejects hole in middle")

	-- Non-array keys (string key, 0 key, negative key, float key)
	local okMixed, errMixed = Condere.validate(S.array(S.number()), { [1] = 1, extra = 2 })
	expectErr(okMixed, errMixed, "non-array key", "array rejects mixed string key")

	local okZero, errZero = Condere.validate(S.array(S.number()), { [0] = 1, [1] = 2 })
	expectErr(okZero, errZero, "non-array key", "array rejects 0 key")

	local okFloat, errFloat = Condere.validate(S.array(S.number()), { [1.5] = 1 })
	expectErr(okFloat, errFloat, "non-array key", "array rejects float key")

	local okDict, errDict = Condere.validate(S.array(S.number()), { a = 1 })
	expectErr(okDict, errDict, "non-array key", "array rejects dictionary table")

	-- Item path annotation
	local okItem, errItem = Condere.validate(scores, { 10, -5 })
	expectErr(okItem, errItem, "[2]: expected number >= 0, got -5", "array index path")
end

-- 8. record(valueSchema)
do
	local Condere = load()
	local S = Condere.S

	local bindings = S.record(S.number({ min = 0, max = 10 }))
	local ok, out = Condere.validate(bindings, { fire = 1, jump = 2 })
	assert(ok and out.fire == 1 and out.jump == 2, "record validates string-keyed map")

	local okBadKey, errBadKey = Condere.validate(bindings, { [1] = 5 })
	expectErr(okBadKey, errBadKey, "expected string key", "record rejects numeric keys")

	local okBadVal, errBadVal = Condere.validate(bindings, { fire = 1, jump = 99 })
	expectErr(okBadVal, errBadVal, "jump: expected number <= 10, got 99", "record path annotation")
end

-- 9. struct(fields, opts?) — defaults, optional, stripping vs strict, nested path errors.
do
	local Condere = load()
	local S = Condere.S

	local configSchema = S.struct({
		audio = S.struct({
			volume = S.default(S.number({ min = 0, max = 1 }), 0.8),
			muted = S.default(S.boolean(), false),
		}),
		profiles = S.default(
			S.array(S.struct({
				name = S.string({ minLength = 1 }),
				fov = S.number({ min = 50, max = 120 }),
			})),
			function()
				return {}
			end
		),
		note = S.optional(S.string()),
	})

	-- Fills defaults and strips unknown keys by default
	local ok, cfg = Condere.validate(configSchema, {
		audio = { volume = 0.5, legacyFlag = true },
		extraRoot = "stripped",
	})
	assert(ok, `expected valid config, got {tostring(cfg)}`)
	assert(cfg.audio.volume == 0.5, "provided field kept")
	assert(cfg.audio.muted == false, "default field filled")
	assert(cfg.audio.legacyFlag == nil, "unknown nested key stripped")
	assert(cfg.extraRoot == nil, "unknown root key stripped")
	assert(type(cfg.profiles) == "table" and #cfg.profiles == 0, "factory default applied")
	assert(cfg.note == nil, "optional omitted stays nil")

	-- Structured path-annotated error messages
	local okBadVol, errBadVol = Condere.validate(configSchema, {
		audio = { volume = 1.5 },
	})
	expectErr(okBadVol, errBadVol, "audio.volume: expected number <= 1, got 1.5", "nested struct path")

	local okBadItem, errBadItem = Condere.validate(configSchema, {
		audio = {},
		profiles = {
			{ name = "Default", fov = 70 },
			{ name = "Wide", fov = 140 },
		},
	})
	expectErr(okBadItem, errBadItem, "profiles[2].fov: expected number <= 120, got 140", "array-in-struct path")

	-- Strict struct rejects unknown keys
	local strictSchema = S.struct({
		audio = S.struct({
			volume = S.number({ min = 0, max = 1 }),
		}, { strict = true }),
	}, { strict = true })

	local okUnknownRoot, errUnknownRoot = Condere.validate(strictSchema, {
		audio = { volume = 0.5 },
		bogus = 123,
	})
	expectErr(okUnknownRoot, errUnknownRoot, "bogus: unknown field", "strict root unknown field")

	local okUnknownNested, errUnknownNested = Condere.validate(strictSchema, {
		audio = { volume = 0.5, typo = true },
	})
	expectErr(okUnknownNested, errUnknownNested, "audio.typo: unknown field", "strict nested unknown field")
end

print("schemas.spec: all schema tests passed")
finished()
