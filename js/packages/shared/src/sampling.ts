/**
 * Samples a trace by its `trace_id` (`contract/traces.json`): the last 52 bits become a number, and the trace is in
 * if it is smaller than the rate. Every SDK uses the same cut: the browser and the server with the same rate decide
 * alike for the same trace, without agreeing on anything, and the one with the higher rate samples everything the one
 * with the lower rate did.
 */
export function sampled(traceId: string, rate: number): boolean {
	if (rate >= 1) return true;
	if (!(rate > 0)) return false;
	const tail = Number.parseInt(traceId.slice(-13), 16);
	return Number.isFinite(tail) && tail / 2 ** 52 < rate;
}
