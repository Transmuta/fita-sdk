// The app's session: the user's id in a cookie. Next has no hook around every request, so each route runs as its user
// with withUser, as the Node README shows.
import { cookies } from 'next/headers';

export async function userId() {
	return (await cookies()).get('session')?.value;
}
