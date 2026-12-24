// A route with a parameter: the request duration has to go by the route (/orders/[id]), never by the address.
export async function GET(_request, { params }) {
	return new Response((await params).id);
}
