// The linter's tools, in a package of their own (not published to npm) only because of TypeScript: typescript-eslint
// reads the types through the compiler's JavaScript API, which TypeScript 7, the one in the rest of the repository,
// no longer has. Here it finds 6. The configuration is in ../../eslint.config.js.
export { default as js } from '@eslint/js';
export { defineConfig } from 'eslint/config';
export { default as ts } from 'typescript-eslint';
