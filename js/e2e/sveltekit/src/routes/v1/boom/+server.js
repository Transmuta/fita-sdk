// A route that throws: SvelteKit answers 500, and fitaHandleError sends the error once, as the session's user.
const run = process.env.FITA_RELEASE ?? '';

export function GET() {
	throw new Error(`route crashed ${run}`);
}
