--!strict
-- Each marked line must be reported by the type checker.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Condere = require(ReplicatedStorage.Condere)

local S = Condere.S

type Config = {
	volume: number,
	muted: boolean,
}

local configSchema: Condere.Schema<Config> = S.struct({
	volume = S.number({ min = 0, max = 1 }),
	muted = S.boolean(),
})

local store = Condere.newStore({
	schema = configSchema,
	defaults = { volume = 0.5, muted = false },
})

local function wrong()
	local badNumOpts = S.number({ min = "0" }) -- error: min must be number
	local badStrOpts = S.string({ minLength = "3" }) -- error: minLength must be number
	local badLit = S.literal({}) -- error: literal must be string | number | boolean
	local badDefault = S.default(S.number(), "not-a-number") -- error: default must match inner T
	local badDefaultFn = S.default(S.boolean(), function() return 123 end) -- error: default factory must return boolean
	local badEnum = S.enum("not-an-enum") -- error: enum expects Roblox Enum
	local badEncode = Condere.encode(S.number(), "wrong") -- error: encode value must match schema T
	local badSerialize = Condere.serialize(S.color3(), Vector3.zero) -- error: serialize value must match Color3
	local badDeserialize = Condere.deserialize(configSchema, 123) -- error: json payload must be string
	local badStore = Condere.newStore({ schema = configSchema, defaults = { volume = "bad", muted = false } }) -- error: defaults must match Config
	local badGet: string = store:Get() -- error: Get returns Config, not string
	local badSnap: number = store:Snapshot() -- error: Snapshot returns Config, not number
	store:Set({ volume = 0.5, muted = "nope" }) -- error: Set expects Config
	store:Patch("not-a-table") -- error: Patch expects table
	store:Deserialize(42) -- error: Deserialize expects string
	store:Save(123) -- error: slot must be string?
	local badList: number = store:List() -- error: List returns { string }
	store:NonExistent() -- error: unknown method
	print(badNumOpts, badStrOpts, badLit, badDefault, badDefaultFn, badEnum, badEncode, badSerialize, badDeserialize, badStore, badGet, badSnap, badList)
end

return wrong
