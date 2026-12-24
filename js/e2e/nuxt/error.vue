<!-- What Nuxt shows when a page breaks. -->
<script setup>
defineProps({ error: { type: Object, required: true } });
</script>

<template>
	<h1 id="error">{{ error.statusCode }} {{ error.statusMessage || error.message }}</h1>
</template>
