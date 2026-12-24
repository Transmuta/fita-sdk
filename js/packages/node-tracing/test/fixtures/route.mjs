// An app with tracing on (node --import ../dist/register.js) whose framework says the request's route on the Node
// request: through the SDK's integration (SvelteKit, Nuxt, Fastify…), or as `next start` keeps it.
import http from 'node:http';

import { fita } from '../../../node/dist/index.js';

const [host] = process.argv.slice(2);
fita.init({
	key: 'fita_br_sec_test1234567890',
	release: 'test',
	host,
	service: 'routed',
	console: false
});

const server = http.createServer((req, res) => {
	if (req.url.startsWith('/orders/')) req[Symbol.for('fita.sh/node/route')] = '/orders/:id';
	if (req.url.startsWith('/shop/'))
		req[Symbol.for('NextInternalRequestMeta')] = {
			match: { definition: { pathname: '/shop/[item]' } }
		};
	res.end('ok');
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const { port } = server.address();
for (const path of ['/orders/7', '/shop/88231', '/plain'])
	await (await fetch(`http://127.0.0.1:${port}${path}`)).text();
server.close();
process.stdout.write(`${await fita.close(5000)}\n`);
