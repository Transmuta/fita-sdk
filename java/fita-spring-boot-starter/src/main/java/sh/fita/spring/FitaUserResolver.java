package sh.fita.spring;

import java.security.Principal;

/**
 * Who the request's user is, for {@code withUser}. Without a bean of this type, it is the {@code getName()} of
 * the authenticated user (in Spring Security, the {@code Authentication}: the login name, or the {@code sub} of
 * a JWT). With it, the app chooses the id (the account number instead of the e-mail, for example).
 * {@code null} leaves the request without a user.
 *
 * <pre>{@code
 * @Bean
 * FitaUserResolver fitaUser() {
 *     return principal -> principal instanceof JwtAuthenticationToken jwt ? jwt.getToken().getClaimAsString("uid") : null;
 * }
 * }</pre>
 */
@FunctionalInterface
public interface FitaUserResolver {
    /** The user's id, or {@code null}. */
    String userId(Principal principal);
}
