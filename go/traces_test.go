package fita

// The link with the tracing package, a fake one here: what the client asks of it and delivers from it.

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"fita.sh/go/internal/bridge"
)

type fakeTracing struct {
	flags  []string
	users  []string
	errors []string
	panics bool
}

func (t *fakeTracing) Current(ctx context.Context) (string, string, bool) {
	if t.panics {
		panic("the tracing package broke")
	}
	if v, ok := ctx.Value(spanKey{}).(string); ok {
		return v, "00f067aa0ba902b7", true
	}
	return "", "", false
}
func (t *fakeTracing) OnFlag(ctx context.Context, name, variant string) {
	t.flags = append(t.flags, name+"="+variant)
}
func (t *fakeTracing) OnUser(ctx context.Context, id string) { t.users = append(t.users, id) }
func (t *fakeTracing) OnError(ctx context.Context, err error) {
	t.errors = append(t.errors, err.Error())
}
func (t *fakeTracing) Flush() {}

type spanKey struct{}

func withTracing(t *testing.T, ft bridge.Tracing) {
	previous := bridge.SetTracing(ft)
	t.Cleanup(func() { bridge.SetTracing(previous) })
}

func TestLogAndErrorCarryTheTraceAndFlagUserAndErrorGoToTheSpan(t *testing.T) {
	ft := &fakeTracing{}
	withTracing(t, ft)
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.rules = []any{toggle("new-checkout", true)} })
	c, _ := testClient(t, f, Options{})
	c.Ready(5 * time.Second)
	ctx := context.WithValue(bg, spanKey{}, "4bf92f3577b34da6a3ce929d0e0e4736")
	ctx = c.WithUser(ctx, "u1")
	c.Flag(ctx, "new-checkout", false)
	c.Info(ctx, "inside", nil)
	c.CaptureError(ctx, errors.New("it fell over"), nil)
	c.Flush(2 * time.Second)
	log := f.items(t, "/v1/logs")[0]
	if log["trace_id"] != "4bf92f3577b34da6a3ce929d0e0e4736" || log["span_id"] != "00f067aa0ba902b7" {
		t.Fatalf("the log: %v", log)
	}
	trace := f.at("/api/1/envelope/")[0].event(t)["contexts"].(map[string]any)["trace"].(map[string]any)
	if trace["trace_id"] != "4bf92f3577b34da6a3ce929d0e0e4736" {
		t.Fatalf("the error: %v", trace)
	}
	if strings.Join(ft.flags, ",") != "new-checkout=on" || strings.Join(ft.users, ",") != "u1" || strings.Join(ft.errors, ",") != "it fell over" {
		t.Fatalf("the span: %+v", ft)
	}
}

func TestTheSinkSendsCleanSpansToV1Traces(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{Service: "shop", Release: "r9"})
	sink := bridge.CurrentSink()
	if sink == nil {
		t.Fatal("the client did not set the delivery point")
	}
	clean := sink.Clean(map[string]any{"url.query": "token=abc&id=7", "http.request.method": "GET"})
	if clean["url.query"] != "token=[redacted]&id=7" {
		t.Fatalf("the redaction: %v", clean)
	}
	if s, e, r := sink.Resource(); s != "shop" || e != "production" || r != "r9" {
		t.Fatalf("the resource: %s %s %s", s, e, r)
	}
	sink.SendSpans([]byte(`{"resource":{},"scopeSpans":[]}`))
	c.Flush(2 * time.Second)
	r := f.at("/v1/traces")
	if len(r) != 1 || r[0].Body != `{"resourceSpans":[{"resource":{},"scopeSpans":[]}]}` || r[0].Headers.Get("authorization") != "Bearer "+testKey {
		t.Fatalf("the spans: %+v", r)
	}
	c.Close(time.Second)
	if bridge.CurrentSink() == sink {
		t.Fatal("close did not remove the delivery point")
	}
}

func TestADefectInTheTracingPackageDoesNotReachTheApp(t *testing.T) {
	withTracing(t, &fakeTracing{panics: true})
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	c.Info(bg, "goes on", nil)
	c.CaptureError(bg, errors.New("x"), nil)
	c.Flush(2 * time.Second)
	if len(f.items(t, "/v1/logs")) != 1 || len(f.at("/api/1/envelope/")) != 1 {
		t.Fatal("the tracing defect stopped the sending")
	}
}

type countingTransport struct{ n atomic.Int32 }

func (c *countingTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	c.n.Add(1)
	return http.DefaultTransport.RoundTrip(r)
}

func TestTheSDKSendsDoNotGoThroughTheAppHTTPClient(t *testing.T) {
	counting := &countingTransport{}
	previous := http.DefaultClient.Transport
	http.DefaultClient.Transport = counting
	t.Cleanup(func() { http.DefaultClient.Transport = previous })
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	c.Ready(2 * time.Second)
	c.Info(bg, "x", nil)
	c.Flush(2 * time.Second)
	if counting.n.Load() != 0 || len(f.at("/v1/logs")) != 1 {
		t.Fatal("the SDK's request went through the app's HTTP client (and would become a span)")
	}
}
