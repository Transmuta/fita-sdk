package sh.fita.android;

import java.io.ByteArrayInputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.zip.GZIPInputStream;

/** The tests' fake device and network. */
final class Fakes {
    private Fakes() {}

    /** A device: the folder is a temporary one, and Logcat, a list. */
    static class FakePlatform implements Platform {
        final File dir;
        final List<String> printed = Collections.synchronizedList(new ArrayList<String>());

        volatile String symbolsId;
        volatile boolean offline;
        volatile boolean wifi = true;

        FakePlatform(File dir) {
            this.dir = dir;
        }

        @Override
        public File dir() {
            return dir;
        }

        @Override
        public void print(int priority, String message) {
            printed.add(priority + " " + message);
        }

        @Override
        public String packageName() {
            return "com.shop.app";
        }

        @Override
        public String appVersion() {
            return "2.14.1";
        }

        @Override
        public String symbolsId() {
            return symbolsId;
        }

        @Override
        public Map<String, Object> contexts() {
            Map<String, Object> os = new LinkedHashMap<>();
            os.put("name", "Android");
            Map<String, Object> c = new LinkedHashMap<>();
            c.put("os", os);
            return c;
        }

        @Override
        public boolean isOffline() {
            return offline;
        }

        @Override
        public boolean isOnWifi() {
            return wifi;
        }

        @Override
        public Object allowDisk() {
            return null;
        }

        @Override
        public void restoreDisk(Object token) {}

        @Override
        public void senderThread() {}

        String printedText() {
            synchronized (printed) {
                return String.join("\n", printed);
            }
        }
    }

    /** A request that reached the fake network. */
    static final class Sent {
        final String url;
        final Map<String, String> headers;
        final String body;

        Sent(String url, Map<String, String> headers, String body) {
            this.url = url;
            this.headers = headers;
            this.body = body;
        }

        Object json() throws Json.ParseException {
            return Json.parse(body, 32);
        }
    }

    /** The fake network: keeps what leaves and answers what the test says. */
    static class FakeTransport extends Transport {
        final List<Sent> sent = Collections.synchronizedList(new ArrayList<Sent>());
        final List<Map<String, Object>> flagRequests = Collections.synchronizedList(new ArrayList<Map<String, Object>>());
        final Map<String, Result> results = new ConcurrentHashMap<>();
        volatile boolean offline;
        volatile int flagsStatus = 200;
        volatile long flagsDelayMs;
        volatile String flagsBody = "{\"flags\":{\"new-checkout\":{\"variant\":\"on\",\"value\":\"true\"}}}";

        @Override
        Result send(String url, Map<String, String> headers, byte[] body) {
            if (offline) return RETRY;
            sent.add(new Sent(url, new LinkedHashMap<>(headers), new String(body, StandardCharsets.UTF_8)));
            for (Map.Entry<String, Result> r : results.entrySet()) if (url.endsWith(r.getKey())) return r.getValue();
            return SENT;
        }

        @Override
        @SuppressWarnings("unchecked")
        Response call(String url, Map<String, String> headers, byte[] body, int limit) throws IOException {
            if (offline) throw new IOException("offline");
            try {
                flagRequests.add((Map<String, Object>) Json.parse(body, 1 << 20, 16));
                if (flagsDelayMs > 0) Thread.sleep(flagsDelayMs);
            } catch (Json.ParseException | InterruptedException e) {
                throw new IOException(e);
            }
            return new Response(flagsStatus, flagsBody.getBytes(StandardCharsets.UTF_8));
        }

        /** What Fita says of the session recording, in JSON. */
        volatile String replay;
        /** What Fita says of the device's traces: null (and nothing of the recording), and the question itself is refused. */
        volatile Double traces;
        volatile int tracesStatus = 200;
        final AtomicInteger asked = new AtomicInteger();

        @Override
        Response get(String url, int limit) throws IOException {
            asked.incrementAndGet();
            if (offline) throw new IOException("offline");
            Double rate = traces;
            String recording = replay;
            if (rate == null && recording == null) return new Response(404, new byte[0]);
            return new Response(tracesStatus, ("{\"traces\":{\"sample_rate\":" + (rate == null ? 0 : rate) + "},\"replay\":" + (recording == null ? "{}" : recording) + "}").getBytes(StandardCharsets.UTF_8));
        }

        /** The spans that left, one by one: its name, its ids and its attributes together. */
        @SuppressWarnings("unchecked")
        List<Map<String, Object>> spans() throws Json.ParseException {
            List<Map<String, Object>> out = new ArrayList<>();
            for (Sent s : to("/v1/traces")) {
                Map<String, Object> body = (Map<String, Object>) ((List<Object>) ((Map<String, Object>) s.json()).get("resourceSpans")).get(0);
                Map<String, Object> scope = (Map<String, Object>) ((List<Object>) body.get("scopeSpans")).get(0);
                for (Map<String, Object> span : (List<Map<String, Object>>) scope.get("spans")) {
                    Map<String, Object> flat = new LinkedHashMap<>(span);
                    for (Map<String, Object> a : (List<Map<String, Object>>) flat.remove("attributes")) {
                        flat.put((String) a.get("key"), ((Map<String, Object>) a.get("value")).values().iterator().next());
                    }
                    out.add(flat);
                }
            }
            return out;
        }

        List<Sent> to(String path) {
            List<Sent> out = new ArrayList<>();
            synchronized (sent) {
                for (Sent s : sent) if (s.url.endsWith(path)) out.add(s);
            }
            return out;
        }

        /** The items of all the requests to a list ({@code /v1/logs}, {@code /v1/events}). */
        @SuppressWarnings("unchecked")
        List<Map<String, Object>> items(String path) throws Json.ParseException {
            List<Map<String, Object>> out = new ArrayList<>();
            for (Sent s : to(path)) out.addAll((List<Map<String, Object>>) s.json());
            return out;
        }

        /** The error events (the third line of each envelope). */
        @SuppressWarnings("unchecked")
        List<Map<String, Object>> errors() throws Json.ParseException {
            List<Map<String, Object>> out = new ArrayList<>();
            for (Sent s : to("/api/1/envelope/")) out.add((Map<String, Object>) Json.parse(s.body.split("\n")[2], 32));
            return out;
        }
    }

    static byte[] gunzip(byte[] raw) throws IOException {
        try (InputStream in = new GZIPInputStream(new ByteArrayInputStream(raw))) {
            return Transport.read(in, 1 << 24);
        }
    }

    /** Waits until the condition holds (or 5 s). */
    static boolean eventually(java.util.function.BooleanSupplier ok) throws InterruptedException {
        for (int i = 0; i < 500; i++) {
            if (ok.getAsBoolean()) return true;
            Thread.sleep(10);
        }
        return ok.getAsBoolean();
    }
}
