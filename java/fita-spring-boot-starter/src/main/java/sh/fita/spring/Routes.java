package sh.fita.spring;

/** The route template, for request metrics. */
final class Routes {
    private Routes() {}

    /**
     * The template with the app's prefix, or {@code null} without one. {@code /**} is the one for Spring's static
     * files, which every unknown URL goes through: it is not a route of the app.
     */
    static String of(String prefix, String pattern) {
        if (pattern == null || pattern.isEmpty() || pattern.equals("/**")) return null;
        return prefix == null || prefix.isEmpty() || prefix.equals("/") ? pattern : prefix + pattern;
    }
}
