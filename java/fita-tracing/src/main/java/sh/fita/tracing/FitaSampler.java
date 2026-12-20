package sh.fita.tracing;

import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanContext;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.context.Context;
import io.opentelemetry.sdk.trace.data.LinkData;
import io.opentelemetry.sdk.trace.samplers.Sampler;
import io.opentelemetry.sdk.trace.samplers.SamplingDecision;
import io.opentelemetry.sdk.trace.samplers.SamplingResult;
import java.util.List;
import java.util.function.DoubleSupplier;

/**
 * The sampler of {@link FitaTracing#start()}: it records every span, so that a trace with an error can arrive
 * whole, and marks as sampled only what is within the rate. The child of a span from this process follows its
 * parent; without a parent, or with a parent from outside ({@code traceparent}), sampling is by
 * {@code trace_id} ({@link Sampling#sampled}). The mark that comes from outside does not decide: browsers and
 * mobile apps send every {@code traceparent} marked.
 */
final class FitaSampler implements Sampler {
    private static final SamplingResult KEEP = SamplingResult.create(SamplingDecision.RECORD_AND_SAMPLE);
    private static final SamplingResult RECORD = SamplingResult.create(SamplingDecision.RECORD_ONLY);

    private final DoubleSupplier rate;

    FitaSampler(DoubleSupplier rate) {
        this.rate = rate;
    }

    @Override
    public SamplingResult shouldSample(Context parentContext, String traceId, String name, SpanKind spanKind,
            Attributes attributes, List<LinkData> parentLinks) {
        boolean keep;
        try {
            SpanContext parent = Span.fromContext(parentContext == null ? Context.root() : parentContext).getSpanContext();
            keep = (parent.isValid() && !parent.isRemote())
                    ? parent.isSampled()
                    : Sampling.sampled(traceId, rate.getAsDouble());
        } catch (Throwable e) {
            // tracing never takes the app down: when in doubt, record and mark
            keep = true;
        }
        return keep ? KEEP : RECORD;
    }

    @Override
    public String getDescription() {
        return "FitaSampler";
    }
}
