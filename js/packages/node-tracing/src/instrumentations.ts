/**
 * The OpenTelemetry instrumentations the app has installed, found the way the app would find them. None is a
 * dependency of this package, and one that doesn't load or doesn't turn on is left out with a warning: the app starts
 * anyway.
 */

import { readFileSync } from 'node:fs';
import { createRequire, isBuiltin } from 'node:module';
import { join } from 'node:path';

import type { Instrumentation } from '@opentelemetry/instrumentation';

import { attempt, messageOf } from '../../shared/src/safe.ts';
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

/** What some are turned on with, besides their own defaults. */
const OPTIONS: Record<string, unknown> = {
	// the job continues the trace of the request that queued it, as RabbitMQ's and Kafka's do
	BullMQInstrumentation: { useProducerSpanAsConsumerParent: true }
};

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

/** The version of a package the app has installed, or `undefined`. */
function installedVersion(name: string): string | undefined {
	for (const from of [join(process.cwd(), 'package.json'), import.meta.url]) {
		for (const dir of attempt(() => createRequire(from).resolve.paths(name), null) ?? []) {
			const version = attempt<unknown>(
				() =>
					(
						JSON.parse(readFileSync(join(dir, name, 'package.json'), 'utf8')) as {
							version?: unknown;
						}
					).version,
				undefined
			);
			if (typeof version === 'string') return version;
		}
	}
	return undefined;
}

/**
 * Warns when the app has a library in a major version its instrumentation doesn't know yet: OpenTelemetry stays quiet
 * about it, and the calls to that library would just be missing from the traces.
 */
export function warnUnsupported(one: Instrumentation): void {
	const definitions = attempt(
		() =>
			(
				one as {
					getModuleDefinitions?: () => { name?: unknown; supportedVersions?: unknown }[];
				}
			).getModuleDefinitions?.() ?? [],
		[]
	);
	const limits = new Map<string, number>();
	for (const { name, supportedVersions } of definitions) {
		if (typeof name !== 'string' || isBuiltin(name) || !Array.isArray(supportedVersions)) continue;
		for (const range of supportedVersions) {
			// `>=3.3.0 <8`: the first major left out; a range without a ceiling takes any version
			const ceiling = /<\s*(\d+)(?:\.0)*(?:-0)?\s*$/.exec(String(range))?.[1];
			limits.set(name, Math.max(limits.get(name) ?? 0, ceiling ? Number(ceiling) : Infinity));
		}
	}
	// one that hooks several packages covers the versions of a library through them: redis 4 and up is @redis/client
	if (limits.size !== 1) return;
	for (const [name, ceiling] of limits) {
		const version = installedVersion(name);
		if (version && Number.parseInt(version, 10) >= ceiling)
			warn(
				`traces:version:${name}`,
				`${one.instrumentationName} doesn't support ${name} ${version} yet (only below ${ceiling}): its calls don't appear in the traces. Update the instrumentation, or keep ${name} below ${ceiling}.`
			);
	}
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
			out.push(new (Class as new (options?: unknown) => Instrumentation)(OPTIONS[exported]));
		} catch (e) {
			warn(
				`traces:${name}`,
				`the instrumentation ${name} did not turn on, and is left out: ${messageOf(e)}`
			);
		}
	}
	return out;
}
