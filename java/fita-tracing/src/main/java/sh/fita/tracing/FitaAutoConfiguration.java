package sh.fita.tracing;

import io.opentelemetry.sdk.autoconfigure.spi.AutoConfigurationCustomizer;
import io.opentelemetry.sdk.autoconfigure.spi.AutoConfigurationCustomizerProvider;

/**
 * Fita's processor in an OpenTelemetry built by autoconfiguration
 * ({@code opentelemetry-sdk-extension-autoconfigure}) or by the javaagent (as an extension:
 * {@code -Dotel.javaagent.extensions=fita-tracing.jar}). OpenTelemetry finds it on its own, through
 * {@code ServiceLoader}, and there is only one: the sampling and the other destinations are the app's. The
 * {@code traceparent} of an outgoing HTTP call goes only to the {@code tracePropagationTargets}
 * ({@link FitaTracing#propagator}).
 */
public final class FitaAutoConfiguration implements AutoConfigurationCustomizerProvider {
    /** Called by OpenTelemetry's {@code ServiceLoader}. */
    public FitaAutoConfiguration() {}

    @Override
    public void customize(AutoConfigurationCustomizer customizer) {
        customizer.addTracerProviderCustomizer((builder, config) -> builder.addSpanProcessor(FitaTracing.spanProcessor()));
        customizer.addPropagatorCustomizer((propagator, config) -> FitaTracing.propagator(propagator));
    }
}
