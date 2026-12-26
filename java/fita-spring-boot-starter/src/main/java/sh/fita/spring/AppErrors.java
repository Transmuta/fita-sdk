package sh.fita.spring;

import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.Set;
import org.springframework.core.annotation.AnnotatedElementUtils;
import org.springframework.web.ErrorResponse;
import org.springframework.web.bind.annotation.ResponseStatus;
import sh.fita.FitaIntegration;

/** What is an app error (and goes to Fita), and what is an error response for the client (and does not). */
final class AppErrors {
    private AppErrors() {}

    // names, and not classes: the starter does not depend on Spring Security or on the server
    private static final Set<String> NOT_APP_ERRORS = Set.of(
            "org.springframework.security.access.AccessDeniedException",
            "org.springframework.security.core.AuthenticationException",
            "org.springframework.security.authorization.AuthorizationDeniedException");

    private static final Set<String> CLIENT_LEFT = Set.of(
            "org.apache.catalina.connector.ClientAbortException",
            "org.springframework.web.context.request.async.AsyncRequestNotUsableException",
            "org.eclipse.jetty.io.EofException");

    private static boolean named(Throwable error, Set<String> names) {
        for (Class<?> k = error.getClass(); k != null && k != Object.class; k = k.getSuperclass()) {
            if (names.contains(k.getName())) return true;
        }
        return false;
    }

    /** Did the caller give up before the response? */
    static boolean clientLeft(Throwable error) {
        return error != null && named(unwrap(error), CLIENT_LEFT);
    }

    /** An error the app should see in Fita: not a 4xx, nor a login, nor a client that gave up. */
    static boolean isAppError(Throwable error) {
        if (error == null) return false;
        if (named(error, NOT_APP_ERRORS) || named(error, CLIENT_LEFT)) return false;
        try {
            if (error instanceof ErrorResponse response) return response.getStatusCode().is5xxServerError();
            ResponseStatus annotated = AnnotatedElementUtils.findMergedAnnotation(error.getClass(), ResponseStatus.class);
            if (annotated != null) return annotated.code().is5xxServerError();
        } catch (Throwable e) {
            // when in doubt, it is the app's
        }
        return true;
    }

    /**
     * Sends to Fita the error that escaped a request, if it is the app's, with the request's method and route template.
     * Never throws.
     */
    static void report(Throwable escaped, String mechanism, String method, String route) {
        try {
            Throwable error = unwrap(escaped);
            if (isAppError(error)) FitaIntegration.captureUnhandled(error, mechanism, method, route);
        } catch (Throwable e) {
            // never changes the app's response
        }
    }

    /** Removes the servlet wrappers ({@code ServletException: Request processing failed}). */
    static Throwable unwrap(Throwable error) {
        Set<Throwable> seen = Collections.newSetFromMap(new IdentityHashMap<>());
        Throwable t = error;
        // only the wrapper is asked for its cause: the getCause of an app error may throw another
        while (t != null && seen.add(t) && isWrapper(t) && t.getCause() != null) t = t.getCause();
        return t;
    }

    private static boolean isWrapper(Throwable t) {
        String name = t.getClass().getName();
        return name.equals("jakarta.servlet.ServletException") || name.equals("org.springframework.web.util.NestedServletException")
                || t instanceof java.lang.reflect.UndeclaredThrowableException;
    }
}
