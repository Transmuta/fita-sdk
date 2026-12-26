package tracing

// The traceparent in the app's outgoing calls: only to the addresses the app named (TracePropagationTargets, in
// fita.Init). OpenTelemetry's own propagator sends it, and the baggage, to every address, and the trace's id would go
// to every company the app calls. What is not an HTTP call keeps it: a job in the app's own queue continues the trace
// of the request that queued it.

import (
	"context"

	"go.opentelemetry.io/otel/propagation"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"

	"fita.sh/go/internal/bridge"
)

// propagator is OpenTelemetry's, without the calls to an address the app did not name.
type propagator struct{ propagation.TextMapPropagator }

func newPropagator() propagator {
	return propagator{propagation.NewCompositeTextMapPropagator(propagation.TraceContext{}, propagation.Baggage{})}
}

func (p propagator) Inject(ctx context.Context, carrier propagation.TextMapCarrier) {
	if !outside(ctx) {
		p.TextMapPropagator.Inject(ctx, carrier)
	}
}

// outside says whether the span in ctx is an HTTP call to an address that does not get the header.
func outside(ctx context.Context) (yes bool) {
	defer func() {
		if recover() != nil {
			yes = true
		}
	}()
	s, ok := trace.SpanFromContext(ctx).(sdktrace.ReadOnlySpan)
	if !ok || s.SpanKind() != trace.SpanKindClient {
		return false
	}
	attributes := s.Attributes()
	address := textOf(attributes, "url.full", "http.url")
	if address == "" && textOf(attributes, "http.request.method", "http.method") == "" {
		return false
	}
	requests, ok := bridge.CurrentSink().(bridge.Requests)
	return !ok || !requests.Propagates(address)
}
