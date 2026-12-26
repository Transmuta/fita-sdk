package sh.fita.tracing;

import io.opentelemetry.api.common.AttributeKey;
import java.util.function.Function;

/** The HTTP attributes of a span, by the names of today's conventions and by those from before. */
final class HttpAttributes {
    private HttpAttributes() {}

    private static final AttributeKey<String> METHOD = AttributeKey.stringKey("http.request.method");
    private static final AttributeKey<String> OLD_METHOD = AttributeKey.stringKey("http.method");
    private static final AttributeKey<String> MICROMETER_METHOD = AttributeKey.stringKey("method");
    private static final AttributeKey<String> FULL = AttributeKey.stringKey("url.full");
    private static final AttributeKey<String> OLD_FULL = AttributeKey.stringKey("http.url");
    private static final AttributeKey<String> PATH = AttributeKey.stringKey("url.path");
    private static final AttributeKey<String> OLD_PATH = AttributeKey.stringKey("http.target");
    private static final AttributeKey<Long> STATUS = AttributeKey.longKey("http.response.status_code");
    private static final AttributeKey<Long> OLD_STATUS = AttributeKey.longKey("http.status_code");

    /** Reads one: {@code ReadableSpan.getAttribute} or {@code Attributes.get}. */
    interface Reader {
        <T> T get(AttributeKey<T> key);
    }

    private static <T> T first(Reader from, AttributeKey<T> key, AttributeKey<T> old) {
        T v = from.get(key);
        return v != null ? v : from.get(old);
    }

    static String method(Reader span) {
        return first(span, METHOD, OLD_METHOD);
    }

    /** The method, by Micrometer's name for it too. */
    static String anyMethod(Reader span) {
        String method = method(span);
        return method != null ? method : span.get(MICROMETER_METHOD);
    }

    static String url(Reader span) {
        return first(span, FULL, OLD_FULL);
    }

    static Long status(Reader span) {
        return first(span, STATUS, OLD_STATUS);
    }

    static boolean isHttp(Reader span) {
        return method(span) != null || url(span) != null;
    }

    /** The path of the request the app received, or {@code null}. */
    static String path(Reader span) {
        String path = first(span, PATH, OLD_PATH);
        if (path != null) return path;
        String url = url(span);
        if (url == null) return null;
        int host = url.indexOf("://");
        int start = host < 0 ? 0 : url.indexOf('/', host + 3);
        return start < 0 ? "/" : url.substring(start);
    }

    /** The host in an address, without the port. */
    static String host(Function<String, Object> attribute) {
        for (String name : new String[] {"server.address", "net.peer.name", "http.host"}) {
            Object v = attribute.apply(name);
            if (v instanceof String) return ((String) v).replaceFirst(":[0-9]+$", "");
        }
        return "";
    }
}
