package sh.fita.tracing;

import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanContext;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.context.Context;
import io.opentelemetry.sdk.common.CompletableResultCode;
import io.opentelemetry.sdk.trace.ReadWriteSpan;
import io.opentelemetry.sdk.trace.ReadableSpan;
import io.opentelemetry.sdk.trace.SpanProcessor;
import io.opentelemetry.sdk.trace.data.SpanData;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

/**
 * Fita's processor: it delivers each span that ends to the main package, which sends it through the same
 * queue, key and redaction as logs, without a second network path. Before {@code Fita.init}, it holds up to
 * 2,000. It also keeps the root span of each trace in this process (the request), to put the user and the
 * variant on it.
 *
 * <p>The first time it sees a span, it links itself to the main package (the {@code Tracing} box of
 * {@link Mailbox}): which span is active, the flag, the user, the error and the sending outside tracing. The
 * link waits for the first span so as not to touch JMX while the javaagent starts, before the app configures
 * its own logging.
 *
 * <p>With a trace sample rate below 1 ({@code FITA_SAMPLE_RATE}, the {@code sampleRate} of
 * {@code Fita.init} or that of {@link FitaTracing#start(double)}), a sampled trace (by {@code trace_id}, with
 * the cut of {@link Sampling#sampled}) is sent span by span, as each one ends. An unsampled one waits: if any
 * span had an error, the whole trace is sent, what was waiting right away and the rest as it ends; if the root
 * span of this process ends with no error at all, it leaves memory without being sent. An error is the
 * {@code ERROR} status, the {@code error.type} attribute, the {@code exception} event or a server span with an
 * HTTP status of 500 or above. The wait is capped, the same in every language:
 * {@value TailBuffer#MAX_SPANS_PER_TRACE} spans per trace, {@value TailBuffer#MAX_PENDING} traces waiting,
 * {@value TailBuffer#MAX_HELD} spans held in total and {@value TailBuffer#MAX_WAIT_SECONDS} s; past that, the
 * trace (which has had no error yet, or it would already have been sent) is left out, with a warning.
 * {@code flush} does not send what is waiting. With a rate of 1 (the default), each span is sent when it ends,
 * as always.
 *
 * <p>No defect here reaches the app: each entry point swallows its own error.
 */
final class FitaSpanProcessor implements SpanProcessor {
    private static final int MAX_ROOTS = 10_000;
    private static final int MAX_DROPPED = 10_000;

    // the root span of each trace in progress, by trace_id
    private final Map<String, ReadWriteSpan> roots = new ConcurrentHashMap<>();
    // the spans of the SDK's own requests, which are not delivered
    private final Set<String> dropped = Collections.newSetFromMap(new ConcurrentHashMap<>());
    private final TailBuffer tail;
    private final Delivery delivery = new Delivery();
    private final TracingLink link = new TracingLink(roots::get, delivery::flush);
    private volatile boolean disabled;

    FitaSpanProcessor() {
        this(new TailBuffer());
    }

    FitaSpanProcessor(TailBuffer tail) {
        this.tail = tail;
    }

    @Override
    public void onStart(Context parentContext, ReadWriteSpan span) {
        try {
            if (disabled) return;
            link.link();
            if (TracingLink.quiet()) {
                if (dropped.size() >= MAX_DROPPED) dropped.clear();
                dropped.add(span.getSpanContext().getSpanId());
                return;
            }
            SpanContext parent = Span.fromContext(parentContext == null ? Context.root() : parentContext).getSpanContext();
            boolean local = !parent.isValid() || parent.isRemote();
            if (!local && span.getKind() != SpanKind.SERVER) return;
            String traceId = span.getSpanContext().getTraceId();
            if (roots.containsKey(traceId)) return;
            if (roots.size() >= MAX_ROOTS) roots.clear();
            roots.putIfAbsent(traceId, span);
        } catch (Throwable e) {
            // tracing never takes the app down
        }
    }

    @Override
    public boolean isStartRequired() {
        return true;
    }

    @Override
    public void onEnd(ReadableSpan span) {
        try {
            if (disabled) return;
            SpanContext sc = span.getSpanContext();
            if (dropped.remove(sc.getSpanId())) return;
            ReadWriteSpan root = roots.get(sc.getTraceId());
            boolean isRoot = root != null && root.getSpanContext().getSpanId().equals(sc.getSpanId());
            if (isRoot) roots.remove(sc.getTraceId());
            SpanData data = span.toSpanData();
            if (root == null) {
                // a root that was not registered: a span without a parent, or with one from outside, is the entry
                SpanContext parent = data.getParentSpanContext();
                isRoot = !parent.isValid() || parent.isRemote();
            }
            double rate = Sampling.rate();
            // a sampled one is sent when it ends; a span the app's sampler did not mark waits, like the one
            // outside the rate
            if (rate >= 1.0 || (sc.isSampled() && Sampling.sampled(sc.getTraceId(), rate))) {
                delivery.deliver(Collections.singletonList(data));
                return;
            }
            List<SpanData> out = tail.hold(data, isRoot);
            if (!out.isEmpty()) delivery.deliver(out);
        } catch (Throwable e) {
            // same here
        }
    }

    @Override
    public boolean isEndRequired() {
        return true;
    }

    @Override
    public CompletableResultCode forceFlush() {
        // a trace without errors that is still waiting is not sent: only its root decides
        delivery.flush();
        return CompletableResultCode.ofSuccess();
    }

    @Override
    public CompletableResultCode shutdown() {
        try {
            delivery.flush();
            disabled = true;
            tail.clear();
            roots.clear();
            dropped.clear();
            link.unlink();
        } catch (Throwable e) {
            // same here
        }
        return CompletableResultCode.ofSuccess();
    }
}
