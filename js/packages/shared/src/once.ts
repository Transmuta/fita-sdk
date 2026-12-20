const MINUTE_MS = 60_000;

/**
 * One warning per minute for each topic: the SDK warns on the app's console, and something that goes wrong on every
 * request must not flood its log. Returns whether this topic's warning may go out now.
 */
export function oncePerMinute(): (topic: string) => boolean {
	const warnedAt = new Map<string, number>();
	return (topic) => {
		const now = Date.now();
		if ((warnedAt.get(topic) ?? 0) > now - MINUTE_MS) return false;
		warnedAt.set(topic, now);
		return true;
	};
}
