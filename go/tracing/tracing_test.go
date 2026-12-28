package tracing

import (
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/propagation"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"
	"go.opentelemetry.io/otel/trace/noop"

	fita "fita.sh/go"
	"fita.sh/go/internal/bridge"
)

const testKey = "fita_br_sec_test1234567890"

func TestMain(m *testing.M) {
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "FITA_") {
			os.Unsetenv(strings.SplitN(kv, "=", 2)[0])
		}
	}
	os.Exit(m.Run())
}

type ingest struct {
	*httptest.Server
	mu   sync.Mutex
	got  map[string][]string
	rule []any
}

func newIngest(t *testing.T) *ingest {
	in := &ingest{got: map[string][]string{}}
	in.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var reader io.Reader = r.Body
		if r.Header.Get("content-encoding") == "gzip" {
			if zr, err := gzip.NewReader(r.Body); err == nil {
				reader = zr
			}
		}
		body, _ := io.ReadAll(reader)
		in.mu.Lock()
		in.got[r.URL.Path] = append(in.got[r.URL.Path], string(body))
		rules := in.rule
		in.mu.Unlock()
		if r.URL.Path == "/v1/flags/rules" {
			out, _ := json.Marshal(map[string]any{"flags": rules})
			_, _ = w.Write(out)
			return
		}
		w.WriteHeader(http.StatusAccepted)
	}))
	t.Cleanup(in.Close)
	return in
}

func (in *ingest) bodies(path string) []string {
	in.mu.Lock()
	defer in.mu.Unlock()
	return append([]string(nil), in.got[path]...)
}

type otlpSpan struct {
	TraceID      string `json:"traceId"`
	SpanID       string `json:"spanId"`
	ParentSpanID string `json:"parentSpanId"`
	Name         string `json:"name"`
	Kind         int    `json:"kind"`
	Attributes   []struct {
		Key   string         `json:"key"`
		Value map[string]any `json:"value"`
	} `json:"attributes"`
	Events []struct {
		Name string `json:"name"`
	} `json:"events"`
	Status struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	} `json:"status"`
}

func (s otlpSpan) attr(key string) any {
	for _, a := range s.Attributes {
		if a.Key == key {
			for _, v := range a.Value {
				return v
			}
		}
	}
	return nil
}

func (in *ingest) spans(t *testing.T) ([]otlpSpan, []string) {
	t.Helper()
	var spans []otlpSpan
	var bodies []string
	for _, body := range in.bodies("/v1/traces") {
		bodies = append(bodies, body)
		var parsed struct {
			ResourceSpans []struct {
				Resource struct {
					Attributes []any `json:"attributes"`
				} `json:"resource"`
				ScopeSpans []struct {
					Spans []otlpSpan `json:"spans"`
				} `json:"scopeSpans"`
			} `json:"resourceSpans"`
		}
		if err := json.Unmarshal([]byte(body), &parsed); err != nil {
			t.Fatalf("the body is not OTLP: %v", err)
		}
		for _, rs := range parsed.ResourceSpans {
			for _, ss := range rs.ScopeSpans {
				spans = append(spans, ss.Spans...)
			}
		}
	}
	return spans, bodies
}

func toggle(key string) map[string]any {
	return map[string]any{
		"key": key, "kind": "toggle", "on": true, "fallback": "off", "rest": "off",
		"variants": []any{map[string]any{"key": "on", "value": "true"}, map[string]any{"key": "off", "value": "false"}},
		"rules":    []any{map[string]any{"who": map[string]any{"kind": "everyone"}, "percent": 100, "split": map[string]any{"on": 100}}},
	}
}

func client(t *testing.T, in *ingest) *fita.Client {
	c := fita.New(fita.Options{Key: testKey, Host: in.URL})
	t.Cleanup(func() { c.Close(time.Second) })
	return c
}

// spanMaker is one of the app's transports that makes each HTTP call a span, as otelhttp would with
// http.DefaultTransport.
type spanMaker struct {
	tracer trace.Tracer
	mu     sync.Mutex
	urls   []string
}

func (s *spanMaker) RoundTrip(r *http.Request) (*http.Response, error) {
	_, span := s.tracer.Start(r.Context(), "HTTP "+r.Method, trace.WithSpanKind(trace.SpanKindClient))
	defer span.End()
	s.mu.Lock()
	s.urls = append(s.urls, r.URL.String())
	s.mu.Unlock()
	return http.DefaultTransport.RoundTrip(r)
}

func TestTheRequestBecomesATraceWithFlagUserLogAndErrorAndTheSDKDoesNotTraceItself(t *testing.T) {
	in := newIngest(t)
	in.rule = []any{toggle("new-checkout")}
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	tracer := provider.Tracer("test")
	app := &spanMaker{tracer: tracer}
	previous := http.DefaultTransport
	http.DefaultTransport = app
	t.Cleanup(func() { http.DefaultTransport = previous })

	c := client(t, in)
	if !c.Ready(5 * time.Second) {
		t.Fatal("the rules did not arrive")
	}
	ctx, root := tracer.Start(context.Background(), "GET /v1/checkout", trace.WithSpanKind(trace.SpanKindServer),
		trace.WithAttributes(attribute.String("url.query", "token=must-not-leak&id=7")))
	ctx = c.WithUser(ctx, "u_4932")
	inner, child := tracer.Start(ctx, "charge")
	if !c.Flag(inner, "new-checkout", false) {
		t.Fatal("the flag")
	}
	c.Info(inner, "charging order", fita.Fields{"password": "must-not-leak"})
	c.CaptureError(inner, errors.New("gateway down"), nil)
	child.End()
	root.End()
	if !c.Flush(3 * time.Second) {
		t.Fatal("the flush did not finish")
	}

	spans, bodies := in.spans(t)
	if len(spans) != 2 {
		t.Fatalf("expected both spans, got %d", len(spans))
	}
	if strings.Contains(strings.Join(bodies, ""), "must-not-leak") {
		t.Fatal("the address token went out in the trace")
	}
	var r, ch otlpSpan
	for _, s := range spans {
		if s.Name == "charge" {
			ch = s
		} else {
			r = s
		}
	}
	if r.Kind != 2 || r.ParentSpanID != "" || ch.ParentSpanID != r.SpanID || r.TraceID != ch.TraceID {
		t.Fatalf("the tree: %+v / %+v", r, ch)
	}
	// the root (the request) carries both; the active span, the flag that was read in it
	if r.attr("flag.new-checkout") != "on" || r.attr("enduser.id") != "u_4932" || ch.attr("flag.new-checkout") != "on" {
		t.Fatalf("the flag and the user: %+v / %+v", r.Attributes, ch.Attributes)
	}
	if r.attr("url.query") != "token=[redacted]&id=7" {
		t.Fatalf("the redaction: %v", r.attr("url.query"))
	}
	if ch.Status.Code != 2 || ch.Status.Message != "gateway down" || len(ch.Events) != 1 || ch.Events[0].Name != "exception" {
		t.Fatalf("the error on the span: %+v", ch)
	}
	var logs []map[string]any
	for _, body := range in.bodies("/v1/logs") {
		var batch []map[string]any
		_ = json.Unmarshal([]byte(body), &batch)
		logs = append(logs, batch...)
	}
	if len(logs) != 1 || logs[0]["trace_id"] != ch.TraceID || logs[0]["span_id"] != ch.SpanID {
		t.Fatalf("the log inside the trace: %v", logs)
	}
	if len(app.urls) != 0 {
		t.Fatalf("the SDK's request became a span: %v", app.urls)
	}
}

func TestSpansBeforeInitWaitForItAndTheResourceIsTheService(t *testing.T) {
	p := newProcessor()
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(p))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	if bridge.CurrentSink() != nil {
		t.Skip("another test left a client running")
	}
	_, s := provider.Tracer("before").Start(context.Background(), "startup")
	s.End()
	in := newIngest(t)
	c := fita.New(fita.Options{Key: testKey, Host: in.URL, Service: "shop", Release: "r1"})
	t.Cleanup(func() { c.Close(time.Second) })
	c.Flush(2 * time.Second)
	bodies := in.bodies("/v1/traces")
	if len(bodies) != 1 || !strings.Contains(bodies[0], `"startup"`) {
		t.Fatalf("the span from before Init: %v", bodies)
	}
	for _, want := range []string{`{"key":"service.name","value":{"stringValue":"shop"}}`, `{"key":"service.version","value":{"stringValue":"r1"}}`, `{"key":"telemetry.sdk.language","value":{"stringValue":"go"}}`} {
		if !strings.Contains(bodies[0], want) {
			t.Fatalf("%s is missing from %s", want, bodies[0])
		}
	}
}

func TestShutdownGivesTheLinkBack(t *testing.T) {
	before := bridge.CurrentTracing()
	p := newProcessor()
	if bridge.CurrentTracing() == before {
		t.Fatal("the processor did not link itself")
	}
	_ = p.Shutdown(context.Background())
	if bridge.CurrentTracing() != before {
		t.Fatal("shutdown did not give back the previous link")
	}
}

func TestStart(t *testing.T) {
	t.Run("without OpenTelemetry, it starts one and registers it as the global one", func(t *testing.T) {
		if !unset(otel.GetTracerProvider()) {
			t.Skip("the global one was already registered in this process (-count greater than 1)")
		}
		t.Setenv("FITA_SAMPLE_RATE", "1")
		otel.SetTextMapPropagator(propagation.NewCompositeTextMapPropagator()) // none, as in an app that did not set one
		tr := Start(Options{})
		if Start(Options{}) != tr {
			t.Fatal("calling it again returns the same one")
		}
		tp, ok := otel.GetTracerProvider().(*sdktrace.TracerProvider)
		if !ok {
			t.Fatalf("the global one: %T", otel.GetTracerProvider())
		}
		if fields := otel.GetTextMapPropagator().Fields(); !strings.Contains(strings.Join(fields, ","), "traceparent") {
			t.Fatalf("the propagator: %v", fields)
		}
		if _, ours := otel.GetTextMapPropagator().(propagator); !ours {
			t.Fatal("the one that sends the header to every address")
		}
		_, s := tp.Tracer("x").Start(context.Background(), "y")
		if !s.SpanContext().IsSampled() {
			t.Fatal("sampling 1 records everything")
		}
		s.End()
		// with fraction 0, the span is recorded, without the sampled mark
		t.Setenv("FITA_SAMPLE_RATE", "0")
		_, z := tp.Tracer("x").Start(context.Background(), "z")
		if !z.IsRecording() || z.SpanContext().IsSampled() {
			t.Fatalf("fraction 0: recording %v, sampled %v", z.IsRecording(), z.SpanContext().IsSampled())
		}
		z.End()
		if err := tr.Shutdown(context.Background()); err != nil {
			t.Fatal(err)
		}
	})
	t.Run("with the app's TracerProvider, it joins it instead of registering another", func(t *testing.T) {
		appTP := sdktrace.NewTracerProvider()
		otel.SetTracerProvider(appTP)
		tr := Start(Options{})
		if otel.GetTracerProvider() != appTP {
			t.Fatal("replaced the app's global one")
		}
		if _, ok := bridge.CurrentTracing().(*link); !ok {
			t.Fatal("Fita's processor did not get in")
		}
		_ = tr.Shutdown(context.Background())
		_ = appTP.Shutdown(context.Background())
	})
	t.Run("with another OpenTelemetry, it changes nothing", func(t *testing.T) {
		other := noop.NewTracerProvider()
		otel.SetTracerProvider(other)
		before := bridge.CurrentTracing()
		tr := Start(Options{})
		if otel.GetTracerProvider() != trace.TracerProvider(other) || bridge.CurrentTracing() != before {
			t.Fatal("touched the app's OpenTelemetry")
		}
		_ = tr.Shutdown(context.Background())
	})
}

func TestTheSampleRateIsTheEnvironmentThenTheInitThenTheTracingOption(t *testing.T) {
	in := newIngest(t)
	p := newProcessor()
	t.Cleanup(func() { _ = p.Shutdown(context.Background()) })
	p.option, p.optionSet = 0.5, true
	if p.rate() != 0.5 {
		t.Fatal("only the tracing option")
	}
	c := fita.New(fita.Options{Key: testKey, Host: in.URL, SampleRate: 0.2})
	t.Cleanup(func() { c.Close(time.Second) })
	if p.rate() != 0.2 {
		t.Fatalf("fita.Init wins over tracing: %v", p.rate())
	}
	t.Setenv("FITA_SAMPLE_RATE", "0.25")
	if p.rate() != 0.25 {
		t.Fatal("the variable wins over everything")
	}
	t.Setenv("FITA_SAMPLE_RATE", "7")
	if p.rate() != 1 {
		t.Fatal("the cap is 1")
	}
	t.Setenv("FITA_SAMPLE_RATE", "")
	c.Close(time.Second)
	p.optionSet = false
	if p.rate() != 1 {
		t.Fatal("with nothing, 1")
	}
}

// request makes a fake request: the root (the server), a child and, if it fails, the error on the
// child.
func request(ctx context.Context, c *fita.Client, tracer trace.Tracer, name string, fail bool) string {
	ctx, root := tracer.Start(ctx, name, trace.WithSpanKind(trace.SpanKindServer))
	inner, child := tracer.Start(ctx, name+"/database")
	if fail {
		c.CaptureError(inner, errors.New("broke "+name), nil)
	}
	child.End()
	root.End()
	return root.SpanContext().TraceID().String()
}

func TestWithSampleRateZeroTheRequestWithErrorArrivesWholeAndTheOtherDoesNot(t *testing.T) {
	in := newIngest(t)
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	tracer := provider.Tracer("test")
	c := fita.New(fita.Options{Key: testKey, Host: in.URL, SampleRate: -1})
	t.Cleanup(func() { c.Close(time.Second) })

	failed := request(context.Background(), c, tracer, "with-error", true)
	request(context.Background(), c, tracer, "without-error", false)
	if !c.Flush(3 * time.Second) {
		t.Fatal("the flush did not finish")
	}
	spans, _ := in.spans(t)
	if len(spans) != 2 {
		t.Fatalf("expected both spans of the trace with an error, got %d: %+v", len(spans), spans)
	}
	for _, s := range spans {
		if s.TraceID != failed {
			t.Fatalf("a span of the trace without an error went out: %+v", s)
		}
	}
}

func TestAFiveHundredOnTheRootAlsoKeepsTheTrace(t *testing.T) {
	in := newIngest(t)
	t.Setenv("FITA_SAMPLE_RATE", "0")
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	c := client(t, in)
	tracer := provider.Tracer("test")
	ctx, root := tracer.Start(context.Background(), "GET /", trace.WithSpanKind(trace.SpanKindServer))
	_, child := tracer.Start(ctx, "database")
	child.End()
	root.SetStatus(codes.Error, "") // otelhttp's 5xx
	root.End()
	c.Flush(3 * time.Second)
	if spans, _ := in.spans(t); len(spans) != 2 {
		t.Fatalf("expected the whole trace, got %d", len(spans))
	}
}

func TestWithSampleRateOneEachSpanLeavesWhenItEnds(t *testing.T) {
	in := newIngest(t)
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	c := client(t, in)
	tracer := provider.Tracer("test")
	ctx, root := tracer.Start(context.Background(), "GET /", trace.WithSpanKind(trace.SpanKindServer))
	_, child := tracer.Start(ctx, "database")
	child.End()
	c.Flush(3 * time.Second)
	if spans, _ := in.spans(t); len(spans) != 1 {
		t.Fatalf("the child goes out without waiting for the root: %d", len(spans))
	}
	root.End()
}

func TestTheTailHasCaps(t *testing.T) {
	var tl tail
	tl.init()
	provider := sdktrace.NewTracerProvider()
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	tracer := provider.Tracer("test")
	now := time.Now()
	// the spans of a trace whose root has not ended: past a thousand, it decides
	ctx, root := tracer.Start(context.Background(), "root")
	defer root.End()
	var warning string
	for i := 0; i <= tl.limits.spansPerTrace; i++ {
		_, s := tracer.Start(ctx, "child")
		s.End()
		_, w := tl.add(s.(sdktrace.ReadOnlySpan), 0, now)
		warning = first(warning, w)
	}
	if len(tl.pending) != 0 || !strings.Contains(warning, "1,000 spans") {
		t.Fatalf("the cap of spans: %d waiting, warning %q", len(tl.pending), warning)
	}
	// many waiting traces: the oldest one decides
	for i := 0; i <= tl.limits.traces; i++ {
		c, r := tracer.Start(context.Background(), "root")
		_, s := tracer.Start(c, "child")
		s.End()
		_, w := tl.add(s.(sdktrace.ReadOnlySpan), 0, now)
		warning = first(w, warning)
		r.End()
	}
	if len(tl.pending) != tl.limits.traces || !strings.Contains(warning, "1,000 traces") {
		t.Fatalf("the cap of traces: %d waiting, warning %q", len(tl.pending), warning)
	}
	// the time
	c, r := tracer.Start(context.Background(), "root")
	_, s := tracer.Start(c, "child")
	s.End()
	_, w := tl.add(s.(sdktrace.ReadOnlySpan), 0, now.Add(2*tl.limits.wait))
	r.End()
	if !strings.Contains(w, "60 s") || len(tl.pending) != 1 {
		t.Fatalf("the cap of time: %d waiting, warning %q", len(tl.pending), w)
	}
}

func TestAttributeTypesBecomeOTLP(t *testing.T) {
	c := func(m map[string]any) map[string]any { return m }
	got := attributes(map[string]any{"s": "a", "b": true, "i": int64(7), "f": 1.5, "l": []any{"x", int64(1)}}, c)
	out, _ := encode(got)
	want := `[{"key":"b","value":{"boolValue":true}},{"key":"f","value":{"doubleValue":1.5}},{"key":"i","value":{"intValue":"7"}},{"key":"l","value":{"arrayValue":{"values":[{"stringValue":"x"},{"intValue":"1"}]}}},{"key":"s","value":{"stringValue":"a"}}]`
	if string(out) != want {
		t.Fatalf("\ngot  %s\nwant %s", out, want)
	}
}

// The contract's names cases, in the span name, the event name and the status message.
func TestTheNamesFollowTheContract(t *testing.T) {
	var contract struct {
		Names []struct{ Input, Expected string }
	}
	readContract(t, &contract)
	if len(contract.Names) < 4 {
		t.Fatalf("the contract has %d names", len(contract.Names))
	}
	in := newIngest(t)
	c := client(t, in)
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	for _, n := range contract.Names {
		_, span := provider.Tracer("names").Start(context.Background(), n.Input)
		span.AddEvent(n.Input)
		span.SetStatus(codes.Error, n.Input)
		span.End()
	}
	if !c.Flush(3 * time.Second) {
		t.Fatal("the flush did not finish")
	}
	_, bodies := in.spans(t)
	body := strings.Join(bodies, "")
	for _, n := range contract.Names {
		expected := `"` + n.Expected + `"`
		if got := strings.Count(body, `"name":`+expected); got != 2 {
			t.Errorf("%s came out %d times, on the span and on the event: %s", expected, got, body)
		}
		if got := strings.Count(body, `"message":`+expected); got != 1 {
			t.Errorf("%s came out %d times on the status: %s", expected, got, body)
		}
	}
}

// The query of a span, whatever instrumentation made it, as it reaches Fita.
func TestTheValuesOfAQueryDoNotLeaveInASpan(t *testing.T) {
	type query struct{ System, Operation, Span, Query, Input, Expected string }
	var contract struct {
		Queries []query
		Names   []query `json:"query_names"`
	}
	readContractFile(t, "driver_text.json", &contract)
	if len(contract.Queries) < 35 || len(contract.Names) < 4 {
		t.Fatalf("the contract has %d queries and %d names", len(contract.Queries), len(contract.Names))
	}
	in := newIngest(t)
	c := client(t, in)
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	start := func(name, system string, attributes ...attribute.KeyValue) {
		_, span := provider.Tracer("other").Start(context.Background(), name)
		if span.SetAttributes(attributes...); system != "" {
			span.SetAttributes(attribute.String("db.system", system))
		}
		span.End()
	}
	for _, q := range contract.Queries {
		attributes := []attribute.KeyValue{attribute.String("db.query.text", q.Input), attribute.String("db.statement", q.Input)}
		if q.Operation != "" {
			attributes = append(attributes, attribute.String("db.operation.name", q.Operation))
		}
		start("query", q.System, attributes...)
	}
	for _, q := range contract.Names {
		start(q.Span, q.System, attribute.String("db.statement", q.Query))
	}
	start("it's", "", attribute.String("why", "no query, and the name stays"))
	if !c.Flush(3 * time.Second) {
		t.Fatal("the flush did not finish")
	}
	spans, _ := in.spans(t)
	if len(spans) != len(contract.Queries)+len(contract.Names)+1 || spans[len(spans)-1].Name != "it's" {
		t.Fatalf("%d spans", len(spans))
	}
	// what the redaction would hide by itself (session:8f3a) is not here: the query's rule goes first
	for i, q := range contract.Queries {
		if text, old := spans[i].attr("db.query.text"), spans[i].attr("db.statement"); text != q.Expected || old != q.Expected {
			t.Errorf("%s: %q became %q and %q, want %q", q.System, q.Input, text, old, q.Expected)
		}
	}
	for i, q := range contract.Names {
		if got := spans[len(contract.Queries)+i].Name; got != q.Expected {
			t.Errorf("the name %q became %q, want %q", q.Span, got, q.Expected)
		}
	}
}

func TestADriversTextIsHiddenInEveryTextOfASpan(t *testing.T) {
	in := newIngest(t)
	c := client(t, in)
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	for _, text := range []string{"to postgres://shop:password@db.example/shop", "Duplicate entry 'ana@example.com' for key 'users.email'"} {
		_, span := provider.Tracer("test").Start(context.Background(), text)
		span.SetAttributes(attribute.String("why", text))
		span.AddEvent(text, trace.WithAttributes(attribute.String("why", text)))
		span.RecordError(errors.New(text))
		span.SetStatus(codes.Error, text)
		span.End()
	}
	if !c.Flush(3 * time.Second) {
		t.Fatal("the flush did not finish")
	}
	spans, bodies := in.spans(t)
	body := strings.Join(bodies, "")
	if len(spans) != 2 || strings.Contains(body, "shop:password") || strings.Contains(body, "ana@example.com") {
		t.Fatalf("%d spans: %s", len(spans), body)
	}
	if n := strings.Count(body, "shop:[redacted]@db.example/shop"); n != 6 {
		t.Fatalf("the address came %d times: %s", n, body)
	}
}

func TestTheSpanNameAndTheEventNameAreCleanedToo(t *testing.T) {
	in := newIngest(t)
	c := client(t, in)
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()) })
	_, span := provider.Tracer("test").Start(context.Background(), "GET /cb?token=must-not-leak")
	span.AddEvent("called with Bearer must-not-leak-1", trace.WithAttributes(attribute.Int("cpf 529.982.247-25", 1)))
	span.End()
	if !c.Flush(3 * time.Second) {
		t.Fatal("the flush did not finish")
	}
	spans, bodies := in.spans(t)
	body := strings.Join(bodies, "")
	if len(spans) != 1 || spans[0].Name != "GET /cb?token=[redacted]" || !strings.Contains(body, "called with Bearer [redacted]") {
		t.Fatalf("the spans: %s", body)
	}
	if strings.Contains(body, "must-not-leak") || strings.Contains(body, "529.982") {
		t.Fatalf("this went out: %s", body)
	}
}
