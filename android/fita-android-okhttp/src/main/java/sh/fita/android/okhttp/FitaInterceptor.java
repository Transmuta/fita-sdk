package sh.fita.android.okhttp;

import java.io.IOException;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collection;
import java.util.Collections;
import java.util.List;
import java.util.Locale;
import okhttp3.Interceptor;
import okhttp3.Request;
import okhttp3.Response;

/**
 * The {@code traceparent} (W3C Trace Context) in OkHttp calls (and in Retrofit's, which uses OkHttp) to the
 * app's own API: the server's trace starts at the user's tap.
 *
 * <pre>{@code
 * OkHttpClient client = new OkHttpClient.Builder()
 *     .addInterceptor(new FitaInterceptor("api.shop.com"))
 *     .build();
 * }</pre>
 *
 * <p>It only goes to the hosts the app names: the exact name ({@code api.shop.com}) or a domain and
 * everything below it ({@code *.shop.com}). Sent to another server, it would hand over the trace id to
 * someone outside the app. A call that already has the {@code traceparent} goes as it came, and any defect
 * here lets the call leave without the header.
 */
public final class FitaInterceptor implements Interceptor {
    private static final SecureRandom RANDOM = new SecureRandom();
    private static final char[] HEX = "0123456789abcdef".toCharArray();

    /**
     * The mark of a span id created on a device (the contract's {@code span_id_prefix}). Fita does not receive
     * this span: without the mark, the server's request would have a parent nobody knows and would disappear
     * from the Requests list.
     */
    private static final String SPAN_ID_PREFIX = "f17af17a";

    private final List<String> exact = new ArrayList<>();
    private final List<String> suffixes = new ArrayList<>();

    /** The {@code traceparent} only for these hosts ({@code api.shop.com} or {@code *.shop.com}). */
    public FitaInterceptor(String... hosts) {
        this(hosts == null ? Collections.<String>emptyList() : Arrays.asList(hosts));
    }

    /** The {@code traceparent} only for these hosts ({@code api.shop.com} or {@code *.shop.com}). */
    public FitaInterceptor(Collection<String> hosts) {
        if (hosts == null) return;
        for (String h : hosts) {
            if (h == null) continue;
            String host = h.trim().toLowerCase(Locale.ROOT);
            if (host.startsWith("*.") && host.length() > 2) suffixes.add(host.substring(1));
            else if (!host.isEmpty() && !host.contains("*")) exact.add(host);
        }
    }

    boolean allowed(String host) {
        if (host == null) return false;
        String h = host.toLowerCase(Locale.ROOT);
        if (exact.contains(h)) return true;
        for (String s : suffixes) if (h.endsWith(s) && h.length() > s.length()) return true;
        return false;
    }

    static String traceparent() {
        byte[] bytes = new byte[20];
        RANDOM.nextBytes(bytes);
        // the trace id cannot be all zeros (the W3C rejects it), nor can what comes after the mark (the contract)
        bytes[0] |= 1;
        bytes[19] |= 1;
        StringBuilder sb = new StringBuilder(55).append("00-");
        for (int i = 0; i < 20; i++) {
            if (i == 16) sb.append('-').append(SPAN_ID_PREFIX);
            sb.append(HEX[(bytes[i] >> 4) & 15]).append(HEX[bytes[i] & 15]);
        }
        return sb.append("-01").toString();
    }

    @Override
    public Response intercept(Chain chain) throws IOException {
        Request request = chain.request();
        Request out = request;
        try {
            if (request.header("traceparent") == null && allowed(request.url().host())) {
                out = request.newBuilder().header("traceparent", traceparent()).build();
            }
        } catch (RuntimeException e) {
            out = request;
        }
        return chain.proceed(out);
    }
}
