package tracing

// The link with the main package (internal/bridge): it asks which span is active and puts the user, the flag and the
// error on it, without importing OpenTelemetry. The part that starts spans is in spans.go.

import (
	"context"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/trace"
)

// link is the link with the main package: which span is active, and what to put on it.
type link struct{ p *processor }

// Current returns the ids of the active span, for the log and the error.
func (l *link) Current(ctx context.Context) (string, string, bool) {
	sc := trace.SpanContextFromContext(ctx)
	if !sc.IsValid() {
		return "", "", false
	}
	return sc.TraceID().String(), sc.SpanID().String(), true
}

// onActive does the same thing on the active span and on the request's span, which is the one Fita shows first.
func (l *link) onActive(ctx context.Context, fn func(s trace.Span)) {
	s := trace.SpanFromContext(ctx)
	if !s.IsRecording() {
		return
	}
	fn(s)
	sc := s.SpanContext()
	if root := l.p.root(sc.TraceID()); root != nil && root.SpanContext().SpanID() != sc.SpanID() && root.IsRecording() {
		fn(root)
	}
}

// OnFlag puts the variant the user saw.
func (l *link) OnFlag(ctx context.Context, name, variant string) {
	l.onActive(ctx, func(s trace.Span) { s.SetAttributes(attribute.String("flag."+name, variant)) })
}

// OnUser puts the user of fita.WithUser.
func (l *link) OnUser(ctx context.Context, id string) {
	l.onActive(ctx, func(s trace.Span) { s.SetAttributes(attribute.String("enduser.id", id)) })
}

// OnError marks the active span with the error the app sent to Errors.
func (l *link) OnError(ctx context.Context, err error) {
	s := trace.SpanFromContext(ctx)
	if !s.IsRecording() {
		return
	}
	// RecordError writes the type and the message, without the stack or the source code
	s.RecordError(err)
	s.SetStatus(codes.Error, err.Error())
}

// Flush delivers the spans that were waiting for fita.Init.
func (l *link) Flush() { l.p.flushWaiting() }
