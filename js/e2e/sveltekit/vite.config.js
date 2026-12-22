import adapter from '@sveltejs/adapter-node';
import { sveltekit } from '@sveltejs/kit/vite';
import { defineConfig } from 'vite';

export default defineConfig({
	plugins: [
		sveltekit({
			adapter: adapter(),
			// SvelteKit's own OpenTelemetry spans (handle, load, +server), which @fita-sh/node-tracing delivers
			tracing: { server: true }
		})
	]
});
