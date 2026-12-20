/** Listens to a page event. Returns how to stop. */
export function listen<E extends Event>(
	target: EventTarget,
	type: string,
	listener: (event: E) => void,
	options?: AddEventListenerOptions
): () => void {
	target.addEventListener(type, listener as EventListener, options);
	return () => target.removeEventListener(type, listener as EventListener, options);
}

/** Undoes everything, only once. A failure in one doesn't leave the others on. */
export function undoAll(cleanups: (() => void)[]): void {
	for (const cleanup of cleanups.splice(0)) {
		try {
			cleanup();
		} catch {
			// keep undoing
		}
	}
}
