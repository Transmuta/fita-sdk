package sh.fita;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.lang.reflect.Method;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.time.ZonedDateTime;
import java.time.format.DateTimeFormatter;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.CompletionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.zip.GZIPOutputStream;

/**
 * The sending: a {@code POST} through the standard library's {@link HttpClient}, with the default TLS
 * verification, a timeout, and without following redirects ({@code Redirect.NEVER}).
 *
 * <p>It returns what to do: it worked, try again (network, 408, 429, 5xx, with the {@code Retry-After}
 * when there is one) or give up (the rest of 4xx and redirects: rejected key, plan without the product,
 * invalid body, another host). Giving up means warning once and throwing it away: repeating a 401 does not
 * fix it and would waste the app's network.
 */
final class Transport {
    static final double MAX_BACKOFF = 5 * 60.0;
    /** The {@code code} of a redirect, which counts as a rejection. */
    static final String REDIRECT = "redirect";
    private static final int GZIP_FROM = 1024;
    private static final Duration TIMEOUT = Duration.ofSeconds(10);

    /** The result of a request. */
    static final class Result {
        final boolean ok;
        final boolean retry;
        final double retryAfter; // in seconds; negative when there was none
        final int status;
        final String code;

        Result(boolean ok, boolean retry, double retryAfter, int status, String code) {
            this.ok = ok;
            this.retry = retry;
            this.retryAfter = retryAfter;
            this.status = status;
            this.code = code;
        }
    }

    static final Result SENT = new Result(true, false, -1, 0, "");
    static final Result RETRY = new Result(false, true, -1, 0, "");

    /** The response of a call that reads the body ({@link #quietCall}). */
    static final class Response {
        final int status;
        final String etag;
        final byte[] body; // null when it went past the cap

        Response(int status, String etag, byte[] body) {
            this.status = status;
            this.etag = etag;
            this.body = body;
        }

        /** The JSON body. Without a 2xx or with the body past the cap, it throws. */
        Object json(int maxBytes, int maxDepth) throws Json.ParseException {
            if (status < 200 || status >= 300 || body == null) throw new IllegalStateException("http " + status);
            return Json.parse(body, maxBytes, maxDepth);
        }

        /** The {@code flags} of the JSON body, or {@code null}. */
        Object flags(int maxBytes, int maxDepth) throws Json.ParseException {
            Object parsed = json(maxBytes, maxDepth);
            return parsed instanceof Map ? ((Map<?, ?>) parsed).get("flags") : null;
        }
    }

    /** The backoff after one more failure, in seconds: 1, 2, 4… up to 5 min. {@code last}: the previous one, or 0. */
    static double nextBackoff(double last) {
        return Math.min(MAX_BACKOFF, last > 0 ? last * 2 : 1.0);
    }

    /** The headers of every request, except the errors' one. */
    static Map<String, String> bearer(Keys.Key key, String contentType) {
        Map<String, String> h = new LinkedHashMap<>();
        h.put("authorization", "Bearer " + key.reveal());
        if (contentType != null) h.put("content-type", contentType);
        h.put("user-agent", Version.USER_AGENT);
        return h;
    }

    /** The headers of the errors' envelope, which is Sentry's. */
    static Map<String, String> sentry(Keys.Key key) {
        Map<String, String> h = new LinkedHashMap<>();
        h.put("content-type", "application/x-sentry-envelope");
        h.put("x-sentry-auth", "Sentry sentry_version=7, sentry_key=" + key.reveal() + ", sentry_client=" + Version.USER_AGENT);
        h.put("user-agent", Version.USER_AGENT);
        return h;
    }

    // only exists from Java 21 on
    private static final Method SHUTDOWN = shutdownMethod();

    private final HttpClient client;
    private volatile boolean stopped;

    Transport() {
        // the HttpClient's threads are daemon too: nothing from the SDK keeps the process open
        ExecutorService executor = Executors.newCachedThreadPool(daemon("fita-http"));
        this.client = HttpClient.newBuilder()
                .followRedirects(HttpClient.Redirect.NEVER)
                .connectTimeout(TIMEOUT)
                .version(HttpClient.Version.HTTP_1_1)
                .executor(executor)
                .build();
    }

    private static Method shutdownMethod() {
        try {
            return HttpClient.class.getMethod("shutdownNow");
        } catch (NoSuchMethodException | SecurityException e) {
            return null;
        }
    }

    /**
     * Shuts down the {@link HttpClient}, with whatever is in flight. Without this, its network thread, parked
     * waiting for the system, makes the JVM wait 0.3 s longer to end.
     */
    void stop() {
        stopped = true;
        try {
            if (SHUTDOWN != null) SHUTDOWN.invoke(client);
        } catch (Exception | LinkageError e) {
            // it stays as it was
        }
    }

    boolean stopped() {
        return stopped;
    }

    private static ThreadFactory daemon(String name) {
        AtomicInteger n = new AtomicInteger();
        return r -> Threads.daemon(r, name + "-" + n.incrementAndGet());
    }

    private static byte[] gzip(byte[] body) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream(body.length / 4 + 64);
        try (GZIPOutputStream gz = new GZIPOutputStream(out)) {
            gz.write(body);
        }
        return out.toByteArray();
    }

    private static HttpRequest.Builder request(String url, Map<String, String> headers) {
        HttpRequest.Builder b = HttpRequest.newBuilder(URI.create(url)).timeout(TIMEOUT);
        for (Map.Entry<String, String> h : headers.entrySet()) b.header(h.getKey(), h.getValue());
        return b;
    }

    /** A {@code POST} with a timeout and gzip from 1 KB up. Never throws. */
    Result send(String url, Map<String, String> headers, byte[] body) {
        try {
            HttpRequest.Builder b = request(url, headers);
            byte[] payload = body;
            if (body.length >= GZIP_FROM) {
                try {
                    payload = gzip(body);
                    b.header("content-encoding", "gzip");
                } catch (IOException e) {
                    payload = body;
                }
            }
            HttpResponse<InputStream> response = client.send(
                    b.POST(HttpRequest.BodyPublishers.ofByteArray(payload)).build(),
                    HttpResponse.BodyHandlers.ofInputStream());
            int status = response.statusCode();
            byte[] raw;
            try (InputStream in = response.body()) {
                raw = read(in, 4096);
            }
            if (status >= 200 && status < 300) return SENT;
            if (status >= 300 && status < 400) {
                // repeating does not change the destination: warn and throw away, like a 4xx
                return new Result(false, false, -1, status, REDIRECT);
            }
            if (status == 408 || status == 429 || (status >= 500 && status != 501)) {
                return new Result(false, true, retryAfter(response.headers().firstValue("retry-after").orElse(null)), status, "");
            }
            return new Result(false, false, -1, status, refusalCode(status, raw));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return RETRY;
        } catch (Exception e) {
            return RETRY;
        }
    }

    /**
     * A {@code GET} (without a body) or a {@code POST} that reads the response up to {@code limit} bytes, outside
     * tracing. A network error comes out as {@link CompletionException}.
     */
    Response quietCall(String url, Map<String, String> headers, byte[] body, int limit) {
        return Bridge.quiet(() -> {
            try {
                return call(url, headers, body, limit);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new CompletionException(e);
            } catch (IOException e) {
                throw new CompletionException(e);
            }
        });
    }

    private Response call(String url, Map<String, String> headers, byte[] body, int limit) throws IOException, InterruptedException {
        HttpRequest.Builder b = request(url, headers);
        b = body == null ? b.GET() : b.POST(HttpRequest.BodyPublishers.ofByteArray(body));
        HttpResponse<InputStream> response = client.send(b.build(), HttpResponse.BodyHandlers.ofInputStream());
        byte[] raw;
        try (InputStream in = response.body()) {
            raw = read(in, limit + 1);
        }
        String etag = response.headers().firstValue("etag").orElse(null);
        return new Response(response.statusCode(), etag, raw.length > limit ? null : raw);
    }

    /** Reads up to {@code limit} bytes and stops (the rest of the body is not read). */
    private static byte[] read(InputStream in, int limit) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream(Math.min(limit, 8192));
        byte[] buf = new byte[8192];
        int left = limit;
        while (left > 0) {
            int n = in.read(buf, 0, Math.min(buf.length, left));
            if (n < 0) break;
            out.write(buf, 0, n);
            left -= n;
        }
        return out.toByteArray();
    }

    static double retryAfter(String header) {
        if (header == null || header.trim().isEmpty()) return -1;
        double seconds;
        try {
            seconds = Double.parseDouble(header.trim());
        } catch (NumberFormatException e) {
            try {
                ZonedDateTime when = ZonedDateTime.parse(header.trim(), DateTimeFormatter.RFC_1123_DATE_TIME);
                seconds = (when.toInstant().toEpochMilli() - System.currentTimeMillis()) / 1000.0;
            } catch (RuntimeException e2) {
                return -1;
            }
        }
        if (Double.isNaN(seconds) || seconds <= 0) return -1;
        return Math.min(seconds, MAX_BACKOFF);
    }

    private static String refusalCode(int status, byte[] body) {
        try {
            Object parsed = Json.parse(body, 4096, 8);
            Object error = parsed instanceof Map ? ((Map<?, ?>) parsed).get("error") : null;
            Object code = error instanceof Map ? ((Map<?, ?>) error).get("code") : null;
            if (code instanceof String) {
                String c = (String) code;
                return c.length() > 64 ? c.substring(0, 64) : c;
            }
        } catch (Json.ParseException | RuntimeException e) {
            // no readable code
        }
        return "http_" + status;
    }
}
