'use client';
// The route's error boundary, as a customer writes it: the error React caught goes to Fita with the route's
// template.
import { useEffect } from 'react';
import { fita } from '@fita-sh/browser';
import { captureBoundaryError } from '@fita-sh/browser/next';

export default function ItemError({ error }) {
	useEffect(() => captureBoundaryError(fita, error, { route: '/shop/[item]' }), [error]);
	return <h1 id="error">500 Something broke</h1>;
}
