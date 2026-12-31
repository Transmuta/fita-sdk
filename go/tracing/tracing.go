// Package tracing turns on the traces of the Fita SDK for Go, through the app's OpenTelemetry.
//
// An app that already sets up its own OpenTelemetry adds Fita's processor to its TracerProvider, and there is
// a single OpenTelemetry:
//
//	tp := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(tracing.SpanProcessor()))
//
// An app that does not have one calls Start, which sets one up and registers it as the global one:
//
//	t := tracing.Start(tracing.Options{})
//	defer t.Shutdown(context.Background())
//
// The instrumentation is OpenTelemetry's own (otelhttp, otelgrpc, otelsql…). Inside each span, the main
// package links the rest: the logs and the errors made with the span's ctx carry the trace_id, and the active
// span and the request's root span carry the user of fita.WithUser (enduser.id) and the variant of each flag
// that was read (flag.<name>), which is what lets Fita compare errors and latency by variant.
//
// The spans go out through the main package's queue, key and redaction, without a second network path, and
// the SDK's own sending uses an HTTP client of its own, which does not become a span. OpenTelemetry belongs to
// the app: the go.mod here asks for the minimum, and the app raises the version whenever it wants.
package tracing

import (
	"context"
	"fmt"
	"os"
	"reflect"
	"sync"

	"go.opentelemetry.io/otel"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"

	"fita.sh/go/internal/bridge"
)

// Version is the version of this module. The tag in the fita-go mirror is tracing/vX.Y.Z.
const Version = "0.2.0"

// warn writes a warning to stderr. The main package's is no use here: Start runs before fita.Init.
func warn(message string) {
	fmt.Fprintf(os.Stderr, "[fita] %s\n", message)
}

// Options configure Start.
type Options struct {
	// SampleRate is the fraction of the requests that become traces (0.1 = 10%), sampled by the trace_id.
	// FITA_SAMPLE_RATE wins over it, and so does the SampleRate of fita.Init. Zero means no option (1); a
	// negative value is 0: only the traces with an error. A request with an error always becomes a whole
	// trace.
	SampleRate float64
}

// Tracing is the tracing turned on by Start.
type Tracing struct {
	shutdown func(context.Context) error // nil: nothing was turned on
	once     sync.Once
}

// Shutdown sends the remaining spans and turns tracing off.
func (t *Tracing) Shutdown(ctx context.Context) error {
	if t == nil || t.shutdown == nil {
		return nil
	}
	var err error
	t.once.Do(func() {
		defer func() { _ = recover() }()
		err = t.shutdown(ctx)
		startMu.Lock()
		started = nil
		startMu.Unlock()
	})
	return err
}

var (
	startMu sync.Mutex
	started *Tracing // Start's, until its Shutdown
)

// unset says whether the global TracerProvider is still the one OpenTelemetry sets before anyone registers
// one (from the internal global package, which only forwards).
func unset(tp trace.TracerProvider) bool {
	t := reflect.TypeOf(tp)
	for t != nil && t.Kind() == reflect.Pointer {
		t = t.Elem()
	}
	return t != nil && t.PkgPath() == "go.opentelemetry.io/otel/internal/global"
}

// Start turns on tracing for an app that does not have an OpenTelemetry yet: a TracerProvider with Fita's
// sampler and processor, registered as the global one, and W3C's propagator (traceparent), if the app has no
// other: it writes the header in the app's queues and, of the HTTP calls, only in the ones to the
// TracePropagationTargets of fita.Init. If the app already has a TracerProvider from OpenTelemetry's SDK, Fita joins it as one more
// processor (the app's sampler decides what is recorded, and Fita's fraction, what goes), instead of
// registering a second one; if it is of another type, nothing changes, and the SDK warns. Calling it again
// returns the same one.
func Start(o Options) (t *Tracing) {
	startMu.Lock()
	defer startMu.Unlock()
	if started != nil {
		return started
	}
	defer func() {
		if r := recover(); r != nil {
			warn(fmt.Sprintf("the traces did not start, and the app goes on: %v", r))
			t = &Tracing{}
		}
	}()
	switch current := otel.GetTracerProvider().(type) {
	case *sdktrace.TracerProvider:
		started = join(current, o)
	default:
		if unset(current) {
			started = register(o)
			break
		}
		warn("the app already has an OpenTelemetry running: add tracing.SpanProcessor() to its TracerProvider, instead of calling tracing.Start.")
		started = &Tracing{shutdown: nothing}
	}
	return started
}

// nothing is the Shutdown of a Start that turned nothing on: the OpenTelemetry is the app's, and the app shuts it down.
func nothing(context.Context) error { return nil }

// join joins the TracerProvider the app already has.
func join(tp *sdktrace.TracerProvider, o Options) *Tracing {
	if _, ours := bridge.CurrentTracing().(*link); ours {
		warn("the app's TracerProvider already has Fita's processor; tracing.Start did not add another.")
		return &Tracing{shutdown: nothing}
	}
	p := newProcessor()
	p.setOption(o.SampleRate)
	tp.RegisterSpanProcessor(p)
	warn("the app already has a TracerProvider: Fita joined it as one more processor: the app's sampler decides what is recorded, and Fita's fraction, what goes.")
	return &Tracing{shutdown: func(ctx context.Context) error {
		tp.UnregisterSpanProcessor(p)
		return p.Shutdown(ctx)
	}}
}

// register sets up a TracerProvider and registers it as the global one.
func register(o Options) *Tracing {
	p := newProcessor()
	p.setOption(o.SampleRate)
	// every span is recorded, and the sampler only marks the sampled ones; an unsampled one waits to know whether
	// there was an error
	provider := sdktrace.NewTracerProvider(
		sdktrace.WithSampler(sampler{rate: p.rate}),
		sdktrace.WithSpanProcessor(p),
	)
	otel.SetTracerProvider(provider)
	if len(otel.GetTextMapPropagator().Fields()) == 0 {
		otel.SetTextMapPropagator(newPropagator())
	}
	return &Tracing{shutdown: provider.Shutdown}
}
