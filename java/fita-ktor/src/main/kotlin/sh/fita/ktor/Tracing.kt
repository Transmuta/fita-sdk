package sh.fita.ktor

import io.ktor.server.application.ApplicationCall
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext

/** The server span of a call, or nothing without tracing. */
internal interface CallTracer {
    fun start(call: ApplicationCall): CallSpan?
}

internal interface CallSpan {
    fun element(): CoroutineContext
    fun end(call: ApplicationCall, error: Throwable?)
}

/** This thread's span, for the coroutine that starts in it. Only called with fita-tracing in the app. */
internal fun otelElement(): CoroutineContext = safely { OtelCallTracer.current() } ?: EmptyCoroutineContext

internal object KtorTracing {
    /** The app's OpenTelemetry, with fita-tracing and without the javaagent (which already traces Ktor). */
    fun create(): CallTracer? {
        val loader = FitaConfig::class.java.classLoader
        fun has(name: String, l: ClassLoader?) = try {
            Class.forName(name, false, l)
            true
        } catch (e: Throwable) {
            false
        }
        if (!has("io.opentelemetry.api.GlobalOpenTelemetry", loader) || !has("sh.fita.tracing.FitaTracing", loader)) return null
        if (has("io.opentelemetry.javaagent.OpenTelemetryAgent", ClassLoader.getSystemClassLoader())) return null
        return safely { OtelCallTracer() }
    }
}
