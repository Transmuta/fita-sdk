// A route that throws: Nitro answers 500, and fitaNitro sends the error once, as the session's user.
const run = process.env.FITA_RELEASE ?? '';

export default defineEventHandler(() => {
	throw new Error(`route crashed ${run}`);
});
