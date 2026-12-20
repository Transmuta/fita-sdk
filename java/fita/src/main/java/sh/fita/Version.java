package sh.fita;

import java.io.InputStream;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Properties;

/** The SDK's name and version, which go in every request. The build writes the version ({@code fita-version.properties}). */
final class Version {
    private Version() {}

    static final String VALUE = load();
    static final String USER_AGENT = "fita-sh-java/" + VALUE;

    /** Who sent it, in the errors' envelope and in the metrics' scope. */
    static Map<String, Object> sdk() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("name", "fita-sh.java");
        m.put("version", VALUE);
        return m;
    }

    private static String load() {
        try (InputStream in = Version.class.getResourceAsStream("fita-version.properties")) {
            if (in != null) {
                Properties p = new Properties();
                p.load(in);
                String v = p.getProperty("version");
                if (v != null && !v.trim().isEmpty()) return v.trim();
            }
        } catch (Exception e) {
            // without the file, the version stays unknown
        }
        return "0.0.0";
    }
}
