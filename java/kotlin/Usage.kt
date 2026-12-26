// The SDK as seen from Kotlin: CI compiles this file against the sh.fita:fita jar (java.yml), so the API stays
// good to use in Kotlin. It does not run and is not published.
import java.time.Duration
import java.util.concurrent.Callable
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executors
import java.util.function.Supplier
import java.util.regex.Pattern
import sh.fita.BatchOptions
import sh.fita.Fita
import sh.fita.FitaOptions
import sh.fita.HeartbeatStatus
import sh.fita.MetricType
import sh.fita.RedactOptions

fun charge(order: Int): String {
    Fita.init(
        FitaOptions().service("checkout").burst(5_000, Duration.ofSeconds(5)).ignoreErrors("gave up").keepProperties("plan").ignorePaths("/ping")
            .tracePropagationTargets("*.internal").flagsInterval(Duration.ofSeconds(10)).region("br").sampleRate(0.1).metrics("app")
            .batch(BatchOptions().interval(Duration.ofSeconds(5)).maxItems(100))
            .redact(RedactOptions().allow("card_brand").fields(Pattern.compile("^internal_"))),
    )
    val pool = Fita.wrap(Executors.newFixedThreadPool(2))
    Fita.withUser("u_1") {
        pool.submit(Callable { Fita.info("on the other thread") })
        Thread(Fita.wrap(Runnable { Fita.info("on a new thread") })).start()
    }
    pool.shutdown()
    Fita.withUser("u_1") {
        if (Fita.flag("free-shipping", false)) Fita.info("shipping", mapOf("order" to order))
        Fita.track("purchased", mapOf("revenue" to 129.9))
    }
    val variant: String = Fita.withUser("u_1", Supplier { Fita.variant("color", "blue") })
    val number: Int = Fita.withUser("u_2", Supplier { 42 })
    try {
        error("failed")
    } catch (e: IllegalStateException) {
        Fita.captureError(e, mapOf("order" to order))
    }
    Fita.metric("queue", 7)
    Fita.metric("orders", 1, mapOf("gateway" to "pix"), MetricType.COUNTER)
    Fita.metric("charge.duration", 0.84, null, MetricType.HISTOGRAM, "s")
    Fita.identify("u_1", mapOf("email" to "ana@example.com"))
    Fita.withUser("u_1", mapOf("company" to "Shop", "properties" to mapOf("plan" to "pro"))) { Fita.info("with traits") }
    val total: Int = Fita.withFields(mapOf("order" to order), Supplier { Fita.span("sum", mapOf("items" to 2), Supplier { 7 }) })
    val later: CompletableFuture<Int> = Fita.withHeartbeat("nightly", Supplier { CompletableFuture.supplyAsync { total } })
    Fita.heartbeat("nightly", HeartbeatStatus.ERROR, Duration.ofSeconds(2))
    Fita.error("not paid", IllegalStateException("refused"))
    val page: String = Fita.toHtmlJson(Fita.getBrowserFlags()) + Fita.getAllFlags().size + later.join()
    Fita.error("error", mapOf("x" to null))
    Fita.ready(Duration.ofSeconds(5))
    Fita.close(2000)
    return variant + number + page
}
