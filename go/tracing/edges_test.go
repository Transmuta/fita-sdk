package tracing

// What is off the usual path: tracing already shut down, what the app set up on its own, the values OTLP does not have
// and the memory after many traces.

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"math"
	"strings"
	"testing"
	"time"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"

	"fita.sh/go/internal/bridge"
)

func traceID(n int) (id trace.TraceID) {
	binary.BigEndian.PutUint64(id[8:], uint64(n)+1)
	return id
}

func TestTheRememberedDecisionsAreOnlyTheLastOnes(t *testing.T) {
	var tl tail
	tl.init()
	for i := range maxDecided + 5 {
		tl.remember(traceID(i), i%2 == 0)
	}
	tl.remember(traceID(maxDecided), false) // changing one does not use up another place
	if len(tl.decided) != maxDecided || len(tl.decidedOrder) != maxDecided {
		t.Fatalf("remembers %d, with %d in the order", len(tl.decided), len(tl.decidedOrder))
	}
	for i := range maxDecided + 5 {
		if _, known := tl.decided[traceID(i)]; known != (i >= 5) {
			t.Fatalf("trace %d: remembered %v", i, known)
		}
	}
	if tl.decided[traceID(maxDecided)] {
		t.Fatal("the new decision did not take effect")
	}
}

func TestTheOrderDoesNotGrowBehindALongTrace(t *testing.T) {
	var tl tail
	tl.init()
	now := time.Now()
	long := tl.open(traceID(0), now)
	for i := range 5000 {
		tl.decide(tl.open(traceID(i+1), now), 0)
	}
	if len(tl.order) > 1100 || tl.oldest() != long {
		t.Fatalf("the order has %d, for one waiting trace", len(tl.order))
	}
	long.err = true
	long.spans = make([]sdktrace.ReadOnlySpan, 2)
	if ready := tl.drain(0); len(ready) != 2 || len(tl.pending) != 0 {
		t.Fatalf("Shutdown sends the trace with an error that was waiting: %d", len(ready))
	}
}

func TestTheShutdownSendsWhatWasSampledAndThenStops(t *testing.T) {
	in := newIngest(t)
	c := client(t, in)
	p := newProcessor()
	p.setOption(-1)
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(p))
	tracer := provider.Tracer("test")
	ctx, root := tracer.Start(context.Background(), "GET /")
	_, child := tracer.Start(ctx, "waits for the root")
	child.End()
	p.setOption(1) // the fraction went up while it waited
	if err := p.Shutdown(context.Background()); err != nil {
		t.Fatal(err)
	}
	root.End() // after Shutdown, nothing gets in
	_, late := tracer.Start(context.Background(), "late")
	late.End()
	c.Flush(2 * time.Second)
	if spans, _ := in.spans(t); len(spans) != 1 || spans[0].Name != "waits for the root" {
		t.Fatalf("the spans: %+v", spans)
	}
	if len(p.roots) != 0 || len(p.waiting) != 0 {
		t.Fatalf("left in memory: %d roots, %d spans", len(p.roots), len(p.waiting))
	}
}

func TestTheSpansBeforeInitHaveACapAndTheNewestStay(t *testing.T) {
	if bridge.CurrentSink() != nil {
		t.Skip("another test left a client running")
	}
	p := newProcessor()
	t.Cleanup(func() { _ = p.Shutdown(context.Background()) })
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(p))
	for i := range maxWaiting + 10 {
		_, s := provider.Tracer("test").Start(context.Background(), "startup", trace.WithAttributes(attribute.Int("n", i)))
		s.End()
	}
	if len(p.waiting) != maxWaiting || p.waiting[0].Attributes()[0].Value.AsInt64() != 10 {
		t.Fatalf("kept %d", len(p.waiting))
	}
	in := newIngest(t)
	c := client(t, in)
	c.Flush(5 * time.Second)
	if spans, _ := in.spans(t); len(spans) != maxWaiting {
		t.Fatalf("after Init, %d went out", len(spans))
	}
}

func TestManyOpenRequestsDoNotGrowForever(t *testing.T) {
	p := newProcessor()
	t.Cleanup(func() { _ = p.Shutdown(context.Background()) })
	p.roots[traceID(1)] = nil
	for i := range maxRoots {
		p.roots[traceID(i+2)] = nil
	}
	_, s := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(p)).Tracer("test").Start(context.Background(), "GET /")
	defer s.End()
	if len(p.roots) != 1 || p.root(s.SpanContext().TraceID()) == nil {
		t.Fatalf("%d stayed", len(p.roots))
	}
}

func TestValuesThatTheOTLPDoesNotHaveStayOut(t *testing.T) {
	for want, v := range map[string]any{
		`{"intValue":"7"}`:                                7,
		`{"intValue":"18446744073709551615"}`:             uint64(math.MaxUint64),
		`{"intValue":"12"}`:                               json.Number("12"),
		`{"doubleValue":1.5}`:                             json.Number("1.5"),
		`{"arrayValue":{"values":[{"boolValue":false}]}}`: []any{false, nil, math.NaN()},
		`null`: math.Inf(1),
	} {
		if got, _ := encode(value(v)); string(got) != want {
			t.Errorf("%v: %s, want %s", v, got, want)
		}
	}
	for _, v := range []any{json.Number("1e999"), struct{}{}, nil} {
		if got := value(v); got != nil {
			t.Errorf("%v became %v", v, got)
		}
	}
	if got := attributes(map[string]any{"a": nil, "b": 1}, func(m map[string]any) map[string]any { return m }); len(got) != 1 {
		t.Errorf("the attribute without a value went: %v", got)
	}
}

func TestTheStatusOfTheOTLPIsNotTheOneOfTheGoPackage(t *testing.T) {
	for code, want := range map[codes.Code]int{codes.Unset: 0, codes.Ok: 1, codes.Error: 2} {
		if got := statusCode(code); got != want {
			t.Errorf("%s: %d, want %d", code, got, want)
		}
	}
}

func TestWithoutASpanThereIsNothingToMark(t *testing.T) {
	in := newIngest(t)
	p := newProcessor()
	t.Cleanup(func() { _ = p.Shutdown(context.Background()) })
	c := client(t, in)
	ctx := c.WithUser(context.Background(), "u1")
	if id := c.CaptureError(ctx, errors.New("outside a span"), nil); id == "" {
		t.Fatal("the error goes, with or without a trace")
	}
	c.Info(ctx, "x", nil)
	c.Flush(2 * time.Second)
	if body := strings.Join(in.bodies("/v1/logs"), ""); body == "" || strings.Contains(body, "trace_id") {
		t.Fatalf("the log: %s", body)
	}
}

func TestTheSpansOfTheIntegrationsCarryEachTypeAndTheError(t *testing.T) {
	in := newIngest(t)
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	previous := otel.GetTracerProvider()
	otel.SetTracerProvider(provider)
	t.Cleanup(func() {
		_ = provider.Shutdown(context.Background())
		otel.SetTracerProvider(previous)
	})
	c := client(t, in)
	spans := bridge.CurrentSpans()
	ctx, s := spans.Start(context.Background(), "SELECT", bridge.KindClient, map[string]any{"b": true, "i": int64(7), "f": 1.5, "other": struct{}{}})
	if !spans.Active(ctx) || spans.Active(context.Background()) {
		t.Fatal("the active span")
	}
	s.RecordError(errors.New("the table does not exist"))
	s.End()
	c.Flush(2 * time.Second)
	got, _ := in.spans(t)
	if len(got) != 1 || got[0].Kind != 3 || got[0].Status.Code != 2 || got[0].Status.Message != "the table does not exist" || len(got[0].Events) != 1 {
		t.Fatalf("the span: %+v", got)
	}
	if got[0].attr("b") != true || got[0].attr("i") != "7" || got[0].attr("f") != 1.5 || got[0].attr("other") != nil {
		t.Fatalf("the attributes: %+v", got[0].Attributes)
	}
}

func TestStartDoesNotPutASecondProcessorInTheProviderOfTheApp(t *testing.T) {
	tp := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	previous := otel.GetTracerProvider()
	otel.SetTracerProvider(tp)
	t.Cleanup(func() { otel.SetTracerProvider(previous) })
	before := bridge.CurrentTracing()
	tr := Start(Options{SampleRate: 0.5})
	if bridge.CurrentTracing() != before {
		t.Fatal("a second processor got in: each span would go twice")
	}
	if err := tr.Shutdown(context.Background()); err != nil || bridge.CurrentTracing() != before {
		t.Fatalf("Shutdown turned off the app's processor: %v", err)
	}
	if again := Start(Options{}); again == tr {
		t.Fatal("after Shutdown, Start starts over")
	} else {
		_ = again.Shutdown(context.Background())
	}
	_ = tp.Shutdown(context.Background())
	if bridge.CurrentTracing() != nil && bridge.CurrentTracing() == before {
		t.Fatal("the app's processor did not turn off")
	}
	var nothing *Tracing
	if nothing.Shutdown(context.Background()) != nil || (&Tracing{}).Shutdown(context.Background()) != nil {
		t.Fatal("the Shutdown of a Start that turned nothing on")
	}
}

func TestAnInvalidSampleRateInTheEnvironmentIsIgnored(t *testing.T) {
	p := newProcessor()
	t.Cleanup(func() { _ = p.Shutdown(context.Background()) })
	p.setOption(0)
	p.setOption(math.NaN())
	if p.optionSet {
		t.Fatal("zero and NaN are the lack of an option")
	}
	p.setOption(0.25)
	for _, raw := range []string{"x", "NaN", "+Inf", " "} {
		t.Setenv("FITA_SAMPLE_RATE", raw)
		if got := p.rate(); got != 0.25 {
			t.Errorf("with %q, the fraction is %v", raw, got)
		}
	}
}

// brokenSpan is a span from an instrumentation with a defect.
type brokenSpan struct{ sdktrace.ReadOnlySpan }

func (brokenSpan) Attributes() []attribute.KeyValue { panic("it broke") }

func TestASpanThatBreaksDoesNotStopTheOthers(t *testing.T) {
	in := newIngest(t)
	t.Setenv("FITA_SAMPLE_RATE", "0")
	p := newProcessor()
	t.Cleanup(func() { _ = p.Shutdown(context.Background()) })
	c := client(t, in)
	provider := sdktrace.NewTracerProvider()
	_, s := provider.Tracer("test").Start(context.Background(), "good")
	s.SetStatus(codes.Error, "it fell over")
	good := endSpan(s)
	_, s = provider.Tracer("test").Start(context.Background(), "broken")
	broken := brokenSpan{endSpan(s)}
	done := make(chan struct{})
	go func() {
		defer close(done)
		p.OnEnd(broken)
		p.OnEnd(good)
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("the defect left the lock held, and the app stuck on the next span")
	}
	c.Flush(2 * time.Second)
	if spans, _ := in.spans(t); len(spans) != 1 {
		t.Fatalf("expected the good span, got %d", len(spans))
	}
}
