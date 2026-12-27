// Everything on the site that is specific to this library.
// Benchmark ids match the first column of the table in docs/DESIGN.md.
export const LIBRARY = {
	id: 'condere',
	name: 'Condere',
	title: 'Validated config for Roblox',
	description: 'Strictly validated config for Roblox and Luau: schemas, lossless JSON for Roblox types and migrations.',
	summary:
		'Condere is a config library for Roblox. Describe your data once, then save, load and upgrade it knowing that bad values are refused with the exact path that failed.',
	gettingStarted: 'Install Condere, describe your settings, and save them safely.',
	design: 'How validation, encoding and migrations work, and the saved format.',
	tabs: ['Settings store', 'Codecs'],
	readings: [
		{ label: 'Validate a struct', benchmark: 'validate_flat_struct' },
		{ label: 'Patch a store', benchmark: 'store_patch_nested' },
		{ label: 'JSON round trip', benchmark: 'serialize_deserialize_json' },
	],
	benchmarks: {
		validate_flat_struct: 'Validate: flat struct',
		validate_nested_config: 'Validate: nested config',
		encode_roblox_types: 'Encode Roblox types',
		decode_roblox_types: 'Decode Roblox types',
		roundtrip_encode_decode: 'Encode + decode',
		serialize_deserialize_json: 'To JSON and back',
		store_patch_nested: 'Store: patch',
		store_migrate_v1_to_v3: 'Store: migrate v1 to v3',
	},
	capabilitiesTitle: 'What Condere protects',
	capabilities: [
		{
			title: 'Errors that name the field',
			text: 'A failure says where and why, such as audio.volume: expected number <= 1, got 1.5. It comes back as a result, so one bad value cannot crash a script.',
		},
		{
			title: 'Roblox types in JSON',
			text: 'Color3, vectors, UDims, NumberRange and enum items are saved at full precision and come back as the same types.',
		},
		{
			title: 'All or nothing',
			text: 'A failed change, load or migration leaves the store exactly as it was.',
		},
		{
			title: 'Old saves keep working',
			text: 'Each save carries a version. Loading runs your migrations in order, then checks the result. Data from a newer version is refused, not guessed at.',
		},
	],
};

export const ECOSYSTEM = [
	{ id: 'celer', name: 'Celer', role: 'Networking' },
	{ id: 'nuntiare', name: 'Nuntiare', role: 'Signals' },
	{ id: 'purgare', name: 'Purgare', role: 'Cleanup' },
	{ id: 'servare', name: 'Servare', role: 'Collections' },
	{ id: 'indicare', name: 'Indicare', role: 'Mouse' },
	{ id: 'fluere', name: 'Fluere', role: 'Reactive state' },
	{ id: 'movere', name: 'Movere', role: 'Animation' },
	{ id: 'premere', name: 'Premere', role: 'Input' },
	{ id: 'volvere', name: 'Volvere', role: 'Virtual lists' },
	{ id: 'tingere', name: 'Tingere', role: 'Color' },
	{ id: 'condere', name: 'Condere', role: 'Config' },
];
