package sh.fita.ktor

import io.ktor.server.application.ApplicationCall
import io.ktor.server.application.ApplicationCallPipeline
import io.ktor.server.application.ApplicationPlugin
import io.ktor.server.application.createApplicationPlugin
import io.ktor.server.application.hooks.ResponseSent
import io.ktor.server.engine.defaultExceptionStatusCode
import io.ktor.server.request.httpMethod
import io.ktor.server.request.path
import io.ktor.util.AttributeKey
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.withContext
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds
import kotlin.time.TimeSource
import kotlin.time.toJavaDuration
import sh.fita.FitaIntegration
import sh.fita.HeartbeatStatus
import sh.fita.MetricType

internal val FitaPlugin: ApplicationPlugin<FitaConfig> = createApplicationPlugin("Fita", ::FitaConfig) {
    val config = pluginConfig
    val tracer = if (config.tracing) KtorTracing.create() else null
    safely { watchRoutes(application) }

    application.intercept(ApplicationCallPipeline.Plugins) {
        val call: ApplicationCall = context
        val person = FitaIntegration.with(
            call.attributes.getOrNull(REQUEST), if (config.user) FitaIntegration.lazyPerson { safely { config.userId(call) } } else null,
        )
        val span = tracer?.start(call)
        val element = PersonElement(person)
        try {
            if (span != null) withContext(element + span.element()) { proceed() } else withContext(element) { proceed() }
            span?.end(call, null)
        } catch (error: Throwable) {
            if (config.errors) remember(call, error, person)
            span?.end(call, error)
            throw error
        }
    }

    // Outside everything: before StatusPages and all plugins. An error nobody handled gets here, and Ktor
    // responds without going through ResponseSent: 500, or the code Ktor gives its own exceptions (400,
    // 404, 415…).
    application.insertPhaseBefore(application.items.first(), OUTERMOST)
    application.intercept(OUTERMOST) {
        val started = System.nanoTime()
        val request = safely { open(context) }
        try {
            if (request == null) proceed() else withContext(PersonElement(request)) { proceed() }
            measure(context, context.response.status()?.value, started)
        } catch (error: Throwable) {
            // what a handler has already answered (StatusPages gives the error back after responding) was
            // decided by ResponseSent
            val answered = safely { context.response.isCommitted || context.response.status() != null } ?: false
            if (answered) {
                measure(context, safely { context.response.status()?.value }, started)
            } else {
                // the coroutine cancelled without a response: the caller gave up, and it is not an app error
                val status = safely { defaultExceptionStatusCode(error)?.value } ?: if (error is CancellationException) null else 500
                measure(context, status, started)
                if (config.errors && status != null) report(safely { context.attributes.getOrNull(FAILED) } ?: Failed(error, request), status, context)
            }
            throw error
        }
    }

    if (config.errors) {
        // the error a handler (StatusPages, for example) turned into a response: sent if it is a 5xx
        on(ResponseSent) { call ->
            val failed = call.attributes.getOrNull(FAILED) ?: return@on
            report(failed, call.response.status()?.value ?: 500, call)
        }
    }
}

/** What `install(Fita) { ... }` changes. */
public class FitaConfig {
    internal var userId: (ApplicationCall) -> String? = ::defaultUserId

    /** Whether the call runs as the logged-in user. Default: yes. */
    public var user: Boolean = true

    /** Whether an error that becomes a 5xx goes to Fita. Default: yes. */
    public var errors: Boolean = true

    /** Whether each call becomes a span, with `sh.fita:fita-tracing`. Default: yes. */
    public var tracing: Boolean = true

    /** Who the call's user is: the id, or `null`. */
    public fun userId(resolver: (ApplicationCall) -> String?) {
        userId = resolver
    }
}

// the call in Fita: the fields and the steps inside it are its own
private fun open(call: ApplicationCall): Any? {
    val request = FitaIntegration.newRequest(call.request.httpMethod.value, call.request.path(), call.request.headers["user-agent"]) {
        call.attributes.getOrNull(ROUTE)
    }
    call.attributes.put(REQUEST, request)
    return request
}

private val REQUEST = AttributeKey<Any>("sh.fita.ktor.request")

// the duration of the call (`http.server.request.duration`), by the route template, and never by the URL
private fun measure(call: ApplicationCall, status: Int?, started: Long) {
    if (!FitaIntegration.measuresRequests()) return
    safely {
        // the health probe, the metrics scrape, a static file
        if (FitaIntegration.isRoutine(call.request.httpMethod.value, call.request.path())) return
        FitaIntegration.request(
            call.request.httpMethod.value, call.attributes.getOrNull(ROUTE), status, (System.nanoTime() - started) / 1e9,
        )
    }
}

private class Failed(val error: Throwable, val person: Any?)

private fun report(failed: Failed, status: Int, call: ApplicationCall) {
    if (status < 500) return
    val previous = FitaIntegration.enter(failed.person)
    try {
        FitaIntegration.captureUnhandled(failed.error, "ktor", call.request.httpMethod.value, safely { call.attributes.getOrNull(ROUTE) })
    } finally {
        FitaIntegration.leave(previous)
    }
}

private val FAILED = AttributeKey<Failed>("sh.fita.ktor.failed")

private val OUTERMOST = io.ktor.util.pipeline.PipelinePhase("FitaCall")

private fun remember(call: ApplicationCall, error: Throwable, person: Any?) {
    try {
        if (!call.attributes.contains(FAILED)) {
            val copy = FitaIntegration.enter(person).let { previous ->
                try {
                    FitaIntegration.remember(error)
                    FitaIntegration.person()
                } finally {
                    FitaIntegration.leave(previous)
                }
            }
            call.attributes.put(FAILED, Failed(error, copy))
        }
    } catch (e: Throwable) {
        // never changes the app's response
    }
}

internal inline fun <T> safely(body: () -> T?): T? =
    try {
        body()
    } catch (e: Throwable) {
        null
    }

/**
 * Fita in Ktor: the plugin (`install(Fita)`) and the whole SDK, with a single import
 * (`import sh.fita.ktor.Fita`). Turn the SDK on first (`Fita.init()`, with the key in `FITA_KEY`) and:
 *
 * ```kotlin
 * install(Fita) {
 *     userId { call -> call.principal<UserIdPrincipal>()?.name } // the default already understands UserIdPrincipal and JWTPrincipal
 * }
 * ```
 *
 * - **The user:** the whole call runs as the logged-in user (`withUser`), including the coroutines it
 *   starts: logs, errors, events and flags carry that user and the variant of each flag evaluated. The
 *   user counts from the moment the route's login knows them.
 * - **Errors:** an error that escapes a route and becomes a 5xx response (with or without `StatusPages`)
 *   goes to Fita only once, with the user; what becomes a 4xx is left out. Ktor responds as always.
 * - **Metrics:** the duration of each call (`http.server.request.duration`), by the route template
 *   (`/order/{id}`), with or without traces. The health probe, the metrics scrape and the static files
 *   are neither measured nor traced.
 * - **Traces:** with `sh.fita:fita-tracing` and the app's OpenTelemetry, each call becomes a server span
 *   (continuing the caller's `traceparent`), with the user and the flags. With the OpenTelemetry
 *   javaagent, or with another plugin that already traces Ktor, use `tracing = false`.
 *
 * Nothing here takes the app down, nor changes the response.
 */
public object Fita : ApplicationPlugin<FitaConfig> by FitaPlugin {
    /** The SDK version. */
    public val VERSION: String get() = sh.fita.Fita.VERSION

    /** Turns the SDK on; the `FITA_*` variables win over the code. */
    public fun init(options: sh.fita.FitaOptions? = null) {
        if (options == null) sh.fita.Fita.init() else sh.fita.Fita.init(options)
    }

    /** A `debug` log. */
    public fun debug(message: String, fields: Map<String, Any?>? = null): Unit = sh.fita.Fita.debug(message, fields)

    /** An `info` log. */
    public fun info(message: String, fields: Map<String, Any?>? = null): Unit = sh.fita.Fita.info(message, fields)

    /** A `warn` log. */
    public fun warn(message: String, fields: Map<String, Any?>? = null): Unit = sh.fita.Fita.warn(message, fields)

    /** An `error` log. */
    public fun error(message: String, fields: Map<String, Any?>? = null): Unit = sh.fita.Fita.error(message, fields)

    /** A `warn` log with an error: its type, message, stack and causes. */
    public fun warn(message: String, error: Throwable): Unit = sh.fita.Fita.warn(message, error)

    /** An `error` log with an error: its type, message, stack and causes. */
    public fun error(message: String, error: Throwable): Unit = sh.fita.Fita.error(message, error)

    /** Sends an error; returns the event id, or `null`. */
    public fun captureError(error: Throwable, fields: Map<String, Any?>? = null): String? = sh.fita.Fita.captureError(error, fields)

    /** Says who the user is (`email`, `company`). */
    public fun identify(id: String, traits: Map<String, Any?>? = null): Unit = sh.fita.Fita.identify(id, traits)

    /** A custom event; the `revenue` property, in Brazilian reais, becomes revenue. */
    public fun track(event: String, properties: Map<String, Any?>? = null): Unit = sh.fita.Fita.track(event, properties)

    /**
     * A number from the app, added up in the process and sent once a minute: `GAUGE` (the default) keeps the
     * last one, `COUNTER` adds up the calls and `HISTOGRAM` keeps how they are spread. What changes on every
     * request (the order id) cannot be a label.
     */
    public fun metric(
        name: String,
        value: Number,
        labels: Map<String, Any?>? = null,
        type: MetricType? = null,
        unit: String? = null,
    ): Unit = sh.fita.Fita.metric(name, value, labels, type, unit)

    /** On or off, right away; without the rules, the `fallback`. */
    public fun flag(name: String, fallback: Boolean): Boolean = sh.fita.Fita.flag(name, fallback)

    /** The variant or the configuration value; without the rules, the `fallback`. */
    public fun variant(name: String, fallback: String): String? = sh.fita.Fita.variant(name, fallback)

    /**
     * Runs `body` as the user `id`, on every thread the coroutine goes through (and in its child
     * coroutines). Inside a route with login, the plugin already does this on its own.
     */
    public suspend fun <T> withUser(id: String, body: suspend () -> T): T =
        withUser(id, null, body)

    /**
     * The same, with who the user is (`email`, `company`, `properties`), which decides the flags inside and never
     * goes to Fita without [identify], besides the email in the errors. For nobody, `body` runs as whoever was there.
     */
    public suspend fun <T> withUser(id: String?, traits: Map<String, Any?>?, body: suspend () -> T): T {
        val person = FitaIntegration.personFor(id, traits) ?: return body()
        return carrying(FitaIntegration.with(FitaIntegration.person(), person), body)
    }

    /** Runs `body` with these fields in every log and error inside, on every thread the coroutine goes through. */
    public suspend fun <T> withFields(fields: Map<String, Any?>, body: suspend () -> T): T =
        carrying(FitaIntegration.withFields(FitaIntegration.person(), fields), body)

    private suspend fun <T> carrying(state: Any, body: suspend () -> T): T = withContext(PersonElement(state)) {
        try {
            body()
        } catch (e: Throwable) {
            FitaIntegration.remember(e)
            throw e
        }
    }

    /** Runs `body` inside a span, with `sh.fita:fita-tracing`; without it, only runs it. */
    public suspend fun <T> span(name: String, attributes: Map<String, Any?>? = null, body: suspend () -> T): T {
        val span = FitaIntegration.span(name, attributes) ?: return body()
        return try {
            val result = withContext(span.within { otelElement() }) { body() }
            span.end(null)
            result
        } catch (e: Throwable) {
            // a coroutine that was cancelled did not fail
            span.end(if (e is CancellationException) null else e)
            throw e
        }
    }

    /** "The job ran" (or failed), for the heartbeat with this slug in Monitors. */
    public fun heartbeat(slug: String, status: HeartbeatStatus = HeartbeatStatus.OK, took: Duration? = null): Unit =
        sh.fita.Fita.heartbeat(slug, status, took?.toJavaDuration())

    /** Runs the job and says it ran, or that it failed, when it ends. A cancelled job says nothing. */
    public suspend fun <T> withHeartbeat(slug: String, job: suspend () -> T): T {
        val started = TimeSource.Monotonic.markNow()
        return try {
            job().also { heartbeat(slug, HeartbeatStatus.OK, started.elapsedNow()) }
        } catch (e: Throwable) {
            if (e !is CancellationException) heartbeat(slug, HeartbeatStatus.ERROR, started.elapsedNow())
            throw e
        }
    }

    /** Every flag of this user, for your own code: `{"flag": {"variant": ..., "value": ...}}`. */
    public fun getAllFlags(): Map<String, Map<String, String>> = sh.fita.Fita.getAllFlags()

    /** Only the flags marked for the browser, to give the page ([toHtmlJson]). */
    public fun getBrowserFlags(): Map<String, Map<String, String>> = sh.fita.Fita.getBrowserFlags()

    /** JSON that can go inside a `<script>` of the page. */
    public fun toHtmlJson(value: Any?): String = sh.fita.Fita.toHtmlJson(value)

    /** Waits for the flag rules; `true` if they arrived. */
    public fun ready(timeout: Duration = 1.seconds): Boolean = sh.fita.Fita.ready(timeout.inWholeMilliseconds)

    /** Sends what is in the queue and waits; `true` if everything was sent. */
    public fun flush(timeout: Duration = 2.seconds): Boolean = sh.fita.Fita.flush(timeout.inWholeMilliseconds)

    /** `flush`, then turns off. */
    public fun close(timeout: Duration = 2.seconds): Boolean = sh.fita.Fita.close(timeout.inWholeMilliseconds)
}
