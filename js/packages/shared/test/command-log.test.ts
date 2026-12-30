// The commands MongoDB's drivers log (contract/command_log.json).

import { readFileSync } from 'node:fs';
import { expect, test } from 'vitest';
import { logStep, makePolicy, redact, redactItem, redactText } from '../src/redact.ts';
import { build, growthOf, type Growth, type Pieces } from './cost.ts';

type Case = { name: string; input: string; expected: string };
const read = <T>(name: string): T =>
	JSON.parse(readFileSync(new URL(`../../../../contract/${name}`, import.meta.url), 'utf8')) as T;
const C = read<{
	texts: Case[];
	items: { name: string; type: string; input: unknown; expected: unknown }[];
	cuts: string[];
	cost: { name: string; input: Pieces; expected: Pieces }[];
}>('command_log.json');
const { cost_growth } = read<{ cost_growth: Growth }>('driver_text.json');
const policy = makePolicy({ patterns: false });

test.each(C.texts)('a text: $name', ({ input, expected }) => {
	expect(redactText(input, policy)).toBe(expected);
	expect(redactText(expected, policy)).toBe(expected);
});

test.each(C.items)('an item: $name', ({ type, input, expected }) => {
	expect(redactItem(type, input, policy)).toEqual(expected);
	expect(redactItem(type, expected, policy)).toEqual(expected);
});

test('a document cut anywhere goes whole', () => {
	const lead = 'commandName find requestId 7 command ';
	const left: string[] = [];
	for (const document of C.cuts) {
		for (let size = 1; size < document.length; size++) {
			const cut = `${document.slice(0, size)}...`;
			const fields = redact({ commandName: 'find', requestId: 7, command: cut }, policy);
			if ((fields as { command: string }).command !== '[redacted]') left.push(cut);
			for (const text of [cut, JSON.stringify(cut)])
				if (redactText(`${lead}${text} serverPort 27017`, policy) !== `${lead}[redacted]`)
					left.push(text);
		}
	}
	expect(left).toEqual([]);
});

test.each(C.cost)('the cost of $name', ({ input, expected }) => {
	const hide = (text: string) => redactText(text, policy);
	expect(hide(build(input))).toBe(build(expected));
	expect(growthOf(hide, input, cost_growth)).toBeLessThanOrEqual(cost_growth.max_ratio);
});

test('a document with more values than what goes out holds is not half read', () => {
	const command = `{"insert":"people","documents":[${'7,'.repeat(16_000)}41771]}`;
	expect(redactText(`commandName insert requestId 7 command ${command}`, policy)).not.toMatch(
		/7,|41771/
	);
	expect(redact({ commandName: 'insert', requestId: 7, command }, policy)).toMatchObject({
		command: '[redacted]'
	});
});

test('the step of the trail, which is cut after it', () => {
	const command = `{"insert":"people","documents":[{"name":"ana"}],"note":"${'x'.repeat(400)}"}`;
	expect(logStep(`commandName insert requestId 7 command ${command}`, makePolicy())).toBe(
		'commandName insert requestId 7 command {"insert":"people","documents":[{"name":"?"}],"note":"?"}'
	);
});

test('takes the colours out once, and not one inside the other', () => {
	const colours = String.fromCharCode(27).repeat(3000) + '[0m'.repeat(3000);
	const text = `QUERY OK db=0.5ms SELECT a FROM t WHERE b = 'ana' ${colours} Command started find shop {"a": "bia"}`;
	const start = performance.now();
	expect(redactText(text, makePolicy())).toBe('[redacted]');
	expect(performance.now() - start).toBeLessThan(500);
});
