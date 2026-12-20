/**
 * The OpenTelemetry instrumentations the app has installed, found the way the app would find them. None is a
 * dependency of this package, and one that doesn't load or doesn't turn on is left out with a warning: the app starts
 * anyway.
 */

import { createRequire } from 'node:module';
import { join } from 'node:path';

import type { Instrumentation } from '@opentelemetry/instrumentation';

import { messageOf } from '../../shared/src/safe.ts';
import { warn } from './sink.ts';

/**
 * The OpenTelemetry instrumentations that turn on by themselves when the app has them installed: the package and the
 * class it exports. http and fetch (undici) are peer dependencies and always turn on.
 */
export const KNOWN_INSTRUMENTATIONS: readonly (readonly [string, string])[] = [
	['@opentelemetry/instrumentation-express', 'ExpressInstrumentation'],
	['@opentelemetry/instrumentation-koa', 'KoaInstrumentation'],
	['@opentelemetry/instrumentation-nestjs-core', 'NestInstrumentation'],
	['@opentelemetry/instrumentation-hapi', 'HapiInstrumentation'],
	['@opentelemetry/instrumentation-graphql', 'GraphQLInstrumentation'],
	['@opentelemetry/instrumentation-pg', 'PgInstrumentation'],
	['@opentelemetry/instrumentation-mysql', 'MySQLInstrumentation'],
	['@opentelemetry/instrumentation-mysql2', 'MySQL2Instrumentation'],
	['@opentelemetry/instrumentation-tedious', 'TediousInstrumentation'],
	['@opentelemetry/instrumentation-knex', 'KnexInstrumentation'],
	['@prisma/instrumentation', 'PrismaInstrumentation'],
	['@opentelemetry/instrumentation-mongodb', 'MongoDBInstrumentation'],
	['@opentelemetry/instrumentation-mongoose', 'MongooseInstrumentation'],
	['@opentelemetry/instrumentation-redis', 'RedisInstrumentation'],
	['@opentelemetry/instrumentation-redis-4', 'Redis4Instrumentation'],
	['@opentelemetry/instrumentation-ioredis', 'IORedisInstrumentation'],
	['@appsignal/opentelemetry-instrumentation-bullmq', 'BullMQInstrumentation'],
	['@opentelemetry/instrumentation-amqplib', 'AmqplibInstrumentation'],
	['@opentelemetry/instrumentation-kafkajs', 'KafkaJsInstrumentation']
];

/**
 * Loads the module the way the app would load it (from its directory) and, if not found, from here. `undefined` when
 * it isn't installed; any other problem becomes a warning, and the rest carries on.
 */
function load(name: string): Record<string, unknown> | undefined {
	for (const from of [join(process.cwd(), 'package.json'), import.meta.url]) {
		let path: string;
		try {
			path = createRequire(from).resolve(name);
		} catch {
			continue;
		}
		try {
			return createRequire(from)(path) as Record<string, unknown>;
		} catch (e) {
			warn(
				`traces:${name}`,
				`the instrumentation ${name} is installed but did not load, and is left out: ${messageOf(e)}`
			);
			return undefined;
		}
	}
	return undefined;
}

/** The instrumentations installed in the app, from the given list (all the known ones, by default). */
export function installedInstrumentations(
	known: readonly (readonly [string, string])[] = KNOWN_INSTRUMENTATIONS
): Instrumentation[] {
	const out: Instrumentation[] = [];
	for (const [name, exported] of known) {
		const mod = load(name);
		const Class = mod?.[exported];
		if (typeof Class !== 'function') continue;
		try {
			out.push(new (Class as new () => Instrumentation)());
		} catch (e) {
			warn(
				`traces:${name}`,
				`the instrumentation ${name} did not turn on, and is left out: ${messageOf(e)}`
			);
		}
	}
	return out;
}
