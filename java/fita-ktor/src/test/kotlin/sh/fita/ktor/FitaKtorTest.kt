package sh.fita.ktor

import io.ktor.client.request.basicAuth
import io.ktor.client.request.get
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.install
import io.ktor.server.auth.Authentication
import io.ktor.server.auth.UserIdPrincipal
import io.ktor.server.auth.authenticate
import io.ktor.server.auth.basic
import io.ktor.server.plugins.NotFoundException
import io.ktor.server.plugins.statuspages.StatusPages
import io.ktor.server.response.respond
import io.ktor.server.response.respondText
import io.ktor.server.routing.get
import io.ktor.server.routing.routing
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext
import org.junit.jupiter.api.AfterAll
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.BeforeAll
import org.junit.jupiter.api.Test
import sh.fita.FakeIngest
import sh.fita.FitaOptions
import sh.fita.tracing.FitaTracing

/** The plugin in a real Ktor app (Ktor's test engine), with login, StatusPages and tracing. */
@Suppress("UNCHECKED_CAST")
class FitaKtorTest {
    companion object {
        lateinit var ingest: FakeIngest
        lateinit var tracing: FitaTracing

        @JvmStatic
        @BeforeAll
        fun start() {
            ingest = FakeIngest()
            tracing = FitaTracing.start()
            sh.fita.Fita.init(
                FitaOptions().key("fita_br_sec_test1234567890").host(ingest.url).flushOnExit(false).captureUncaught(false).service("shop"),
            )
            runApp()
            sh.fita.Fita.flush(5000)
        }

        @JvmStatic
        @AfterAll
        fun stop() {
            sh.fita.Fita.close(1000)
            tracing.shutdown()
            ingest.close()
        }

        class Gateway(message: String) : RuntimeException(message)

        class Mapped(message: String) : RuntimeException(message)

        private fun runApp() = testApplication {
            application {
                install(StatusPages) {
                    exception<Mapped> { call, _ -> call.respond(HttpStatusCode.BadRequest) }
                    exception<Gateway> { call, _ -> call.respond(HttpStatusCode.BadGateway) }
                }
                install(Fita)
                install(Authentication) {
                    basic("account") {
                        validate { c -> if (c.password == "secret") UserIdPrincipal(c.name) else null }
                    }
                }
                routing {
                    authenticate("account") {
                        get("/order/{id}") {
                            sh.fita.Fita.info("charging order", mapOf("order" to call.parameters["id"]))
                            val other = coroutineScope {
                                async(Dispatchers.IO) {
                                    sh.fita.Fita.info("on the other thread")
                                    Thread.currentThread().name
                                }.await()
                            }
                            withContext(Dispatchers.Default) { sh.fita.Fita.info("after $other") }
                            call.respondText("ok")
                        }
                        get("/handled") { throw Gateway("gateway down") }
                    }
                    get("/crash") { throw IllegalStateException("unhandled crash") }
                    get("/mapped") { throw Mapped("becomes a 400") }
                    get("/slow") { throw kotlinx.coroutines.CancellationException("the caller gave up") }
                    get("/not-found") { throw NotFoundException("gone") }
                    get("/captured") {
                        val e = Gateway("captured by the app")
                        sh.fita.Fita.captureError(e)
                        throw e
                    }
                }
            }
            assertEquals(HttpStatusCode.OK, client.get("/order/88231?token=must-not-leak") { basicAuth("u_4932", "secret") }.status)
            assertEquals(HttpStatusCode.BadGateway, client.get("/handled") { basicAuth("u_4932", "secret") }.status)
            assertEquals(HttpStatusCode.InternalServerError, client.get("/crash").status)
            assertEquals(HttpStatusCode.BadRequest, client.get("/mapped").status)
            assertEquals(HttpStatusCode.NotFound, client.get("/not-found").status)
            assertEquals(HttpStatusCode.BadGateway, client.get("/captured").status)
            assertEquals(HttpStatusCode.Unauthorized, client.get("/order/88232").status)
            assertEquals(HttpStatusCode.NotFound, client.get("/nothing/88233").status)
            runCatching { client.get("/slow") }
            Fita.metric("queue", 7, mapOf("shop" to "center"))
        }
    }

    private fun logs(prefix: String) = ingest.items("/v1/logs").filter { (it["message"] as String).startsWith(prefix) }

    @Test
    fun thePersonOfTheLoginGoesInEveryLogOfTheCallEvenInOtherThreads() {
        val all = logs("charging") + logs("on the other") + logs("after")
        assertEquals(3, all.size, all.toString())
        for (l in all) assertEquals("u_4932", l["user_id"], l.toString())
        assertEquals("88231", all[0]["order"])
        assertTrue(all[0]["trace_id"] is String, "the log inside the call's trace")
    }

    @Test
    fun eachErrorThatBecomesA5xxGoesOnceWithThePersonAndThe4xxDoNot() {
        val byMessage = HashMap<String, Map<String, Any>>()
        for (e in ingest.errors()) {
            val values = (e["exception"] as Map<String, Any>)["values"] as List<Map<String, Any>>
            byMessage[values.last()["value"] as String] = e
        }
        assertEquals(setOf("gateway down", "unhandled crash", "captured by the app"), byMessage.keys)
        assertEquals(mapOf("id" to "u_4932"), byMessage["gateway down"]!!["user"])
        val values = (byMessage["gateway down"]!!["exception"] as Map<String, Any>)["values"] as List<Map<String, Any>>
        assertEquals(mapOf("type" to "ktor", "handled" to false), values.last()["mechanism"])
        assertNull(byMessage["unhandled crash"]!!["user"])
        val captured = (byMessage["captured by the app"]!!["exception"] as Map<String, Any>)["values"] as List<Map<String, Any>>
        assertEquals(mapOf("type" to "generic", "handled" to true), captured.last()["mechanism"])
    }

    @Test
    fun eachCallIsMeasuredOnceByTheRouteTemplateAndNeverByTheAddress() {
        val measured = ingest.points().filter { it.name == "http.server.request.duration" }.associate { p ->
            assertEquals("histogram", p.kind)
            assertEquals("s", p.unit)
            listOf(p.labels["http.request.method"], p.labels["http.route"], p.labels["http.response.status_code"]) to p.data["count"]
        }
        assertEquals(
            mapOf(
                listOf("GET", "/order/{id}", "200") to 1L,
                listOf("GET", "/order/{id}", "401") to 1L,
                listOf("GET", "/handled", "502") to 1L,
                listOf("GET", "/crash", "500") to 1L,
                listOf("GET", "/mapped", "400") to 1L,
                listOf("GET", "/not-found", "404") to 1L,
                listOf("GET", "/captured", "502") to 1L,
                listOf("GET", "/slow", null) to 1L,
                listOf("GET", null, "404") to 1L,
            ),
            measured,
        )
        // the order number loose in the body proves nothing: a time or a duration may have it by chance
        assertTrue(ingest.points().none { p -> p.labels.values.any { it.contains("8823") } })
        assertTrue(ingest.at("/v1/metrics").none { it.body.contains("/8823") || it.body.contains("token") })
        assertEquals(mapOf("shop" to "center"), ingest.points().single { it.name == "queue" }.labels)
    }

    @Test
    fun eachCallBecomesAServerSpanWithTheRouteThePersonAndTheRedactedQuery() {
        val spans = ingest.spans()
        val order = spans.first { it["name"] == "GET /order/{id}" }
        val attrs = HashMap<String, Any?>()
        for (kv in order["attributes"] as List<Map<String, Any>>) attrs[kv["key"] as String] = (kv["value"] as Map<String, Any>).values.first()
        assertEquals(2L, (order["kind"] as Number).toLong())
        assertEquals("u_4932", attrs["enduser.id"])
        assertEquals("token=[redacted]", attrs["url.query"])
        assertEquals("200", attrs["http.response.status_code"].toString())
        assertEquals(logs("charging")[0]["trace_id"], order["traceId"])
        assertTrue(spans.any { it["name"] == "GET /crash" && (it["status"] as Map<String, Any>)["code"] == 2L })
    }
}
