package sh.fita.spring;

import java.security.Principal;
import org.springframework.util.ClassUtils;

/** Who is logged in, with Spring Security or without it. */
final class SpringSecurity {
    private SpringSecurity() {}

    private static final boolean PRESENT = ClassUtils.isPresent(
            "org.springframework.security.core.context.SecurityContextHolder", SpringSecurity.class.getClassLoader());

    /** This thread's {@code Authentication}, or {@code null}. */
    static Principal current() {
        if (!PRESENT) return null;
        try {
            return Holder.current();
        } catch (Throwable e) {
            return null;
        }
    }

    /**
     * The user's id: what the app's {@code resolver} says or, without it, {@code getName()}. {@code null} if it
     * is not a user, or if the app threw while saying it.
     */
    static String userId(Principal principal, FitaUserResolver resolver) {
        try {
            if (anonymous(principal)) return null;
            String id = resolver != null ? resolver.userId(principal) : principal.getName();
            return id == null || id.isEmpty() ? null : id;
        } catch (Throwable e) {
            return null;
        }
    }

    /** Spring Security's anonymous (or an {@code Authentication} that did not authenticate) is not a user. */
    private static boolean anonymous(Principal principal) {
        if (principal == null) return true;
        if (!PRESENT) return false;
        try {
            return Holder.anonymous(principal);
        } catch (Throwable e) {
            return false;
        }
    }

    // only loaded with Spring Security in the app
    private static final class Holder {
        private Holder() {}

        static Principal current() {
            org.springframework.security.core.context.SecurityContext context =
                    org.springframework.security.core.context.SecurityContextHolder.getContext();
            return context == null ? null : context.getAuthentication();
        }

        static boolean anonymous(Principal principal) {
            if (principal instanceof org.springframework.security.authentication.AnonymousAuthenticationToken) return true;
            return principal instanceof org.springframework.security.core.Authentication login && !login.isAuthenticated();
        }
    }
}
