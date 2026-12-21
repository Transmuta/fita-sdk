// An app with tracing on (node --import ../dist/register.js): an incoming request, with the user, a flag, a log and
// an error inside, and an outgoing call with a secret in the address.
import http from 'node:http';

import { fita } from '../../../node/dist/index.js';

const [host] = process.argv.slice(2);
fita.init({
	key: 'fita_br_sec_test1234567890',
	release: 'test',
	host,
	service: 'traced-app',
	console: false
});
await fita.ready(3000);

const server = http.createServer((req, res) => {
	fita.withUser('u1', () => {
		fita.flag('new-checkout', false);
		fita.info('inside the request');
		fita.captureError(new Error('failed in the request'));
		res.end('ok');
	});
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const { port } = server.address();
await (await fetch(`http://127.0.0.1:${port}/order?token=secret123&id=7`)).text();
server.close();
process.stdout.write(`${await fita.close(5000)}\n`);
