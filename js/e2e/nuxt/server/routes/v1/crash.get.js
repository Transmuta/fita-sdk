// The app that breaks: an error escapes outside any request. Nitro traps it and keeps serving, as it does without the
// SDK; the SDK sends it.
const run = process.env.FITA_RELEASE ?? '';

export default defineEventHandler(() => {
	setTimeout(() => {
		throw new Error(`unhandled crash ${run}`);
	}, 50);
	return '';
});
