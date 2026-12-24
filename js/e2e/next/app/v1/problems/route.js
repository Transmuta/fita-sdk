import { problems } from '../../../lib/problems.js';

export const dynamic = 'force-dynamic';

export function GET() {
	return Response.json(problems);
}
