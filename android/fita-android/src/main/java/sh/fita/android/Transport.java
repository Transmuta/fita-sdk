package sh.fita.android;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.text.ParsePosition;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;
import java.util.TimeZone;
import java.util.zip.GZIPOutputStream;

/**
 * The sending: a {@code POST} through Android's {@link HttpURLConnection}, with the system's TLS verification
 * (the SDK does not replace the {@code SSLSocketFactory} or the {@code HostnameVerifier}), a timeout, and
 * without following redirects.
 *
 * <p>It returns what to do: it worked, try again (network, 408, 429, 5xx, with the {@code Retry-After} when
 * there is one) or give up (the rest of 4xx and redirects: rejected key, plan without the product, invalid
 * body, another host). Giving up means warning once and throwing it away: repeating a 401 does not fix it and
 * would waste the user's battery and data plan.
 */
class Transport {
    static final String USER_AGENT = "fita-sh-android/" + Version.VALUE;
    /** The {@code code} of a redirect, which counts as a rejection. */
    static final String REDIRECT = "redirect";
    private static final double MAX_BACKOFF = 5 * 60.0;
    private static final int GZIP_FROM = 1024;
    private static final int TIMEOUT_MS = 10_000;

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

    /** Fita received it. */
    static final Result SENT = new Result(true, false, -1, 0, "");
    /** It did not get there: try again, with the queue's backoff. */
    static final Result RETRY = new Result(false, true, -1, 0, "");

    /** The response of a request that reads the body. */
    static final class Response {
        final int status;
        final byte[] body; // null when it went past the cap

        Response(int status, byte[] body) {
            this.status = status;
            this.body = body;
        }
    }

    /**
     * The backoff after one more failure, in seconds: 1, 2, 4… up to {@code max}. {@code last}: the previous
     * one, or 0.
     */
    static double nextBackoff(double last, double max) {
        return Math.min(max, last > 0 ? last * 2 : 1.0);
    }

    /** A queue's backoff after one more failure: up to 5 min. */
    static double nextBackoff(double last) {
        return nextBackoff(last, MAX_BACKOFF);
    }

    /** The headers of every JSON request. */
    static Map<String, String> bearer(Keys.Key key) {
        Map<String, String> h = new LinkedHashMap<>();
        h.put("authorization", "Bearer " + key.value);
        h.put("content-type", "application/json");
        h.put("user-agent", USER_AGENT);
        return h;
    }

    /** The headers of the errors' envelope, which is Sentry's. */
    static Map<String, String> sentry(Keys.Key key) {
        Map<String, String> h = new LinkedHashMap<>();
        h.put("content-type", "application/x-sentry-envelope");
        h.put("x-sentry-auth", "Sentry sentry_version=7, sentry_key=" + key.value + ", sentry_client=" + USER_AGENT);
        h.put("user-agent", USER_AGENT);
        return h;
    }

    private static byte[] gzip(byte[] body) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream(body.length / 4 + 64);
        try (GZIPOutputStream gz = new GZIPOutputStream(out)) {
            gz.write(body);
        }
        return out.toByteArray();
    }

    private static HttpURLConnection open(String url) throws IOException {
        HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
        c.setInstanceFollowRedirects(false);
        c.setConnectTimeout(TIMEOUT_MS);
        c.setReadTimeout(TIMEOUT_MS);
        c.setUseCaches(false);
        return c;
    }

    private static HttpURLConnection open(String url, Map<String, String> headers, int length) throws IOException {
        HttpURLConnection c = open(url);
        c.setRequestMethod("POST");
        c.setDoOutput(true);
        c.setFixedLengthStreamingMode(length);
        for (Map.Entry<String, String> h : headers.entrySet()) c.setRequestProperty(h.getKey(), h.getValue());
        return c;
    }

    // the response body, up to limit bytes; empty if there was none
    private static byte[] body(HttpURLConnection c, int status, int limit) throws IOException {
        InputStream open;
        try {
            open = status >= 400 ? c.getErrorStream() : c.getInputStream();
        } catch (IOException e) {
            return new byte[0];
        }
        if (open == null) return new byte[0];
        try (InputStream in = open) {
            return read(in, limit);
        }
    }

    /** Is it an answer that may be another one later? */
    static boolean isWorthRepeating(int status) {
        return status == 408 || status == 429 || (status >= 500 && status != 501);
    }

    /** A {@code POST} with a timeout and gzip from 1 KB up. Never throws. */
    Result send(String url, Map<String, String> headers, byte[] body) {
        HttpURLConnection c = null;
        try {
            byte[] payload = body;
            boolean zipped = false;
            if (body.length >= GZIP_FROM) {
                try {
                    payload = gzip(body);
                    zipped = true;
                } catch (IOException e) {
                    payload = body;
                }
            }
            c = open(url, headers, payload.length);
            if (zipped) c.setRequestProperty("content-encoding", "gzip");
            try (OutputStream out = c.getOutputStream()) {
                out.write(payload);
            }
            int status = c.getResponseCode();
            // read even when it is of no use: it is what leaves the connection ready for the next request
            byte[] raw = body(c, status, 4096);
            if (status >= 200 && status < 300) return SENT;
            if (status >= 300 && status < 400) {
                // repeating does not change the destination: warn and throw away, like a 4xx
                return new Result(false, false, -1, status, REDIRECT);
            }
            if (isWorthRepeating(status)) {
                return new Result(false, true, retryAfter(c.getHeaderField("retry-after")), status, "");
            }
            return new Result(false, false, -1, status, refusalCode(status, raw));
        } catch (Throwable e) {
            if (c != null) c.disconnect();
            return RETRY;
        }
    }

    /** A {@code POST} that reads the response up to {@code limit} bytes. Throws the network error. */
    Response call(String url, Map<String, String> headers, byte[] body, int limit) throws IOException {
        HttpURLConnection c = open(url, headers, body.length);
        try {
            try (OutputStream out = c.getOutputStream()) {
                out.write(body);
            }
            int status = c.getResponseCode();
            byte[] raw = body(c, status, limit + 1);
            return new Response(status, raw.length > limit ? null : raw);
        } catch (IOException | RuntimeException e) {
            c.disconnect();
            throw e;
        }
    }

    /** A {@code GET} that reads the response up to {@code limit} bytes. Throws the network error. */
    Response get(String url, int limit) throws IOException {
        HttpURLConnection c = open(url);
        try {
            c.setRequestProperty("user-agent", USER_AGENT);
            int status = c.getResponseCode();
            byte[] raw = body(c, status, limit + 1);
            return new Response(status, raw.length > limit ? null : raw);
        } catch (IOException | RuntimeException e) {
            c.disconnect();
            throw e;
        }
    }

    /** Reads up to {@code limit} bytes and stops (the rest of the body is not read). */
    static byte[] read(InputStream in, int limit) throws IOException {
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

    /**
     * The {@code Retry-After} in seconds (a number or a date), up to 5 min; negative if there was none or it is
     * in the past.
     */
    static double retryAfter(String header) {
        if (header == null || header.trim().isEmpty()) return -1;
        double seconds;
        try {
            seconds = Double.parseDouble(header.trim());
        } catch (NumberFormatException e) {
            SimpleDateFormat http = new SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss zzz", Locale.US);
            http.setTimeZone(TimeZone.getTimeZone("GMT"));
            Date when = http.parse(header.trim(), new ParsePosition(0));
            if (when == null) return -1;
            seconds = (when.getTime() - System.currentTimeMillis()) / 1000.0;
        }
        if (Double.isNaN(seconds) || seconds <= 0) return -1;
        return Math.min(seconds, MAX_BACKOFF);
    }

    // the code Fita puts in the body of a rejection, or http_<status>
    private static String refusalCode(int status, byte[] body) {
        try {
            Object parsed = Json.parse(body, 4096, 8);
            Object error = parsed instanceof Map ? ((Map<?, ?>) parsed).get("error") : null;
            Object code = error instanceof Map ? ((Map<?, ?>) error).get("code") : null;
            if (code instanceof String) return Text.cut((String) code, 64);
        } catch (Json.ParseException | RuntimeException e) {
            // no readable code
        }
        return "http_" + status;
    }
}
