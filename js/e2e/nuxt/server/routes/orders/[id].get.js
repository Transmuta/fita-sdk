// A route with a parameter: the request duration goes by the matched route (/orders/:id), never by the address.
export default defineEventHandler((event) => getRouterParam(event, 'id'));
