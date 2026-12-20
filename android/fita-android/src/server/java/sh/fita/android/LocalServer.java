package sh.fita.android;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;

/**
 * A minimal HTTP/1.1 server on the machine itself, for the tests ({@code com.sun.net.httpserver} is not on
 * Android's classpath). One request per connection, and it answers what the {@link Handler} says.
 */
public final class LocalServer implements AutoCloseable {
    /** A request that arrived. */
    public static final class Request {
        public String method;
        public String path;
        public final Map<String, String> headers = new LinkedHashMap<>();
        public byte[] body = new byte[0];
    }

    /** A response: the status, the headers and the body. */
    public static final class Reply {
        final int status;
        final Map<String, String> headers = new LinkedHashMap<>();
        final byte[] body;

        public Reply(int status, String body) {
            this.status = status;
            this.body = body.getBytes(StandardCharsets.UTF_8);
        }

        public Reply header(String name, String value) {
            headers.put(name, value);
            return this;
        }
    }

    /** Whoever answers. */
    public interface Handler {
        Reply handle(Request request);
    }

    private final ServerSocket socket;
    private final Thread thread;
    public final int port;

    public LocalServer(Handler handler) throws IOException {
        socket = new ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"));
        port = socket.getLocalPort();
        thread = new Thread(() -> {
            while (!socket.isClosed()) {
                try (Socket s = socket.accept()) {
                    serve(s, handler);
                } catch (IOException | RuntimeException e) {
                    // the connection dropped: on to the next one
                }
            }
        }, "local-server");
        thread.setDaemon(true);
        thread.start();
    }

    private static String line(InputStream in) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        int c;
        while ((c = in.read()) >= 0 && c != '\n') if (c != '\r') out.write(c);
        return out.toString("UTF-8");
    }

    private static void serve(Socket s, Handler handler) throws IOException {
        InputStream in = s.getInputStream();
        Request r = new Request();
        String[] first = line(in).split(" ");
        r.method = first[0];
        r.path = first.length > 1 ? first[1] : "/";
        String h;
        while (!(h = line(in)).isEmpty()) {
            int colon = h.indexOf(':');
            if (colon > 0) r.headers.put(h.substring(0, colon).trim().toLowerCase(Locale.ROOT), h.substring(colon + 1).trim());
        }
        String length = r.headers.get("content-length");
        if (length != null) {
            int n = Integer.parseInt(length);
            byte[] body = new byte[n];
            int read = 0;
            while (read < n) {
                int k = in.read(body, read, n - read);
                if (k < 0) break;
                read += k;
            }
            r.body = body;
        }
        Reply reply = handler.handle(r);
        StringBuilder head = new StringBuilder("HTTP/1.1 " + reply.status + " X\r\n");
        for (Map.Entry<String, String> e : reply.headers.entrySet()) head.append(e.getKey()).append(": ").append(e.getValue()).append("\r\n");
        head.append("content-length: ").append(reply.body.length).append("\r\nconnection: close\r\n\r\n");
        OutputStream out = s.getOutputStream();
        out.write(head.toString().getBytes(StandardCharsets.UTF_8));
        out.write(reply.body);
        out.flush();
    }

    @Override
    public void close() throws IOException {
        socket.close();
    }
}
