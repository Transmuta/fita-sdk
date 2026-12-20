package sh.fita.android.gradle;

import groovy.json.JsonException;
import groovy.json.JsonSlurper;
import java.io.IOException;
import java.io.InputStream;
import java.net.URI;
import java.net.URLEncoder;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpRequest.BodyPublishers;
import java.net.http.HttpResponse;
import java.net.http.HttpResponse.BodyHandlers;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.Map;

/**
 * Fita's entry point for symbols: {@code POST /v1/symbols} with the file in the body and the secret key in the
 * header, and {@code GET /v1/symbols/<id>} until Fita finishes reading. It does not follow redirects (the key
 * would go to another host), and the key never shows up in a message.
 */
final class SymbolsClient {
    /** So that the tests do not really wait. */
    interface Sleeper {
        void sleep(long ms) throws InterruptedException;
    }

    /** The cap of one upload. */
    static final long MAX_BYTES = 95L * 1024 * 1024;
    static final int ATTEMPTS = 3;
    private static final long POLL_MS = 2000;
    private static final long POLL_LIMIT_MS = 5 * 60_000;
    private static final long MAX_WAIT_MS = 60_000;
    private static final Duration CONNECT = Duration.ofSeconds(10);
    // the upload of 95 MB on a slow network, and the response, which waits up to 25 s for the file to be read
    private static final Duration READ = Duration.ofMinutes(5);

    private final String key;
    private final String host;
    private final Sleeper sleeper;
    // never follows redirects; and, on a 401, returns Fita's message, which HttpURLConnection swallows
    private final HttpClient http =
            HttpClient.newBuilder().version(HttpClient.Version.HTTP_1_1).followRedirects(HttpClient.Redirect.NEVER).connectTimeout(CONNECT).build();

    private SymbolsClient(String key, String host, Sleeper sleeper) {
        this.key = key;
        this.host = host;
        this.sleeper = sleeper;
    }

    /** Checks the key and the host before sending anything. Without {@code host}, that of the key's region. */
    static SymbolsClient open(String rawKey, String rawHost, Sleeper sleeper) throws SymbolsException {
        Keys.Key key = Keys.parseKey(rawKey);
        if (!key.ok()) throw new SymbolsException("key", "FITA_KEY is no good: " + key.error);
        if (!"secret".equals(key.kind)) {
            throw new SymbolsException("public_key", "FITA_KEY is the public key, and symbols need the project's secret key (fita_"
                    + key.region + "_sec_…), only in CI");
        }
        String host = rawHost == null || rawHost.isBlank() ? Keys.regionHost(key.region) : Keys.safeHost(rawHost);
        if (host == null) {
            throw new SymbolsException("host", "the ingest host (FITA_HOST) must be HTTPS (HTTP only for localhost)");
        }
        return new SymbolsClient(key.value, host, sleeper);
    }

    String host() {
        return host;
    }

    private record Answer(int status, String retryAfter, Map<?, ?> json) {
        String text(String name) {
            return json.get(name) instanceof String s ? s : "";
        }

        Map<?, ?> error() {
            return json.get("error") instanceof Map<?, ?> m ? m : Map.of();
        }
    }

    /**
     * Sends a file and waits for Fita to read it: {@code ready}, or {@code processing} when it takes more than
     * 5 minutes (the upload arrived, and the reading finishes without the build).
     */
    String send(Path file, Map<String, String> params) throws SymbolsException, InterruptedException {
        long size;
        try {
            size = Files.size(file);
        } catch (IOException e) {
            throw new SymbolsException("file", "could not read " + file.getFileName() + ": " + e.getMessage());
        }
        if (size > MAX_BYTES) {
            throw new SymbolsException("too_large", "the upload is " + size / (1024 * 1024)
                    + " MB, and the cap is 95 MB. Send this one with sentry-cli (debug-files upload), which sends in chunks");
        }
        StringBuilder url = new StringBuilder(host).append("/v1/symbols");
        char sep = '?';
        for (Map.Entry<String, String> p : params.entrySet()) {
            if (p.getValue() == null || p.getValue().isEmpty()) continue;
            url.append(sep).append(p.getKey()).append('=')
                    .append(URLEncoder.encode(p.getValue(), StandardCharsets.UTF_8).replace("+", "%20"));
            sep = '&';
        }
        Answer answer = settled(call("POST", url.toString(), file));
        String id = answer.text("id");
        long waited = 0;
        while ("processing".equals(answer.text("state")) && id.matches("[A-Za-z0-9-]{1,64}")) {
            if (waited >= POLL_LIMIT_MS) return "processing";
            sleeper.sleep(POLL_MS);
            waited += POLL_MS;
            answer = settled(call("GET", host + "/v1/symbols/" + id, null));
        }
        return "ready";
    }

    // the rejection becomes Fita's message
    private Answer settled(Answer a) throws SymbolsException {
        boolean failed = "failed".equals(a.text("state"));
        if (a.status >= 200 && a.status < 300 && !failed) return a;
        String code = a.error().get("code") instanceof String s ? s : "http_" + a.status;
        String message = a.error().get("message") instanceof String s ? s
                : a.status >= 300 && a.status < 400 ? "the host answered with a redirect (" + a.status + "), which the upload does not follow"
                : "Fita answered " + a.status;
        throw new SymbolsException(code, message);
    }

    private Answer call(String method, String url, Path body) throws SymbolsException, InterruptedException {
        for (int attempt = 1; ; attempt++) {
            Answer answer = null;
            String problem;
            try {
                answer = once(method, url, body);
                if (answer.status != 429 && answer.status < 500) return answer;
                problem = "Fita answered " + answer.status;
            } catch (IOException e) {
                problem = "no response from " + host + " (" + e.getClass().getSimpleName() + (e.getMessage() == null ? "" : ": " + e.getMessage()) + ")";
            }
            if (attempt == ATTEMPTS) throw new SymbolsException("unavailable", problem + ", after " + ATTEMPTS + " attempts");
            sleeper.sleep(wait(answer == null ? null : answer.retryAfter, attempt));
        }
    }

    private static long wait(String retryAfter, int attempt) {
        if (retryAfter != null && retryAfter.trim().matches("[0-9]{1,6}")) {
            return Math.min(MAX_WAIT_MS, Math.max(1, Long.parseLong(retryAfter.trim())) * 1000);
        }
        return 2000L * attempt;
    }

    private Answer once(String method, String url, Path body) throws IOException, InterruptedException {
        HttpRequest request = HttpRequest.newBuilder(URI.create(url))
                .timeout(READ)
                .header("authorization", "Bearer " + key)
                .header("user-agent", "fita-sh-android-gradle/" + version())
                .header("accept", "application/json")
                .method(method, body == null ? BodyPublishers.noBody() : BodyPublishers.ofFile(body))
                .build();
        HttpResponse<InputStream> r = http.send(request, BodyHandlers.ofInputStream());
        byte[] raw;
        try (InputStream in = r.body()) {
            raw = in.readNBytes(64 * 1024);
        }
        return new Answer(r.statusCode(), r.headers().firstValue("retry-after").orElse(null), parse(raw));
    }

    private static Map<?, ?> parse(byte[] raw) {
        try {
            return new JsonSlurper().parseText(new String(raw, StandardCharsets.UTF_8)) instanceof Map<?, ?> m ? m : Map.of();
        } catch (JsonException | IllegalArgumentException e) {
            return Map.of();
        }
    }

    private static String version() {
        String v = SymbolsClient.class.getPackage().getImplementationVersion();
        return v == null ? "dev" : v;
    }
}
