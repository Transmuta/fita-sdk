/** The common guard (`shared/src/guard.ts`), with the warning for what Fita rejected on a server. */

import { createGuard as createBase, type Guard as Base } from '../../shared/src/guard.ts';

export type Guard = Base & {
	/** The warning for what Fita rejected, for the `what` queue. */
	refused: (what: string) => (status: number, code: string) => void;
};

export function createGuard(out: Console): Guard {
	const base = createBase(out);
	return {
		...base,
		refused: (what) => (status, code) => {
			const hint =
				status === 401
					? 'the key was rejected; check FITA_KEY'
					: status === 403
						? `rejected (${code}): the plan does not include the product, the workspace is suspended, or this key cannot be used for this`
						: `rejected (${status} ${code})`;
			base.warn(
				`refused:${what}:${status}`,
				`${what}: ${hint}. What was rejected is not sent again.`
			);
		}
	};
}
