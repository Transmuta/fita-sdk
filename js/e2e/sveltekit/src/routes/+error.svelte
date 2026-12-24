<!-- What SvelteKit shows when a page breaks: the message the app's handleError returned. -->
<script>
	import { page } from '$app/state';
</script>

<h1 id="error">{page.status} {page.error?.message}</h1>
