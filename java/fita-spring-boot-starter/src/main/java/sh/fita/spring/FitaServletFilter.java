package sh.fita.spring;

import jakarta.servlet.Filter;
import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.ServletRequest;
import jakarta.servlet.ServletResponse;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import java.security.Principal;
import org.springframework.core.Ordered;
import sh.fita.FitaIntegration;

/**
 * Fita's filter on each Spring MVC request: it runs the request as the authenticated user ({@code withUser},
 * with the Spring Security or the server's user), and sends to Fita, only once, the error that escaped and the
 * one Spring turned into a 5xx response. It sits right after Spring Security in the filter order, so it
 * already sees who is logged in. It does not change the response, nor the order of the rest.
 */
public final class FitaServletFilter implements Filter, Ordered {
    /** Right after Spring Security ({@code -100}). */
    public static final int ORDER = -90;

    private final boolean user;
    private final boolean errors;
    private final FitaUserResolver resolver;

    /**
     * The filter. {@code user}: the authenticated user becomes {@code withUser}; {@code errors}: the error goes
     * to Fita; {@code resolver}: who the user is (or {@code null}, for {@code getName()}).
     */
    public FitaServletFilter(boolean user, boolean errors, FitaUserResolver resolver) {
        this.user = user;
        this.errors = errors;
        this.resolver = resolver;
    }

    @Override
    public int getOrder() {
        return ORDER;
    }

    @Override
    public void doFilter(ServletRequest req, ServletResponse res, FilterChain chain) throws IOException, ServletException {
        if (!(req instanceof HttpServletRequest request) || !(res instanceof HttpServletResponse response)) {
            chain.doFilter(req, res);
            return;
        }
        Object person = user ? FitaIntegration.personFor(userId(request)) : null;
        Object previous = person == null ? null : FitaIntegration.enter(person);
        try {
            run(request, response, chain);
        } finally {
            if (person != null) FitaIntegration.leave(previous);
        }
    }

    private void run(HttpServletRequest request, HttpServletResponse response, FilterChain chain) throws IOException, ServletException {
        try {
            chain.doFilter(request, response);
        } catch (IOException | ServletException | RuntimeException | Error e) {
            if (errors) AppErrors.report(e, "spring");
            throw e;
        }
        if (!errors) return;
        try {
            if (request.isAsyncStarted()) return;
            Object handled = request.getAttribute(FitaExceptionResolver.ERROR_ATTRIBUTE);
            if (handled instanceof Throwable error && response.getStatus() >= 500) {
                FitaIntegration.captureUnhandled(error, "spring");
            }
        } catch (Throwable e) {
            // never changes the app's response
        }
    }

    private String userId(HttpServletRequest request) {
        try {
            Principal principal = request.getUserPrincipal();
            if (principal == null) principal = SpringSecurity.current();
            return SpringSecurity.userId(principal, resolver);
        } catch (Throwable e) {
            return null;
        }
    }
}
