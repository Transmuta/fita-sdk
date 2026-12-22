// What the importer sees of an export the module reassigns: ESM keeps the binding live, and tracing must not freeze
// it (wrapping every module did, and SvelteKit answered 500 to every request).
import { hooks, setHooks } from './live/state.mjs';

setHooks({ reroute: () => '/' });
console.log(typeof hooks === 'object' && typeof hooks.reroute === 'function');
