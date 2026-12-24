// The Nuxt app of the end-to-end scenario (e2e/README.md), built for Node (Nitro's node-server). What the page reads
// from the server's environment is its runtime config (NUXT_PUBLIC_FITA_KEY, NUXT_PUBLIC_FITA_HOST,
// NUXT_PUBLIC_FITA_RELEASE), set by the driver: the public key, never the secret one.
export default defineNuxtConfig({
	compatibilityDate: '2026-11-01',
	devtools: { enabled: false },
	telemetry: false,
	runtimeConfig: { public: { fitaKey: '', fitaHost: '', fitaRelease: '' } }
});
