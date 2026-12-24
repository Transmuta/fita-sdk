// The app's instrumentation, as a customer writes it (and as @fita-sh/node/next documents): the SDK from the
// environment (FITA_KEY, FITA_HOST, FITA_SERVICE, FITA_RELEASE), on Node only, and the server's errors through
// onRequestError.
export async function register() {
	if (process.env.NEXT_RUNTIME !== 'nodejs') return;
	const { fita } = await import('@fita-sh/node');
	const { expect } = await import('./lib/problems.js');
	fita.init();
	expect('flag before the rules', fita.flag('new-checkout', false), false);
	expect('ready', await fita.ready(5000), true);
}

export async function onRequestError(...args) {
	if (process.env.NEXT_RUNTIME === 'nodejs')
		(await import('@fita-sh/node/next')).onRequestError(...args);
}
