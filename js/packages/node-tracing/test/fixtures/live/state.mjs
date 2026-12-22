// A module that changes what it exports after loading, as SvelteKit does with its hooks (`set_hooks`).
export let hooks = false;
export function setHooks(value) {
	hooks = value;
}
