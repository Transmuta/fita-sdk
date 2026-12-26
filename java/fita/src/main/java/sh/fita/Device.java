package sh.fita;

import java.util.regex.Pattern;

/**
 * The device in a {@code User-Agent}, as Fita reads it ({@code contract/devices.json}): the words Analytics shows and
 * a flag rule by device compares with. The order matters: an iPad says "Mac OS X", and Android says "Linux".
 */
final class Device {
    private Device() {}

    private static final int MAX = 512; // what is past this is junk or an attack
    private static final Pattern BOT = Pattern.compile(
            "bot|crawl|spider|slurp|headless|curl/|wget/|python-requests|go-http-client|httpclient|java/|lighthouse|pingdom"
                    + "|uptime|facebookexternalhit", Pattern.CASE_INSENSITIVE);
    private static final Pattern DESKTOP = Pattern.compile("Windows|CrOS|Macintosh|Mac OS X|Linux|X11");

    /** {@code null} without a {@code User-Agent}. */
    static String of(String userAgent) {
        if (userAgent == null || userAgent.isEmpty()) return null;
        String ua = userAgent.length() > MAX ? userAgent.substring(0, MAX) : userAgent;
        boolean mobile = ua.contains("Mobile");
        if (BOT.matcher(ua).find()) return "bot";
        if (ua.contains("iPad")) return "tablet";
        if (ua.contains("iPhone") || ua.contains("iPod")) return "mobile";
        if (ua.contains("Android")) return mobile ? "mobile" : "tablet";
        if (DESKTOP.matcher(ua).find()) return "desktop";
        return mobile ? "mobile" : "other";
    }
}
