package sh.fita.scenario;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Locale;
import java.util.zip.GZIPInputStream;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** A Fita on the device itself, for the steps that do not need the real one: it keeps what arrives and gives flags. */
final class FakeFita implements AutoCloseable {
    private final ServerSocket server = new ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"));
    private final List<String> events = Collections.synchronizedList(new ArrayList<>());
    private final List<String> traces = Collections.synchronizedList(new ArrayList<>());
    private final List<String> recording = Collections.synchronizedList(new ArrayList<>());

    FakeFita() throws IOException {
        Thread t = new Thread(() -> {
            while (!server.isClosed()) {
                try {
                    Socket s = server.accept();
                    new Thread(() -> answer(s)).start();
                } catch (IOException e) {
                    // closed
                }
            }
        });
        t.setDaemon(true);
        t.start();
    }

    String host() {
        return "http://127.0.0.1:" + server.getLocalPort();
    }

    /** The screens that arrived, in order. */
    List<String> screens() throws JSONException {
        List<String> out = new ArrayList<>();
        for (String body : new ArrayList<>(events)) {
            JSONArray items = new JSONArray(body);
            for (int i = 0; i < items.length(); i++) {
                JSONObject e = items.getJSONObject(i);
                if ("pageview".equals(e.optString("type"))) out.add(e.optString("path"));
            }
        }
        return out;
    }

    /** The spans of the device's traces, in order: each one's name, with its attributes inside. */
    List<JSONObject> spans() throws JSONException {
        List<JSONObject> out = new ArrayList<>();
        for (String body : new ArrayList<>(traces)) {
            JSONArray spans = new JSONObject(body).getJSONArray("resourceSpans").getJSONObject(0)
                    .getJSONArray("scopeSpans").getJSONObject(0).getJSONArray("spans");
            for (int i = 0; i < spans.length(); i++) out.add(spans.getJSONObject(i));
        }
        return out;
    }

    /** The chunks of the session recording, in order. */
    List<JSONObject> recording() throws JSONException {
        List<JSONObject> out = new ArrayList<>();
        for (String body : new ArrayList<>(recording)) out.add(new JSONObject(body));
        return out;
    }

    static String attribute(JSONObject span, String key) throws JSONException {
        JSONArray all = span.getJSONArray("attributes");
        for (int i = 0; i < all.length(); i++) {
            JSONObject a = all.getJSONObject(i);
            if (key.equals(a.getString("key"))) {
                JSONObject value = a.getJSONObject("value");
                return value.getString(value.keys().next());
            }
        }
        return "";
    }

    static long millis(JSONObject span) throws JSONException {
        return (Long.parseLong(span.getString("endTimeUnixNano")) - Long.parseLong(span.getString("startTimeUnixNano"))) / 1_000_000;
    }

    /** Everything that arrived about what the user did. */
    String all() {
        return events.toString() + traces;
    }

    private void answer(Socket s) {
        try (Socket socket = s) {
            InputStream in = socket.getInputStream();
            String head = "";
            while (!head.endsWith("\r\n\r\n")) {
                int c = in.read();
                if (c < 0) return;
                head += (char) c;
            }
            String lower = head.toLowerCase(Locale.ROOT);
            int at = lower.indexOf("content-length:");
            int length = at < 0 ? 0 : Integer.parseInt(lower.substring(at + 15, lower.indexOf('\r', at)).trim());
            byte[] body = new byte[length];
            for (int n = 0; n < length; ) n += Math.max(0, in.read(body, n, length - n));
            String text = lower.contains("content-encoding: gzip") ? unzip(body) : new String(body, StandardCharsets.UTF_8);
            if (head.contains("/v1/events")) events.add(text);
            if (head.contains("/v1/traces")) traces.add(text);
            if (head.contains("/v1/replay")) recording.add(text);
            // many flags, so that writing them takes a while
            StringBuilder flags = new StringBuilder("{\"flags\":{\"new-checkout\":{\"variant\":\"on\"}");
            for (int i = 0; i < 1000; i++) flags.append(",\"f").append(i).append("\":{\"variant\":\"on\"}");
            String answer = head.contains("/v1/flags") ? flags.append("}}").toString()
                    : head.contains("/v1/app") ? "{\"traces\":{\"sample_rate\":1},\"replay\":{\"enabled\":true,\"sample_rate\":1,\"on_error\":1}}" : "{}";
            byte[] out = answer.getBytes(StandardCharsets.UTF_8);
            socket.getOutputStream().write(("HTTP/1.1 200 OK\r\nContent-Length: " + out.length + "\r\nConnection: close\r\n\r\n").getBytes(StandardCharsets.UTF_8));
            socket.getOutputStream().write(out);
        } catch (IOException e) {
            // the SDK gave up on this one
        }
    }

    private static String unzip(byte[] body) throws IOException {
        try (InputStream in = new GZIPInputStream(new java.io.ByteArrayInputStream(body))) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            return new String(out.toByteArray(), StandardCharsets.UTF_8);
        }
    }

    @Override
    public void close() throws IOException {
        server.close();
    }
}
