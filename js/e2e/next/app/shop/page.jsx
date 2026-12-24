// The shop: each link is a navigation in the browser, whose page renders there (shop/[item]/page.js).
import Link from 'next/link';

export default function Shop() {
	return (
		<>
			<Link href="/shop/88231" prefetch={false}>
				The order
			</Link>
			<Link href="/shop/missing" prefetch={false}>
				A missing item
			</Link>
		</>
	);
}
