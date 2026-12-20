package sh.fita.ktor

import io.ktor.client.request.get
import io.ktor.client.request.header
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.install
import io.ktor.server.auth.Authentication
import io.ktor.server.auth.AuthenticationConfig
import io.ktor.server.auth.AuthenticationContext
import io.ktor.server.auth.AuthenticationProvider
import io.ktor.server.auth.authenticate
import io.ktor.server.plugins.statuspages.StatusPages
import io.ktor.server.response.respond
import io.ktor.server.response.respondText
import io.ktor.server.routing.get
import io.ktor.server.routing.routing
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.jupiter.api.AfterAll
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.BeforeAll
import org.junit.jupiter.api.Test
import sh.fita.FakeIngest
import sh.fita.FitaOptions
import sh.fita.tracing.FitaTracing

/** Ktor's `Fita` as the SDK (a single import), the plugin's options and an app error that cannot be read. */
class FitaApiTest {
    companion object {
        lateinit var ingest: FakeIngest
        lateinit var tracing: FitaTracing

        @JvmStatic
        @BeforeAll
        fun start() {
            ingest = FakeIngest()
            tracing = FitaTracing.start()
            Fita.init(FitaOptions().key("fita_br_sec_test1234567890").host(ingest.url).logLevel("debug").flushOnExit(false).captureUncaught(false))
            Fita.init() // again: the first one stands, and it only warns
        }

        @JvmStatic
        @AfterAll
        fun stop() {
            assertTrue(Fita.close())
            tracing.shutdown()
            ingest.close()
        }
    }

    @Suppress("UNCHECKED_CAST")
    private fun attributes(span: Map<String, Any>) =
        (span["attributes"] as List<Map<String, Any>>).associate { it["key"] as String to (it["value"] as Map<String, Any>).values.first() }

    @Test
    fun everyCallOfTheSdkWorksFromTheSameImport(): Unit = runBlocking {
        Fita.withUser("u_7") {
            Fita.debug("d", mapOf("note" to null))
            withContext(Dispatchers.IO) { Fita.info("i") }
            Fita.warn("w")
            Fita.error("e")
            assertEquals(32, Fita.captureError(IllegalStateException("captured"))?.length)
            Fita.identify("u_7", mapOf("email" to "ana@example.com"))
            Fita.track("purchased", mapOf("revenue" to 10))
        }
        assertTrue(Fita.ready())
        assertTrue(Fita.flag("missing", true))
        assertEquals("x", Fita.variant("missing", "x"))
        assertTrue(Fita.flush())
        assertEquals(sh.fita.Fita.VERSION, Fita.VERSION)
        val logs = ingest.items("/v1/logs").filter { (it["message"] as String).length == 1 }
        assertEquals(listOf("debug d u_7", "info i u_7", "warn w u_7", "error e u_7"), logs.map { "${it["level"]} ${it["message"]} ${it["user_id"]}" })
        assertEquals(listOf("identify", "event"), ingest.items("/v1/events").map { it["type"] })
    }

    class Unreadable : RuntimeException() {
        override val message: String get() = error("the database session is already closed")
    }

    /** Like `JWTPrincipal`: the plugin only knows it by `getSubject()`. */
    class Token {
        @Suppress("unused")
        fun getSubject(): String = "u_jwt"
    }

    private class TokenProvider(config: Config) : AuthenticationProvider(config) {
        class Config : AuthenticationProvider.Config("token")

        override suspend fun onAuthenticate(context: AuthenticationContext) {
            if (context.call.request.headers["authorization"] != null) context.principal(Token())
        }
    }

    private fun AuthenticationConfig.token() = register(TokenProvider(TokenProvider.Config()))

    @Test
    fun theErrorThatCannotBeReadBecomesTheSame500AndTheSpanIsMarked(): Unit = testApplication {
        application {
            // the app responds: without this, Ktor (3.6 and later) reads the message to respond, and breaks on its own
            install(StatusPages) { exception<Unreadable> { call, _ -> call.respond(HttpStatusCode.InternalServerError) } }
            install(Fita)
            install(Authentication) { token() }
            routing {
                get("/unreadable") { throw Unreadable() }
                authenticate("token") { get("/account") { call.respondText("ok").also { Fita.info("from the account") } } }
            }
        }
        assertEquals(HttpStatusCode.InternalServerError, client.get("/unreadable").status)
        assertEquals(HttpStatusCode.OK, client.get("/account") { header("authorization", "Bearer abc") }.status)
        Fita.flush()
        val error = ingest.errors().single { it.toString().contains("Unreadable") }
        assertNotNull(error["event_id"])
        val span = ingest.spans().single { it["name"] == "GET /unreadable" }
        assertEquals(mapOf("code" to 2L, "message" to Unreadable::class.java.name), span["status"])
        assertEquals("u_jwt", ingest.items("/v1/logs").single { it["message"] == "from the account" }["user_id"])
    }

    @Test
    fun whatTheAppTurnsOffStaysOffAndThePersonCanBeAnother(): Unit = testApplication {
        application {
            install(Fita) {
                errors = false
                tracing = false
                userId { call -> call.request.headers["x-account"] ?: error("no account") }
            }
            routing {
                get("/quiet") { throw IllegalStateException("not sent") }
                get("/who") { call.respondText("ok").also { Fita.info("who") } }
            }
        }
        client.get("/quiet")
        client.get("/who") { header("x-account", "c_9") }
        client.get("/who")
        Fita.flush()
        assertFalse(ingest.errors().any { it.toString().contains("not sent") })
        assertFalse(ingest.spans().any { attributes(it)["url.path"] == "/quiet" })
        assertEquals(listOf("c_9", null), ingest.items("/v1/logs").filter { it["message"] == "who" }.map { it["user_id"] })
    }
}
