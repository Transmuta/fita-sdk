// The item's page: the order renders a part that breaks in the browser (broken.js); a missing item is the app's
// notFound(), an answer.
import { notFound } from 'next/navigation';

import { Broken } from './broken.jsx';

export default async function Item({ params }) {
	const { item } = await params;
	if (item === 'missing') notFound();
	return <Broken />;
}
