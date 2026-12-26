package tracing

// Fita's processor, which goes into the app's TracerProvider: it receives each span that starts and ends, decides what
// goes (sampling.go), writes it as OTLP (otlp.go) and delivers it to the main package.

import (
	"context"
	"math"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"

	fita "fita.sh/go"
	"fita.sh/go/internal/bridge"
)

const (
	maxWaiting    = 2000  // spans kept before fita.Init
	maxRoots      = 10000 // requests open at the same time
	spansPerBatch = 100   // spans in a resourceSpans
)

// processor delivers each span that ends to the main package, and keeps the root span of each trace of this
// process (the request), to put the user and the variant on it. A span of a sampled trace goes out when it
// ends; those of an unsampled trace wait for the error or the root (sampling.go).
type processor struct {
	mu       sync.Mutex
	roots    map[trace.TraceID]sdktrace.ReadWriteSpan // the open request spans
	waiting  []sdktrace.ReadOnlySpan                  // what can already go out, waiting for fita.Init
	skipped  skipped                                  // the spans of the requests that do not become a trace
	disabled bool                                     // after Shutdown
	previous bridge.Tracing                           // the link that was there before this one
	tail     tail
	// the sampling from the tracing package's option (optionSet false: no option)
	option    float64
	optionSet bool
}

// SpanProcessor returns Fita's processor, for the app to add to its TracerProvider. It sends the spans
// through the main package's queue, key and redaction, and links the flag, the user, the logs and the errors
// to the trace. The app's sampler decides what is recorded; of what is recorded, Fita's fraction
// (FITA_SAMPLE_RATE or the SampleRate of fita.Init, 1 with neither) decides by the trace_id what goes, and
// a trace with an error always goes, whole.
func SpanProcessor() sdktrace.SpanProcessor {
	return newProcessor()
}

func newProcessor() *processor {
	p := &processor{roots: map[trace.TraceID]sdktrace.ReadWriteSpan{}}
	p.tail.init()
	p.previous = bridge.SetTracing(&link{p: p})
	return p
}

// setOption keeps the option's sampling; zero means no option.
func (p *processor) setOption(rate float64) {
	if rate != 0 && !math.IsNaN(rate) {
		p.option, p.optionSet = rate, true
	}
}

// OnStart keeps the request's span: the root in this process, or the first server span.
func (p *processor) OnStart(_ context.Context, s sdktrace.ReadWriteSpan) {
	defer func() { _ = recover() }()
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.disabled || p.leaves(s) || (!localRoot(s) && s.SpanKind() != trace.SpanKindServer) {
		return
	}
	id := s.SpanContext().TraceID()
	if _, has := p.roots[id]; has {
		return
	}
	if len(p.roots) >= maxRoots {
		clear(p.roots)
	}
	p.roots[id] = s
}

// root is the request's span of this trace, or nil.
func (p *processor) root(id trace.TraceID) sdktrace.ReadWriteSpan {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.roots[id]
}

// OnEnd delivers the spans that can already go out.
func (p *processor) OnEnd(s sdktrace.ReadOnlySpan) {
	defer func() { _ = recover() }()
	ready, warning := p.receive(s)
	if warning != "" {
		warn(warning)
	}
	if len(ready) > 0 {
		p.deliver(ready)
	}
}

// receive passes the span through the sampling. The lock is released in a defer: a defect here cannot leave it held,
// with the app stuck on the next span.
func (p *processor) receive(s sdktrace.ReadOnlySpan) (ready []sdktrace.ReadOnlySpan, warning string) {
	sc := s.SpanContext()
	rate := p.rate()
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.disabled || p.skipped.has(sc.SpanID()) {
		return nil, ""
	}
	if root, ok := p.roots[sc.TraceID()]; ok && root.SpanContext().SpanID() == sc.SpanID() {
		delete(p.roots, sc.TraceID())
	}
	if !alreadyEnded.first(sc) {
		return nil, ""
	}
	return p.tail.add(s, rate, time.Now())
}

// deliver converts and delivers the spans. Before fita.Init, it keeps up to 2,000.
func (p *processor) deliver(spans []sdktrace.ReadOnlySpan) {
	// the trace never takes the app down: a span that could not be converted is left out
	defer func() { _ = recover() }()
	sink := bridge.CurrentSink()
	batch := p.joinWaiting(spans, sink != nil)
	if sink == nil || len(batch) == 0 {
		return
	}
	resource := resourceOf(sink)
	// one resourceSpans per delivery: the main package's queue puts several in a single request
	for chunk := range slices.Chunk(batch, spansPerBatch) {
		if body, err := encode(resourceSpans(chunk, resource, sink.Clean)); err == nil {
			sink.SendSpans(body)
		}
	}
}

// joinWaiting returns the spans that were waiting for fita.Init and these ones, in this order. With the SDK not started
// (out false), it keeps them all, and returns none.
func (p *processor) joinWaiting(spans []sdktrace.ReadOnlySpan, out bool) []sdktrace.ReadOnlySpan {
	p.mu.Lock()
	defer p.mu.Unlock()
	if out && len(p.waiting) == 0 {
		return spans
	}
	all := append(p.waiting, spans...)
	if out {
		p.waiting = nil
		return all
	}
	if over := len(all) - maxWaiting; over > 0 {
		all = slices.Clone(all[over:])
	}
	p.waiting = all
	return nil
}

// resourceOf says who the spans belong to.
func resourceOf(sink bridge.Sink) map[string]any {
	service, env, release := sink.Resource()
	out := map[string]any{
		"service.name":                service,
		"deployment.environment.name": env,
		"telemetry.sdk.name":          "fita-sh",
		"telemetry.sdk.language":      "go",
		"telemetry.sdk.version":       fita.Version,
	}
	if release != "" {
		out["service.version"] = release
	}
	return out
}

// flushWaiting delivers the spans that were waiting for fita.Init, if it was already called.
func (p *processor) flushWaiting() {
	if bridge.CurrentSink() != nil {
		p.deliver(nil)
	}
}

// decideAll decides the traces that were waiting for the root, in Shutdown: one that had an error or was sampled
// goes, and the rest leaves memory without going.
func (p *processor) decideAll() {
	rate := p.rate()
	p.mu.Lock()
	ready := p.tail.drain(rate)
	p.mu.Unlock()
	if len(ready) > 0 {
		p.deliver(ready)
	}
}

// ForceFlush delivers what can already go out. A trace without an error that still waits for the root keeps
// waiting: an error after the flush still sends the whole trace.
func (p *processor) ForceFlush(context.Context) error {
	p.flushWaiting()
	return nil
}

// Shutdown decides what was waiting, delivers it and turns the processor off.
func (p *processor) Shutdown(context.Context) error {
	p.decideAll()
	p.flushWaiting()
	p.mu.Lock()
	p.disabled = true
	clear(p.roots)
	p.mu.Unlock()
	// gives back the previous link (the processor the app set up, if this was an extra one)
	if current, ok := bridge.CurrentTracing().(*link); ok && current.p == p {
		bridge.SetTracing(p.previous)
	}
	return nil
}

// envRate is FITA_SAMPLE_RATE, if it is a number.
func envRate() (float64, bool) {
	raw := strings.TrimSpace(os.Getenv("FITA_SAMPLE_RATE"))
	if raw == "" {
		return 0, false
	}
	v, err := strconv.ParseFloat(raw, 64)
	if err != nil || math.IsNaN(v) || math.IsInf(v, 0) {
		return 0, false
	}
	return clamp(v), true
}

func clamp(v float64) float64 { return math.Min(1, math.Max(0, v)) }

// rate is the sampling in effect now: FITA_SAMPLE_RATE, the SampleRate of fita.Init, the tracing package's
// option, and 1.
func (p *processor) rate() float64 {
	if r, ok := envRate(); ok {
		return r
	}
	if sampler, ok := bridge.CurrentSink().(bridge.Sampler); ok {
		if r, set := sampler.SampleRate(); set {
			return clamp(r)
		}
	}
	if p.optionSet {
		return clamp(p.option)
	}
	return 1
}
