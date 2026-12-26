// The routine nobody is behind (node --import ../dist/register.js): the health probe, the scrape of the metrics and a
// path of the app's own list don't become traces, nor does the call the probe makes inside; the request does.
// FITA_TRACE_ROUTINE=true keeps them all.
import http from 'node:http';

import { fita } from '../../../node/dist/index.js';

const [host] = process.argv.slice(2);
fita.init({
	key: 'fita_br_sec_test1234567890',
	release: 'test',
	host,
	service: 'app-routine',
	console: false,
	ignorePaths: ['/saude'],
	// the call the probe makes continues its trace: without the header, it would be a request of its own
	tracePropagationTargets: ['127.0.0.1']
});

let base = '';
const server = http.createServer(async (req, res) => {
	if (req.url === '/healthz') await (await fetch(`${base}/dependency`)).text();
	res.end('ok');
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
base = `http://127.0.0.1:${server.address().port}`;
for (const path of ['/healthz', '/saude', '/readyz?verbose=1', '/metrics', '/ok'])
	await (await fetch(`${base}${path}`)).text();
server.close();
process.stdout.write(`${await fita.close(5000)}\n`);
