// The checks and saved format of the schema shown in the demo:
//   S.struct({
//     accent = S.color3(),
//     audio = S.struct({ volume = S.number({ min = 0, max = 1 }) }),
//     theme = S.literal("Light", "Dark"),
//   })
export interface Settings {
	accent: string;
	volume: number | null;
	theme: string;
}

export type Result = { ok: true; json: string } | { ok: false; error: string };

export function serialize({ accent, volume, theme }: Settings): Result {
	const fail = (error: string): Result => ({ ok: false, error });
	if (volume === null) return fail('audio.volume: expected number, got nil');
	if (volume < 0) return fail(`audio.volume: expected number >= 0, got ${volume}`);
	if (volume > 1) return fail(`audio.volume: expected number <= 1, got ${volume}`);
	if (theme !== 'Light' && theme !== 'Dark') return fail(`theme: expected one of "Light", "Dark", got "${theme}"`);
	const n = parseInt(accent.slice(1), 16);
	// Color3 stores 32-bit floats.
	const channel = (shift: number) => Math.fround(((n >> shift) & 255) / 255);
	const data = {
		accent: { __t: 'Color3', r: channel(16), g: channel(8), b: channel(0) },
		audio: { volume },
		theme,
	};
	return { ok: true, json: JSON.stringify({ v: 1, data }, null, 2) };
}
