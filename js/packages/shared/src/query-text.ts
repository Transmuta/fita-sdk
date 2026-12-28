/**
 * The query of a database span (`db.query.text`, `db.statement`) without the values written in it
 * (contract/driver_text.json, `queries`): the app writes some by hand, and some instrumentations put each parameter
 * in the place of its placeholder. What the query does stays: the words, the names and the placeholders.
 *
 * It goes forward over the text, once, and an end that isn't there takes everything up to the end.
 */

import { after, closes, isName, numberEnd } from './driver-text.ts';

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

/** What goes out is at most this size, and what comes after it isn't read (MAX_STRING, in redact.ts). */
const MAX_OUT = 32 * 1024;

const WORD_CHAR = /[A-Za-z0-9_\u0080-\uffff]/;
const WORD = /[A-Za-z0-9_$@#\u0080-\uffff]+/y;
const PLACEHOLDER = /[$?:]\d+/y;
const DOLLAR_TAG = /\$(?:[A-Za-z_\u0080-\uffff][\w\u0080-\uffff]*)?\$/y;
const PREFIX = /^(?:[enxb]|n?q)$/i;
const TEXT_STOP = /['"\\]/g;
const COMMENT_MARK = /\/\*|\*\//g;
const VALUE = /\s*:\s*(["'])/y;
const FIELD = /\s*:/y;
const PAIRS: Record<string, string> = { '[': ']', '(': ')', '<': '>', '{': '}' };

/** After the first `mark` from `from` on, or the end of the text. */
function past(text: string, mark: string, from: number): number {
	const at = text.indexOf(mark, from);
	return at < 0 ? text.length : at + mark.length;
}

type Backslash = 'escapes' | 'plain' | 'unknown';

/** After the quote that closes the text that starts at `from`. */
function textEnd(text: string, from: number, quote: string, backslash: Backslash): number {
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

/** A piece of the query: where it ends and, when it isn't to stay, what goes in its place. */
type Piece = [end: number, instead?: string];
type Read = (text: string, at: number) => Piece;

/** The text with each piece as `read` says. */
function rewrite(text: string, read: Read): string {
	let out = '';
	let done = 0;
	for (let at = 0; at < text.length && out.length + at - done <= MAX_OUT;) {
		const [end, instead] = read(text, at);
		if (instead !== undefined) {
			out += text.slice(done, at) + instead;
			done = end;
		}
		at = end;
	}
	return out + text.slice(done, done + MAX_OUT + 1);
}

function sql(system: string): Read {
	const mysql = likeMysql(system);
	const backslash = mysql ? 'escapes' : plainBackslash(system) ? 'plain' : 'unknown';

	return (text, at) => {
		const c = text[at]!;
		const next = text[at + 1];
		const before = at > 0 ? text[at - 1]! : '';
		if (c === "'" || (c === '"' && mysql)) return [textEnd(text, at + 1, c, backslash), '?'];
		if (c === '"' || c === '`') {
			const end = text.indexOf(c, at + 1);
			if (end < 0) return [text.length, '?'];
			return end === at + 1 || isName(text, at + 1, end) ? [end + 1] : [end + 1, '?'];
		}
		if (c === '-' && next === '-' && (!mysql || !/\S/.test(text[at + 2] ?? ''))) {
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
			if (/[\w\u0080-\uffff"`\]]/.test(before)) return [after(WORD, text, at + 1)];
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

/** The commands whose first field has the name of the collection: `{"find":"users"}`. */
const ON_COLLECTION = new Set(
	(
		'aggregate collmod collstats compact count create createindexes delete distinct drop dropindexes find ' +
		'findandmodify insert listindexes mapreduce reindex update validate'
	).split(' ')
);
/** The other commands of MongoDB, and the names its drivers give to an operation. */
const MONGO = new Set([
	...ON_COLLECTION,
	...(
		'aborttransaction authenticate buildinfo bulkwrite committransaction connectionstatus countdocuments createcollection ' +
		'createindex createuser currentop dbstats deletemany deleteone dropcollection dropdatabase dropindex endsessions ' +
		'estimateddocumentcount explain findone findoneanddelete findoneandreplace findoneandupdate getmore getparameter ' +
		'hello hostinfo insertmany insertone ismaster killcursors killop listcollections listdatabases ping remove ' +
		'renamecollection replaceone rungetmore runcommand save saslcontinue saslstart serverstatus startsession updatemany ' +
		'updateone usersinfo watch'
	).split(' ')
]);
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
const isMongo = (word: string) => MONGO.has(word.toLowerCase());

/** The field that ends at `end` is a command, and its value is the collection: where that value ends, or `end`. */
function collectionEnd(text: string, field: string, end: number): number {
	const from = after(VALUE, text, end);
	if (from === end || !ON_COLLECTION.has(field.toLowerCase())) return end;
	const close = text.indexOf(text[from - 1]!, from);
	return close > from && isName(text, from, close) ? close + 1 : end;
}

/** `operation` is what the span says it does, when it says it. */
function document(mongodb: boolean, operation?: string): Read {
	let isFirst = mongodb;
	return (text, at) => {
		const c = text[at]!;
		if (c === '"' || c === "'") {
			let end = at + 1;
			while (end < text.length && text[end] !== c) end += text[end] === '\\' ? 2 : 1;
			if (end >= text.length) return [text.length, '"?"'];
			const isField = after(FIELD, text, end + 1) > end + 1 && isName(text, at + 1, end);
			const field = isField && isFirst ? text.slice(at + 1, end) : '';
			isFirst = false;
			if (!isField) return [end + 1, '"?"'];
			if (!field || (operation && operation !== field)) return [end + 1];
			// a command that isn't one is what somebody sent
			if (operation && !isMongo(field)) return [end + 1, '"?"'];
			return [collectionEnd(text, field, end + 1)];
		}
		const digit = c === '-' || c === '.' ? text[at + 1] : c;
		if (digit !== undefined && /\d/.test(digit))
			return [numberEnd(text, c === '-' ? at + 1 : at), '"?"'];
		if (!/[\s{[]/.test(c)) isFirst = false;
		return [Math.max(after(WORD, text, at), at + 1)];
	};
}

const COMMAND = /^\s*([A-Za-z][\w.-]{0,29})(?!\S)(?:\s+([A-Za-z][A-Za-z_-]{0,39}:)?)?/;
const HIDDEN_COMMAND = /^([A-Za-z][\w.-]{0,29})(?: \?)*$/;

function command(text: string): string {
	const isHidden = (line: string) => isRedis(HIDDEN_COMMAND.exec(line)?.[1] ?? '');
	if (text.length <= MAX_OUT && text.split('\n').every(isHidden)) return text;
	const [all = '', name = '', prefix = ''] = COMMAND.exec(text) ?? [];
	if (!isRedis(name)) return '?';
	if (!text.slice(all.length).trim() && !prefix) return name;
	return `${name} ${/^auth$/i.test(name) ? '' : prefix}?`;
}

const FIRST_WORD = /^\s*([^\s{[]+)/;

/** MongoDB, as a text: `find users {…}`, `users.find({…})`. What is not a command becomes `?`. */
function mongoText(text: string): string {
	const [all = '', word = ''] = FIRST_WORD.exec(text) ?? [];
	if (!word) return text;
	const name = word.replace(/\(.*/s, '').split('.').pop()!;
	if (isMongo(name)) return rewrite(text, document(false));
	return `?${rewrite(text.slice(all.length), document(false))}`;
}

/** The query without the values in it. `system` is the span's `db.system.name`, or `db.system`. */
export function hideQueryValues(query: string, system: string, operation?: string): string {
	const name = system.toLowerCase();
	if (isCommand(name)) return command(query);
	const mongodb = name.startsWith('mongodb');
	if (/^\s*[{[]/.test(query)) return rewrite(query, document(mongodb, operation));
	if (mongodb) return mongoText(query);
	return rewrite(query, isDocument(name) ? document(false) : sql(name));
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
		for (const word of (attributes[key] as string).split(/\s+/))
			if (word && word !== '?' && !isKnown!(word)) unknown.add(word);
	if (isKnown === isRedis)
		for (const key of own) {
			const word = /^\s*(\S+)/.exec((attributes[key] as string).slice(0, MAX_OUT))?.[1];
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
