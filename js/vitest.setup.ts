// The tests that start a real process run the built packages, as a customer's app would: the build happens here,
// once, before any test.
import { execFileSync } from 'node:child_process';

export default function setup(): void {
	execFileSync('pnpm', ['--silent', 'build'], { stdio: 'inherit' });
}
