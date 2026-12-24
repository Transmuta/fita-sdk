<!-- The shop: each link is a navigation in the browser, whose page runs there (shop/[item].vue). -->
<template>
	<NuxtLink to="/shop/88231" :prefetch="false">The order</NuxtLink>
	<NuxtLink to="/shop/missing" :prefetch="false">A missing item</NuxtLink>
</template>
