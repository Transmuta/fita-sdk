/**
 * The query of a database span (`db.query.text`, `db.statement`) without the values written in it
 * (contract/driver_text.json, `queries`): the app writes some by hand, and some instrumentations put each parameter
 * in the place of its placeholder. What the query does stays: the words, the names and the placeholders.
 *
 * It goes forward over the text, once, and an end that isn't there takes everything up to the end.
 */

import { document, isMongo, MAX_OUT, type Read, rewrite, WORD } from './document.ts';
import { aroundSecrets, makePolicy } from './redact.ts';
import { WIDE } from './space.ts';
import { after, closes, hasTableIn, isEscapeMark, isName, numberEnd } from './statement.ts';

/** The systems by how their name starts, as in the contract. */
const starts = (names: string[]) => (system: string) => names.some((n) => system.startsWith(n));
const likeMysql = starts(['mysql', 'mariadb', 'bigquery', 'gcp.bigquery', 'neo4j']);
const plainBackslash = starts([
	'postgres',
	'sqlite',
	'mssql',
	'microsoft.sql_server',
	'oracle',
	'cockroachdb',
	'db2',
	'ibm.db2',
	'h2',
	'hsqldb',
	'derby'
]);
const isDocument = starts([
	'mongodb',
	'elasticsearch',
	'opensearch',
	'dynamodb',
	'aws.dynamodb',
	'couchdb'
]);
const isCommand = starts(['redis', 'valkey', 'memcached']);

const WORD_CHAR = new RegExp(`[A-Za-z0-9_${WIDE}]`);
const PLACEHOLDER = /[$?:]\d+/y;
const DOLLAR_TAG = new RegExp(String.raw`\$(?:[A-Za-z_${WIDE}][\w${WIDE}]*)?\$`, 'y');
const PREFIX = /^(?:[enxb]|n?q)$/i;
const TEXT_STOP = /['"\\]/g;
const COMMENT_MARK = /\/\*|\*\//g;
const PAIRS: Record<string, string> = { '[': ']', '(': ')', '<': '>', '{': '}' };

/** After the first `mark` from `from` on, or the end of the text. */
function past(text: string, mark: string, from: number): number {
	const at = text.indexOf(mark, from);
	return at < 0 ? text.length : at + mark.length;
}

type Backslash = 'escapes' | 'plain' | 'unknown';

/** After the quote that closes the text that starts at `from`. */
function textEnd(text: string, from: number, quote: string, backslash: Backslash): number {
	if (isEscapeMark(text, from, quote)) return from + 2;
	TEXT_STOP.lastIndex = from;
	for (let m = TEXT_STOP.exec(text); m; m = TEXT_STOP.exec(text)) {
		const next = text[m.index + 1];
		if (m[0] === '\\') {
			if (backslash === 'plain') continue;
			// where this text ends depends on the database, and nobody said which one it is
			if (backslash === 'unknown' && next === quote) return text.length;
			if (backslash === 'escapes' || next === '\\') TEXT_STOP.lastIndex = m.index + 2;
		} else if (m[0] === quote) {
			if (next === quote) TEXT_STOP.lastIndex = m.index + 2;
			else if (closes(text, m.index)) return m.index + 1;
		}
	}
	return text.length;
}

/** The end of a comment, which may have others inside it. */
function commentEnd(text: string, from: number): number {
	let depth = 1;
	COMMENT_MARK.lastIndex = from;
	for (let m = COMMENT_MARK.exec(text); m; m = COMMENT_MARK.exec(text)) {
		depth += m[0] === '/*' ? 1 : -1;
		if (depth === 0) return COMMENT_MARK.lastIndex;
	}
	return text.length;
}

function sql(system: string, query: string): Read {
	const mysql = likeMysql(system);
	// SQLite takes a text between double quotes, and GORM writes its values so
	const isText = mysql || hasTableIn(query, '`');
	const backslash = mysql ? 'escapes' : plainBackslash(system) ? 'plain' : 'unknown';

	return (text, at) => {
		const c = text[at]!;
		const next = text[at + 1];
		const before = at > 0 ? text[at - 1]! : '';
		if (c === "'" || (c === '"' && isText)) return [textEnd(text, at + 1, c, backslash), '?'];
		if (c === '"' || c === '`') {
			const end = text.indexOf(c, at + 1);
			if (end < 0) return [text.length, '?'];
			return end === at + 1 || isName(text, at + 1, end) ? [end + 1] : [end + 1, '?'];
		}
		if (c === '-' && next === '-' && (!mysql || !/[^\s\u0085]/.test(text[at + 2] ?? ''))) {
			return [past(text, '\n', at) - (text.includes('\n', at) ? 1 : 0), mysql ? '-- ?' : '--?'];
		}
		if (c === '#' && mysql) {
			return [past(text, '\n', at) - (text.includes('\n', at) ? 1 : 0), '#?'];
		}
		// `#tmp1` is a name in SQL Server, and `#7` isn't in any
		if (c === '#' && /\d/.test(next ?? '')) return [numberEnd(text, at + 1), '#?'];
		if (c === '/' && next === '*') {
			const end = commentEnd(text, at + 2);
			return [end, text.endsWith('*/', end) && end >= at + 4 ? '/*?*/' : '/*?'];
		}
		if (c === '$' || c === '?' || (c === ':' && !WORD_CHAR.test(before))) {
			const end = after(PLACEHOLDER, text, at);
			if (end > at) return [end];
			const tag = c === '$' ? after(DOLLAR_TAG, text, at) : at;
			if (tag > at) return [past(text, text.slice(at, tag), tag), '?'];
		}
		if (/\d/.test(c)) return [numberEnd(text, at), '?'];
		if (c === '.' && next !== undefined && /\d/.test(next)) {
			// `users.2fa`: the name goes on
			if (WORD_CHAR.test(before) || /["`\]]/.test(before)) return [after(WORD, text, at + 1)];
			return [numberEnd(text, at), '?'];
		}
		const end = after(WORD, text, at);
		if (end === at) return [at + 1];
		const word = end - at <= 2 ? text.slice(at, end) : '';
		if (/^u$/i.test(word) && text.startsWith("&'", end))
			return [textEnd(text, end + 2, "'", backslash), '?'];
		if (text[end] !== "'" || !PREFIX.test(word)) return [end];
		if (/q$/i.test(word)) {
			const open = text[end + 1] ?? '';
			return [past(text, `${PAIRS[open] ?? open}'`, end + 2), '?'];
		}
		return [textEnd(text, end + 1, "'", /e/i.test(word) ? 'escapes' : backslash), '?'];
	};
}

/** The commands of Redis, Valkey and Memcached, and the names their clients give to an operation. */
const REDIS = new Set(
	(
		'acl append asking auth bgrewriteaof bgsave bitcount bitfield bitfield_ro bitop bitpos blmove blmpop blpop brpop ' +
		'brpoplpush bzmpop bzpopmax bzpopmin client cluster command config copy dbsize debug decr decrby del discard dump ' +
		'echo eval eval_ro evalsha evalsha_ro exec exists expire expireat expiretime failover fcall fcall_ro flushall ' +
		'flushdb function geoadd geodist geohash geopos georadius georadius_ro georadiusbymember georadiusbymember_ro ' +
		'geosearch geosearchstore get getbit getdel getex getrange getset hdel hello hexists hexpire hexpireat hexpiretime ' +
		'hget hgetall hgetdel hgetex hincrby hincrbyfloat hkeys hlen hmget hmset hpersist hpexpire hpexpireat hpexpiretime ' +
		'hpttl hrandfield hscan hset hsetex hsetnx hstrlen httl hvals incr incrby incrbyfloat info keys lastsave latency ' +
		'lcs lindex linsert llen lmove lmpop lolwut lpop lpos lpush lpushx lrange lrem lset ltrim memory mget migrate ' +
		'module monitor move mset msetnx multi object persist pexpire pexpireat pexpiretime pfadd pfcount pfdebug pfmerge ' +
		'pfselftest ping psetex psubscribe psync pttl publish pubsub punsubscribe quit randomkey readonly readwrite rename ' +
		'renamenx replconf replicaof reset restore role rpop rpoplpush rpush rpushx sadd save scan scard script sdiff ' +
		'sdiffstore select set setbit setex setnx setrange shutdown sinter sintercard sinterstore sismember slaveof slowlog ' +
		'smembers smismember smove sort sort_ro spop spublish srandmember srem sscan ssubscribe strlen subscribe substr ' +
		'sunion sunionstore sunsubscribe swapdb sync time touch ttl type unlink unsubscribe unwatch vadd vcard vdim vemb ' +
		'vgetattr vinfo vlinks vrandmember vrem vsetattr vsim wait waitaof watch xack xackdel xadd xautoclaim xclaim xdel ' +
		'xdelex xgroup xinfo xlen xpending xrange xread xreadgroup xrevrange xsetid xtrim zadd zcard zcount zdiff zdiffstore ' +
		'zincrby zinter zintercard zinterstore zlexcount zmpop zmscore zpopmax zpopmin zrandmember zrange zrangebylex ' +
		'zrangebyscore zrangestore zrank zrem zremrangebylex zremrangebyrank zremrangebyscore zrevrange zrevrangebylex ' +
		'zrevrangebyscore zrevrank zscan zscore zunion zunionstore ' +
		// Memcached
		'add cas delete flush_all gat gats gets ma md me mg mn ms prepend replace stats touch verbosity version ' +
		// the newest ones, of Redis and Valkey
		'commandlog delex delifeq digest hotkeys msetex vismember vrange xcfgset ' +
		// the clients
		'batch close connect disconnect execute pipeline transaction'
	).split(' ')
);
/** A command of a Redis module: `JSON.SET`. */
const OF_MODULE = /^(?:bf|cf|cms|ft|graph|json|tdigest|topk|ts|vset)\.[a-z_]{1,20}$/;

const isRedis = (word: string) =>
	REDIS.has(word.toLowerCase()) || OF_MODULE.test(word.toLowerCase());
const COMMAND =
	/^[\s\u0085]*([A-Za-z][\w.-]{0,29})(?![^\s\u0085])(?:[\s\u0085]+([A-Za-z][A-Za-z_-]{0,39}:)?)?/;
const HIDDEN_COMMAND = /^([A-Za-z][\w.-]{0,29})(?: \?)*$/;

function command(text: string): string {
	const isHidden = (line: string) => isRedis(HIDDEN_COMMAND.exec(line)?.[1] ?? '');
	if (text.length <= MAX_OUT && text.split('\n').every(isHidden)) return text;
	const [all = '', name = '', prefix = ''] = COMMAND.exec(text) ?? [];
	if (!isRedis(name)) return '?';
	if (!text.slice(all.length).trim() && !prefix) return name;
	return `${name} ${/^auth$/i.test(name) ? '' : prefix}?`;
}

const FIRST_WORD = /^[\s\u0085]*([^\s\u0085{[]+)/;

/** MongoDB, as a text: `find users {…}`, `users.find({…})`. What is not a command becomes `?`. */
function mongoText(text: string): string {
	const [all = '', word = ''] = FIRST_WORD.exec(text) ?? [];
	if (!word) return text;
	const name = word.replace(/\(.*/s, '').split('.').pop()!;
	if (isMongo(name)) return rewrite(text, document(false));
	return `?${rewrite(text.slice(all.length), document(false))}`;
}

/** The query without the values in it. `system` is the span's `db.system.name`, or `db.system`. */
export const hideQueryValues = (query: string, system: string, operation?: string): string =>
	aroundSecrets(query, BY_NAME, (text) => withoutValues(text, system, operation), '?');

/** The secrets by the names the SDK knows: the app's own go in the redaction, after this. */
const BY_NAME = makePolicy();

function withoutValues(query: string, system: string, operation?: string): string {
	const name = system.toLowerCase();
	if (isCommand(name)) return command(query);
	const mongodb = name.startsWith('mongodb');
	if (/^[\s\u0085]*[{[]/.test(query)) return rewrite(query, document(mongodb, operation));
	if (mongodb) return mongoText(query);
	return rewrite(query, isDocument(name) ? document(false) : sql(name, query));
}

const QUERIES = ['db.query.text', 'db.statement'];
const OPERATIONS = ['db.operation.name', 'db.operation'];

/** The text with `word` as `?`, where it is a whole word. */
function hideWord(text: string, word: string): string {
	let out = '';
	let done = 0;
	for (let i = text.indexOf(word); i >= 0; i = text.indexOf(word, i + word.length)) {
		if (WORD_CHAR.test(text[i - 1] ?? '') || WORD_CHAR.test(text[i + word.length] ?? '')) continue;
		out += `${text.slice(done, i)}?`;
		done = i + word.length;
	}
	return out + text.slice(done);
}

/** The name and the attributes of a span, without the values of its query. */
export function hideSpanQuery(
	name: string,
	attributes: Record<string, unknown>
): { name: string; attributes: Record<string, unknown> } {
	const said = attributes['db.system.name'] ?? attributes['db.system'];
	const system = typeof said === 'string' ? said.toLowerCase() : '';
	const isText = (key: string) => typeof attributes[key] === 'string';
	const own = QUERIES.filter(isText);
	const isKnown = isCommand(system) ? isRedis : system.startsWith('mongodb') ? isMongo : undefined;
	const operations = isKnown ? OPERATIONS.filter(isText) : [];
	if (own.length === 0 && operations.length === 0) return { name, attributes };

	const out = { ...attributes };
	const operation = operations[0] && (attributes[operations[0]] as string);
	for (const key of own) out[key] = hideQueryValues(attributes[key] as string, system, operation);
	// some instrumentations name the span after the beginning of the query
	const written =
		/['"]/.test(name) || own.some((key) => (attributes[key] as string).startsWith(name));
	let safe = written ? hideQueryValues(name, system, operation) : name;
	// a command nobody knows is what somebody sent, and goes to the operation and to the name
	const unknown = new Set<string>();
	for (const key of operations)
		for (const word of (attributes[key] as string).split(/[\s\u0085]+/))
			if (word && word !== '?' && !isKnown!(word)) unknown.add(word);
	if (isKnown === isRedis)
		for (const key of own) {
			const word = /^[\s\u0085]*([^\s\u0085]+)/.exec(
				(attributes[key] as string).slice(0, MAX_OUT)
			)?.[1];
			if (word && word !== '?' && !isRedis(word)) unknown.add(word);
		}
	for (const word of unknown) {
		for (const written of [word, word.toUpperCase(), word.toLowerCase()]) {
			safe = hideWord(safe, written);
			for (const key of operations) out[key] = hideWord(out[key] as string, written);
		}
	}
	return { name: safe, attributes: out };
}
