package tracing

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/propagation"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"

	"fita.sh/go/fitahttp"
)

// fitahttp with the real OpenTelemetry: a request that arrives with a traceparent becomes the server span, a child
// of the caller's, and the outgoing call carries its traceparent forward.
func TestFitahttpBecomesSpansThroughTheAppOpenTelemetry(t *testing.T) {
	in := newIngest(t)
	provider := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()))
	previous, previousProp := otel.GetTracerProvider(), otel.GetTextMapPropagator()
	otel.SetTracerProvider(provider)
	otel.SetTextMapPropagator(propagation.TraceContext{})
	t.Cleanup(func() {
		_ = provider.Shutdown(context.Background())
		otel.SetTracerProvider(previous)
		otel.SetTextMapPropagator(previousProp)
	})
	c := client(t, in)

	var downstream string
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		downstream = r.Header.Get("traceparent")
	}))
	defer other.Close()
	host := strings.TrimPrefix(other.URL, "http://")
	out := fitahttp.Client(host)

	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/checkout", func(w http.ResponseWriter, r *http.Request) {
		ctx := c.WithUser(r.Context(), "u_4932")
		c.Info(ctx, "charging", nil)
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, other.URL+"/stock", nil)
		if resp, err := out.Do(req); err == nil {
			resp.Body.Close()
		}
		w.WriteHeader(http.StatusBadGateway)
	})
	srv := httptest.NewServer(fitahttp.Handler(mux))
	defer srv.Close()

	upstream := trace.SpanContextFromContext(propagation.TraceContext{}.Extract(context.Background(),
		propagation.HeaderCarrier{"Traceparent": []string{"00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"}}))
	req, _ := http.NewRequest(http.MethodPost, srv.URL+"/v1/checkout?token=nao-pode-sair", nil)
	req.Header.Set("traceparent", "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if !c.Flush(3 * time.Second) {
		t.Fatal("the flush did not finish")
	}
	spans, bodies := in.spans(t)
	if len(spans) != 2 {
		t.Fatalf("expected the server and the call, got %d", len(spans))
	}
	var server, call otlpSpan
	for _, s := range spans {
		if s.Kind == 2 {
			server = s
		} else {
			call = s
		}
	}
	if server.TraceID != upstream.TraceID().String() || server.ParentSpanID != upstream.SpanID().String() {
		t.Fatalf("the server span is not a child of the caller: %+v", server)
	}
	if server.Name != "POST /v1/checkout" || server.Status.Code != 2 || server.attr("enduser.id") != "u_4932" ||
		server.attr("url.query") != "token=[redacted]" {
		t.Fatalf("the server span: %+v", server)
	}
	if call.ParentSpanID != server.SpanID || !strings.Contains(downstream, call.SpanID) {
		t.Fatalf("the outgoing call: %+v, traceparent %q", call, downstream)
	}
	if strings.Contains(strings.Join(bodies, ""), "must-not-leak") {
		t.Fatal("the token went out")
	}
}
