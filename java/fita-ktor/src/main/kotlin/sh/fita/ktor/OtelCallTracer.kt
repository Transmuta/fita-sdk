package sh.fita.ktor

import io.ktor.http.Headers
import io.ktor.server.application.ApplicationCall
import io.ktor.server.plugins.origin
import io.ktor.server.request.httpMethod
import io.ktor.server.request.path
import io.ktor.server.request.queryString
import io.opentelemetry.api.GlobalOpenTelemetry
import io.opentelemetry.api.trace.Span
import io.opentelemetry.api.trace.SpanKind
import io.opentelemetry.api.trace.StatusCode
import io.opentelemetry.context.Context
import io.opentelemetry.context.Scope
import io.opentelemetry.context.propagation.TextMapGetter
import kotlinx.coroutines.ThreadContextElement
import kotlin.coroutines.CoroutineContext

/** The server span of each call, through the OpenTelemetry API (only loaded when the app has it). */
internal class OtelCallTracer : CallTracer {
    private val tracer = GlobalOpenTelemetry.getTracer("sh.fita.ktor", sh.fita.Fita.VERSION)

    override fun start(call: ApplicationCall): CallSpan? = safely {
        val parent = GlobalOpenTelemetry.getPropagators().textMapPropagator.extract(Context.current(), call.request.headers, HEADERS)
        val method = call.request.httpMethod.value
        val builder = tracer.spanBuilder(method).setParent(parent).setSpanKind(SpanKind.SERVER)
            .setAttribute("http.request.method", method)
            .setAttribute("url.path", call.request.path())
            .setAttribute("url.scheme", call.request.origin.scheme)
        val query = call.request.queryString()
        if (query.isNotEmpty()) builder.setAttribute("url.query", query)
        val span = builder.startSpan()
        OtelCallSpan(parent.with(span), span)
    }

    private class OtelCallSpan(private val context: Context, private val span: Span) : CallSpan {
        override fun element(): CoroutineContext = OtelElement(context)

        override fun end(call: ApplicationCall, error: Throwable?) {
            try {
                val route = call.attributes.getOrNull(ROUTE)
                if (route != null) {
                    span.setAttribute("http.route", route)
                    span.updateName("${call.request.httpMethod.value} $route")
                }
                val status = call.response.status()?.value
                if (status != null) span.setAttribute("http.response.status_code", status.toLong())
                if (error != null) {
                    // the app's error may throw another when read: the span is still marked
                    safely { span.recordException(error) }
                    span.setStatus(StatusCode.ERROR, safely { error.message } ?: error.javaClass.name)
                } else if (status != null && status >= 500) {
                    span.setStatus(StatusCode.ERROR)
                }
            } catch (e: Throwable) {
                // tracing never takes the app down
            } finally {
                safely { span.end() }
            }
        }
    }

    companion object {
        /** The context of this thread, for the coroutine that starts in it. */
        fun current(): CoroutineContext = OtelElement(Context.current())
    }

    /**
     * The OpenTelemetry context on each thread where the call's coroutine runs. It runs inside the app's
     * coroutines: an error here would break its call.
     */
    private class OtelElement(private val context: Context) : ThreadContextElement<Scope?> {
        companion object Key : CoroutineContext.Key<OtelElement>

        override val key: CoroutineContext.Key<OtelElement> get() = Key

        override fun updateThreadContext(context: CoroutineContext): Scope? = safely { this.context.makeCurrent() }

        override fun restoreThreadContext(context: CoroutineContext, oldState: Scope?) {
            safely { oldState?.close() }
        }
    }

    private object HEADERS : TextMapGetter<Headers> {
        override fun keys(carrier: Headers): Iterable<String> = carrier.names()

        override fun get(carrier: Headers?, key: String): String? = carrier?.get(key)
    }
}
