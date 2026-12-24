'use client';
// A part that breaks only in the browser, after the server rendered it: React hands it to the nearest error
// boundary (error.js), which sends it.
import { useEffect, useState } from 'react';

export function Broken() {
	const [mounted, setMounted] = useState(false);
	useEffect(() => setMounted(true), []);
	if (mounted) throw new Error(`client crashed ${process.env.NEXT_PUBLIC_FITA_RELEASE ?? ''}`);
	return <p>The item.</p>;
}
