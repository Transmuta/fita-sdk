package sh.fita;

import java.util.List;
import java.util.Locale;
import java.util.regex.Pattern;

/**
 * The address of an outgoing call: what a step and a span carry of it ({@code contract/breadcrumbs.json}), and whether
 * the {@code traceparent} goes to it ({@code contract/targets.json}). It is read by hand: {@link java.net.URI} refuses
 * the addresses with a character out of place that the HTTP clients accept.
 */
final class Address {
    // the hosts that carry the secret in the path (a webhook, a bot's token); "*." takes the subdomains
    private static final String[] SECRET_HOSTS = {
        "hooks.slack.com", "discord.com", "discordapp.com", "api.telegram.org", "webhook.office.com",
        "*.webhook.office.com", "outlook.office.com",
    };
    private static final int MIN_MIXED = 16;
    private static final int MIN_ANY = 32;

    final String scheme;
    /** The host with the port, when it is not the scheme's own. */
    final String host;
    final String hostname;
    /** The path, with the slash. */
    final String path;

    private Address(String scheme, String host, String hostname, String path) {
        this.scheme = scheme;
        this.host = host;
        this.hostname = hostname;
        this.path = path;
    }

    /** {@code null} when it is not an absolute address. Without {@code http}, only the scheme is read. */
    static Address parse(String raw) {
        if (raw == null) return null;
        String url = raw.trim();
        int colon = url.indexOf(':');
        if (colon <= 0 || !isScheme(url.substring(0, colon))) return null;
        String scheme = url.substring(0, colon).toLowerCase(Locale.ROOT);
        if (!scheme.equals("http") && !scheme.equals("https")) return new Address(scheme, "", "", "");
        if (!url.startsWith("//", colon + 1)) return null;
        int start = colon + 3;
        int end = firstOf(url, start, "/?#\\");
        String authority = url.substring(url.lastIndexOf('@', end - 1) + 1 > start ? url.lastIndexOf('@', end - 1) + 1 : start, end)
                .toLowerCase(Locale.ROOT);
        int port = authority.lastIndexOf(':');
        if (port >= 0 && authority.indexOf(']', port) >= 0) port = -1; // inside an IPv6 address
        String hostname = port < 0 ? authority : authority.substring(0, port);
        String number = port < 0 ? "" : authority.substring(port + 1);
        if (hostname.isEmpty() || firstOf(hostname, 0, " \t\r\n") < hostname.length()) return null;
        boolean usual = number.isEmpty() || number.equals(scheme.equals("https") ? "443" : "80");
        int query = firstOf(url, end, "?#");
        String path = url.substring(end, query);
        return new Address(scheme, usual ? hostname : authority, hostname, path.isEmpty() ? "/" : path);
    }

    private static boolean isScheme(String text) {
        for (int i = 0; i < text.length(); i++) {
            char c = text.charAt(i);
            boolean letter = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
            if (!letter && (i == 0 || !((c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.'))) return false;
        }
        return true;
    }

    /** Where the first of {@code chars} is, or the end of the text. */
    static int firstOf(String text, int from, String chars) {
        int i = from;
        while (i < text.length() && chars.indexOf(text.charAt(i)) < 0) i++;
        return i;
    }

    /**
     * The address as a step carries it: without the query, the fragment, the user and the password, and with what in
     * the path can be a secret hidden ({@code full} keeps the path whole). Another scheme keeps only its name; what
     * cannot be read, nothing.
     */
    static String clean(String raw, boolean full) {
        Address a = parse(raw);
        if (a == null) return "";
        if (a.host.isEmpty()) return a.scheme + ":";
        return a.scheme + "://" + a.host + (full ? a.path : cleanPath(a.hostname, a.path));
    }

    /**
     * The address of a span: the same path, with the query, which goes through the redaction by name. What is not an
     * absolute address stays as it came.
     */
    static String cleanKeepingQuery(String raw, boolean full) {
        Address a = parse(raw);
        if (a == null || a.host.isEmpty()) return raw;
        String url = raw.trim();
        int query = firstOf(url, url.indexOf("//") + 2, "?#");
        return clean(url, full) + url.substring(query);
    }

    /** The path of a call to {@code hostname} without what can be a secret in it. */
    static String cleanPath(String hostname, String path) {
        if (path.isEmpty() || path.equals("/")) return path;
        if (isSecretHost(hostname)) return "/" + Redact.REDACTED;
        StringBuilder out = new StringBuilder(path.length());
        int from = 0;
        while (true) {
            int end = firstOf(path, from, "/");
            String segment = path.substring(from, end);
            out.append(isSecretSegment(segment) ? Redact.REDACTED : segment);
            if (end == path.length()) return out.toString();
            out.append('/');
            from = end + 1;
        }
    }

    private static boolean isSecretHost(String hostname) {
        for (String h : SECRET_HOSTS) if (h.startsWith("*.") ? hostname.endsWith(h.substring(1)) : hostname.equals(h)) return true;
        return false;
    }

    // a token, a key, an e-mail or an id that can stand for a person
    private static boolean isSecretSegment(String s) {
        if (s.length() >= MIN_ANY || s.indexOf('@') >= 0 || s.indexOf(':') >= 0 || s.contains("%40")) return true;
        if (s.length() < MIN_MIXED) return false;
        boolean digit = false;
        boolean letter = false;
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            digit |= c >= '0' && c <= '9';
            letter |= (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
        }
        return digit && letter;
    }

    /**
     * Does the {@code traceparent} go to this address? Each target is an exact host (with its port or not), the
     * subdomains of one ({@code *.example.com}), the beginning of a URL, an expression over the whole URL
     * ({@link Pattern}) or {@code *}, every address.
     */
    static boolean isTarget(String url, List<Object> targets) {
        if (targets.isEmpty()) return false;
        Address a = parse(url);
        if (a == null || a.host.isEmpty()) return false;
        for (Object target : targets) if (a.matches(target, url)) return true;
        return false;
    }

    private boolean matches(Object target, String url) {
        if (target instanceof Pattern) {
            try {
                return ((Pattern) target).matcher(url).find();
            } catch (RuntimeException | StackOverflowError e) {
                return false; // an app expression that fails matches nothing
            }
        }
        String t = (String) target;
        if (t.equals("*")) return true;
        if (t.contains("://")) {
            String lower = url.toLowerCase(Locale.ROOT);
            if (!lower.startsWith(t)) return false;
            // the beginning ends where a part of the address ends: /v2 is not /v2x
            return lower.length() == t.length() || t.endsWith("/") || "/?#".indexOf(lower.charAt(t.length())) >= 0;
        }
        if (t.startsWith("*.")) return hostname.endsWith(t.substring(1));
        return t.equals(hostname) || t.equals(host);
    }
}
