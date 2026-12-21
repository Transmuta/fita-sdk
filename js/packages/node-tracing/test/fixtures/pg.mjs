// The instrumentations installed in the app turn on by themselves (node --import ../dist/register.js, with no list):
// Postgres, through @opentelemetry/instrumentation-pg, on a connection that fails.
import http from 'node:http';

import pg from 'pg';

import { fita } from '../../../node/dist/index.js';

const [host] = process.argv.slice(2);
fita.init({
	key: 'fita_br_sec_test1234567890',
	release: 'test',
	host,
	service: 'app-pg',
	console: false
});

const server = http.createServer(async (_req, res) => {
	const client = new pg.Client({ host: '127.0.0.1', port: 9, user: 'x', database: 'x' });
	try {
		await client.connect();
	} catch {
		res.statusCode = 503;
	}
	res.end();
});
await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
await fetch(`http://127.0.0.1:${server.address().port}/orders`);
server.close();
process.stdout.write(`${await fita.close(5000)}\n`);
