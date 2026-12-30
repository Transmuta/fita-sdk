/**
 * The device in a `User-Agent`, as Fita reads it (contract/devices.json): the same words Analytics shows and a flag
 * rule by device compares with. The order matters: an iPad says "Mac OS X", and Android says "Linux".
 */

import type { Device } from './person.ts';

/** What is past this is junk or an attack. */
const MAX = 512;
const BOT =
	/bot|crawl|spider|slurp|headless|curl\/|wget\/|python-requests|go-http-client|httpclient|java\/|lighthouse|pingdom|uptime|facebookexternalhit/i;

export function deviceOf(userAgent: unknown): Device | undefined {
	if (typeof userAgent !== 'string' || !userAgent) return undefined;
	const ua = userAgent.slice(0, MAX);
	const mobile = ua.includes('Mobile');
	if (BOT.test(ua)) return 'bot';
	if (ua.includes('iPad')) return 'tablet';
	if (/iPhone|iPod/.test(ua)) return 'mobile';
	if (ua.includes('Android')) return mobile ? 'mobile' : 'tablet';
	if (/Windows|CrOS|Macintosh|Mac OS X|Linux|X11/.test(ua)) return 'desktop';
	return mobile ? 'mobile' : 'other';
}
