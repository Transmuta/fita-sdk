package sh.fita.android;

import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * What a span may say of an address and of a screen ({@code urls} and {@code screens} in {@code
 * contract/device_spans.json}). Fita cleans them again; here it is so that nothing personal leaves the device.
 */
final class SpanAddress {
    private static final int MAX_ADDRESS = 1000;
    private static final int MAX_SCREEN = 300;
    private static final int MIN_MIXED = 16;
    private static final int MIN_ANY = 32;
    // http(s)://[user[:password]@]host[:port][/path], up to the query or the fragment
    private static final Pattern HTTP = Pattern.compile(
            "(https?)://(?:[^/?#\\\\]*@)?(\\[[0-9a-f:.]+\\]|[^\\s/?#@:\\\\\\[\\]]+)(?::([0-9]{0,5}))?(/[^?#]*)?(?:[?#].*)?",
            Pattern.CASE_INSENSITIVE | Pattern.DOTALL);
    private static final Pattern SPACE = Pattern.compile("\\s");
    // the ones that carry the secret in the path; the ones with a dot take the subdomains
    private static final String[] SECRET_HOSTS = {
        "hooks.slack.com", "discord.com", "discordapp.com", "api.telegram.org", "webhook.office.com",
        ".webhook.office.com", "outlook.office.com",
    };
    private static final Pattern NUMBER = Pattern.compile("[0-9][0-9 .\\-_+()]*");
    private static final Pattern UUID = Pattern.compile("[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", Pattern.CASE_INSENSITIVE);

    final String url;
    final String path;

    private SpanAddress(String url, String path) {
        this.url = Text.cut(url, MAX_ADDRESS);
        this.path = Text.cut(path, MAX_ADDRESS);
    }

    /** Without the user, the query and the fragment, and with a clean path; {@code null} for what is not HTTP. */
    static SpanAddress of(String raw) {
        Matcher m = HTTP.matcher(raw.trim());
        if (!m.matches()) return null;
        String scheme = m.group(1).toLowerCase(Locale.ROOT);
        String host = m.group(2).toLowerCase(Locale.ROOT);
        String port = m.group(3);
        boolean usual = port == null || port.isEmpty() || port.equals(scheme.equals("http") ? "80" : "443");
        String path = m.group(4) == null ? "/" : SPACE.matcher(m.group(4).replace('\\', '/')).replaceAll("%20");
        String clean = cleanPath(host, path);
        return new SpanAddress(scheme + "://" + host + (usual ? "" : ":" + port) + clean, clean);
    }

    private static String cleanPath(String host, String path) {
        for (String secret : SECRET_HOSTS) {
            if (secret.startsWith(".") ? host.endsWith(secret) : host.equals(secret)) return path.equals("/") ? path : "/" + Redact.REDACTED;
        }
        return each(path, segment -> isSecret(segment) ? Redact.REDACTED : segment);
    }

    private static boolean isSecret(String segment) {
        return segment.length() >= MIN_ANY || segment.indexOf('@') >= 0 || segment.indexOf(':') >= 0 || segment.contains("%40") || isMixed(segment);
    }

    /** The template of a screen: {@code /order/:id}, also when the app gave {@code /order/8123}. Empty without a name. */
    static String screen(String name) {
        if (name == null) return "";
        int end = 0;
        while (end < name.length() && name.charAt(end) != '?' && name.charAt(end) != '#') end++;
        String path = name.substring(0, end).trim();
        if (path.isEmpty()) return "";
        int start = 0;
        while (start < path.length() && path.charAt(start) == '/') start++;
        return Text.cut(each("/" + path.substring(start), piece -> isFilled(piece) ? ":id" : piece), MAX_SCREEN);
    }

    /** Did this piece come filled in? The parameter of a template ({@code :id}) starts with a colon. */
    private static boolean isFilled(String piece) {
        if (NUMBER.matcher(piece).matches() || UUID.matcher(piece).matches() || piece.indexOf('@') >= 0 || piece.indexOf(':') > 0) return true;
        String lower = piece.toLowerCase(Locale.ROOT);
        if (lower.contains("%40") || lower.contains("%3a")) return true;
        for (String part : piece.split("[-_.]", -1)) if (isMixed(part)) return true;
        return false;
    }

    /** A long piece with letters and digits: a token, a key or an id. */
    private static boolean isMixed(String text) {
        boolean digit = false;
        boolean letter = false;
        for (int i = 0; i < text.length(); i++) {
            digit |= DriverText.isDigit(text.charAt(i));
            char c = (char) (text.charAt(i) | 0x20);
            letter |= c >= 'a' && c <= 'z';
        }
        return text.length() >= MIN_MIXED && digit && letter;
    }

    private interface Piece {
        String clean(String piece);
    }

    private static String each(String path, Piece piece) {
        StringBuilder out = new StringBuilder(path.length());
        for (int from = 0; from <= path.length(); ) {
            int slash = path.indexOf('/', from);
            int end = slash < 0 ? path.length() : slash;
            out.append(piece.clean(path.substring(from, end)));
            if (slash >= 0) out.append('/');
            from = end + 1;
        }
        return out.toString();
    }
}
