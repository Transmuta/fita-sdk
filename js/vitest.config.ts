import { defineConfig } from 'vitest/config';

export default defineConfig({
	test: {
		include: ['packages/*/test/**/*.test.ts'],
		globalSetup: ['./vitest.setup.ts'],
		coverage: {
			provider: 'v8',
			reporter: ['text', 'json-summary'],
			include: ['packages/*/src/**/*.ts'],
			exclude: [
				// they only run with `node --import`, in another process, from the built package: process.test.ts and
				// tracing.test.ts are what check them
				'packages/{node,node-tracing}/src/register.ts'
			],
			// each package's floor: the measurement from when it was set, rounded down
			thresholds: {
				'packages/browser/src/**': { lines: 99 },
				'packages/browser-replay/src/**': { lines: 99 },
				'packages/edge/src/**': { lines: 95 },
				'packages/node/src/**': { lines: 97 },
				'packages/node-tracing/src/**': { lines: 96 },
				'packages/react-native/src/**': { lines: 98 },
				'packages/react-native-replay/src/**': { lines: 99 },
				'packages/shared/src/**': { lines: 99 },
				'packages/tag/src/**': { lines: 100 }
			}
		}
	}
});
