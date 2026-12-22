import { problems } from '#lib/server/problems.js';

export function GET() {
	return Response.json(problems);
}
