// The error that escapes unhandled (e2e/README.md): the process has to exit with 1, and the error has to arrive.
import { fita } from '../dist/index.js';

fita.init();
setTimeout(() => {
	throw new TypeError(`unhandled crash ${process.env.FITA_RELEASE ?? ''}`);
}, 50);
