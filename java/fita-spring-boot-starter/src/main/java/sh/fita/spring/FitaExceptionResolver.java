package sh.fita.spring;

import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.springframework.core.Ordered;
import org.springframework.web.servlet.HandlerExceptionResolver;
import org.springframework.web.servlet.ModelAndView;
import sh.fita.FitaIntegration;

/**
 * Stores in the request the error Spring MVC is about to handle (the {@code @ExceptionHandler}, the
 * {@code @ResponseStatus}, the app's resolvers), without handling it: the app still decides the response. At
 * the end of the request, {@link FitaServletFilter} sends the error if the response was a 5xx, only once. It
 * is the same way Spring Boot's {@code DefaultErrorAttributes} works.
 */
public final class FitaExceptionResolver implements HandlerExceptionResolver, Ordered {
    /** The request attribute with the error Spring handled. */
    public static final String ERROR_ATTRIBUTE = FitaExceptionResolver.class.getName() + ".ERROR";

    /** The resolver; the starter creates one. */
    public FitaExceptionResolver() {}

    @Override
    public ModelAndView resolveException(HttpServletRequest request, HttpServletResponse response, Object handler, Exception ex) {
        try {
            if (request == null || ex == null) return null;
            FitaIntegration.remember(ex); // whose it was, for the response that ends on another thread
            request.setAttribute(ERROR_ATTRIBUTE, ex);
        } catch (Throwable e) {
            // never changes the app's response
        }
        return null;
    }

    @Override
    public int getOrder() {
        return Ordered.HIGHEST_PRECEDENCE;
    }
}
