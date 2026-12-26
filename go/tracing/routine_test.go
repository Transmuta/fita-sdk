package tracing

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sort"
	"strings"
	"testing"
	"time"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/propagation"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"

	fita "fita.sh/go"
	"fita.sh/go/fitahttp"
)

// provided is a TracerProvider with Fita's processor and sampler, as Start's.
func provided(t *testing.T) *sdktrace.TracerProvider {
	t.Helper()
	p := newProcessor()
	provider := sdktrace.NewTracerProvider(sdktrace.WithSampler(sampler{rate: p.rate}), sdktrace.WithSpanProcessor(p))
	previous, previousProp := otel.GetTracerProvider(), otel.GetTextMapPropagator()
	otel.SetTracerProvider(provider)
	otel.SetTextMapPropagator(newPropagator())
	t.Cleanup(func() {
		_ = provider.Shutdown(context.Background())
		otel.SetTracerProvider(previous)
		otel.SetTextMapPropagator(previousProp)
	})
	return provider
}

func configured(t *testing.T, in *ingest, o fita.Options) *fita.Client {
	t.Helper()
	o.Key, o.Host = testKey, in.URL
	c := fita.New(o)
	t.Cleanup(func() { c.Close(time.Second) })
	return c
}

func names(spans []otlpSpan) string {
	var out []string
	for _, s := range spans {
		out = append(out, s.Name)
	}
	sort.Strings(out)
	return strings.Join(out, ",")
}

func arriving(tracer trace.Tracer, ctx context.Context, method, path string) (context.Context, trace.Span) {
	return tracer.Start(ctx, method+" "+path, trace.WithSpanKind(trace.SpanKindServer),
		trace.WithAttributes(attribute.String("http.request.method", method), attribute.String("url.path", path)))
}

func TestTheProbeAndTheStaticFileLeaveNoTraceAndNeitherDoesWhatTheyStart(t *testing.T) {
	in := newIngest(t)
	tracer := provided(t).Tracer("app")
	c := configured(t, in, fita.Options{IgnorePaths: []string{"/ping"}})
	id := traceID(7)
	for _, path := range []string{"/healthz", "/ping", "/logo.png"} {
		ctx, server := arriving(tracer, remoteParent(id, trace.FlagsSampled), "GET", path)
		if server.SpanContext().IsSampled() {
			t.Errorf("%s: whoever it calls would keep its part of the trace", path)
		}
		inner, ping := tracer.Start(ctx, "ping "+path)
		ping.RecordError(context.Canceled) // not even with an error
		server.End()
		_, late := tracer.Start(inner, "after "+path) // one that starts after the request ended
		late.End()
		ping.End()
	}
	// the same trace id from outside, in a request that counts
	_, server := arriving(tracer, remoteParent(id, trace.FlagsSampled), "GET", "/orders")
	server.End()
	_, post := arriving(tracer, context.Background(), "POST", "/logo.png")
	post.End()
	_, job := tracer.Start(context.Background(), "/healthz")
	job.End()
	c.Flush(2 * time.Second)
	spans, _ := in.spans(t)
	if got := names(spans); got != "/healthz,GET /orders,POST /logo.png" {
		t.Fatalf("the spans: %s", got)
	}
}

func TestTraceRoutineKeepsTheProbe(t *testing.T) {
	in := newIngest(t)
	tracer := provided(t).Tracer("app")
	c := configured(t, in, fita.Options{TraceRoutine: true, TraceStaticAssets: true})
	for _, path := range []string{"/healthz", "/x.css"} {
		_, s := arriving(tracer, context.Background(), "GET", path)
		s.End()
	}
	c.Flush(2 * time.Second)
	if spans, _ := in.spans(t); len(spans) != 2 {
		t.Fatalf("the spans: %s", names(spans))
	}
}

func TestTheSpansLeftOutDoNotGrowForever(t *testing.T) {
	var s skipped
	id := func(n int) (id trace.SpanID) {
		copy(id[:], fmt.Sprintf("%08d", n))
		return id
	}
	for n := range 3 * maxSkipped {
		s.add(id(n))
	}
	if len(s.now)+len(s.before) > 2*maxSkipped || !s.has(id(3*maxSkipped-1)) || !s.has(id(2*maxSkipped)) || s.has(id(0)) {
		t.Fatalf("remembered %d and %d", len(s.now), len(s.before))
	}
}

func TestThePropagatorWritesTheHeaderOnlyForTheTargetsAndForTheQueuesOfTheApp(t *testing.T) {
	in := newIngest(t)
	tracer := provided(t).Tracer("app")
	header := func(kind trace.SpanKind, attributes ...attribute.KeyValue) string {
		ctx, s := tracer.Start(context.Background(), "x", trace.WithSpanKind(kind), trace.WithAttributes(attributes...))
		defer s.End()
		carrier := propagation.HeaderCarrier{}
		otel.GetTextMapPropagator().Inject(ctx, carrier)
		return carrier.Get("traceparent")
	}
	stock := attribute.String("url.full", "https://stock.example.com/x")
	if header(trace.SpanKindClient, stock) != "" {
		t.Error("before fita.Init nobody named it")
	}
	configured(t, in, fita.Options{TracePropagationTargets: []string{"stock.example.com"}})
	for name, tc := range map[string]struct {
		kind  trace.SpanKind
		attrs []attribute.KeyValue
		want  bool
	}{
		"a target":              {trace.SpanKindClient, []attribute.KeyValue{stock}, true},
		"with the older name":   {trace.SpanKindClient, []attribute.KeyValue{attribute.String("http.url", "https://stock.example.com/x")}, true},
		"another address":       {trace.SpanKindClient, []attribute.KeyValue{attribute.String("url.full", "https://other.site/")}, false},
		"HTTP without address":  {trace.SpanKindClient, []attribute.KeyValue{attribute.String("http.request.method", "GET")}, false},
		"a job in the queue":    {trace.SpanKindProducer, nil, true},
		"a call without HTTP":   {trace.SpanKindClient, []attribute.KeyValue{attribute.String("rpc.system", "grpc")}, true},
		"the app, by its hands": {trace.SpanKindInternal, nil, true},
	} {
		if got := header(tc.kind, tc.attrs...); (got != "") != tc.want {
			t.Errorf("%s: %q", name, got)
		}
	}
}

func TestTheAddressOfAnOutgoingCallGoesWithoutTheSecretOfItsPath(t *testing.T) {
	in := newIngest(t)
	tracer := provided(t).Tracer("app")
	c := configured(t, in, fita.Options{})
	const slack = "https://hooks.slack.com/services/T0000/B0000/XXXXslackWEBHOOKsecret"
	start := func(name string, kind trace.SpanKind, attributes ...attribute.KeyValue) {
		_, s := tracer.Start(context.Background(), name, trace.WithSpanKind(kind), trace.WithAttributes(attributes...))
		s.End()
	}
	start("full", trace.SpanKindClient, attribute.String("url.full", slack+"?token=abc&page=2"), attribute.String("url.path", "/services/T0000/B0000/XXXXslackWEBHOOKsecret"))
	start("older", trace.SpanKindClient, attribute.String("net.peer.name", "files.example.com"), attribute.String("http.target", "/d/a8F3kz9QpL2mX7vB4nR1?page=2"))
	start("server", trace.SpanKindServer, attribute.String("url.path", "/d/a8F3kz9QpL2mX7vB4nR1"))
	c.Flush(2 * time.Second)
	spans, _ := in.spans(t)
	got := map[string]otlpSpan{}
	for _, s := range spans {
		got[s.Name] = s
	}
	if s := got["full"]; s.attr("url.full") != "https://hooks.slack.com/[redacted]?token=[redacted]&page=2" || s.attr("url.path") != "/[redacted]" {
		t.Errorf("full: %+v", s)
	}
	if s := got["older"]; s.attr("http.target") != "/d/[redacted]?page=2" {
		t.Errorf("older: %+v", s)
	}
	if s := got["server"]; s.attr("url.path") != "/d/a8F3kz9QpL2mX7vB4nR1" {
		t.Errorf("server: %+v", s)
	}
}

// A probe that calls another service with the app's own TracerProvider, whose sampler marks everything.
func TestTheCallOfAProbeDoesNotStartATraceElsewhere(t *testing.T) {
	in := newIngest(t)
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	previous := otel.GetTracerProvider()
	otel.SetTracerProvider(provider)
	t.Cleanup(func() { _ = provider.Shutdown(context.Background()); otel.SetTracerProvider(previous) })
	configured(t, in, fita.Options{})
	got := map[string]string{}
	other := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) { got[r.URL.Path] = r.Header.Get("traceparent") }))
	defer other.Close()
	calls := fitahttp.Client(other.URL)
	srv := httptest.NewServer(fitahttp.Handler(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		req, _ := http.NewRequestWithContext(r.Context(), http.MethodGet, other.URL+r.URL.Path, nil)
		if resp, err := calls.Do(req); err == nil {
			resp.Body.Close()
		}
	})))
	defer srv.Close()
	for _, path := range []string{"/healthz", "/orders"} {
		if resp, err := http.Get(srv.URL + path); err == nil {
			resp.Body.Close()
		}
	}
	if !strings.HasSuffix(got["/healthz"], "-00") || !strings.HasSuffix(got["/orders"], "-01") {
		t.Fatalf("the headers: %v", got)
	}
}

func TestTheSpanOfTheAppGoesInsideTheRequest(t *testing.T) {
	in := newIngest(t)
	tracer := provided(t).Tracer("app")
	c := configured(t, in, fita.Options{})
	ctx, server := arriving(tracer, context.Background(), "GET", "/orders")
	_ = fita.Span(ctx, "charge", func(ctx context.Context) error {
		c.Info(ctx, "charging", nil)
		return context.DeadlineExceeded
	}, fita.Fields{"gateway": "pix", "tries": 2, "password": "x"})
	server.End()
	c.Flush(2 * time.Second)
	spans, _ := in.spans(t)
	for _, s := range spans {
		if s.Name == "charge" {
			if s.ParentSpanID != server.SpanContext().SpanID().String() || s.Status.Code != 2 || s.attr("gateway") != "pix" || s.attr("tries") != "2" || s.attr("password") != "[redacted]" ||
				!strings.Contains(strings.Join(in.bodies("/v1/logs"), ""), s.SpanID) {
				t.Fatalf("the span: %+v", s)
			}
			return
		}
	}
	t.Fatalf("the spans: %s", names(spans))
}
