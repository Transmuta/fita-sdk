package sh.fita;

import java.io.IOException;
import java.lang.reflect.InvocationTargetException;
import java.net.Authenticator;
import java.net.CookieHandler;
import java.net.ProxySelector;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.net.http.WebSocket;
import java.time.Duration;
import java.util.Optional;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.Executor;
import java.util.function.Consumer;
import java.util.function.Supplier;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLParameters;

/** The {@code HttpClient} of {@link Fita#wrap(HttpClient)}: the app's own, and each call becomes a step ({@link Steps}). */
final class SteppingHttpClient extends HttpClient {
    private final HttpClient inner;
    private final Client fita;

    SteppingHttpClient(HttpClient inner, Client fita) {
        this.inner = inner;
        this.fita = fita;
    }

    private Consumer<Object[]> begin() {
        try {
            return fita.step();
        } catch (Throwable e) {
            return null;
        }
    }

    private static void end(Consumer<Object[]> step, HttpRequest request, HttpResponse<?> response) {
        try {
            if (step != null) step.accept(new Object[] {request.method(), request.uri().toString(), response == null ? null : response.statusCode()});
        } catch (Throwable e) {
            // the step is lost, and the app's call is not
        }
    }

    @Override
    public <T> HttpResponse<T> send(HttpRequest request, HttpResponse.BodyHandler<T> handler) throws IOException, InterruptedException {
        Consumer<Object[]> step = begin();
        HttpResponse<T> response = null;
        try (Steps.Seen seen = Steps.seen()) {
            response = inner.send(request, handler);
            return response;
        } finally {
            end(step, request, response);
        }
    }

    private <T> CompletableFuture<HttpResponse<T>> async(HttpRequest request, Supplier<CompletableFuture<HttpResponse<T>>> call) {
        Consumer<Object[]> step = begin();
        CompletableFuture<HttpResponse<T>> sent;
        try (Steps.Seen seen = Steps.seen()) {
            sent = call.get();
        }
        // the step comes before what the app chains, which may be the error it belongs to
        return step == null || sent == null ? sent : Following.mirror(sent, (response, error) -> end(step, request, response));
    }

    @Override
    public <T> CompletableFuture<HttpResponse<T>> sendAsync(HttpRequest request, HttpResponse.BodyHandler<T> handler) {
        return async(request, () -> inner.sendAsync(request, handler));
    }

    @Override
    public <T> CompletableFuture<HttpResponse<T>> sendAsync(HttpRequest request, HttpResponse.BodyHandler<T> handler,
            HttpResponse.PushPromiseHandler<T> pushes) {
        return async(request, () -> inner.sendAsync(request, handler, pushes));
    }

    @Override
    public Optional<CookieHandler> cookieHandler() {
        return inner.cookieHandler();
    }

    @Override
    public Optional<Duration> connectTimeout() {
        return inner.connectTimeout();
    }

    @Override
    public Redirect followRedirects() {
        return inner.followRedirects();
    }

    @Override
    public Optional<ProxySelector> proxy() {
        return inner.proxy();
    }

    @Override
    public SSLContext sslContext() {
        return inner.sslContext();
    }

    @Override
    public SSLParameters sslParameters() {
        return inner.sslParameters();
    }

    @Override
    public Optional<Authenticator> authenticator() {
        return inner.authenticator();
    }

    @Override
    public Version version() {
        return inner.version();
    }

    @Override
    public Optional<Executor> executor() {
        return inner.executor();
    }

    @Override
    public WebSocket.Builder newWebSocketBuilder() {
        return inner.newWebSocketBuilder();
    }

    // ----- from Java 21 on, HttpClient can be closed; this is compiled for 11, where these do not exist yet -----

    /** See {@code HttpClient.shutdown}. */
    public void shutdown() {
        Object unused = call("shutdown");
    }

    /** See {@code HttpClient.shutdownNow}. */
    public void shutdownNow() {
        Object unused = call("shutdownNow");
    }

    /** See {@code HttpClient.isTerminated}. */
    public boolean isTerminated() {
        return Boolean.TRUE.equals(call("isTerminated"));
    }

    /** See {@code HttpClient.awaitTermination}. */
    public boolean awaitTermination(Duration wait) throws InterruptedException {
        return Boolean.TRUE.equals(call("awaitTermination", wait));
    }

    /** See {@code HttpClient.close}. */
    public void close() {
        Object unused = call("close");
    }

    private Object call(String method, Duration... wait) {
        try {
            return wait.length == 0 ? HttpClient.class.getMethod(method).invoke(inner)
                    : HttpClient.class.getMethod(method, Duration.class).invoke(inner, (Object) wait[0]);
        } catch (InvocationTargetException e) {
            throw Client.<RuntimeException>same(e.getCause());
        } catch (ReflectiveOperationException e) {
            return null; // an older Java, where nobody calls it
        }
    }
}
