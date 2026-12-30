// The linter: ESLint's recommended rules and typescript-eslint's **with types**, which find the forgotten promise and
// the `any` that leaked from a response. Formatting is prettier's. The tools live in packages/lint.
import { defineConfig, js, ts } from './packages/lint/index.js';

export default defineConfig(
	{
		ignores: [
			'**/dist/**',
			'**/coverage/**',
			'**/generated/**',
			'packages/react-native/{android,ios,e2e}/**',
			'packages/react-native-replay/android/**',
			// what the framework apps of the end-to-end scenario build
			'e2e/*/{build,.svelte-kit,.next,.nuxt,.output}/**'
		]
	},
	js.configs.recommended,
	{
		files: ['packages/*/{src,test}/**/*.ts'],
		extends: [ts.configs.recommendedTypeChecked],
		languageOptions: {
			parserOptions: { project: './tsconfig.json', tsconfigRootDir: import.meta.dirname }
		},
		rules: {
			// a leading `_` says the argument is only there because of the order
			'@typescript-eslint/no-unused-vars': [
				'error',
				{ argsIgnorePattern: '^_', ignoreRestSiblings: true }
			],
			// whoever returns a promise says `async`, even without awaiting anything: an error inside becomes a
			// rejection
			'@typescript-eslint/require-await': 'off'
		}
	},
	{
		// The tests read what reached the fake ingestion: untyped JSON, checked by `expect` itself.
		files: ['packages/*/test/**/*.ts'],
		rules: {
			'@typescript-eslint/no-explicit-any': 'off',
			'@typescript-eslint/no-unsafe-argument': 'off',
			'@typescript-eslint/no-unsafe-assignment': 'off',
			'@typescript-eslint/no-unsafe-call': 'off',
			'@typescript-eslint/no-unsafe-member-access': 'off',
			'@typescript-eslint/no-unsafe-return': 'off',
			// `fetch`, `console` and the browser's methods are replaced, stored and compared as values
			'@typescript-eslint/unbound-method': 'off'
		}
	},
	{
		// the tools' configuration, outside tsconfig.json: no types
		files: ['**/*.config.ts', 'vitest.setup.ts'],
		extends: [ts.configs.recommended]
	},
	{
		// in TypeScript, a name that doesn't exist is a compiler error; the .mjs scripts use Node's
		rules: { 'no-undef': 'off' }
	}
);
