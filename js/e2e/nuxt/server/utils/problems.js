// What came out different from the expected, read by the driver at the end (/v1/problems).
export const problems = [];

export function expect(what, got, want) {
	if (got !== want)
		problems.push(`${what}: got ${JSON.stringify(got)}, expected ${JSON.stringify(want)}`);
}
