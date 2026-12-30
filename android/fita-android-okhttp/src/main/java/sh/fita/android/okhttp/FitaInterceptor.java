package sh.fita.android.okhttp;

import java.io.IOException;
import java.io.InterruptedIOException;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collection;
import java.util.Collections;
import java.util.List;
import java.util.Locale;
import java.util.regex.Pattern;
import okhttp3.Call;
import okhttp3.HttpUrl;
import okhttp3.Interceptor;
import okhttp3.Request;
import okhttp3.Response;
import sh.fita.android.FitaBridge;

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
 * <p>It only goes to the addresses the app names: an exact host ({@code api.shop.com}, with the port or not),
 * everything below a domain ({@code *.shop.com}), the beginning of a URL ({@code https://api.shop.com/v2}, which ends
 * where a part of the URL ends) or, in a list, an expression over the whole URL. Sent to another server, it would
 * hand over the trace id to someone outside the app. A call that already has the {@code traceparent} goes as it came, and any defect
 * here lets the call leave without the header.
 *
 * <p>With the device's traces turned on in Fita, each call through here also becomes a request there, to any address:
 * how long it took until the answer began, its status, or why there was none. {@code new FitaInterceptor()}, with no
 * address, does only that.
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

    /** The call's clock starts a little before this interceptor. */
    private static final long CLOSE_NANOS = 50_000_000;

    private final List<String> hosts = new ArrayList<>();
    private final List<String> domains = new ArrayList<>(); // .shop.com
    private final List<String> beginnings = new ArrayList<>();
    private final List<Pattern> expressions = new ArrayList<>();

    /**
     * The {@code traceparent} only for these: {@code api.shop.com}, {@code *.shop.com} or
     * {@code https://api.shop.com/v2}.
     */
    public FitaInterceptor(String... targets) {
        this(targets == null ? Collections.<String>emptyList() : Arrays.asList(targets));
    }

    /**
     * The {@code traceparent} only for these: {@code api.shop.com}, {@code *.shop.com},
     * {@code https://api.shop.com/v2} or a {@code Pattern} over the whole URL.
     */
    public FitaInterceptor(Collection<?> targets) {
        if (targets == null) return;
        for (Object t : targets) {
            if (t instanceof Pattern) expressions.add((Pattern) t);
            if (!(t instanceof String)) continue;
            String target = ((String) t).trim().toLowerCase(Locale.ROOT);
            if (target.contains("://")) beginnings.add(target);
            else if (target.startsWith("*.") && target.length() > 2) domains.add(target.substring(1));
            else if (!target.isEmpty() && !target.contains("*")) hosts.add(target);
        }
    }

    boolean allowed(HttpUrl url) {
        String host = url.host().contains(":") ? "[" + url.host() + "]" : url.host(); // IPv6
        if (hosts.contains(host) || hosts.contains(host + ":" + url.port())) return true;
        for (String domain : domains) if (host.endsWith(domain) && host.length() > domain.length()) return true;
        String whole = url.toString();
        String lower = whole.toLowerCase(Locale.ROOT);
        for (String beginning : beginnings) if (begins(lower, beginning)) return true;
        for (Pattern expression : expressions) if (finds(expression, whole)) return true;
        return false;
    }

    // it ends where a part of the URL ends: https://api.shop.com is not the beginning of https://api.shop.com.other.site
    private static boolean begins(String url, String beginning) {
        if (!url.startsWith(beginning)) return false;
        return beginning.endsWith("/") || url.length() == beginning.length() || "/?#".indexOf(url.charAt(beginning.length())) >= 0;
    }

    private static boolean finds(Pattern expression, String url) {
        try {
            return expression.matcher(url).find();
        } catch (RuntimeException | StackOverflowError e) {
            return false; // an app expression that fails matches nothing
        }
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
        FitaBridge.Call measured = FitaBridge.request(request.method(), request.url().toString());
        Request out = request;
        try {
            if (request.header("traceparent") == null && allowed(request.url())) {
                out = request.newBuilder().header("traceparent", measured == null ? traceparent() : measured.traceparent()).build();
            }
        } catch (RuntimeException e) {
            out = request;
        }
        if (measured == null) return chain.proceed(out);
        long from = System.nanoTime();
        try {
            Response response = chain.proceed(out);
            if (!isFromCache(response)) measured.answered(response.code());
            return response;
        } catch (IOException e) {
            Call call = chain.call();
            boolean late = isLate(call, System.nanoTime() - from);
            measured.failed(late ? new InterruptedIOException("timeout") : e, !late && call.isCanceled());
            throw e;
        }
    }

    /** Nothing went to the network: it is no request. */
    private static boolean isFromCache(Response response) {
        if (response.networkResponse() != null) return false;
        // 504: the app only wanted what was in the cache, and it wasn't
        return response.cacheResponse() != null || (response.code() == 504 && response.request().cacheControl().onlyIfCached());
    }

    /** OkHttp cancels the call that goes past its {@code callTimeout}, and it looks like one the app gave up on. */
    private static boolean isLate(Call call, long tookNanos) {
        long limit = call.timeout().timeoutNanos();
        return limit > 0 && tookNanos >= limit - CLOSE_NANOS;
    }
}
