// A SvelteKit app's `src/app.d.ts`, for the type tests: the user its own `handle` puts in `locals`, and a field of its
// own in the error page's `App.Error`.
declare namespace App {
	interface Error {
		message: string;
		ref?: string;
	}
	interface Locals {
		user?: { id: string; name?: string };
	}
}
