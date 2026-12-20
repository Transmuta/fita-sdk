package sh.fita.android.gradle;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.Deque;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.zip.GZIPInputStream;
import java.util.zip.ZipEntry;
import java.util.zip.ZipInputStream;

/** A fake of Fita's entry point for symbols: keeps what arrives and answers what the test says. */
final class FakeFita implements AutoCloseable {
    /** An upload that arrived: the path, the parameters and the body. */
    record Sent(String method, String path, Map<String, String> query, String authorization, String agent, byte[] body) {
        String text() throws IOException {
            return new String(new GZIPInputStream(new ByteArrayInputStream(body)).readAllBytes(), StandardCharsets.UTF_8);
        }

        Map<String, byte[]> zip() throws IOException {
            Map<String, byte[]> out = new LinkedHashMap<>();
            try (ZipInputStream in = new ZipInputStream(new ByteArrayInputStream(body))) {
                for (ZipEntry e; (e = in.getNextEntry()) != null; ) out.put(e.getName(), in.readAllBytes());
            }
            return out;
        }
    }

    record Reply(int status, String body, String retryAfter, String location) {
        Reply(int status, String body) {
            this(status, body, null, null);
        }
    }

    static final Reply READY = new Reply(200, "{\"id\":\"e1\",\"state\":\"ready\",\"files\":1,\"release\":\"2.14.1\"}");

    final List<Sent> sent = new CopyOnWriteArrayList<>();
    final Deque<Reply> replies = new ArrayDeque<>();
    private final HttpServer server;

    FakeFita() throws IOException {
        server = HttpServer.create(new InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0), 0);
        server.createContext("/", this::handle);
        server.start();
    }

    String url() {
        return "http://127.0.0.1:" + server.getAddress().getPort();
    }

    List<Sent> posts() {
        return sent.stream().filter(s -> s.method().equals("POST")).toList();
    }

    private synchronized void handle(HttpExchange x) throws IOException {
        byte[] body = x.getRequestBody().readAllBytes();
        Map<String, String> query = new LinkedHashMap<>();
        String raw = x.getRequestURI().getRawQuery();
        for (String pair : raw == null ? new String[0] : raw.split("&")) {
            int eq = pair.indexOf('=');
            // "+" stands for itself at the symbols entry point
            query.put(pair.substring(0, eq), URLDecoder.decode(pair.substring(eq + 1).replace("+", "%2B"), StandardCharsets.UTF_8));
        }
        sent.add(new Sent(x.getRequestMethod(), x.getRequestURI().getPath(), query,
                x.getRequestHeaders().getFirst("authorization"), x.getRequestHeaders().getFirst("user-agent"), body));
        Reply r = replies.isEmpty() ? READY : replies.poll();
        if (r.retryAfter() != null) x.getResponseHeaders().set("retry-after", r.retryAfter());
        if (r.location() != null) x.getResponseHeaders().set("location", r.location());
        byte[] out = r.body().getBytes(StandardCharsets.UTF_8);
        x.sendResponseHeaders(r.status(), out.length == 0 ? -1 : out.length);
        try (OutputStream o = x.getResponseBody()) {
            o.write(out);
        }
    }

    @Override
    public void close() {
        server.stop(0);
    }
}
