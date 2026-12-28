package tracing

// The sampling and the trace with an error: the contract's threshold (contract/traces.json), the sampler, what an
// error is and the caps of the waiting.

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"
)

// readContract reads contract/traces.json itself. Outside the repository (the module downloaded from the mirror,
// which does not carry the folder), the test is skipped; in CI, FITA_CONTRACT=required makes its absence fail.
func readContract(t *testing.T, into any) {
	t.Helper()
	readContractFile(t, "traces.json", into)
}

func readContractFile(t *testing.T, name string, into any) {
	t.Helper()
	path := filepath.Join("..", "..", "contract", name)
	raw, err := os.ReadFile(path)
	if err != nil {
		if os.Getenv("FITA_CONTRACT") == "required" {
			t.Fatalf("the contract is not at %s: %v", path, err)
		}
		t.Skipf("without the contract/ folder (%v)", err)
	}
	if err := json.Unmarshal(raw, into); err != nil {
		t.Fatal(err)
	}
}

// The sampling threshold, by the contract.
func TestTheSamplingByTraceIDFollowsTheContract(t *testing.T) {
	var contract struct {
		Cases []struct {
			TraceID  string  `json:"trace_id"`
			Rate     float64 `json:"rate"`
			Expected bool    `json:"expected"`
			Note     string  `json:"note"`
		} `json:"cases"`
	}
	readContract(t, &contract)
	if len(contract.Cases) == 0 {
		t.Fatal("the contract has no cases")
	}
	for _, c := range contract.Cases {
		id, err := trace.TraceIDFromHex(c.TraceID)
		if err != nil && c.TraceID != strings.Repeat("0", 32) {
			t.Fatalf("trace_id %s: %v", c.TraceID, err)
		}
		if got := sampled(id, c.Rate); got != c.Expected {
			t.Errorf("%s with %v: got %v, want %v (%s)", c.TraceID, c.Rate, got, c.Expected, c.Note)
		}
	}
}

func remoteParent(id trace.TraceID, flags trace.TraceFlags) context.Context {
	return trace.ContextWithRemoteSpanContext(context.Background(), trace.NewSpanContext(trace.SpanContextConfig{
		TraceID: id, SpanID: trace.SpanID{1}, TraceFlags: flags, Remote: true,
	}))
}

func localParent(id trace.TraceID, flags trace.TraceFlags) context.Context {
	return trace.ContextWithSpanContext(context.Background(), trace.NewSpanContext(trace.SpanContextConfig{
		TraceID: id, SpanID: trace.SpanID{1}, TraceFlags: flags,
	}))
}

// the largest trace_id: only fraction 1 samples it
var lastID = trace.TraceID{0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff}

// the smallest valid trace_id: any fraction above 0 samples it
var firstID = trace.TraceID{15: 1}

func TestTheSamplerSamplesTheRemoteParentByTraceIDAndTheLocalChildFollowsTheParent(t *testing.T) {
	decide := func(rate float64, ctx context.Context, id trace.TraceID) sdktrace.SamplingDecision {
		s := sampler{rate: func() float64 { return rate }}
		return s.ShouldSample(sdktrace.SamplingParameters{ParentContext: ctx, TraceID: id, Name: "x"}).Decision
	}
	cases := []struct {
		name string
		rate float64
		ctx  context.Context
		id   trace.TraceID
		want sdktrace.SamplingDecision
	}{
		{"a marked parent from outside does not decide: fraction 0, recorded but not sampled", 0, remoteParent(firstID, trace.FlagsSampled), firstID, sdktrace.RecordOnly},
		{"an unmarked parent from outside does not decide: fraction 1, sampled", 1, remoteParent(lastID, 0), lastID, sdktrace.RecordAndSample},
		{"a sampled parent of this process: the child follows, even with fraction 0", 0, localParent(lastID, trace.FlagsSampled), lastID, sdktrace.RecordAndSample},
		{"an unsampled parent of this process: the child follows, even with fraction 1", 1, localParent(firstID, 0), firstID, sdktrace.RecordOnly},
		{"no parent, by the trace_id: within the threshold", 0.5, context.Background(), firstID, sdktrace.RecordAndSample},
		{"no parent, by the trace_id: outside the threshold", 0.5, context.Background(), lastID, sdktrace.RecordOnly},
	}
	for _, c := range cases {
		if got := decide(c.rate, c.ctx, c.id); got != c.want {
			t.Errorf("%s: got %v", c.name, got)
		}
	}
}

// ended makes a finished span, with the parent and the options asked for.
func ended(ctx context.Context, name string, opts ...trace.SpanStartOption) sdktrace.ReadOnlySpan {
	provider := sdktrace.NewTracerProvider(sdktrace.WithSampler(sdktrace.AlwaysSample()))
	defer func() { _ = provider.Shutdown(context.Background()) }()
	_, s := provider.Tracer("test").Start(ctx, name, opts...)
	return endSpan(s)
}

func endSpan(s trace.Span, opts ...trace.SpanEndOption) sdktrace.ReadOnlySpan {
	s.End(opts...)
	return s.(sdktrace.ReadOnlySpan)
}

func TestTheRequestFromOutsideMarkedSampledIsNotSentWithRateZero(t *testing.T) {
	var tl tail
	tl.init()
	ctx := remoteParent(firstID, trace.FlagsSampled)
	ready, _ := tl.add(ended(ctx, "GET /", trace.WithSpanKind(trace.SpanKindServer)), 0, time.Now())
	if len(ready) != 0 {
		t.Fatalf("the marked trace from outside went out with fraction 0: %d spans", len(ready))
	}
}

func TestTheSampledTraceLeavesWhenEachSpanEnds(t *testing.T) {
	var tl tail
	tl.init()
	provider := sdktrace.NewTracerProvider(sdktrace.WithSampler(sdktrace.AlwaysSample()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	ctx, root := provider.Tracer("test").Start(remoteParent(firstID, 0), "GET /", trace.WithSpanKind(trace.SpanKindServer))
	defer root.End()
	_, child := provider.Tracer("test").Start(ctx, "database")
	ready, _ := tl.add(endSpan(child), 0.5, time.Now())
	if len(ready) != 1 || len(tl.pending) != 0 {
		t.Fatalf("the child of the sampled trace did not go out right away: %d ready, %d waiting", len(ready), len(tl.pending))
	}
}

func TestWhatIsAnError(t *testing.T) {
	server := trace.WithSpanKind(trace.SpanKindServer)
	client := trace.WithSpanKind(trace.SpanKindClient)
	ctx := context.Background()
	provider := sdktrace.NewTracerProvider(sdktrace.WithSampler(sdktrace.AlwaysSample()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	withEvent := func() sdktrace.ReadOnlySpan {
		_, s := provider.Tracer("test").Start(ctx, "event")
		s.AddEvent("exception")
		return endSpan(s)
	}
	withStatus := func() sdktrace.ReadOnlySpan {
		_, s := provider.Tracer("test").Start(ctx, "status")
		s.SetStatus(codes.Error, "it broke")
		return endSpan(s)
	}
	cases := []struct {
		name string
		span sdktrace.ReadOnlySpan
		want bool
	}{
		{"the error status", withStatus(), true},
		{"the error.type attribute", ended(ctx, "type", trace.WithAttributes(attribute.String("error.type", "timeout"))), true},
		{"the exception event", withEvent(), true},
		{"the server with http.response.status_code 500", ended(ctx, "GET /", server, trace.WithAttributes(attribute.Int("http.response.status_code", 500))), true},
		{"the server with the old http.status_code 503", ended(ctx, "GET /", server, trace.WithAttributes(attribute.Int64("http.status_code", 503))), true},
		{"the server with the status as text", ended(ctx, "GET /", server, trace.WithAttributes(attribute.String("http.response.status_code", "502"))), true},
		{"the server with 404", ended(ctx, "GET /", server, trace.WithAttributes(attribute.Int("http.response.status_code", 404))), false},
		{"the client with 502 does not count by the attribute", ended(ctx, "GET", client, trace.WithAttributes(attribute.Int("http.response.status_code", 502))), false},
		{"the span with nothing", ended(ctx, "nothing"), false},
	}
	for _, c := range cases {
		if got := failed(c.span); got != c.want {
			t.Errorf("%s: got %v", c.name, got)
		}
	}
}

func TestEachFormOfErrorSendsTheWholeTraceWithRateZero(t *testing.T) {
	forms := map[string]func(trace.Span){
		"status":     func(s trace.Span) { s.SetStatus(codes.Error, "") },
		"error.type": func(s trace.Span) { s.SetAttributes(attribute.String("error.type", "x")) },
		"exception":  func(s trace.Span) { s.AddEvent("exception") },
	}
	provider := sdktrace.NewTracerProvider(sdktrace.WithSampler(sdktrace.AlwaysSample()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	tracer := provider.Tracer("test")
	for name, mark := range forms {
		var tl tail
		tl.init()
		now := time.Now()
		ctx, root := tracer.Start(context.Background(), "GET /", trace.WithSpanKind(trace.SpanKindServer))
		_, quiet := tracer.Start(ctx, "check stock")
		ready, _ := tl.add(endSpan(quiet), 0, now)
		_, bad := tracer.Start(ctx, "charge")
		mark(bad)
		more, _ := tl.add(endSpan(bad), 0, now)
		ready = append(ready, more...)
		if len(ready) != 2 {
			t.Fatalf("%s: the first error decides, and what was waiting goes out right away: %d spans", name, len(ready))
		}
		more, _ = tl.add(endSpan(root), 0, now)
		if len(more) != 1 || len(tl.pending) != 0 {
			t.Fatalf("%s: the root, which ends later, goes along: %d", name, len(more))
		}
	}
	// the server's 5xx, on the root
	var tl tail
	tl.init()
	ctx, root := tracer.Start(context.Background(), "GET /", trace.WithSpanKind(trace.SpanKindServer))
	_, child := tracer.Start(ctx, "database")
	ready, _ := tl.add(endSpan(child), 0, time.Now())
	root.SetAttributes(attribute.Int("http.response.status_code", 502))
	more, _ := tl.add(endSpan(root), 0, time.Now())
	if len(append(ready, more...)) != 2 {
		t.Fatal("the server's 5xx sends the whole trace")
	}
	// the client's 5xx, without an error status, does not
	tl.init()
	ctx, root = tracer.Start(context.Background(), "GET /", trace.WithSpanKind(trace.SpanKindServer))
	_, call := tracer.Start(ctx, "GET", trace.WithSpanKind(trace.SpanKindClient), trace.WithAttributes(attribute.Int("http.response.status_code", 502)))
	ready, _ = tl.add(endSpan(call), 0, time.Now())
	more, _ = tl.add(endSpan(root), 0, time.Now())
	if len(append(ready, more...)) != 0 || len(tl.pending) != 0 {
		t.Fatal("the client's 5xx alone is not an error, and the trace leaves memory without going")
	}
}

func TestTheCapOfHeldSpans(t *testing.T) {
	var tl tail
	tl.init()
	tl.limits.held = 10
	provider := sdktrace.NewTracerProvider(sdktrace.WithSampler(sdktrace.AlwaysSample()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	tracer := provider.Tracer("test")
	now := time.Now()
	var warning string
	var roots []trace.Span
	for i := 0; i < 3; i++ {
		ctx, root := tracer.Start(context.Background(), "GET /")
		roots = append(roots, root)
		for j := 0; j < 4; j++ {
			_, s := tracer.Start(ctx, "child")
			ready, w := tl.add(endSpan(s), 0, now)
			warning = first(warning, w)
			if len(ready) != 0 {
				t.Fatal("no trace had an error: nothing goes out")
			}
		}
	}
	if tl.held > 10 || len(tl.pending) != 2 || !strings.Contains(warning, "10 spans kept") {
		t.Fatalf("the cap of kept spans: %d kept, %d waiting, warning %q", tl.held, len(tl.pending), warning)
	}
	if _, waiting := tl.pending[roots[0].SpanContext().TraceID()]; waiting {
		t.Fatal("the oldest trace is the one that leaves")
	}
	for _, r := range roots {
		r.End()
	}
}

func TestPassingACapAfterAnErrorStillSendsTheTrace(t *testing.T) {
	var tl tail
	tl.init()
	tl.limits.spansPerTrace = 3
	tl.limits.held = 3
	provider := sdktrace.NewTracerProvider(sdktrace.WithSampler(sdktrace.AlwaysSample()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	tracer := provider.Tracer("test")
	now := time.Now()
	ctx, root := tracer.Start(context.Background(), "GET /", trace.WithSpanKind(trace.SpanKindServer))
	sent := 0
	for i := 0; i < 2; i++ {
		_, s := tracer.Start(ctx, "before")
		ready, _ := tl.add(endSpan(s), 0, now)
		sent += len(ready)
	}
	_, bad := tracer.Start(ctx, "charge")
	bad.SetStatus(codes.Error, "")
	ready, _ := tl.add(endSpan(bad), 0, now)
	sent += len(ready)
	for i := 0; i < 5; i++ {
		_, s := tracer.Start(ctx, "after")
		ready, _ := tl.add(endSpan(s), 0, now)
		sent += len(ready)
	}
	ready, _ = tl.add(endSpan(root), 0, now)
	sent += len(ready)
	if sent != 9 {
		t.Fatalf("the trace with an error goes whole, even past the caps: %d of 9", sent)
	}
}

func TestTheFlushDoesNotDecideTheTraceThatStillWaits(t *testing.T) {
	in := newIngest(t)
	t.Setenv("FITA_SAMPLE_RATE", "0")
	p := newProcessor()
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(p))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	c := client(t, in)
	tracer := provider.Tracer("test")
	ctx, root := tracer.Start(context.Background(), "GET /", trace.WithSpanKind(trace.SpanKindServer))
	_, quiet := tracer.Start(ctx, "check stock")
	quiet.End()
	if err := provider.ForceFlush(context.Background()); err != nil {
		t.Fatal(err)
	}
	c.Flush(2 * time.Second)
	if spans, _ := in.spans(t); len(spans) != 0 {
		t.Fatalf("the flush sent the trace without an error that was waiting: %d", len(spans))
	}
	// an error after the flush still sends the whole trace
	_, bad := tracer.Start(ctx, "charge")
	bad.SetStatus(codes.Error, "")
	bad.End()
	root.End()
	c.Flush(2 * time.Second)
	if spans, _ := in.spans(t); len(spans) != 3 {
		t.Fatalf("the trace with an error after the flush: %d of 3", len(spans))
	}
}

func TestStartRecordsEverySpanAndMarksOnlyTheSampled(t *testing.T) {
	p := newProcessor()
	t.Cleanup(func() { _ = p.Shutdown(context.Background()) })
	p.option, p.optionSet = 0.5, true
	provider := sdktrace.NewTracerProvider(sdktrace.WithSampler(sampler{rate: p.rate}), sdktrace.WithSpanProcessor(p))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	_, out := provider.Tracer("test").Start(remoteParent(lastID, trace.FlagsSampled), "GET /")
	_, in := provider.Tracer("test").Start(remoteParent(firstID, 0), "GET /")
	defer out.End()
	defer in.End()
	if !out.IsRecording() || out.SpanContext().IsSampled() {
		t.Fatal("outside the threshold: recorded, without the mark")
	}
	if !in.IsRecording() || !in.SpanContext().IsSampled() {
		t.Fatal("within the threshold: recorded, with the mark")
	}
}
