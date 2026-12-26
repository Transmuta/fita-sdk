// Package bridge is the meeting point of the main package and the tracing one
// (fita.sh/go/tracing), which is another module and imports this one by its path.
//
// The main one does not import OpenTelemetry: when the traces are on, tracing puts its Tracing here
// (which span is active, and what to put on it), and the client puts its Sink (the queue, the redaction
// and which service this is). Without traces, Tracing is nil and each call from the client does nothing.
//
// Changing a signature here breaks the published tracing module: only add to it.
package bridge

import (
	"context"
	"net/http"
	"sync/atomic"
)

// Tracing is what the tracing package offers the main one.
type Tracing interface {
	// Current returns the trace_id and the span_id of the active span in ctx.
	Current(ctx context.Context) (traceID, spanID string, ok bool)
	OnFlag(ctx context.Context, name, variant string)
	OnUser(ctx context.Context, id string)
	OnError(ctx context.Context, err error)
	// Flush delivers the spans that were waiting for fita.Init.
	Flush()
}

// Sink is what the main package offers the tracing one.
type Sink interface {
	// SendSpans puts an OTLP resourceSpans, already in JSON and redacted, in the spans queue.
	SendSpans(resourceSpans []byte)
	// Clean passes the attributes through the SDK's redaction.
	Clean(attributes map[string]any) map[string]any
	// Resource gives the service, the environment and the version.
	Resource() (service, env, release string)
}

// Sampler is what the Sink offers on top since 0.1: the sampling of fita.Init (ok false when there is
// none, and then the tracing package's applies). It is a separate interface, and not one more method on
// Sink, so that one version of tracing and another of the main module keep understanding each other.
type Sampler interface {
	SampleRate() (rate float64, ok bool)
}

// Requests is what the Sink offers on top about the app's HTTP requests. It is separate for the same reason as Sampler.
type Requests interface {
	// Skips says whether a request the app receives is left out of the traces (a health probe, a static file).
	Skips(method, path string) bool
	// Propagates says whether the traceparent goes to this address, in a request the app makes.
	Propagates(address string) bool
	// CleanAddress is the address of a request the app makes, without what can be a secret in its path.
	CleanAddress(address string) string
}

// Errors is what the Sink offers on top about the texts of the errors. It is separate for the same reason as Sampler.
type Errors interface {
	// ErrorText is the message of the error, without a row's values.
	ErrorText(err error) string
	// WithoutRows does the same to the text alone, of a span that another instrumentation wrote.
	WithoutRows(text string) string
}

// SpanKind is the kind of the span, with OpenTelemetry's numbering.
type SpanKind int

const (
	KindInternal SpanKind = 1
	KindServer   SpanKind = 2
	KindClient   SpanKind = 3
)

// Span is a span started by fitahttp or fitasql.
type Span interface {
	SetAttributes(attributes map[string]any)
	SetName(name string)
	// SetError marks the span as an error, with the message (no stack).
	SetError(message string)
	RecordError(err error)
	End()
}

// Spans is what the tracing package offers on top for fitahttp and fitasql to start spans without
// importing OpenTelemetry. It is also separate from Tracing, for the same reason as Sampler.
type Spans interface {
	// Start starts a child span of ctx and returns the ctx with it.
	Start(ctx context.Context, name string, kind SpanKind, attributes map[string]any) (context.Context, Span)
	// Active says whether ctx already has a span of this process recording (the app's otelhttp, for example).
	Active(ctx context.Context) bool
	// Extract reads the caller's traceparent.
	Extract(ctx context.Context, header http.Header) context.Context
	// Inject writes the traceparent of the span in ctx.
	Inject(ctx context.Context, header http.Header)
}

type tracingBox struct{ t Tracing }
type sinkBox struct{ s Sink }

var (
	tracing atomic.Pointer[tracingBox]
	sink    atomic.Pointer[sinkBox]
)

// SetTracing sets (or removes, with nil) the tracing package, and returns the previous one.
func SetTracing(t Tracing) Tracing {
	var old *tracingBox
	if t == nil {
		old = tracing.Swap(nil)
	} else {
		old = tracing.Swap(&tracingBox{t})
	}
	if old == nil {
		return nil
	}
	return old.t
}

// CurrentTracing is the tracing package in use, or nil.
func CurrentTracing() Tracing {
	if b := tracing.Load(); b != nil {
		return b.t
	}
	return nil
}

// SetSink sets the client's delivery point.
func SetSink(s Sink) {
	sink.Store(&sinkBox{s})
}

// DropSink removes the delivery point, if it is still s.
func DropSink(s Sink) {
	if b := sink.Load(); b != nil && b.s == s {
		sink.CompareAndSwap(b, nil)
	}
}

// CurrentSink is the delivery point in use, or nil.
func CurrentSink() Sink {
	if b := sink.Load(); b != nil {
		return b.s
	}
	return nil
}

// CurrentSpans is the tracing package, if it knows how to start spans.
func CurrentSpans() Spans {
	s, _ := CurrentTracing().(Spans)
	return s
}
