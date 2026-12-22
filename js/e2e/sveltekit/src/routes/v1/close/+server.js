// The end of the scenario: everything sent before the driver stops the server.
import { fita } from '@fita-sh/node';

export async function GET() {
	return Response.json({ closed: await fita.close(10_000) });
}
