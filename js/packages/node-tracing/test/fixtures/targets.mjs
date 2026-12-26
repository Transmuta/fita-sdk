// Where the traceparent goes (node --import ../dist/register.js): a server that answers with the header it got, called
// through fetch and http by two names, of which only one is a target.
import http from 'node:http';

import { fita } from '../../../node/dist/index.js';

const [host] = process.argv.slice(2);
fita.init({
	key: 'fita_br_sec_test1234567890',
	release: 'test',
	host,
	console: false,
	tracePropagationTargets: ['localhost']
});

const server = http.createServer((req, res) => res.end(req.headers.traceparent ?? 'none'));
await new Promise((resolve) => server.listen(0, resolve));
const { port } = server.address();
const byHttp = (url) =>
	new Promise((resolve) => http.get(url, (res) => res.setEncoding('utf8').on('data', resolve)));
const got = await fita.span('calls', async () => [
	await (await fetch(`http://localhost:${port}/a`)).text(),
	await byHttp(`http://localhost:${port}/b`),
	await (await fetch(`http://127.0.0.1:${port}/c`)).text(),
	await byHttp(`http://127.0.0.1:${port}/d`)
]);
server.close();
await fita.close(5000);
process.stdout.write(JSON.stringify(got));
