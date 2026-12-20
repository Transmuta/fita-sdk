package sh.fita.spring;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import jakarta.servlet.AsyncContext;
import jakarta.servlet.AsyncEvent;
import jakarta.servlet.AsyncListener;
import jakarta.servlet.ServletContext;
import jakarta.servlet.ServletException;
import jakarta.servlet.ServletRequest;
import jakarta.servlet.ServletResponse;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import java.lang.reflect.Proxy;
import java.security.Principal;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeSet;
import java.util.concurrent.Callable;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.boot.context.properties.bind.Binder;
import org.springframework.core.env.MapPropertySource;
import org.springframework.core.env.StandardEnvironment;
import org.springframework.http.HttpStatus;
import org.springframework.web.bind.annotation.ResponseStatus;
import org.springframework.web.server.ResponseStatusException;
import sh.fita.FakeIngest;
import sh.fita.Fita;
import sh.fita.FitaIntegration;

/** The filters off the happy path: what breaks in Fita, or in the app's error, never changes the app's response. */
class DefectsTest {
    static FakeIngest ingest;

    @BeforeAll
    static void start() throws Exception {
        ingest = new FakeIngest();
        StandardEnvironment env = new StandardEnvironment();
        env.getPropertySources().addFirst(new MapPropertySource("test", Map.of("fita.key", "fita_br_sec_test1234567890", "fita.host", ingest.url,
                "fita.region", "br", "fita.service", "shop", "fita.env", "staging", "fita.release", "r1", "fita.log-level", "warn",
                "fita.sample-rate", "one tenth", "fita.metrics", "all", "fita.jul", "false")));
        FitaIntegration.initIfNeeded(FitaApplicationListener.options(Binder.get(env)));
        assertTrue(FitaIntegration.active());
    }

    @AfterAll
    static void stop() {
        Fita.close(1000);
        ingest.close();
    }

    @BeforeEach
    void clean() {
        Fita.flush(3000);
        synchronized (ingest.received) {
            ingest.received.clear();
        }
    }

    /** A server object that answers only what the test says; the rest is null, false or zero. */
    static <T> T fake(Class<T> type, Map<String, Callable<Object>> answers) {
        return type.cast(Proxy.newProxyInstance(type.getClassLoader(), new Class<?>[] {type}, (self, method, args) -> {
            Callable<Object> answer = answers.get(method.getName());
            if (answer != null) return answer.call();
            Class<?> r = method.getReturnType();
            return r == boolean.class ? (Object) false : r == int.class ? (Object) 0 : null;
        }));
    }

    static HttpServletRequest request(Map<String, Callable<Object>> more) {
        Map<String, Callable<Object>> m = new HashMap<>(more);
        m.put("getMethod", () -> "GET");
        m.putIfAbsent("getServletContext", () -> fake(ServletContext.class, Map.of("getContextPath", () -> "/shop")));
        m.putIfAbsent("getAttribute", () -> "/orders/{id}");
        return fake(HttpServletRequest.class, m);
    }

    static HttpServletResponse response(int status, boolean committed) {
        return fake(HttpServletResponse.class, Map.of("getStatus", () -> status, "isCommitted", () -> committed));
    }

    static List<String> measured() throws Exception {
        Fita.flush(3000);
        List<String> out = new ArrayList<>();
        for (FakeIngest.Point p : ingest.points()) {
            if (p.name.equals("http.server.request.duration")) out.add(p.labels.get("http.route") + " " + p.labels.get("http.response.status_code"));
        }
        return new ArrayList<>(new TreeSet<>(out));
    }

    static List<Object> errors() throws Exception {
        Fita.flush(3000);
        List<Object> out = new ArrayList<>();
        for (Map<String, Object> e : ingest.errors()) {
            List<?> values = (List<?>) ((Map<?, ?>) e.get("exception")).get("values");
            out.add(((Map<?, ?>) values.get(values.size() - 1)).get("type"));
        }
        return out;
    }

    static final class NoCause extends RuntimeException {
        private static final long serialVersionUID = 1L;

        @Override
        public synchronized Throwable getCause() {
            throw new IllegalStateException("getCause");
        }
    }

    @ResponseStatus(HttpStatus.NOT_FOUND)
    static final class Gone extends RuntimeException {
        private static final long serialVersionUID = 1L;
    }

    /** Like Tomcat's, which Jetty and Undertow do not have: only the name counts. */
    static Throwable clientLeft() {
        return new org.apache.catalina.connector.ClientAbortException();
    }

    @Test
    void theErrorThatEscapesPassesAsItCameAndIsMeasuredAndSentOnce() throws Exception {
        NoCause boom = new NoCause();
        FitaRequestFilter outer = new FitaRequestFilter();
        FitaServletFilter inner = new FitaServletFilter(true, true, null);
        assertSame(boom, assertThrows(NoCause.class, () -> outer.doFilter(request(Map.of()), response(200, false),
                (req, res) -> inner.doFilter(req, res, (a, b) -> {
                    throw boom;
                }))));
        assertEquals(List.of("/shop/orders/{id} 500"), measured());
        assertEquals(List.of("DefectsTest$NoCause"), errors());
    }

    @Test
    void whoGaveUpIsNotAnErrorOfTheAppAndCountsWithoutTheStatus() throws Exception {
        FitaRequestFilter filter = new FitaRequestFilter();
        assertThrows(IOException.class, () -> filter.doFilter(request(Map.of()), response(200, false), (req, res) -> {
            throw (IOException) clientLeft();
        }));
        assertThrows(ServletException.class, () -> filter.doFilter(request(Map.of()), response(206, true), (req, res) -> {
            throw new ServletException(clientLeft());
        }));
        assertEquals(List.of("/shop/orders/{id} 206", "/shop/orders/{id} null"), measured());
    }

    @Test
    void theRequestObjectThatBreaksDoesNotReachTheApp() throws Exception {
        HttpServletRequest broken = request(Map.of("getServletContext", () -> {
            throw new IllegalStateException("already recycled");
        }, "getUserPrincipal", () -> {
            throw new IllegalStateException("already recycled");
        }, "isAsyncStarted", () -> {
            throw new IllegalArgumentException("already recycled");
        }));
        List<String> ran = new ArrayList<>();
        new FitaRequestFilter().doFilter(broken, response(200, true), (a, b) ->
                new FitaServletFilter(true, true, null).doFilter(a, b, (c, d) -> ran.add("route")));
        assertEquals(List.of("route"), ran);
        RuntimeException boom = new IllegalStateException("from the app");
        assertSame(boom, assertThrows(IllegalStateException.class, () -> new FitaRequestFilter().doFilter(broken, response(200, false), (a, b) -> {
            throw boom;
        })));
    }

    @Test
    void whatIsNotHttpPassesStraightThrough() throws Exception {
        List<String> ran = new ArrayList<>();
        ServletRequest req = fake(ServletRequest.class, Map.of());
        ServletResponse res = fake(ServletResponse.class, Map.of());
        new FitaRequestFilter().doFilter(req, res, (a, b) -> ran.add("measured"));
        new FitaServletFilter(true, true, null).doFilter(req, res, (a, b) -> ran.add("user"));
        assertEquals(List.of("measured", "user"), ran);
    }

    @Test
    void theAsyncAnswerIsMeasuredWhenItEndsHoweverItEnds() throws Exception {
        List<AsyncListener> listening = new ArrayList<>();
        AsyncContext context = AsyncContext.class.cast(Proxy.newProxyInstance(AsyncContext.class.getClassLoader(), new Class<?>[] {AsyncContext.class},
                (self, method, args) -> {
                    if (method.getName().equals("addListener")) listening.add((AsyncListener) args[0]);
                    return null;
                }));
        HttpServletRequest async = request(Map.of("isAsyncStarted", () -> true, "getAsyncContext", () -> context));
        FitaRequestFilter filter = new FitaRequestFilter();
        filter.doFilter(async, response(200, true), (a, b) -> {});
        AsyncListener first = listening.remove(0);
        first.onTimeout(new AsyncEvent(context));
        first.onStartAsync(new AsyncEvent(context));
        assertSame(first, listening.remove(0), "startAsync again forgets who was listening");
        first.onStartAsync(new AsyncEvent(null)); // the server without the context: it must not throw
        first.onComplete(new AsyncEvent(context));
        first.onComplete(new AsyncEvent(context));
        filter.doFilter(async, response(200, false), (a, b) -> {});
        AsyncListener left = listening.remove(0);
        left.onError(new AsyncEvent(context, clientLeft()));
        left.onComplete(new AsyncEvent(context));
        // it ended between isAsyncStarted and getAsyncContext
        filter.doFilter(request(Map.of("isAsyncStarted", () -> true, "getAsyncContext", () -> {
            throw new IllegalStateException("already ended");
        })), response(204, true), (a, b) -> {});
        assertEquals(List.of("/shop/orders/{id} 200", "/shop/orders/{id} 204", "/shop/orders/{id} null"), measured());
    }

    @Test
    void whatIsAnErrorOfTheApp() {
        assertFalse(AppErrors.isAppError(null));
        assertTrue(AppErrors.isAppError(new IllegalStateException()));
        assertFalse(AppErrors.isAppError(new Gone()));
        assertFalse(AppErrors.isAppError(new ResponseStatusException(HttpStatus.NOT_FOUND)));
        assertTrue(AppErrors.isAppError(new ResponseStatusException(HttpStatus.BAD_GATEWAY)));
        assertFalse(AppErrors.isAppError(new org.springframework.security.access.AccessDeniedException("x")));
        assertFalse(AppErrors.isAppError(clientLeft()));
        IllegalStateException inner = new IllegalStateException("inside");
        assertSame(inner, AppErrors.unwrap(new ServletException(new java.lang.reflect.UndeclaredThrowableException(inner))));
        ServletException alone = new ServletException("without a cause");
        assertSame(alone, AppErrors.unwrap(alone));
    }

    @Test
    void thePersonIsTheOneTheAppSaysAndADefectThereIsNobody() {
        Principal ana = () -> "ana";
        assertEquals("ana", SpringSecurity.userId(ana, null));
        assertEquals("id of ana", SpringSecurity.userId(ana, p -> "id of " + p.getName()));
        assertNull(SpringSecurity.userId(ana, p -> ""));
        assertNull(SpringSecurity.userId(null, null));
        assertNull(SpringSecurity.userId(ana, p -> {
            throw new IllegalStateException("defect");
        }));
        assertNull(SpringSecurity.current());
    }

    @Test
    void theResolverNeverAnswersAndABrokenRequestDoesNotReachTheApp() {
        FitaExceptionResolver resolver = new FitaExceptionResolver();
        assertNull(resolver.resolveException(null, null, null, new Gone()));
        assertNull(resolver.resolveException(request(Map.of("setAttribute", () -> {
            throw new IllegalStateException("already recycled");
        })), null, null, new Gone()));
        assertEquals("/a/{id}", Routes.of("/", "/a/{id}"));
        assertNull(Routes.of("/shop", "/**"));
        assertNull(Routes.of("/shop", null));
    }
}
