package tracing

// The spans that fitahttp and fitasql start, through the app's OpenTelemetry (the global TracerProvider),
// without them importing OpenTelemetry.

import (
	"context"
	"net/http"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/trace"

	fita "fita.sh/go"
	"fita.sh/go/internal/bridge"
)

const scopeName = "fita.sh/go"

func keyValues(attributes map[string]any) []attribute.KeyValue {
	out := make([]attribute.KeyValue, 0, len(attributes))
	for k, v := range attributes {
		switch x := v.(type) {
		case string:
			out = append(out, attribute.String(k, x))
		case bool:
			out = append(out, attribute.Bool(k, x))
		case int:
			out = append(out, attribute.Int(k, x))
		case int64:
			out = append(out, attribute.Int64(k, x))
		case float64:
			out = append(out, attribute.Float64(k, x))
		}
	}
	return out
}

func (l *link) Start(ctx context.Context, name string, kind bridge.SpanKind, attributes map[string]any) (context.Context, bridge.Span) {
	tracer := otel.GetTracerProvider().Tracer(scopeName, trace.WithInstrumentationVersion(fita.Version))
	ctx, s := tracer.Start(ctx, name, trace.WithSpanKind(trace.SpanKind(kind)), trace.WithAttributes(keyValues(attributes)...))
	return ctx, &bridgeSpan{s: s}
}

func (l *link) Active(ctx context.Context) bool {
	s := trace.SpanFromContext(ctx)
	sc := s.SpanContext()
	return sc.IsValid() && !sc.IsRemote() && s.IsRecording()
}

// Extract reads the caller through the app's propagator (W3C's traceparent, in Start's).
func (l *link) Extract(ctx context.Context, header http.Header) context.Context {
	return otel.GetTextMapPropagator().Extract(ctx, propagation.HeaderCarrier(header))
}

// Inject writes only the traceparent (and the tracestate), and never the baggage, which may carry the app's data.
func (l *link) Inject(ctx context.Context, header http.Header) {
	if sc := trace.SpanContextFromContext(ctx); l.p.leftOut(sc.SpanID()) {
		// the trace does not exist: whoever is called must not keep its part of it
		ctx = trace.ContextWithSpanContext(ctx, sc.WithTraceFlags(sc.TraceFlags().WithSampled(false)))
	}
	propagation.TraceContext{}.Inject(ctx, propagation.HeaderCarrier(header))
}

type bridgeSpan struct{ s trace.Span }

func (s *bridgeSpan) SetAttributes(attributes map[string]any) {
	s.s.SetAttributes(keyValues(attributes)...)
}
func (s *bridgeSpan) SetName(name string)     { s.s.SetName(name) }
func (s *bridgeSpan) SetError(message string) { s.s.SetStatus(codes.Error, message) }
func (s *bridgeSpan) RecordError(err error) {
	recordError(s.s, err)
}
func (s *bridgeSpan) End() { s.s.End() }
