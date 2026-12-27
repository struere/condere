--!strict
-- Must type-check with no errors.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Condere = require(ReplicatedStorage.Condere)

local S = Condere.S
local version: string = Condere.VERSION
local isSch: boolean = Condere.isSchema(S.boolean())
print(version, isSch)

-- Primitive & container schemas
local boolS: Condere.Schema<boolean> = S.boolean()
local numS: Condere.Schema<number> = S.number({ min = 0, max = 1, integer = false, finite = true })
local strS: Condere.Schema<string> = S.string({ minLength = 1, maxLength = 32, pattern = "^[%w_]+$" })
local litS: Condere.Schema<string> = S.literal("low", "medium", "high")
local optS: Condere.Schema<number?> = S.optional(numS)
local defValS: Condere.Schema<number> = S.default(numS, 0.5)
local defFnS: Condere.Schema<{ string }> = S.default(S.array(strS, { minLength = 0, maxLength = 10 }), function()
	return { "a" }
end)
local recS: Condere.Schema<{ [string]: number }> = S.record(numS)

-- Roblox datatype schemas
local c3S: Condere.Schema<Color3> = S.color3()
local v2S: Condere.Schema<Vector2> = S.vector2()
local v3S: Condere.Schema<Vector3> = S.vector3()
local udimS: Condere.Schema<UDim> = S.udim()
local udim2S: Condere.Schema<UDim2> = S.udim2()
local rangeS: Condere.Schema<NumberRange> = S.numberRange()
local enumS: Condere.Schema<EnumItem> = S.enum(Enum.Material)

print(boolS, litS, optS, defValS, defFnS, recS, c3S, v2S, v3S, udimS, udim2S, rangeS, enumS)

-- Typed struct schema
type AudioConfig = {
	volume: number,
	muted: boolean,
}

type AppConfig = {
	audio: AudioConfig,
	accent: Color3,
	spawn: Vector3,
	material: EnumItem,
	tags: { string },
}

local configSchema: Condere.Schema<AppConfig> = Condere.Schema.struct({
	audio = S.struct({
		volume = S.default(S.number({ min = 0, max = 1 }), 0.8),
		muted = S.default(S.boolean(), false),
	}, { strict = true }),
	accent = S.color3(),
	spawn = S.vector3(),
	material = S.enum(Enum.Material),
	tags = S.array(S.string()),
}, { strict = true })

local sample: AppConfig = {
	audio = { volume = 0.75, muted = false },
	accent = Color3.new(0.2, 0.4, 0.8),
	spawn = Vector3.new(0, 5, 0),
	material = Enum.Material.Neon,
	tags = { "default" },
}

-- Validation & codec functions
local vOk: boolean, vRes: AppConfig | string = Condere.validate(configSchema, sample)
local eOk: boolean, encoded: any = Condere.encode(configSchema, sample)
local dOk: boolean, dRes: AppConfig | string = Condere.decode(configSchema, encoded)
local sOk: boolean, jsonStr: string = Condere.serialize(configSchema, sample, 2)
local dsOk: boolean, dsRes: AppConfig | string = Condere.deserialize(configSchema, jsonStr, {
	version = 2,
	migrations = {
		[2] = function(raw: any): any
			return raw
		end,
	},
})
print(vOk, vRes, eOk, dOk, dRes, sOk, dsOk, dsRes)

-- Storage adapter & Store<T>
local adapter: Condere.StorageAdapter = {
	Read = function(_key: string): string?
		return nil
	end,
	Write = function(_key: string, _value: string) end,
	Delete = function(_key: string) end,
	List = function(_prefix: string): { string }
		return {}
	end,
}

local migration: Condere.Migration = function(raw: any): any
	return raw
end

local storeOpts: Condere.StoreOptions<AppConfig> = {
	schema = configSchema,
	defaults = function(): AppConfig
		return sample
	end,
	version = 2,
	migrations = { [2] = migration },
	prefix = "app:",
	storage = adapter,
}

local store: Condere.Store<AppConfig> = Condere.newStore(storeOpts)
local current: AppConfig = store:Get()
local setOk: boolean, setErr: string? = store:Set(sample)
local patchOk: boolean, patchErr: string? = store:Patch({ audio = { volume = 0.5 } })
local resetCfg: AppConfig = store:Reset()
local snap: AppConfig = store:Snapshot()
local serOk: boolean, serStr: string = store:Serialize()
local desOk: boolean, desErr: string? = store:Deserialize(serStr)
local saveOk: boolean, saveErr: string? = store:Save("slot1")
local loadOk: boolean, loadErr: string? = store:Load("slot1")
local delOk: boolean, delErr: string? = store:Delete("slot1")
local slots: { string } = store:List()

print(current, setOk, setErr, patchOk, patchErr, resetCfg, snap, serOk, desOk, desErr, saveOk, saveErr, loadOk, loadErr, delOk, delErr, slots)

return store
