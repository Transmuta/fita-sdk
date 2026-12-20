package sh.fita.ktor

import io.ktor.server.application.ApplicationCall
import io.ktor.server.auth.principal

private val AUTH = try {
    Class.forName("io.ktor.server.auth.UserIdPrincipal", false, FitaConfig::class.java.classLoader)
    true
} catch (e: Throwable) {
    false
}

/**
 * The default: the principal from `ktor-server-auth`, when the app uses Ktor's login. `UserIdPrincipal`
 * gives its `name`; `JWTPrincipal`, its `sub`. Any other principal needs `userId { }`.
 */
internal fun defaultUserId(call: ApplicationCall): String? = if (AUTH) Auth.userId(call) else null

// only loaded with ktor-server-auth in the app
private object Auth {
    fun userId(call: ApplicationCall): String? {
        val principal = safely { call.principal<Any>() } ?: return null
        if (principal is io.ktor.server.auth.UserIdPrincipal) return principal.name
        // JWTPrincipal lives in ktor-server-auth-jwt, which this package does not ask for
        return safely { principal.javaClass.getMethod("getSubject").invoke(principal) as? String }
    }
}
