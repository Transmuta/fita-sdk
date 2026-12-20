package fitahttp_test

import (
	"context"
	"net/http"
	"testing"

	"fita.sh/go/fitahttp"
	"fita.sh/go/internal/bridge"
	"fita.sh/go/internal/testingest"
)

// brokenSpans is a tracing package with a defect: it breaks when reading the caller and when starting a span.
type brokenSpans struct{ testingest.FakeSpans }

func (*brokenSpans) Active(context.Context) bool { return false }
func (*brokenSpans) Extract(context.Context, http.Header) context.Context {
	panic("the tracing package broke")
}

// brokenClientSpans breaks when starting the span of an outgoing call.
type brokenClientSpans struct{ testingest.FakeSpans }

func (*brokenClientSpans) Start(context.Context, string, bridge.SpanKind, map[string]any) (context.Context, bridge.Span) {
	panic("the tracing package broke")
}

func TestADefectInTheTracingPackageDoesNotReachTheRequest(t *testing.T) {
	previous := bridge.SetTracing(&brokenSpans{})
	t.Cleanup(func() { bridge.SetTracing(previous) })
	srv, _ := serve(t, fitahttp.Handler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	})))
	if status, err := get(t, srv.URL); err != nil || status != http.StatusNoContent {
		t.Fatalf("the app's handler should have answered 204: %d %v", status, err)
	}
	if sent := errorsSent(t); len(sent) != 0 {
		t.Fatalf("the SDK's defect is not one of the app's errors: %v", sent)
	}
}
