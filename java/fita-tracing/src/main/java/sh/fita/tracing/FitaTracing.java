package sh.fita.tracing;

import io.opentelemetry.api.GlobalOpenTelemetry;
import io.opentelemetry.api.OpenTelemetry;
import io.opentelemetry.api.baggage.propagation.W3CBaggagePropagator;
import io.opentelemetry.api.trace.propagation.W3CTraceContextPropagator;
import io.opentelemetry.context.propagation.ContextPropagators;
import io.opentelemetry.context.propagation.TextMapPropagator;
import io.opentelemetry.sdk.OpenTelemetrySdk;
import io.opentelemetry.sdk.trace.SdkTracerProvider;
import io.opentelemetry.sdk.trace.SpanProcessor;
import java.util.concurrent.TimeUnit;

/**
 * Traces for the Fita SDK, through the app's OpenTelemetry.
 *
 * <p>An app that already builds its own OpenTelemetry adds Fita's processor to its
 * {@code SdkTracerProvider}, and there is only one OpenTelemetry:
 *
 * <pre>{@code
 * SdkTracerProvider.builder().addSpanProcessor(FitaTracing.spanProcessor())...
 * }</pre>
 *
 * <p>and, for the {@code traceparent} to go only to its own services, {@link #propagator} around its propagator; for
 * {@code Fita.span} to work without a global OpenTelemetry, {@link #use}.
 *
 * <p>Whoever uses OpenTelemetry's autoconfiguration or the javaagent writes nothing:
 * {@link FitaAutoConfiguration} comes in on its own (in the javaagent, with
 * {@code -Dotel.javaagent.extensions=fita-tracing.jar}). Whoever has no OpenTelemetry at all calls
 * {@link #start()}, which builds one and registers it as the global one.
 *
 * <p>Inside each span, the main package connects the rest: logs and errors carry the {@code trace_id}, and
 * the active span and the request's root span carry the user from {@code Fita.withUser}
 * ({@code enduser.id}) and the variant of each flag evaluated ({@code flag.<name>}), which is what lets Fita
 * compare errors and slowness by variant.
 */
public final class FitaTracing {
    private static final Object LOCK = new Object();
    private static FitaTracing started;

    private final Runnable stop;

    private FitaTracing(Runnable stop) {
        this.stop = stop;
    }

    /**
     * Fita's processor, for the app to add to its {@code SdkTracerProvider}. It sends the spans through the
     * main package's queue, key and redaction. The sampling is the app's.
     */
    public static SpanProcessor spanProcessor() {
        FitaSpanProcessor processor = new FitaSpanProcessor();
        // in the javaagent, only at the first span: linking loads JMX, and the app has not configured its logging yet
        return agent() ? processor : processor.linked();
    }

    /**
     * The app's propagator, which writes the {@code traceparent} in an outgoing HTTP call only when its address is one
     * of the {@code tracePropagationTargets} of {@code Fita.init} (none, by default). Messages in a queue always carry
     * it, and the one that comes in is always read. {@link #start()}, the autoconfiguration and the Spring starter
     * already use it.
     */
    public static TextMapPropagator propagator(TextMapPropagator app) {
        return app == null || app instanceof TargetsPropagator ? app : new TargetsPropagator(app);
    }

    /**
     * The OpenTelemetry {@code Fita.span} opens its spans in. {@link #start()} and the Spring starter already say it,
     * and the global one needs no saying.
     */
    public static void use(OpenTelemetry openTelemetry) {
        AppSpans.used = openTelemetry;
    }

    /**
     * Turns tracing on with the rate from {@code FITA_SAMPLE_RATE} or from the {@code sampleRate} of
     * {@code Fita.init}, or every request.
     */
    public static FitaTracing start() {
        return start(Double.NaN);
    }

    /**
     * Turns tracing on for an app that does not have an OpenTelemetry yet: an {@code SdkTracerProvider} with
     * Fita's processor, registered as the global one, with the W3C propagator ({@code traceparent}, which goes only to the
     * {@code tracePropagationTargets}). The rate
     * asked for ({@code 0.1} = 10% of requests; {@code FITA_SAMPLE_RATE} and the {@code sampleRate} of
     * {@code Fita.init} win) is sampled by {@code trace_id}, and the mark of a {@code traceparent} that comes
     * from outside does not decide: the provider records every span, marks only the sampled ones, and a trace
     * with an error is always sent whole. If the app already has a global OpenTelemetry, nothing changes, and
     * the SDK warns. Calling it again returns the same one.
     */
    public static FitaTracing start(double sampleRate) {
        synchronized (LOCK) {
            if (started != null) return started;
            if (!Double.isNaN(sampleRate)) Sampling.started = Sampling.clamp(sampleRate);
            try {
                if (agent()) {
                    Warn.once("agent", "the OpenTelemetry javaagent is on: Fita's traces come in through it, "
                            + "with -Dotel.javaagent.extensions=<the fita-tracing jar>, and FitaTracing.start() starts no other.");
                    started = new FitaTracing(FitaTracing::clear);
                    return started;
                }
                SpanProcessor processor = spanProcessor();
                SdkTracerProvider provider = SdkTracerProvider.builder()
                        // records everything and marks only the sampled; the unsampled waits in the processor
                        .setSampler(new FitaSampler(Sampling::rate))
                        .addSpanProcessor(processor)
                        .build();
                OpenTelemetrySdk sdk = OpenTelemetrySdk.builder()
                        .setTracerProvider(provider)
                        .setPropagators(ContextPropagators.create(propagator(TextMapPropagator.composite(
                                W3CTraceContextPropagator.getInstance(), W3CBaggagePropagator.getInstance()))))
                        .build();
                try {
                    GlobalOpenTelemetry.set(sdk);
                } catch (IllegalStateException e) {
                    provider.shutdown().join(1, TimeUnit.SECONDS);
                    Warn.once("global", "the app already has a global OpenTelemetry: add FitaTracing.spanProcessor() "
                            + "to its SdkTracerProvider, instead of FitaTracing.start().");
                    started = new FitaTracing(FitaTracing::clear);
                    return started;
                }
                started = new FitaTracing(() -> {
                    provider.shutdown().join(2, TimeUnit.SECONDS);
                    clear();
                });
                return started;
            } catch (Throwable e) {
                Warn.once("start", "tracing did not turn on, and the app carries on: " + e);
                return new FitaTracing(() -> {});
            }
        }
    }

    private static void clear() {
        synchronized (LOCK) {
            started = null;
            Sampling.started = Double.NaN;
        }
    }

    /** Is the OpenTelemetry javaagent in this JVM? */
    private static boolean agent() {
        try {
            Class.forName("io.opentelemetry.javaagent.OpenTelemetryAgent", false, ClassLoader.getSystemClassLoader());
            return true;
        } catch (Throwable e) {
            return false;
        }
    }

    /** Sends the remaining spans and turns off. */
    public void shutdown() {
        try {
            stop.run();
        } catch (Throwable e) {
            // tracing never takes the app down
        }
    }
}
