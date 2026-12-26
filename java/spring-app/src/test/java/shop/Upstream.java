package shop;

import com.sun.net.httpserver.HttpServer;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;

/** The other service the shop calls: it answers 402 on /charges and keeps each path with the traceparent it got. */
final class Upstream implements AutoCloseable {
    final Map<String, String> traceparents = new ConcurrentHashMap<>();
    final HttpServer server;
    final int port;

    Upstream() throws Exception {
        server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
        server.setExecutor(Executors.newCachedThreadPool(r -> {
            Thread t = new Thread(r);
            t.setDaemon(true);
            return t;
        }));
        server.createContext("/", exchange -> {
            String path = exchange.getRequestURI().getPath();
            String sent = exchange.getRequestHeaders().getFirst("traceparent");
            traceparents.put(path, sent == null ? "" : sent);
            exchange.sendResponseHeaders(path.startsWith("/charges") ? 402 : 200, -1);
            exchange.close();
        });
        server.start();
        port = server.getAddress().getPort();
    }

    @Override
    public void close() {
        server.stop(0);
    }
}
