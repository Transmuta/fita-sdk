package sh.fita;

import java.net.IDN;
import java.net.URI;
import java.net.URISyntaxException;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The project's key and the ingest host (https://fita.sh/docs/sdk, "Configuration").
 *
 * <p>The key says the region and the kind: {@code fita_<region>_sec_…} (the secret one, server only) and
 * {@code fita_<region>_pub_…} (the public one, in the browser and on mobile). The public api's key
 * ({@code fita_<region>_api_…}) does not send data, and is rejected here so it does not end up in the wrong
 * place.
 *
 * <p>The host is the region's ({@code https://in-br.fita.sh}) or the {@code host} from the configuration,
 * which can only be HTTPS. HTTP is only good for the machine itself ({@code localhost}, {@code 127.0.0.1},
 * {@code [::1]}), in development: the key goes in every request, and cannot cross the network unencrypted.
 */
final class Keys {
    private Keys() {}

    private static final Pattern KEY = Pattern.compile("fita_([a-z]{2})_(sec|pub)_[A-Za-z0-9_-]{8,200}");
    private static final Pattern API_KEY = Pattern.compile("fita_[a-z]{2}_api_.*", Pattern.DOTALL);
    private static final Pattern HOSTNAME = Pattern.compile("[a-z0-9.-]+");

    /**
     * The key, parsed. {@code error} says why it is no good, and then the other fields are null. Its text only
     * comes out through {@link #reveal()}, at the time of the request: the field is {@code transient}, so whoever
     * dumps an object by its fields (Gson, {@code ReflectionToStringBuilder}) does not get it.
     */
    static final class Key {
        private final transient String value;
        final String region;
        final String kind; // "secret" or "public"
        final String error;

        private Key(String value, String region, String kind, String error) {
            this.value = value;
            this.region = region;
            this.kind = kind;
            this.error = error;
        }

        boolean ok() {
            return error == null;
        }

        /** Is it the browser and mobile key, which only sends events and reads flags? */
        boolean isPublic() {
            return "public".equals(kind);
        }

        /** The whole key, for the request header and nothing else. */
        String reveal() {
            return value;
        }

        @Override
        public String toString() {
            // the key never goes whole into a text
            return ok() ? "Key(" + region + ", " + kind + ")" : "Key(" + error + ")";
        }
    }

    static Key parseKey(String raw) {
        if (raw == null || raw.trim().isEmpty()) return new Key(null, null, null, "no key");
        String value = raw.trim();
        if (API_KEY.matcher(value).lookingAt()) {
            return new Key(null, null, null, "the public api's key does not send data: use the project's ingest key");
        }
        Matcher m = KEY.matcher(value);
        if (!m.matches()) {
            return new Key(null, null, null, "the key is not in Fita's format (fita_br_sec_… or fita_br_pub_…)");
        }
        return new Key(value, m.group(1), "sec".equals(m.group(2)) ? "secret" : "public", null);
    }

    /** The ingest host, without a trailing slash, or {@code null} if it is not safe. */
    static String safeHost(String raw) {
        if (raw == null) return null;
        String text = raw.trim();
        if (text.isEmpty()) return null;
        for (int i = 0; i < text.length(); i++) {
            char c = text.charAt(i);
            if (c <= 0x20 || Character.isWhitespace(c) || Character.isSpaceChar(c) || c == 0x7f) return null;
        }
        URI url;
        try {
            url = new URI(text);
        } catch (URISyntaxException e) {
            return null;
        }
        String scheme = url.getScheme() == null ? "" : url.getScheme().toLowerCase(Locale.ROOT);
        if (url.isOpaque() || url.getRawUserInfo() != null || url.getRawQuery() != null || url.getRawFragment() != null) {
            return null;
        }
        // "?" and "#" alone, with nothing after them, are no good either
        if (text.indexOf('?') >= 0 || text.indexOf('#') >= 0 || text.indexOf('@') >= 0) return null;
        String host = url.getHost();
        if (host == null || host.isEmpty()) return null;
        host = host.toLowerCase(Locale.ROOT);
        boolean local = host.equals("localhost") || host.equals("127.0.0.1") || host.equals("[::1]");
        if (!(scheme.equals("https") || (scheme.equals("http") && local))) return null;
        String netloc;
        if (host.startsWith("[")) {
            if (!host.equals("[::1]")) return null;
            netloc = "[::1]";
        } else {
            String ascii;
            try {
                ascii = IDN.toASCII(host, IDN.ALLOW_UNASSIGNED).toLowerCase(Locale.ROOT);
            } catch (IllegalArgumentException e) {
                return null;
            }
            if (!HOSTNAME.matcher(ascii).matches()) return null;
            netloc = ascii;
        }
        int port = url.getPort();
        int defaultPort = scheme.equals("https") ? 443 : 80;
        if (port != -1 && port != defaultPort) netloc = netloc + ":" + port;
        String path = url.getRawPath() == null ? "" : url.getRawPath();
        String out = scheme + "://" + netloc + path;
        while (out.endsWith("/")) out = out.substring(0, out.length() - 1);
        return out;
    }

    /** The host of the key's region. */
    static String regionHost(String region) {
        return "https://in-" + region + ".fita.sh";
    }
}
