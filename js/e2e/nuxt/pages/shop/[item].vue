<!--
	A page that breaks in the browser, on a navigation: Vue catches it and Nuxt shows its error page, and the plugin
	sends it once, with the route (/shop/:item) and not the item in the address. A missing item is the app's 404: an
	answer, which stays out.
-->
<script setup>
const route = useRoute();
const { fitaRelease } = useRuntimeConfig().public;
if (import.meta.client) {
	if (route.params.item === 'missing')
		throw createError({ statusCode: 404, statusMessage: 'No such item', fatal: true });
	throw new Error(`client crashed ${fitaRelease}`);
}
</script>

<template>
	<p>The item.</p>
</template>
