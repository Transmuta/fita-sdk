// What came out different from the expected, read by the driver at the end (/v1/problems). It lives in globalThis:
// Next bundles this file into each route, and the routes must share one list.
const KEY = Symbol.for('fita.sh/e2e/problems');
export const problems = (globalThis[KEY] ??= []);

export function expect(what, got, want) {
	if (got !== want)
		problems.push(`${what}: got ${JSON.stringify(got)}, expected ${JSON.stringify(want)}`);
}
