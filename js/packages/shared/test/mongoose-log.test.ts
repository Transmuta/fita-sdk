import { describe, expect, it } from 'vitest';
import { makePolicy, redactItem, redactText } from '../src/redact.ts';

const policy = makePolicy();
const hide = (text: string) => redactText(text, policy);
const item = (data: Record<string, unknown>) => redactItem('log', data, policy);

// what Mongoose 9.13 and 8.24 write on MongoDB 8.0, with other values
describe("Mongoose's debug", () => {
	it('keeps the collection, the operation and the names, and no value', () => {
		expect(
			hide(
				`Mongoose: people.insertOne({ name: 'ana "a" silva', note: "it's", at: new Date("Mon, 12 Oct 2026 17:49:24 GMT"), ref: ObjectId("6b33a7221be7391c5f7dfa6e"), bin: 'BinData(0, "enFiaW4=")', price: new Decimal128('9.36'), big: 918273645546372819n, tags: [ 'vip', null, true ], sub: [ { street: 'x', deep: { a: [Object] } } ], map: Map(1) { 'k' => 'v' }, 'a.b-c': -1.5e+30, __v: 0}, {})`
			)
		).toBe(
			`Mongoose: people.insertOne({ name: ?, note: ?, at: new Date(?), ref: ObjectId(?), bin: ?, price: new Decimal128(?), big: ?, tags: [ ?, null, true ], sub: [ { street: ?, deep: { a: [Object] } } ], map: Map(?) { ? => ? }, 'a.b-c': ?, __v: ?}, {})`
		);
	});

	it('reads a regex, dates inside a filter and a session', () => {
		expect(
			hide(
				`Mongoose: people.find({ name: /^an'a{1,2}/i, at: { '$gt': 2026-10-12T17:49:24.000Z }, ref: { '$in': [ new ObjectId('6b33a7221be7391c5f7dfa6e') ] }}, { limit: 3, session: ClientSession("0a1b") })`
			)
		).toBe(
			`Mongoose: people.find({ name: ?, at: { '$gt': ? }, ref: { '$in': [ new ObjectId(?) ] }}, { limit: ?, session: ClientSession(?) })`
		);
	});

	it('reads it with colours, which is how it comes, and with its time', () => {
		const e = String.fromCharCode(27);
		expect(
			hide(
				`${e}[0;90m[2026-12-29T12:27:14.746Z]${e}[0m ${e}[0;36mMongoose:${e}[0m people.findOne({ name: ${e}[32m'ana'${e}[39m, ${e}[32m'a.b'${e}[39m: ${e}[33m41${e}[39m, x: ${e}[1mnull${e}[22m}, {})`
			)
		).toBe(
			`${e}[0;90m[2026-12-29T12:27:14.746Z]${e}[0m ${e}[0;36mMongoose:${e}[0m people.findOne({ name: ${e}[32m?${e}[39m, ${e}[32m'a.b'${e}[39m: ${e}[33m?${e}[39m, x: ${e}[1mnull${e}[22m}, {})`
		);
	});

	it('reads it inside a line of JSON', () => {
		const line = (value: string) =>
			JSON.stringify({ msg: `Mongoose: people.findOne({ a: ${value}, b: ${value}}, {})` });
		expect(hide(line(`"it's"`))).toBe(line('?'));
	});

	it('takes the whole of the arguments that were cut, and what comes after', () => {
		expect(hide(`Mongoose: people.insertOne({ name: 'ana', note: 'bia and`)).toBe(
			'Mongoose: people.insertOne([redacted]'
		);
		expect(hide(`Mongoose: people.find({ a: what is this 'ana' }, {}) and bia`)).toBe(
			'Mongoose: people.find([redacted]'
		);
	});

	it("leaves an app's sentence as it is", () => {
		for (const text of [
			'Mongoose: people.find(query) is slow',
			'Mongoose: connected (3 ms)',
			'Mongoose: people.greet({ name: 41 })',
			"called people.insertOne({ name: 'ana' }, {})",
			'see Mongoose: the docs (chapter 3) say so'
		])
			expect(hide(text)).toBe(text);
	});

	it('does not keep the statement around it from being read', () => {
		expect(
			hide(
				`save insert into people (a, b) values ('ana', 'Mongoose: a.find({') - duplicate key value`
			)
		).toBe(`save insert into people (a, b) values ('[redacted]', '[redacted]`);
	});

	it('takes no more time with a text built to hang it', () => {
		for (const text of [
			'Mongoose: a.find({ '.repeat(1700),
			`Mongoose: a.find(${'['.repeat(32_000)}`,
			`Mongoose: a.find({ ${'a'.repeat(32_000)}`,
			`Mongoose: a.find({ a: '${"\\'".repeat(16_000)}`,
			`Mongoose: ${'a.find('.repeat(4500)}`,
			`Mongoose: a.find({ a: /${'\\/'.repeat(16_000)}`
		]) {
			const start = performance.now();
			hide(text);
			expect(performance.now() - start).toBeLessThan(500);
		}
	});
});

describe("Mongoose's debug as a function, given to the app's logger", () => {
	class ObjectId {
		id = 'ana';
		toJSON() {
			return this.id;
		}
	}

	it('keeps the names and no value, whatever the value is', () => {
		const args = [
			{ name: 'ana', ref: new ObjectId(), at: new Date(5), re: /ana/, l: [1, null, true] },
			{ limit: 3 }
		];
		const hidden = [
			{ name: '?', ref: '?', at: '?', re: '?', l: ['?', null, true] },
			{ limit: '?' }
		];
		expect(
			item({ message: 'q', collectionName: 'people', methodName: 'insertOne', methodArgs: args })
		).toMatchObject({ collectionName: 'people', methodName: 'insertOne', methodArgs: hidden });
		expect(
			item({ message: 'q', coll: 'people', method: 'find', query: args[0], options: args[1] })
		).toMatchObject({ coll: 'people', method: 'find', query: hidden[0], options: hidden[1] });
	});

	it('reads the arguments the app turned into text', () => {
		const fields = (query: string) => ({ message: 'q', collection: 'a', method: 'find', query });
		expect(item(fields(`{"name":"ana"}`))).toMatchObject(fields(`{"name":"?"}`));
		expect(item(fields(`{ name: 'ana' }`))).toMatchObject(fields(`{ name: ? }`));
		expect(item(fields(`{ name: 'an`))).toMatchObject(fields('[redacted]'));
	});

	it("leaves an app's fields as they are", () => {
		for (const fields of [
			{ message: 'q', method: 'GET', query: { page: 2 } },
			{ message: 'q', collection: 'summer', method: 'card', options: { size: 41 } },
			{ message: 'q', method: 'update', params: { id: 41 } }
		])
			expect(item(fields)).toMatchObject(fields);
	});
});
