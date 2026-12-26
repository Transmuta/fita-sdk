<?php

declare(strict_types=1);

namespace FitaSh\Internal;

/**
 * The device in a `User-Agent`, as Fita reads it (`contract/devices.json`): the same words Analytics shows and a flag
 * rule by device compares with. The order matters: an iPad says "Mac OS X", and Android says "Linux".
 *
 * @internal
 */
final class Device
{
    /** What is past this is junk or an attack. */
    private const MAX = 512;
    private const BOT = '#bot|crawl|spider|slurp|headless|curl/|wget/|python-requests|go-http-client|httpclient|java/|lighthouse|pingdom|uptime|facebookexternalhit#i';

    public static function of(mixed $userAgent): ?string
    {
        if (!is_string($userAgent) || $userAgent === '') {
            return null;
        }
        $ua = substr($userAgent, 0, self::MAX);
        $mobile = str_contains($ua, 'Mobile');

        return match (true) {
            preg_match(self::BOT, $ua) === 1 => 'bot',
            str_contains($ua, 'iPad') => 'tablet',
            preg_match('/iPhone|iPod/', $ua) === 1 => 'mobile',
            str_contains($ua, 'Android') => $mobile ? 'mobile' : 'tablet',
            preg_match('/Windows|CrOS|Macintosh|Mac OS X|Linux|X11/', $ua) === 1 => 'desktop',
            default => $mobile ? 'mobile' : 'other',
        };
    }
}
