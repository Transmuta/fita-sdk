// The app that breaks: an error escapes outside any request, and the process ends as it would without the SDK.
const run = process.env.FITA_RELEASE ?? '';

export function GET() {
	setTimeout(() => {
		throw new Error(`unhandled crash ${run}`);
	}, 50);
	return new Response('');
}
