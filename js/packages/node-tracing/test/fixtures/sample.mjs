// Sampling with sampleRate 0 (node --import ../dist/register.js): the request with an error arrives whole (the entry,
// the call it made and the response), and the one without an error doesn't arrive.
import http from 'node:http';

import { fita } from '../../../node/dist/index.js';

const [host] = process.argv.slice(2);
fita.init({
	key: 'fita_br_sec_test1234567890',
	release: 'test',
	host,
	service: 'app-sample',
	console: false,
	sampleRate: 0,
	tracePropagationTargets: ['127.0.0.1']
});

let base = '';
const server = http.createServer(async (req, res) => {
	if (req.url === '/dependency') {
		res.end('ok');
		return;
	}
	await (await fetch(`${base}/dependency`)).text();
	res.statusCode = req.url === '/error' ? 500 : 200;
	res.end();
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
base = `http://127.0.0.1:${server.address().port}`;
await fetch(`${base}/ok`);
await fetch(`${base}/error`);
await fetch(`${base}/ok`);
server.close();
process.stdout.write(`${await fita.close(5000)}\n`);
