package sh.fita.ktor

import io.ktor.client.request.get
import io.ktor.server.application.ApplicationCallPipeline
import io.ktor.server.application.install
import io.ktor.server.response.respondText
import io.ktor.server.routing.get
import io.ktor.server.routing.routing
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.jupiter.api.AfterAll
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.BeforeAll
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import sh.fita.FakeIngest
import sh.fita.FitaOptions
import sh.fita.HeartbeatStatus
import sh.fita.tracing.FitaTracing

/** What belongs to each call: its fields and its steps, on whatever thread its coroutines run, and what nobody asked for. */
@Suppress("UNCHECKED_CAST")
class FitaCallTest {
    companion object {
        lateinit var ingest: FakeIngest
        lateinit var tracing: FitaTracing

        @JvmStatic
        @BeforeAll
        fun start() {
            ingest = FakeIngest()
            tracing = FitaTracing.start()
            Fita.init(FitaOptions().key("fita_br_sec_test1234567890").host(ingest.url).logLevel("debug").flushOnExit(false).captureUncaught(false))
        }

        @JvmStatic
        @AfterAll
        fun stop() {
            Fita.close()
            tracing.shutdown()
            ingest.close()
        }
    }

    @BeforeEach
    fun clean() {
        Fita.flush()
        synchronized(ingest.received) { ingest.received.clear() }
    }

    private fun steps(event: Map<String, Any>) =
        ((event["breadcrumbs"] as Map<String, Any>?)?.get("values") as List<Map<String, Any>>?).orEmpty().map { it["message"] }

    private fun attributes(span: Map<String, Any>) =
        (span["attributes"] as List<Map<String, Any>>).associate { it["key"] as String to (it["value"] as Map<String, Any>).values.first() }

    @Test
    fun whatHappensBeforeThePluginsIsStillOfTheCall(): Unit = testApplication {
        application {
            intercept(ApplicationCallPipeline.Setup) { Fita.info("set up") }
            install(Fita)
            routing { get("/broken") { error("refused") } }
        }
        client.get("/broken")
        assertTrue(Fita.flush())
        assertEquals(listOf("set up"), steps(ingest.errors().single()))
    }

    @Test
    fun manyCallsAtOnceNeverShareAUserAFieldOrAStep(): Unit = testApplication {
        application {
            install(Fita)
            routing {
                get("/pay/{id}") {
                    val id = call.parameters["id"]!!
                    Fita.withUser("u_$id", mapOf("email" to "$id@example.com")) {
                        Fita.withFields(mapOf("order" to id)) {
                            Fita.info("opened $id")
                            delay(5)
                            withContext(Dispatchers.IO) { Fita.warn("charging $id") }
                            delay(5)
                            error("refused $id")
                        }
                    }
                }
                get("/open") {
                    Fita.track("opened")
                    call.respondText("ok")
                }
                get("/health") { call.respondText("ok") }
                get("/logo.png") { call.respondText("ok") }
            }
        }
        coroutineScope { (1..40).map { i -> async(Dispatchers.IO) { client.get("/pay/$i") } }.awaitAll() }
        client.get("/open")
        client.get("/health")
        client.get("/logo.png")
        assertTrue(Fita.flush())

        val errors = ingest.errors()
        assertEquals(40, errors.size)
        for (e in errors) {
            val id = (e["extra"] as Map<String, Any>)["order"]
            assertEquals(mapOf("id" to "u_$id", "email" to "$id@example.com"), e["user"])
            assertEquals(mapOf("method" to "GET", "url" to "/pay/{id}"), e["request"])
            assertEquals(listOf("opened $id", "charging $id"), steps(e))
        }
        assertEquals("/open", ingest.items("/v1/events").single { it["name"] == "opened" }["path"])
        assertEquals(setOf("/pay/{id}", "/open"), ingest.points().filter { it.name == "http.server.request.duration" }.map { it.labels["http.route"] }.toSet())
        assertEquals(setOf("GET /pay/{id}", "GET /open"), ingest.spans().map { it["name"] }.toSet())
    }

    @Test
    fun theSpanGoesAcrossTheThreadsAndEndsWithTheError(): Unit = runBlocking {
        val failed = runCatching {
            Fita.span("outer", mapOf("items" to 2)) {
                withContext(Dispatchers.IO) { Fita.info("inside") }
                delay(5)
                Fita.span("inner") { throw IllegalStateException("no stock") }
            }
        }
        assertEquals("no stock", failed.exceptionOrNull()?.message)
        assertThrows(CancellationException::class.java) { runBlocking { Fita.span("given up") { throw CancellationException("left") } } }
        Fita.flush()
        val spans = ingest.spans().associateBy { it["name"] }
        assertEquals(spans["outer"]!!["spanId"], spans["inner"]!!["parentSpanId"])
        assertEquals("2", attributes(spans["outer"]!!)["items"].toString())
        assertEquals(2L, (spans["inner"]!!["status"] as Map<String, Any>)["code"])
        assertFalse((spans["given up"]!!["status"] as Map<String, Any>)["code"] == 2L)
        assertEquals(spans["outer"]!!["spanId"], ingest.items("/v1/logs").single()["span_id"])
    }

    @Test
    fun theHeartbeatWaitsForTheEndOfTheJob(): Unit = runBlocking {
        assertEquals(7, Fita.withHeartbeat("nightly") { delay(30).let { 7 } })
        assertThrows(IllegalStateException::class.java) { runBlocking { Fita.withHeartbeat("backup") { delay(1); error("disk full") } } }
        assertThrows(CancellationException::class.java) { runBlocking { Fita.withHeartbeat("cancelled") { throw CancellationException("stop") } } }
        Fita.heartbeat("by hand", HeartbeatStatus.ERROR)
        Fita.flush()
        val sent = ingest.errors().associateBy { it["monitor_slug"] }
        assertEquals(setOf("nightly", "backup", "by hand"), sent.keys)
        assertEquals("ok", sent["nightly"]!!["status"])
        assertTrue((sent["nightly"]!!["duration"] as Number).toDouble() >= 0.03)
        assertEquals("error", sent["backup"]!!["status"])
    }

    @Test
    fun nobodyIsNobodyAndTheRestOfTheSdkIsHere(): Unit = runBlocking {
        Fita.withUser("u1") { Fita.withUser(null, null) { Fita.info("still u1") } }
        Fita.withUser("null", mapOf("email" to "x@example.com")) { Fita.info("nobody") }
        Fita.warn("with its error", IllegalStateException("a"))
        Fita.error("with its error", IllegalStateException("b"))
        Fita.flush()
        val logs = ingest.items("/v1/logs").associateBy { it["message"] as String }
        assertEquals("u1", logs["still u1"]!!["user_id"])
        assertNull(logs["nobody"]!!["user_id"])
        assertTrue(logs["with its error"].toString().contains("IllegalStateException"))
        assertEquals(emptyMap<String, Any>(), Fita.getAllFlags())
        assertEquals("{\"a\":\"\\u003c/script>\"}", Fita.toHtmlJson(mapOf("a" to "</script>")).replace("\\u003e", ">"))
        assertEquals(emptyMap<String, Any>(), Fita.getBrowserFlags())
    }
}
