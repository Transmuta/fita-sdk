// The app that breaks: an error escapes outside any request. Next logs it and keeps serving, as it does without the
// SDK; the SDK sends it.
const run = process.env.FITA_RELEASE ?? '';

export function GET() {
	setTimeout(() => {
		throw new Error(`unhandled crash ${run}`);
	}, 50);
	return new Response('');
}
