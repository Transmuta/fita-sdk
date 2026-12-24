'use client';
// The browser SDK, with the project's public key and host from the build's environment (NEXT_PUBLIC_FITA_KEY,
// NEXT_PUBLIC_FITA_HOST, NEXT_PUBLIC_FITA_RELEASE, set by e2e/next.sh): the public key, never the secret one.
import { fita } from '@fita-sh/browser';

if (typeof window !== 'undefined')
	fita.init({
		key: process.env.NEXT_PUBLIC_FITA_KEY ?? '',
		host: process.env.NEXT_PUBLIC_FITA_HOST,
		release: process.env.NEXT_PUBLIC_FITA_RELEASE,
		service: 'scenario-browser',
		vitals: false
	});

export function Fita() {
	return null;
}
