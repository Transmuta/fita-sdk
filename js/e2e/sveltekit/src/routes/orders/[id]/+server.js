// A route with a parameter: the request duration goes by the route id (/orders/[id]), never by the address.
export function GET({ params }) {
	return new Response(params.id);
}
