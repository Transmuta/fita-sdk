package sh.fita;

import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;

/**
 * The requests nobody is behind: the orchestrator's health probe and the scrape of the metrics endpoint
 * ({@code contract/routine.json}), and the static files of the site ({@code contract/static-assets.json}). Each one
 * became a trace that spent the plan's quota and filled the search with lines nobody opens. They become neither a
 * trace nor a point of {@code http.server.request.duration}.
 */
final class Routine {
    static final List<String> DEFAULT_PATHS = List.of("/health", "/healthz", "/ready", "/readyz", "/livez", "/metrics");

    private static final Set<String> EXTENSIONS = Set.of(
            "ico", "png", "jpg", "jpeg", "gif", "svg", "css", "js", "woff", "woff2", "ttf", "eot", "webp", "avif");
    // the metadata of the site, and SvelteKit's version, which the page asks for to know a new deploy is out
    private static final Set<String> FILES = Set.of(
            "/robots.txt", "/sitemap.xml", "/manifest.json", "/browserconfig.xml", "/_app/version.json");
    private static final List<String> BUILD_FOLDERS = List.of("/_app/immutable/", "/_next/static/", "/_nuxt/");

    private final List<String> paths;
    private final boolean staticFiles;

    /** {@code paths}: from {@link #paths}; {@code staticFiles}: a GET to a static file is routine too. */
    Routine(List<String> paths, boolean staticFiles) {
        this.paths = paths;
        this.staticFiles = staticFiles;
    }

    /** Is the request routine? {@code path} is the address's, with the query or not. Never throws. */
    boolean covers(String method, String path) {
        if (path == null) return false;
        return isIgnored(path, paths) || (staticFiles && isStaticFile(method, path));
    }

    /** The list in force: the default one plus the app's, or none when the app keeps the routine. */
    static List<String> paths(List<String> extra, boolean keepRoutine) {
        if (keepRoutine) return List.of();
        Set<String> out = new LinkedHashSet<>(DEFAULT_PATHS);
        for (String p : extra) if (p != null && !p.trim().isEmpty()) out.add(normalize(p.trim()));
        return List.copyOf(out);
    }

    /** The pieces of a list separated by commas, as the environment variables write it. */
    static List<String> split(String value) {
        List<String> out = new ArrayList<>();
        if (value == null) return out;
        for (String piece : value.split(",", -1)) if (!piece.trim().isEmpty()) out.add(piece.trim());
        return out;
    }

    // with the leading slash and without the trailing one
    private static String normalize(String path) {
        String p = path.startsWith("/") ? path : "/" + path;
        int end = p.length();
        while (end > 1 && p.charAt(end - 1) == '/') end--;
        return p.substring(0, end);
    }

    static boolean isIgnored(String path, List<String> paths) {
        if (paths.isEmpty()) return false;
        String bare = normalize(routed(path.substring(0, Address.firstOf(path, 0, "?#"))));
        for (String ignored : paths) {
            if (bare.equals(ignored) || (bare.startsWith(ignored) && bare.charAt(ignored.length()) == '/')) return true;
        }
        return false;
    }

    /**
     * The path as the server routes it: {@code .} and {@code ..} resolved (escaped too) and the escapes decoded.
     * Without it, {@code /healthz/../admin} would pass for the probe, and the request to /admin would go untraced.
     */
    private static String routed(String path) {
        if (path.indexOf('.') < 0 && path.indexOf('%') < 0) return path;
        List<String> out = new ArrayList<>();
        String[] segments = path.split("/", -1);
        for (int i = 0; i < segments.length; i++) {
            String s = segments[i].toLowerCase(Locale.ROOT).replace("%2e", ".");
            boolean up = s.equals("..");
            if (!up && !s.equals(".")) {
                out.add(segments[i]);
                continue;
            }
            if (up && out.size() > 1) out.remove(out.size() - 1);
            // at the end, it is the folder: with the slash
            if (i == segments.length - 1) out.add("");
        }
        return decode(String.join("/", out));
    }

    /** The %-escapes as text, or the text as it came if one of them is not UTF-8. */
    private static String decode(String text) {
        if (text.indexOf('%') < 0) return text;
        byte[] in = text.getBytes(StandardCharsets.UTF_8);
        byte[] out = new byte[in.length];
        int n = 0;
        for (int i = 0; i < in.length; i++) {
            if (in[i] != '%') {
                out[n++] = in[i];
                continue;
            }
            int high = i + 2 < in.length ? Character.digit(in[i + 1], 16) : -1;
            int low = high < 0 ? -1 : Character.digit(in[i + 2], 16);
            if (low < 0) return text;
            out[n++] = (byte) (high * 16 + low);
            i += 2;
        }
        try {
            return StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(out, 0, n)).toString();
        } catch (CharacterCodingException e) {
            return text;
        }
    }

    static boolean isStaticFile(String method, String path) {
        if (!"GET".equalsIgnoreCase(method)) return false;
        String bare = path.substring(0, Address.firstOf(path, 0, "?#"));
        if (EXTENSIONS.contains(bare.substring(bare.lastIndexOf('.') + 1)) && bare.indexOf('.') >= 0) return true;
        if (FILES.contains(bare)) return true;
        for (String folder : BUILD_FOLDERS) if (bare.startsWith(folder)) return true;
        return false;
    }
}
