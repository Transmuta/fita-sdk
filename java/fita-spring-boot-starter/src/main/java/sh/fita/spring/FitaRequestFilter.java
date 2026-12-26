package sh.fita.spring;

import jakarta.servlet.AsyncEvent;
import jakarta.servlet.AsyncListener;
import jakarta.servlet.Filter;
import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.ServletRequest;
import jakarta.servlet.ServletResponse;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import java.util.concurrent.atomic.AtomicBoolean;
import org.springframework.core.Ordered;
import org.springframework.web.servlet.HandlerMapping;
import sh.fita.FitaIntegration;

/**
 * Opens each Spring MVC request in Fita, for its fields and steps to be its own, and measures it
 * ({@code http.server.request.duration}). It is the first of the filters: it also counts the ones Spring Security
 * rejected. The route is the template Spring found ({@code /orders/{id}}), and never the URL. The health probe, the
 * metrics scrape and the static files are not measured. It does not change the response.
 */
public final class FitaRequestFilter implements Filter, Ordered {
    /** The filter; the starter creates one. */
    public FitaRequestFilter() {}

    @Override
    public int getOrder() {
        return Ordered.HIGHEST_PRECEDENCE;
    }

    @Override
    public void doFilter(ServletRequest req, ServletResponse res, FilterChain chain) throws IOException, ServletException {
        if (!FitaIntegration.active() || !(req instanceof HttpServletRequest request)
                || !(res instanceof HttpServletResponse response)) {
            chain.doFilter(req, res);
            return;
        }
        String path = path(request);
        Object previous = FitaIntegration.openRequest(request.getMethod(), path, userAgent(request), () -> route(request));
        try {
            if (FitaIntegration.measuresRequests() && !FitaIntegration.isRoutine(request.getMethod(), path)) measured(request, response, chain);
            else chain.doFilter(request, response);
        } finally {
            FitaIntegration.leave(previous);
        }
    }

    private static void measured(HttpServletRequest request, HttpServletResponse response, FilterChain chain) throws IOException, ServletException {
        Measure measure = new Measure(request, response);
        try {
            chain.doFilter(request, response);
        } catch (IOException | ServletException | RuntimeException | Error e) {
            measure.failed(e);
            throw e;
        }
        measure.returned();
    }

    private static final class Measure implements AsyncListener {
        private final long started = System.nanoTime();
        private final AtomicBoolean done = new AtomicBoolean();
        private final HttpServletRequest request;
        private final HttpServletResponse response;
        private final String method;
        private volatile String route;
        private volatile boolean left;

        Measure(HttpServletRequest request, HttpServletResponse response) {
            this.request = request;
            this.response = response;
            this.method = request.getMethod();
        }

        /** The error that escaped: the server answers 500 after this, if the response has not gone out yet. */
        void failed(Throwable error) {
            try {
                route = route(request);
                if (response.isCommitted()) record(response.getStatus());
                else record(AppErrors.clientLeft(error) ? null : (Integer) 500);
            } catch (Throwable e) {
                // the measurement never reaches the app
            }
        }

        void returned() {
            try {
                // before the async response ends, the server may go through /error, which would change the route
                route = route(request);
                if (request.isAsyncStarted()) request.getAsyncContext().addListener(this);
                else record(response.getStatus());
            } catch (IllegalStateException e) {
                // the async response ended between one line and the next
                record(response.getStatus());
            } catch (Throwable e) {
                // the measurement never reaches the app
            }
        }

        private void record(Integer status) {
            if (done.compareAndSet(false, true)) {
                FitaIntegration.request(method, route, status, (System.nanoTime() - started) / 1e9);
            }
        }

        @Override
        public void onComplete(AsyncEvent event) {
            try {
                record(left && !response.isCommitted() ? null : (Integer) response.getStatus());
            } catch (Throwable e) {
                // same here
            }
        }

        @Override
        public void onError(AsyncEvent event) {
            left = AppErrors.clientLeft(event.getThrowable());
        }

        @Override
        public void onTimeout(AsyncEvent event) {
            // the server decides the response, and onComplete comes later
        }

        @Override
        public void onStartAsync(AsyncEvent event) {
            try {
                // each startAsync forgets who was listening to the previous one
                event.getAsyncContext().addListener(this);
            } catch (Throwable e) {
                // same here: the request goes without the measurement
            }
        }
    }

    // without the prefix the app is under, which is not in the list of the paths
    private static String path(HttpServletRequest request) {
        try {
            String path = request.getRequestURI();
            String prefix = request.getContextPath();
            return path != null && prefix != null && path.startsWith(prefix) ? path.substring(prefix.length()) : path;
        } catch (Throwable e) {
            return null;
        }
    }

    private static String userAgent(HttpServletRequest request) {
        try {
            return request.getHeader("user-agent");
        } catch (Throwable e) {
            return null;
        }
    }

    static String route(HttpServletRequest request) {
        Object pattern = request.getAttribute(HandlerMapping.BEST_MATCHING_PATTERN_ATTRIBUTE);
        // the prefix is the one the app configured, and not the one that came in the URL
        return Routes.of(request.getServletContext().getContextPath(), pattern == null ? null : pattern.toString());
    }
}
