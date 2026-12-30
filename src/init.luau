--!native
--!optimize 2
-- Condere: fast, strictly typed schema-validated configuration, lossless
-- Roblox-type JSON codecs, and versioned migrations for Roblox and Luau.
-- https://github.com/struere/condere (MIT)
--
-- Design guarantees:
--   * Zero dependencies: single-file Luau module with native codegen and
--     integer-tagged schema dispatch.
--   * Strict validation: rejects NaN and +/-inf by default on numbers and
--     Roblox datatypes, rejects sparse or mixed-key arrays, fills defaults
--     without aliasing mutable tables, and reports structured path-annotated
--     errors (e.g. `audio.volume: expected number <= 1, got 1.5`).
--   * Lossless Roblox codecs: tagged JSON-safe tables for Color3, Vector2,
--     Vector3, UDim, UDim2, NumberRange, and EnumItem preserving full float
--     precision (no 8-bit hex rounding) and HDR Color3 ranges.
--   * Atomic versioned stores: sequential migrations (v1 -> v2 -> ... -> vN)
--     followed by full schema decode and validation; failed Set, Patch,
--     Deserialize, or Load calls never mutate existing store state.

local Condere = {}
Condere.VERSION = "0.1.1"

local HUGE = math.huge
local floor = math.floor
local format = string.format
local match = string.match
local sub = string.sub
local concat = table.concat
local tcreate = table.create
local tinsert = table.insert
local tsort = table.sort

-- Integer dispatch tags for tight --!native branches.
local TAG_BOOLEAN = 1
local TAG_NUMBER = 2
local TAG_STRING = 3
local TAG_LITERAL = 4
local TAG_OPTIONAL = 5
local TAG_DEFAULT = 6
local TAG_ARRAY = 7
local TAG_RECORD = 8
local TAG_STRUCT = 9
local TAG_COLOR3 = 10
local TAG_VECTOR2 = 11
local TAG_VECTOR3 = 12
local TAG_UDIM = 13
local TAG_UDIM2 = 14
local TAG_NUMBER_RANGE = 15
local TAG_ENUM = 16

local SCHEMA_MARKER = newproxy(false)

-- Reusable path stack so valid paths allocate zero path strings or tables.
local hotPath: { any }? = nil

local function acquirePath(): { any }
	local path = hotPath
	if path ~= nil then
		hotPath = nil
		return path
	end
	return tcreate(8)
end

local function releasePath(path: { any })
	if hotPath == nil then
		hotPath = path
	end
end

local function formatPath(path: { any }, depth: number): string
	if depth == 0 then
		return ""
	end
	local parts = tcreate(depth)
	for i = 1, depth do
		local seg = path[i]
		if type(seg) == "number" then
			parts[i] = "[" .. tostring(seg) .. "]"
		elseif i == 1 then
			parts[i] = seg
		else
			parts[i] = "." .. seg
		end
	end
	return concat(parts)
end

local function fail(path: { any }, depth: number, message: string): (boolean, string)
	if depth == 0 then
		return false, message
	end
	return false, formatPath(path, depth) .. ": " .. message
end

local MAX_SAFE_INT = 9007199254740991 -- 2^53 - 1

local function isFinite(n: any): boolean
	return type(n) == "number" and n == n and n ~= HUGE and n ~= -HUGE
end

local function isPositiveInt(n: any): boolean
	return type(n) == "number" and n == n and n >= 1 and n <= MAX_SAFE_INT and floor(n) == n
end

local function isNonNegativeInt(n: any): boolean
	return type(n) == "number" and n == n and n ~= HUGE and n >= 0 and floor(n) == n
end

-- Fractional offsets are allowed: UDim.new truncates them, and saved data may hold them.
local function isOffset(n: any): boolean
	return type(n) == "number" and n >= -2147483648 and n <= 2147483647
end

local function isSchemaInternal(value: any): boolean
	return type(value) == "table" and value._marker == SCHEMA_MARKER
end

local function formatLiteral(v: any): string
	if type(v) == "string" then
		return format("%q", v)
	end
	return tostring(v)
end

local function deepClone(value: any, seen: { [any]: any }?): any
	if type(value) ~= "table" then
		return value
	end
	if seen ~= nil then
		local cached = seen[value]
		if cached ~= nil then
			return cached
		end
	end
	local copy: { [any]: any } = {}
	local map = seen
	if map ~= nil then
		map[value] = copy
	end
	for k, v in value do
		if type(v) == "table" then
			if map == nil then
				map = { [value] = copy }
			end
			copy[k] = deepClone(v, map)
		else
			copy[k] = v
		end
	end
	return copy
end

-- Unwraps optional/default layers to check if the underlying schema is a struct.
local function unwrapStruct(schema: any): any?
	local cur = schema
	while cur ~= nil do
		local tag = cur._tag
		if tag == TAG_STRUCT then
			return cur
		elseif tag == TAG_OPTIONAL or tag == TAG_DEFAULT then
			cur = cur._inner
		else
			return nil
		end
	end
	return nil
end

local function mergeStructPatch(schema: any, base: any, patch: any): any
	if type(base) ~= "table" or type(patch) ~= "table" then
		return patch
	end
	local structSchema = unwrapStruct(schema)
	if structSchema == nil then
		return patch
	end
	-- validateNode builds brand-new tables for every struct, array, and record without mutating merged.
	-- Get() hands out the state, so a caller may have given it a metatable; table.clone
	-- would copy it, or throw if it is protected.
	local merged = if getmetatable(base) == nil then table.clone(base) else deepClone(base)
	local fieldMap = structSchema._fieldMap
	for k, v in patch do
		local fieldSchema = fieldMap[k]
		if fieldSchema == nil then
			-- Unknown fields are either stripped or rejected by validate without reading their value.
			merged[k] = true
		elseif type(v) == "table" and type(merged[k]) == "table" and unwrapStruct(fieldSchema) ~= nil then
			merged[k] = mergeStructPatch(fieldSchema, merged[k], v)
		else
			merged[k] = v
		end
	end
	return merged
end

-- ============================================================================
-- Schema Builders (Condere.Schema / Condere.S)
-- ============================================================================

local SchemaBuilder = {}

local BOOLEAN_SCHEMA = table.freeze({
	_marker = SCHEMA_MARKER,
	_kind = "boolean",
	_tag = TAG_BOOLEAN,
})

local DEFAULT_NUMBER_SCHEMA = table.freeze({
	_marker = SCHEMA_MARKER,
	_kind = "number",
	_tag = TAG_NUMBER,
	_min = nil,
	_max = nil,
	_integer = false,
	_finite = true,
})

local DEFAULT_STRING_SCHEMA = table.freeze({
	_marker = SCHEMA_MARKER,
	_kind = "string",
	_tag = TAG_STRING,
	_minLength = nil,
	_maxLength = nil,
	_pattern = nil,
})

local COLOR3_SCHEMA = table.freeze({
	_marker = SCHEMA_MARKER,
	_kind = "Color3",
	_tag = TAG_COLOR3,
})

local VECTOR2_SCHEMA = table.freeze({
	_marker = SCHEMA_MARKER,
	_kind = "Vector2",
	_tag = TAG_VECTOR2,
})

local VECTOR3_SCHEMA = table.freeze({
	_marker = SCHEMA_MARKER,
	_kind = "Vector3",
	_tag = TAG_VECTOR3,
})

local UDIM_SCHEMA = table.freeze({
	_marker = SCHEMA_MARKER,
	_kind = "UDim",
	_tag = TAG_UDIM,
})

local UDIM2_SCHEMA = table.freeze({
	_marker = SCHEMA_MARKER,
	_kind = "UDim2",
	_tag = TAG_UDIM2,
})

local NUMBER_RANGE_SCHEMA = table.freeze({
	_marker = SCHEMA_MARKER,
	_kind = "NumberRange",
	_tag = TAG_NUMBER_RANGE,
})

function SchemaBuilder.boolean(): any
	return BOOLEAN_SCHEMA
end

function SchemaBuilder.number(opts: any?): any
	if opts == nil then
		return DEFAULT_NUMBER_SCHEMA
	end
	if type(opts) ~= "table" then
		error("Condere.S.number: options must be a table", 2)
	end
	local minVal = opts.min
	local maxVal = opts.max
	if minVal ~= nil and (type(minVal) ~= "number" or minVal ~= minVal) then
		error("Condere.S.number: min must be a non-NaN number", 2)
	end
	if maxVal ~= nil and (type(maxVal) ~= "number" or maxVal ~= maxVal) then
		error("Condere.S.number: max must be a non-NaN number", 2)
	end
	if minVal ~= nil and maxVal ~= nil and minVal > maxVal then
		error("Condere.S.number: min cannot be greater than max", 2)
	end
	local integer = opts.integer == true
	local finite = if opts.finite ~= nil then opts.finite == true else true
	return table.freeze({
		_marker = SCHEMA_MARKER,
		_kind = "number",
		_tag = TAG_NUMBER,
		_min = minVal,
		_max = maxVal,
		_integer = integer,
		_finite = finite,
	})
end

function SchemaBuilder.string(opts: any?): any
	if opts == nil then
		return DEFAULT_STRING_SCHEMA
	end
	if type(opts) ~= "table" then
		error("Condere.S.string: options must be a table", 2)
	end
	local minLength = opts.minLength
	local maxLength = opts.maxLength
	local pattern = opts.pattern
	if minLength ~= nil and not isNonNegativeInt(minLength) then
		error("Condere.S.string: minLength must be a non-negative integer", 2)
	end
	if maxLength ~= nil and not isNonNegativeInt(maxLength) then
		error("Condere.S.string: maxLength must be a non-negative integer", 2)
	end
	if minLength ~= nil and maxLength ~= nil and minLength > maxLength then
		error("Condere.S.string: minLength cannot be greater than maxLength", 2)
	end
	if pattern ~= nil then
		if type(pattern) ~= "string" then
			error("Condere.S.string: pattern must be a string", 2)
		end
		if not pcall(match, "", pattern) then
			error("Condere.S.string: invalid pattern", 2)
		end
	end
	return table.freeze({
		_marker = SCHEMA_MARKER,
		_kind = "string",
		_tag = TAG_STRING,
		_minLength = minLength,
		_maxLength = maxLength,
		_pattern = pattern,
	})
end

function SchemaBuilder.literal(...: any): any
	local count = select("#", ...)
	if count == 0 then
		error("Condere.S.literal: at least one literal value is required", 2)
	end
	local allowed: { [any]: boolean } = {}
	local labels = tcreate(count)
	for i = 1, count do
		local v = select(i, ...)
		local tv = type(v)
		if tv ~= "string" and tv ~= "number" and tv ~= "boolean" then
			error(`Condere.S.literal: literal #{i} must be string, number, or boolean, got {typeof(v)}`, 2)
		end
		if tv == "number" and v ~= v then
			error(`Condere.S.literal: literal #{i} cannot be NaN`, 2)
		end
		allowed[v] = true
		labels[i] = formatLiteral(v)
	end
	table.freeze(allowed)
	return table.freeze({
		_marker = SCHEMA_MARKER,
		_kind = "literal",
		_tag = TAG_LITERAL,
		_allowed = allowed,
		_label = concat(labels, ", "),
	})
end

function SchemaBuilder.optional(inner: any): any
	if not isSchemaInternal(inner) then
		error("Condere.S.optional: inner must be a Schema", 2)
	end
	return table.freeze({
		_marker = SCHEMA_MARKER,
		_kind = "optional",
		_tag = TAG_OPTIONAL,
		_inner = inner,
	})
end

function SchemaBuilder.default(inner: any, defaultValue: any): any
	if not isSchemaInternal(inner) then
		error("Condere.S.default: inner must be a Schema", 2)
	end
	return table.freeze({
		_marker = SCHEMA_MARKER,
		_kind = "default",
		_tag = TAG_DEFAULT,
		_inner = inner,
		_default = defaultValue,
		_isFactory = type(defaultValue) == "function",
	})
end

function SchemaBuilder.array(item: any, opts: any?): any
	if not isSchemaInternal(item) then
		error("Condere.S.array: item must be a Schema", 2)
	end
	local minLength: number? = nil
	local maxLength: number? = nil
	if opts ~= nil then
		if type(opts) ~= "table" then
			error("Condere.S.array: options must be a table", 2)
		end
		minLength = opts.minLength
		maxLength = opts.maxLength
		if minLength ~= nil and not isNonNegativeInt(minLength) then
			error("Condere.S.array: minLength must be a non-negative integer", 2)
		end
		if maxLength ~= nil and not isNonNegativeInt(maxLength) then
			error("Condere.S.array: maxLength must be a non-negative integer", 2)
		end
		if minLength ~= nil and maxLength ~= nil and minLength > maxLength then
			error("Condere.S.array: minLength cannot be greater than maxLength", 2)
		end
	end
	return table.freeze({
		_marker = SCHEMA_MARKER,
		_kind = "array",
		_tag = TAG_ARRAY,
		_item = item,
		_minLength = minLength,
		_maxLength = maxLength,
	})
end

function SchemaBuilder.record(valueSchema: any): any
	if not isSchemaInternal(valueSchema) then
		error("Condere.S.record: valueSchema must be a Schema", 2)
	end
	return table.freeze({
		_marker = SCHEMA_MARKER,
		_kind = "record",
		_tag = TAG_RECORD,
		_value = valueSchema,
	})
end

function SchemaBuilder.struct(fields: any, opts: any?): any
	if type(fields) ~= "table" then
		error("Condere.S.struct: fields must be a table", 2)
	end
	local strict = false
	if opts ~= nil then
		if type(opts) ~= "table" then
			error("Condere.S.struct: options must be a table", 2)
		end
		strict = opts.strict == true
	end
	local fieldNames: { string } = {}
	local fieldMap: { [string]: any } = {}
	for k, v in fields do
		if type(k) ~= "string" then
			error(`Condere.S.struct: field key must be a string, got {typeof(k)}`, 2)
		end
		if not isSchemaInternal(v) then
			error(`Condere.S.struct: field "{k}" must be a Schema`, 2)
		end
		tinsert(fieldNames, k)
		fieldMap[k] = v
	end
	tsort(fieldNames)
	local fieldCount = #fieldNames
	local fieldSchemas = tcreate(fieldCount)
	-- Results start as a copy of this, so they do not grow field by field. It holds only
	-- required fields: a slot for an absent optional one costs more than it saves.
	local blank: { [string]: any } = {}
	local required = 0
	for i = 1, fieldCount do
		local fieldSchema = fieldMap[fieldNames[i]]
		fieldSchemas[i] = fieldSchema
		if fieldSchema._tag ~= TAG_OPTIONAL then
			blank[fieldNames[i]] = false
			required += 1
		end
	end
	table.freeze(blank)
	table.freeze(fieldNames)
	table.freeze(fieldSchemas)
	table.freeze(fieldMap)
	return table.freeze({
		_marker = SCHEMA_MARKER,
		_kind = "struct",
		_tag = TAG_STRUCT,
		_fieldNames = fieldNames,
		_fieldSchemas = fieldSchemas,
		_fieldMap = fieldMap,
		_fieldCount = fieldCount,
		_strict = strict,
		_blank = if required >= 2 then blank else false,
	})
end

function SchemaBuilder.color3(): any
	return COLOR3_SCHEMA
end

function SchemaBuilder.vector2(): any
	return VECTOR2_SCHEMA
end

function SchemaBuilder.vector3(): any
	return VECTOR3_SCHEMA
end

function SchemaBuilder.udim(): any
	return UDIM_SCHEMA
end

function SchemaBuilder.udim2(): any
	return UDIM2_SCHEMA
end

function SchemaBuilder.numberRange(): any
	return NUMBER_RANGE_SCHEMA
end

function SchemaBuilder.enum(enumType: any): any
	if enumType == nil then
		error("Condere.S.enum: enumType is required", 2)
	end
	local okItems, items = pcall(function()
		return enumType:GetEnumItems()
	end)
	if not okItems or type(items) ~= "table" then
		error(`Condere.S.enum: expected a Roblox Enum, got {typeof(enumType)}`, 2)
	end
	local byName: { [string]: any } = {}
	local enumName = tostring(enumType)
	if sub(enumName, 1, 5) == "Enum." then
		enumName = sub(enumName, 6)
	end
	for i = 1, #items do
		local item = items[i]
		byName[item.Name] = item
	end
	if (enumName == "" or match(enumName, "^table:") ~= nil) and #items > 0 then
		local extracted = match(tostring(items[1]), "^Enum%.([^%.]+)%.")
		if extracted ~= nil then
			enumName = extracted
		end
	end
	table.freeze(byName)
	return table.freeze({
		_marker = SCHEMA_MARKER,
		_kind = "EnumItem",
		_tag = TAG_ENUM,
		_enumType = enumType,
		_enumName = enumName,
		_byName = byName,
	})
end

table.freeze(SchemaBuilder)
Condere.Schema = SchemaBuilder
Condere.S = SchemaBuilder

function Condere.isSchema(value: unknown): boolean
	return isSchemaInternal(value)
end

-- ============================================================================
-- Validation, Encoding, and Decoding Engine
-- ============================================================================

local validateNode: (schema: any, value: any, path: { any }, depth: number) -> (boolean, any)
local encodeNode: (schema: any, value: any, path: { any }, depth: number) -> (boolean, any)
local decodeNode: (schema: any, value: any, path: { any }, depth: number) -> (boolean, any)

local function checkNumber(schema: any, value: any, path: { any }, depth: number): (boolean, any)
	if type(value) ~= "number" then
		return fail(path, depth, "expected number, got " .. typeof(value))
	end
	if value ~= value then
		return fail(path, depth, "expected finite number, got NaN")
	end
	if schema._finite and (value == HUGE or value == -HUGE) then
		return fail(path, depth, "expected finite number, got " .. tostring(value))
	end
	if schema._integer and (value == HUGE or value == -HUGE or floor(value) ~= value) then
		return fail(path, depth, "expected integer, got " .. tostring(value))
	end
	local minVal = schema._min
	if minVal ~= nil and value < minVal then
		return fail(path, depth, "expected number >= " .. tostring(minVal) .. ", got " .. tostring(value))
	end
	local maxVal = schema._max
	if maxVal ~= nil and value > maxVal then
		return fail(path, depth, "expected number <= " .. tostring(maxVal) .. ", got " .. tostring(value))
	end
	return true, value
end

local function checkString(schema: any, value: any, path: { any }, depth: number): (boolean, any)
	if type(value) ~= "string" then
		return fail(path, depth, "expected string, got " .. typeof(value))
	end
	local len = #value
	local minLen = schema._minLength
	if minLen ~= nil and len < minLen then
		return fail(path, depth, "expected string length >= " .. tostring(minLen) .. ", got " .. tostring(len))
	end
	local maxLen = schema._maxLength
	if maxLen ~= nil and len > maxLen then
		return fail(path, depth, "expected string length <= " .. tostring(maxLen) .. ", got " .. tostring(len))
	end
	local pattern = schema._pattern
	if pattern ~= nil and match(value, pattern) == nil then
		return fail(path, depth, 'expected string matching pattern "' .. pattern .. '"')
	end
	return true, value
end

local function checkLiteral(schema: any, value: any, path: { any }, depth: number): (boolean, any)
	if value ~= nil and schema._allowed[value] == true then
		return true, value
	end
	return fail(path, depth, "expected one of " .. schema._label .. ", got " .. formatLiteral(value))
end

local function checkDenseArray(schema: any, value: any, path: { any }, depth: number): (boolean, any)
	if type(value) ~= "table" then
		return fail(path, depth, "expected array, got " .. typeof(value))
	end
	local n = #value
	local count = 0
	for k in value do
		if type(k) ~= "number" or k < 1 or k > n or floor(k) ~= k then
			return fail(path, depth, "expected dense array, found non-array key " .. tostring(k))
		end
		count += 1
	end
	if count ~= n then
		return fail(path, depth, "expected dense array, got sparse table")
	end
	local minLen = schema._minLength
	if minLen ~= nil and n < minLen then
		return fail(path, depth, "expected array length >= " .. tostring(minLen) .. ", got " .. tostring(n))
	end
	local maxLen = schema._maxLength
	if maxLen ~= nil and n > maxLen then
		return fail(path, depth, "expected array length <= " .. tostring(maxLen) .. ", got " .. tostring(n))
	end
	return true, n
end

local function checkStrictStructKeys(schema: any, value: any, path: { any }, depth: number): (boolean, string?)
	if not schema._strict then
		return true, nil
	end
	local fieldMap = schema._fieldMap
	local unknown: string? = nil
	for k in value do
		if fieldMap[k] == nil then
			local ks = tostring(k)
			if unknown == nil or ks < unknown then
				unknown = ks
			end
		end
	end
	if unknown ~= nil then
		path[depth + 1] = unknown
		local ok, err = fail(path, depth + 1, "unknown field")
		path[depth + 1] = nil
		return ok, err
	end
	return true, nil
end

validateNode = function(schema: any, value: any, path: { any }, depth: number): (boolean, any)
	local tag = schema._tag

	if tag == TAG_NUMBER then
		return checkNumber(schema, value, path, depth)
	elseif tag == TAG_STRING then
		return checkString(schema, value, path, depth)
	elseif tag == TAG_BOOLEAN then
		if type(value) ~= "boolean" then
			return fail(path, depth, "expected boolean, got " .. typeof(value))
		end
		return true, value
	elseif tag == TAG_STRUCT then
		if type(value) ~= "table" then
			return fail(path, depth, "expected struct, got " .. typeof(value))
		end
		if schema._strict then
			local strictOk, strictErr = checkStrictStructKeys(schema, value, path, depth)
			if not strictOk then
				return false, strictErr
			end
		end
		local fieldNames = schema._fieldNames
		local fieldSchemas = schema._fieldSchemas
		local fieldCount = schema._fieldCount
		local blank = schema._blank
		local out: { [string]: any } = if blank then table.clone(blank) else {}
		local nextDepth = depth + 1
		for i = 1, fieldCount do
			local key = fieldNames[i]
			path[nextDepth] = key
			local ok, res = validateNode(fieldSchemas[i], value[key], path, nextDepth)
			if not ok then
				path[nextDepth] = nil
				return false, res
			end
			if res ~= nil then
				out[key] = res
			elseif blank then
				-- A default can resolve to nil, which must not leave the placeholder.
				out[key] = nil
			end
		end
		path[nextDepth] = nil
		return true, out
	elseif tag == TAG_DEFAULT then
		if value == nil then
			local resolved = if schema._isFactory then schema._default() else schema._default
			return validateNode(schema._inner, resolved, path, depth)
		end
		return validateNode(schema._inner, value, path, depth)
	elseif tag == TAG_OPTIONAL then
		if value == nil then
			return true, nil
		end
		return validateNode(schema._inner, value, path, depth)
	elseif tag == TAG_ARRAY then
		local okLen, nOrErr = checkDenseArray(schema, value, path, depth)
		if not okLen then
			return false, nOrErr
		end
		local n = nOrErr :: number
		local itemSchema = schema._item
		local out = tcreate(n)
		local nextDepth = depth + 1
		for i = 1, n do
			path[nextDepth] = i
			local ok, res = validateNode(itemSchema, value[i], path, nextDepth)
			if not ok then
				path[nextDepth] = nil
				return false, res
			end
			out[i] = res
		end
		path[nextDepth] = nil
		return true, out
	elseif tag == TAG_LITERAL then
		return checkLiteral(schema, value, path, depth)
	elseif tag == TAG_RECORD then
		if type(value) ~= "table" then
			return fail(path, depth, "expected record, got " .. typeof(value))
		end
		local valSchema = schema._value
		local out: { [string]: any } = {}
		local nextDepth = depth + 1
		for k, v in value do
			if type(k) ~= "string" then
				path[nextDepth] = nil
				return fail(path, depth, "expected string key, got " .. typeof(k))
			end
			path[nextDepth] = k
			local ok, res = validateNode(valSchema, v, path, nextDepth)
			if not ok then
				path[nextDepth] = nil
				return false, res
			end
			out[k] = res
		end
		path[nextDepth] = nil
		return true, out
	elseif tag == TAG_COLOR3 then
		if typeof(value) ~= "Color3" then
			return fail(path, depth, "expected Color3, got " .. typeof(value))
		end
		if not (isFinite(value.R) and isFinite(value.G) and isFinite(value.B)) then
			return fail(path, depth, "expected Color3 with finite components")
		end
		return true, value
	elseif tag == TAG_VECTOR2 then
		if typeof(value) ~= "Vector2" then
			return fail(path, depth, "expected Vector2, got " .. typeof(value))
		end
		if not (isFinite(value.X) and isFinite(value.Y)) then
			return fail(path, depth, "expected Vector2 with finite components")
		end
		return true, value
	elseif tag == TAG_VECTOR3 then
		if typeof(value) ~= "Vector3" then
			return fail(path, depth, "expected Vector3, got " .. typeof(value))
		end
		if not (isFinite(value.X) and isFinite(value.Y) and isFinite(value.Z)) then
			return fail(path, depth, "expected Vector3 with finite components")
		end
		return true, value
	elseif tag == TAG_UDIM then
		if typeof(value) ~= "UDim" then
			return fail(path, depth, "expected UDim, got " .. typeof(value))
		end
		if not (isFinite(value.Scale) and isFinite(value.Offset)) then
			return fail(path, depth, "expected UDim with finite components")
		end
		return true, value
	elseif tag == TAG_UDIM2 then
		if typeof(value) ~= "UDim2" then
			return fail(path, depth, "expected UDim2, got " .. typeof(value))
		end
		local x, y = value.X, value.Y
		if not (isFinite(x.Scale) and isFinite(x.Offset) and isFinite(y.Scale) and isFinite(y.Offset)) then
			return fail(path, depth, "expected UDim2 with finite components")
		end
		return true, value
	elseif tag == TAG_NUMBER_RANGE then
		if typeof(value) ~= "NumberRange" then
			return fail(path, depth, "expected NumberRange, got " .. typeof(value))
		end
		if not (isFinite(value.Min) and isFinite(value.Max)) then
			return fail(path, depth, "expected NumberRange with finite components")
		end
		return true, value
	elseif tag == TAG_ENUM then
		if typeof(value) ~= "EnumItem" or value.EnumType ~= schema._enumType or schema._byName[value.Name] == nil then
			return fail(path, depth, "expected Enum." .. schema._enumName .. " item, got " .. typeof(value))
		end
		return true, value
	end

	return fail(path, depth, "unknown schema tag")
end

encodeNode = function(schema: any, value: any, path: { any }, depth: number): (boolean, any)
	local tag = schema._tag

	if tag == TAG_NUMBER then
		return checkNumber(schema, value, path, depth)
	elseif tag == TAG_STRING then
		return checkString(schema, value, path, depth)
	elseif tag == TAG_BOOLEAN then
		if type(value) ~= "boolean" then
			return fail(path, depth, "expected boolean, got " .. typeof(value))
		end
		return true, value
	elseif tag == TAG_STRUCT then
		if type(value) ~= "table" then
			return fail(path, depth, "expected struct, got " .. typeof(value))
		end
		if schema._strict then
			local strictOk, strictErr = checkStrictStructKeys(schema, value, path, depth)
			if not strictOk then
				return false, strictErr
			end
		end
		local fieldNames = schema._fieldNames
		local fieldSchemas = schema._fieldSchemas
		local fieldCount = schema._fieldCount
		local blank = schema._blank
		local out: { [string]: any } = if blank then table.clone(blank) else {}
		local nextDepth = depth + 1
		for i = 1, fieldCount do
			local key = fieldNames[i]
			path[nextDepth] = key
			local ok, res = encodeNode(fieldSchemas[i], value[key], path, nextDepth)
			if not ok then
				path[nextDepth] = nil
				return false, res
			end
			if res ~= nil then
				out[key] = res
			elseif blank then
				-- A default can resolve to nil, which must not leave the placeholder.
				out[key] = nil
			end
		end
		path[nextDepth] = nil
		return true, out
	elseif tag == TAG_DEFAULT then
		if value == nil then
			local resolved = if schema._isFactory then schema._default() else schema._default
			return encodeNode(schema._inner, resolved, path, depth)
		end
		return encodeNode(schema._inner, value, path, depth)
	elseif tag == TAG_OPTIONAL then
		if value == nil then
			return true, nil
		end
		return encodeNode(schema._inner, value, path, depth)
	elseif tag == TAG_ARRAY then
		local okLen, nOrErr = checkDenseArray(schema, value, path, depth)
		if not okLen then
			return false, nOrErr
		end
		local n = nOrErr :: number
		local itemSchema = schema._item
		local out = tcreate(n)
		local nextDepth = depth + 1
		for i = 1, n do
			path[nextDepth] = i
			local ok, res = encodeNode(itemSchema, value[i], path, nextDepth)
			if not ok then
				path[nextDepth] = nil
				return false, res
			end
			out[i] = res
		end
		path[nextDepth] = nil
		return true, out
	elseif tag == TAG_LITERAL then
		return checkLiteral(schema, value, path, depth)
	elseif tag == TAG_RECORD then
		if type(value) ~= "table" then
			return fail(path, depth, "expected record, got " .. typeof(value))
		end
		local valSchema = schema._value
		local out: { [string]: any } = {}
		local nextDepth = depth + 1
		for k, v in value do
			if type(k) ~= "string" then
				path[nextDepth] = nil
				return fail(path, depth, "expected string key, got " .. typeof(k))
			end
			path[nextDepth] = k
			local ok, res = encodeNode(valSchema, v, path, nextDepth)
			if not ok then
				path[nextDepth] = nil
				return false, res
			end
			out[k] = res
		end
		path[nextDepth] = nil
		return true, out
	elseif tag == TAG_COLOR3 then
		if typeof(value) ~= "Color3" then
			return fail(path, depth, "expected Color3, got " .. typeof(value))
		end
		local r, g, b = value.R, value.G, value.B
		if not (isFinite(r) and isFinite(g) and isFinite(b)) then
			return fail(path, depth, "expected Color3 with finite components")
		end
		return true, { __t = "Color3", r = r, g = g, b = b }
	elseif tag == TAG_VECTOR2 then
		if typeof(value) ~= "Vector2" then
			return fail(path, depth, "expected Vector2, got " .. typeof(value))
		end
		local x, y = value.X, value.Y
		if not (isFinite(x) and isFinite(y)) then
			return fail(path, depth, "expected Vector2 with finite components")
		end
		return true, { __t = "Vector2", x = x, y = y }
	elseif tag == TAG_VECTOR3 then
		if typeof(value) ~= "Vector3" then
			return fail(path, depth, "expected Vector3, got " .. typeof(value))
		end
		local x, y, z = value.X, value.Y, value.Z
		if not (isFinite(x) and isFinite(y) and isFinite(z)) then
			return fail(path, depth, "expected Vector3 with finite components")
		end
		return true, { __t = "Vector3", x = x, y = y, z = z }
	elseif tag == TAG_UDIM then
		if typeof(value) ~= "UDim" then
			return fail(path, depth, "expected UDim, got " .. typeof(value))
		end
		local s, o = value.Scale, value.Offset
		if not (isFinite(s) and isFinite(o)) then
			return fail(path, depth, "expected UDim with finite components")
		end
		return true, { __t = "UDim", s = s, o = o }
	elseif tag == TAG_UDIM2 then
		if typeof(value) ~= "UDim2" then
			return fail(path, depth, "expected UDim2, got " .. typeof(value))
		end
		local vx, vy = value.X, value.Y
		local xs, xo, ys, yo = vx.Scale, vx.Offset, vy.Scale, vy.Offset
		if not (isFinite(xs) and isFinite(xo) and isFinite(ys) and isFinite(yo)) then
			return fail(path, depth, "expected UDim2 with finite components")
		end
		return true, { __t = "UDim2", xs = xs, xo = xo, ys = ys, yo = yo }
	elseif tag == TAG_NUMBER_RANGE then
		if typeof(value) ~= "NumberRange" then
			return fail(path, depth, "expected NumberRange, got " .. typeof(value))
		end
		local minV, maxV = value.Min, value.Max
		if not (isFinite(minV) and isFinite(maxV)) then
			return fail(path, depth, "expected NumberRange with finite components")
		end
		return true, { __t = "NumberRange", min = minV, max = maxV }
	elseif tag == TAG_ENUM then
		if typeof(value) ~= "EnumItem" or value.EnumType ~= schema._enumType or schema._byName[value.Name] == nil then
			return fail(path, depth, "expected Enum." .. schema._enumName .. " item, got " .. typeof(value))
		end
		return true, { __t = "EnumItem", enum = schema._enumName, name = value.Name }
	end

	return fail(path, depth, "unknown schema tag")
end

decodeNode = function(schema: any, value: any, path: { any }, depth: number): (boolean, any)
	local tag = schema._tag

	if tag == TAG_NUMBER then
		return checkNumber(schema, value, path, depth)
	elseif tag == TAG_STRING then
		return checkString(schema, value, path, depth)
	elseif tag == TAG_BOOLEAN then
		if type(value) ~= "boolean" then
			return fail(path, depth, "expected boolean, got " .. typeof(value))
		end
		return true, value
	elseif tag == TAG_STRUCT then
		if type(value) ~= "table" then
			return fail(path, depth, "expected struct, got " .. typeof(value))
		end
		if schema._strict then
			local strictOk, strictErr = checkStrictStructKeys(schema, value, path, depth)
			if not strictOk then
				return false, strictErr
			end
		end
		local fieldNames = schema._fieldNames
		local fieldSchemas = schema._fieldSchemas
		local fieldCount = schema._fieldCount
		local blank = schema._blank
		local out: { [string]: any } = if blank then table.clone(blank) else {}
		local nextDepth = depth + 1
		for i = 1, fieldCount do
			local key = fieldNames[i]
			path[nextDepth] = key
			local ok, res = decodeNode(fieldSchemas[i], value[key], path, nextDepth)
			if not ok then
				path[nextDepth] = nil
				return false, res
			end
			if res ~= nil then
				out[key] = res
			elseif blank then
				-- A default can resolve to nil, which must not leave the placeholder.
				out[key] = nil
			end
		end
		path[nextDepth] = nil
		return true, out
	elseif tag == TAG_DEFAULT then
		if value == nil then
			-- Default values are live Luau/Roblox values, so validate them directly.
			local resolved = if schema._isFactory then schema._default() else schema._default
			return validateNode(schema._inner, resolved, path, depth)
		end
		return decodeNode(schema._inner, value, path, depth)
	elseif tag == TAG_OPTIONAL then
		if value == nil then
			return true, nil
		end
		return decodeNode(schema._inner, value, path, depth)
	elseif tag == TAG_ARRAY then
		local okLen, nOrErr = checkDenseArray(schema, value, path, depth)
		if not okLen then
			return false, nOrErr
		end
		local n = nOrErr :: number
		local itemSchema = schema._item
		local out = tcreate(n)
		local nextDepth = depth + 1
		for i = 1, n do
			path[nextDepth] = i
			local ok, res = decodeNode(itemSchema, value[i], path, nextDepth)
			if not ok then
				path[nextDepth] = nil
				return false, res
			end
			out[i] = res
		end
		path[nextDepth] = nil
		return true, out
	elseif tag == TAG_LITERAL then
		return checkLiteral(schema, value, path, depth)
	elseif tag == TAG_RECORD then
		if type(value) ~= "table" then
			return fail(path, depth, "expected record, got " .. typeof(value))
		end
		local valSchema = schema._value
		local out: { [string]: any } = {}
		local nextDepth = depth + 1
		for k, v in value do
			if type(k) ~= "string" then
				path[nextDepth] = nil
				return fail(path, depth, "expected string key, got " .. typeof(k))
			end
			path[nextDepth] = k
			local ok, res = decodeNode(valSchema, v, path, nextDepth)
			if not ok then
				path[nextDepth] = nil
				return false, res
			end
			out[k] = res
		end
		path[nextDepth] = nil
		return true, out
	elseif tag == TAG_COLOR3 then
		if typeof(value) == "Color3" then
			if not (isFinite(value.R) and isFinite(value.G) and isFinite(value.B)) then
				return fail(path, depth, "expected Color3 with finite components")
			end
			return true, value
		end
		if type(value) ~= "table" or value.__t ~= "Color3" then
			return fail(path, depth, "expected encoded Color3, got " .. typeof(value))
		end
		local r, g, b = value.r, value.g, value.b
		if not (isFinite(r) and isFinite(g) and isFinite(b)) then
			return fail(path, depth, "expected Color3 with finite r, g, b numbers")
		end
		local built = Color3.new(r, g, b)
		if not (isFinite(built.R) and isFinite(built.G) and isFinite(built.B)) then
			return fail(path, depth, "expected Color3 with finite components")
		end
		return true, built
	elseif tag == TAG_VECTOR2 then
		if typeof(value) == "Vector2" then
			if not (isFinite(value.X) and isFinite(value.Y)) then
				return fail(path, depth, "expected Vector2 with finite components")
			end
			return true, value
		end
		if type(value) ~= "table" or value.__t ~= "Vector2" then
			return fail(path, depth, "expected encoded Vector2, got " .. typeof(value))
		end
		local x, y = value.x, value.y
		if not (isFinite(x) and isFinite(y)) then
			return fail(path, depth, "expected Vector2 with finite x, y numbers")
		end
		local built = Vector2.new(x, y)
		if not (isFinite(built.X) and isFinite(built.Y)) then
			return fail(path, depth, "expected Vector2 with finite components")
		end
		return true, built
	elseif tag == TAG_VECTOR3 then
		if typeof(value) == "Vector3" then
			if not (isFinite(value.X) and isFinite(value.Y) and isFinite(value.Z)) then
				return fail(path, depth, "expected Vector3 with finite components")
			end
			return true, value
		end
		if type(value) ~= "table" or value.__t ~= "Vector3" then
			return fail(path, depth, "expected encoded Vector3, got " .. typeof(value))
		end
		local x, y, z = value.x, value.y, value.z
		if not (isFinite(x) and isFinite(y) and isFinite(z)) then
			return fail(path, depth, "expected Vector3 with finite x, y, z numbers")
		end
		local built = Vector3.new(x, y, z)
		if not (isFinite(built.X) and isFinite(built.Y) and isFinite(built.Z)) then
			return fail(path, depth, "expected Vector3 with finite components")
		end
		return true, built
	elseif tag == TAG_UDIM then
		if typeof(value) == "UDim" then
			if not (isFinite(value.Scale) and isFinite(value.Offset)) then
				return fail(path, depth, "expected UDim with finite components")
			end
			return true, value
		end
		if type(value) ~= "table" or value.__t ~= "UDim" then
			return fail(path, depth, "expected encoded UDim, got " .. typeof(value))
		end
		local s, o = value.s, value.o
		if not (isFinite(s) and isOffset(o)) then
			return fail(path, depth, "expected UDim with finite s and int32 o numbers")
		end
		local built = UDim.new(s, o)
		if not (isFinite(built.Scale) and isFinite(built.Offset)) then
			return fail(path, depth, "expected UDim with finite components")
		end
		return true, built
	elseif tag == TAG_UDIM2 then
		if typeof(value) == "UDim2" then
			local vx, vy = value.X, value.Y
			if not (isFinite(vx.Scale) and isFinite(vx.Offset) and isFinite(vy.Scale) and isFinite(vy.Offset)) then
				return fail(path, depth, "expected UDim2 with finite components")
			end
			return true, value
		end
		if type(value) ~= "table" or value.__t ~= "UDim2" then
			return fail(path, depth, "expected encoded UDim2, got " .. typeof(value))
		end
		local xs, xo, ys, yo = value.xs, value.xo, value.ys, value.yo
		if not (isFinite(xs) and isOffset(xo) and isFinite(ys) and isOffset(yo)) then
			return fail(path, depth, "expected UDim2 with finite xs, ys and int32 xo, yo numbers")
		end
		local built = UDim2.new(xs, xo, ys, yo)
		local vx, vy = built.X, built.Y
		if not (isFinite(vx.Scale) and isFinite(vx.Offset) and isFinite(vy.Scale) and isFinite(vy.Offset)) then
			return fail(path, depth, "expected UDim2 with finite components")
		end
		return true, built
	elseif tag == TAG_NUMBER_RANGE then
		if typeof(value) == "NumberRange" then
			if not (isFinite(value.Min) and isFinite(value.Max)) then
				return fail(path, depth, "expected NumberRange with finite components")
			end
			return true, value
		end
		if type(value) ~= "table" or value.__t ~= "NumberRange" then
			return fail(path, depth, "expected encoded NumberRange, got " .. typeof(value))
		end
		local minV, maxV = value.min, value.max
		if not (isFinite(minV) and isFinite(maxV)) then
			return fail(path, depth, "expected NumberRange with finite min, max numbers")
		end
		if minV > maxV then
			return fail(path, depth, "expected NumberRange with min <= max")
		end
		local built = NumberRange.new(minV, maxV)
		if not (isFinite(built.Min) and isFinite(built.Max)) then
			return fail(path, depth, "expected NumberRange with finite components")
		end
		return true, built
	elseif tag == TAG_ENUM then
		if typeof(value) == "EnumItem" and value.EnumType == schema._enumType and schema._byName[value.Name] ~= nil then
			return true, value
		end
		if type(value) ~= "table" or value.__t ~= "EnumItem" then
			return fail(path, depth, "expected encoded Enum." .. schema._enumName .. ", got " .. typeof(value))
		end
		local enumTag = value.enum
		if enumTag ~= nil and (type(enumTag) ~= "string" or enumTag ~= schema._enumName) then
			return fail(
				path,
				depth,
				"expected Enum." .. schema._enumName .. ", got Enum." .. tostring(enumTag)
			)
		end
		local name = value.name
		if type(name) ~= "string" then
			return fail(path, depth, "expected string name for Enum." .. schema._enumName)
		end
		local item = schema._byName[name]
		if item == nil then
			return fail(path, depth, "unknown Enum." .. schema._enumName .. ' item "' .. name .. '"')
		end
		return true, item
	end

	return fail(path, depth, "unknown schema tag")
end

function Condere.validate(schema: any, value: any): (boolean, any)
	if not isSchemaInternal(schema) then
		return false, "Condere.validate: expected a Schema"
	end
	local path = acquirePath()
	local ok, result = validateNode(schema, value, path, 0)
	releasePath(path)
	return ok, result
end

function Condere.encode(schema: any, value: any): (boolean, any)
	if not isSchemaInternal(schema) then
		return false, "Condere.encode: expected a Schema"
	end
	local path = acquirePath()
	local ok, result = encodeNode(schema, value, path, 0)
	releasePath(path)
	return ok, result
end

function Condere.decode(schema: any, raw: any): (boolean, any)
	if not isSchemaInternal(schema) then
		return false, "Condere.decode: expected a Schema"
	end
	local path = acquirePath()
	local ok, result = decodeNode(schema, raw, path, 0)
	releasePath(path)
	return ok, result
end

-- ============================================================================
-- JSON Serialization & Versioned Deserialization
-- ============================================================================

local cachedHttpCodec: any = nil

local function resolveJsonCodec(override: any?): any?
	if override ~= nil then
		return override
	end
	if cachedHttpCodec ~= nil then
		return cachedHttpCodec
	end
	local ok, httpService = pcall(function()
		return game:GetService("HttpService")
	end)
	if ok and httpService ~= nil then
		local codec = {
			Encode = function(val: any): string
				return httpService:JSONEncode(val)
			end,
			Decode = function(str: string): any
				return httpService:JSONDecode(str)
			end,
		}
		cachedHttpCodec = codec
		return codec
	end
	return nil
end

function Condere.serialize(schema: any, value: any, version: number?, json: any?): (boolean, string)
	if not isSchemaInternal(schema) then
		return false, "Condere.serialize: expected a Schema"
	end
	local ver = if version ~= nil then version else 1
	if not isPositiveInt(ver) then
		return false, "Condere.serialize: version must be an integer >= 1"
	end
	local codec = resolveJsonCodec(json)
	if codec == nil then
		return false, "Condere.serialize: HttpService is unavailable and no json codec was provided"
	end
	local ok, encoded = Condere.encode(schema, value)
	if not ok then
		return false, encoded
	end
	local envelope = {
		v = ver,
		data = encoded,
	}
	local encOk, jsonStr = pcall(codec.Encode, envelope)
	if not encOk or type(jsonStr) ~= "string" then
		return false, "JSON encode failed: " .. tostring(jsonStr)
	end
	return true, jsonStr
end

function Condere.deserialize(schema: any, jsonStr: string, options: any?): (boolean, any)
	if not isSchemaInternal(schema) then
		return false, "Condere.deserialize: expected a Schema"
	end
	if type(jsonStr) ~= "string" then
		return false, "expected JSON string, got " .. typeof(jsonStr)
	end
	if options ~= nil and type(options) ~= "table" then
		return false, "Condere.deserialize: options must be a table"
	end
	local codec = resolveJsonCodec(if options ~= nil then options.json else nil)
	if codec == nil then
		return false, "Condere.deserialize: HttpService is unavailable and no json codec was provided"
	end
	local decOk, parsed = pcall(codec.Decode, jsonStr)
	if not decOk then
		return false, "invalid JSON: " .. tostring(parsed)
	end

	local savedVersion = 1
	local rawData: any = parsed
	if type(parsed) == "table" and parsed.v ~= nil then
		local isEnvelope = parsed.data ~= nil
		if not isEnvelope then
			isEnvelope = true
			for k in parsed do
				if k ~= "v" then
					isEnvelope = false
					break
				end
			end
		end
		if isEnvelope then
			local v = parsed.v
			if not isNonNegativeInt(v) or v > MAX_SAFE_INT then
				return false, "invalid envelope version: " .. tostring(v)
			end
			savedVersion = v
			rawData = parsed.data
		end
	end

	local targetVersion = if options ~= nil then options.version else nil
	local migrations = if options ~= nil then options.migrations else nil
	if targetVersion ~= nil then
		if not isPositiveInt(targetVersion) then
			return false, "Condere.deserialize: target version must be an integer >= 1"
		end
		if savedVersion > targetVersion then
			return false, format("saved version %.0f is newer than current version %.0f", savedVersion, targetVersion)
		end
		if savedVersion < targetVersion and migrations ~= nil then
			-- Sorting the keys keeps a huge gap from looping over every version. It cannot see
			-- migrations supplied through a metatable, so those always use the loop.
			if targetVersion - savedVersion <= 64 or getmetatable(migrations) ~= nil then
				for nextV = savedVersion + 1, targetVersion do
					local migrate = migrations[nextV]
					if migrate ~= nil then
						local migOk, migrated = pcall(migrate, rawData)
						if not migOk then
							return false, format("migration to v%.0f failed: %s", nextV, tostring(migrated))
						end
						if migrated == nil then
							return false, format("migration to v%.0f returned nil", nextV)
						end
						rawData = migrated
					end
				end
			else
				local steps: { number } = {}
				for k in migrations do
					if isPositiveInt(k) and k > savedVersion and k <= targetVersion then
						tinsert(steps, k)
					end
				end
				tsort(steps)
				for i = 1, #steps do
					local nextV = steps[i]
					local migrate = migrations[nextV]
					local migOk, migrated = pcall(migrate, rawData)
					if not migOk then
						return false, format("migration to v%.0f failed: %s", nextV, tostring(migrated))
					end
					if migrated == nil then
						return false, format("migration to v%.0f returned nil", nextV)
					end
					rawData = migrated
				end
			end
		end
	end

	return Condere.decode(schema, rawData)
end

-- ============================================================================
-- Versioned Config Store
-- ============================================================================

local function createMemoryStorage(): any
	local entries: { [string]: string } = {}
	return {
		Read = function(key: string): string?
			return entries[key]
		end,
		Write = function(key: string, value: string)
			entries[key] = value
		end,
		Delete = function(key: string)
			entries[key] = nil
		end,
		List = function(prefix: string): { string }
			local found: { string } = {}
			local prefixLen = #prefix
			for key in entries do
				if prefixLen == 0 or sub(key, 1, prefixLen) == prefix then
					tinsert(found, key)
				end
			end
			tsort(found)
			return found
		end,
	}
end

local StoreMethods = {}
StoreMethods.__index = StoreMethods

local function storageKey(store: any, slot: string?): (string, string)
	local slotName = if slot ~= nil then slot else "default"
	local prefix = store._prefix
	if prefix == "" then
		return slotName, slotName
	end
	return prefix .. slotName, slotName
end

local function buildDefaults(store: any): (boolean, any)
	local raw = if store._defaultsIsFactory then store._defaults() else store._defaults
	local ok, validated = Condere.validate(store._schema, raw)
	if not ok then
		return false, "Condere store: invalid defaults: " .. tostring(validated)
	end
	return true, validated
end

function StoreMethods:Get(): any
	return self._state
end

function StoreMethods:Set(value: any): (boolean, string?)
	local ok, validated = Condere.validate(self._schema, value)
	if not ok then
		return false, validated
	end
	self._state = validated
	return true, nil
end

function StoreMethods:Patch(partial: any): (boolean, string?)
	if type(partial) ~= "table" then
		return false, "expected table for Patch, got " .. typeof(partial)
	end
	if unwrapStruct(self._schema) == nil then
		return false, "Condere store: Patch requires a struct schema"
	end
	local merged = mergeStructPatch(self._schema, self._state, partial)
	local ok, validated = Condere.validate(self._schema, merged)
	if not ok then
		return false, validated
	end
	self._state = validated
	return true, nil
end

function StoreMethods:Reset(): any
	local ok, fresh = buildDefaults(self)
	if not ok then
		error(fresh, 2)
	end
	self._state = fresh
	return fresh
end

function StoreMethods:Snapshot(): any
	return deepClone(self._state)
end

function StoreMethods:Serialize(): (boolean, string)
	return Condere.serialize(self._schema, self._state, self._version, self._json)
end

function StoreMethods:Deserialize(jsonStr: string): (boolean, string?)
	local ok, decoded = Condere.deserialize(self._schema, jsonStr, self._deserializeOptions)
	if not ok then
		return false, decoded
	end
	self._state = decoded
	return true, nil
end

function StoreMethods:Save(slot: string?): (boolean, string?)
	if slot ~= nil and type(slot) ~= "string" then
		return false, "slot must be a string"
	end
	local ok, payload = self:Serialize()
	if not ok then
		return false, payload
	end
	local key = storageKey(self, slot)
	local writeOk, err = pcall(self._storage.Write, key, payload)
	if not writeOk then
		return false, "storage write failed: " .. tostring(err)
	end
	return true, nil
end

function StoreMethods:Load(slot: string?): (boolean, string?)
	if slot ~= nil and type(slot) ~= "string" then
		return false, "slot must be a string"
	end
	local key, slotName = storageKey(self, slot)
	local readOk, payload = pcall(self._storage.Read, key)
	if not readOk then
		return false, "storage read failed: " .. tostring(payload)
	end
	if payload == nil then
		return false, "slot not found: " .. slotName
	end
	if type(payload) ~= "string" then
		return false, "storage returned non-string payload: " .. typeof(payload)
	end
	return self:Deserialize(payload)
end

function StoreMethods:Delete(slot: string?): (boolean, string?)
	if slot ~= nil and type(slot) ~= "string" then
		return false, "slot must be a string"
	end
	local deleteFn = self._storage.Delete
	if deleteFn == nil then
		return false, "storage adapter does not implement Delete"
	end
	local key = storageKey(self, slot)
	local ok, err = pcall(deleteFn, key)
	if not ok then
		return false, "storage delete failed: " .. tostring(err)
	end
	return true, nil
end

function StoreMethods:List(): { string }
	local listFn = self._storage.List
	if listFn == nil then
		return {}
	end
	local prefix = self._prefix
	local ok, rawKeys = pcall(listFn, prefix)
	if not ok or type(rawKeys) ~= "table" then
		return {}
	end
	local prefixLen = #prefix
	local slots = tcreate(#rawKeys)
	for i = 1, #rawKeys do
		local key = rawKeys[i]
		if type(key) == "string" then
			if prefixLen > 0 and sub(key, 1, prefixLen) == prefix then
				tinsert(slots, sub(key, prefixLen + 1))
			else
				tinsert(slots, key)
			end
		end
	end
	return slots
end

function Condere.newStore(options: any): any
	if type(options) ~= "table" then
		error("Condere.newStore: options must be a table", 2)
	end
	local schema = options.schema
	if not isSchemaInternal(schema) then
		error("Condere.newStore: options.schema must be a Schema", 2)
	end
	local defaults = options.defaults
	if defaults == nil and schema._tag ~= TAG_OPTIONAL and schema._tag ~= TAG_DEFAULT then
		error("Condere.newStore: options.defaults is required", 2)
	end
	local version = if options.version ~= nil then options.version else 1
	if not isPositiveInt(version) then
		error("Condere.newStore: options.version must be an integer >= 1", 2)
	end
	local prefix = if options.prefix ~= nil then options.prefix else ""
	if type(prefix) ~= "string" then
		error("Condere.newStore: options.prefix must be a string", 2)
	end
	local migrations = options.migrations
	if migrations ~= nil then
		if type(migrations) ~= "table" then
			error("Condere.newStore: options.migrations must be a table", 2)
		end
		for k, fn in migrations do
			if not isPositiveInt(k) then
				error(`Condere.newStore: migration key must be an integer >= 1, got {tostring(k)}`, 2)
			end
			if type(fn) ~= "function" then
				error(`Condere.newStore: migration[{k}] must be a function`, 2)
			end
		end
	end
	local storage = options.storage
	if storage ~= nil then
		if type(storage) ~= "table" or type(storage.Read) ~= "function" or type(storage.Write) ~= "function" then
			error("Condere.newStore: options.storage must provide Read and Write functions", 2)
		end
		if storage.Delete ~= nil and type(storage.Delete) ~= "function" then
			error("Condere.newStore: options.storage.Delete must be a function", 2)
		end
		if storage.List ~= nil and type(storage.List) ~= "function" then
			error("Condere.newStore: options.storage.List must be a function", 2)
		end
	else
		storage = createMemoryStorage()
	end
	local json = options.json
	if json ~= nil then
		if type(json) ~= "table" or type(json.Encode) ~= "function" or type(json.Decode) ~= "function" then
			error("Condere.newStore: options.json must provide Encode and Decode functions", 2)
		end
	end

	local store = setmetatable({
		_schema = schema,
		_defaults = defaults,
		_defaultsIsFactory = type(defaults) == "function",
		_version = version,
		_migrations = migrations,
		_prefix = prefix,
		_storage = storage,
		_json = json,
		_deserializeOptions = {
			version = version,
			migrations = migrations,
			json = json,
		},
		_state = nil :: any,
	}, StoreMethods)

	local ok, initial = buildDefaults(store)
	if not ok then
		error(initial, 2)
	end
	store._state = initial
	return store
end

-- ============================================================================
-- Exported Types
-- ============================================================================

export type LiteralValue = string | number | boolean

export type NumberOptions = {
	min: number?,
	max: number?,
	integer: boolean?,
	finite: boolean?,
}

export type StringOptions = {
	minLength: number?,
	maxLength: number?,
	pattern: string?,
}

export type ArrayOptions = {
	minLength: number?,
	maxLength: number?,
}

export type StructOptions = {
	strict: boolean?,
}

export type Schema<T = any> = {
	_kind: string,
	_type: T,
}

export type JsonCodec = {
	Encode: (value: any) -> string,
	Decode: (payload: string) -> any,
}

export type StorageAdapter = {
	Read: (key: string) -> string?,
	Write: (key: string, value: string) -> (),
	Delete: ((key: string) -> ())?,
	List: ((prefix: string) -> { string })?,
}

export type Migration = (raw: any) -> any

export type DeserializeOptions = {
	version: number?,
	migrations: { [number]: Migration }?,
	json: JsonCodec?,
}

export type StoreOptions<T> = {
	schema: Schema<T>,
	defaults: T | () -> T,
	version: number?,
	migrations: { [number]: Migration }?,
	prefix: string?,
	storage: StorageAdapter?,
	json: JsonCodec?,
}

export type Store<T> = {
	Get: (self: Store<T>) -> T,
	Set: (self: Store<T>, value: T) -> (boolean, string?),
	Patch: (self: Store<T>, partial: { [string]: any }) -> (boolean, string?),
	Reset: (self: Store<T>) -> T,
	Snapshot: (self: Store<T>) -> T,
	Serialize: (self: Store<T>) -> (boolean, string),
	Deserialize: (self: Store<T>, json: string) -> (boolean, string?),
	Save: (self: Store<T>, slot: string?) -> (boolean, string?),
	Load: (self: Store<T>, slot: string?) -> (boolean, string?),
	Delete: (self: Store<T>, slot: string?) -> (boolean, string?),
	List: (self: Store<T>) -> { string },
}

export type SchemaBuilders = {
	boolean: () -> Schema<boolean>,
	number: (opts: NumberOptions?) -> Schema<number>,
	string: (opts: StringOptions?) -> Schema<string>,
	literal: (...LiteralValue) -> Schema<any>,
	optional: <T>(inner: Schema<T>) -> Schema<T?>,
	default: <T>(inner: Schema<T>, defaultValue: T | () -> T) -> Schema<T>,
	array: <T>(item: Schema<T>, opts: ArrayOptions?) -> Schema<{ T }>,
	record: <V>(valueSchema: Schema<V>) -> Schema<{ [string]: V }>,
	struct: (fields: { [string]: Schema<any> }, opts: StructOptions?) -> Schema<any>,
	color3: () -> Schema<Color3>,
	vector2: () -> Schema<Vector2>,
	vector3: () -> Schema<Vector3>,
	udim: () -> Schema<UDim>,
	udim2: () -> Schema<UDim2>,
	numberRange: () -> Schema<NumberRange>,
	enum: (enumType: Enum) -> Schema<EnumItem>,
}

export type Condere = {
	VERSION: string,
	Schema: SchemaBuilders,
	S: SchemaBuilders,
	isSchema: (value: unknown) -> boolean,
	validate: <T>(schema: Schema<T>, value: any) -> (boolean, T | string),
	encode: <T>(schema: Schema<T>, value: T) -> (boolean, any),
	decode: <T>(schema: Schema<T>, raw: any) -> (boolean, T | string),
	serialize: <T>(schema: Schema<T>, value: T, version: number?, json: JsonCodec?) -> (boolean, string),
	deserialize: <T>(schema: Schema<T>, json: string, options: DeserializeOptions?) -> (boolean, T | string),
	newStore: <T>(options: StoreOptions<T>) -> Store<T>,
}

return (Condere :: any) :: Condere
