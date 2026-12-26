package tracing

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"

	sdktrace "go.opentelemetry.io/otel/sdk/trace"

	"fita.sh/go/internal/bridge"
)

// Two files of the app that each add Fita's processor: every span ends once in each.
func TestTheProcessorAddedTwiceSendsEachSpanOnce(t *testing.T) {
	in := newIngest(t)
	c := client(t, in)
	tp := sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(SpanProcessor()), sdktrace.WithSpanProcessor(SpanProcessor()))
	ctx, root := tp.Tracer("app").Start(context.Background(), "GET /orders/{id}")
	_, inner := tp.Tracer("app").Start(ctx, "inner")
	inner.End()
	root.End()
	_ = tp.Shutdown(context.Background())
	c.Flush(3 * time.Second)
	spans, _ := in.spans(t)
	var names []string
	for _, s := range spans {
		names = append(names, s.Name)
	}
	slices.Sort(names)
	if strings.Join(names, ", ") != "GET /orders/{id}, inner" {
		t.Fatalf("the spans: %v", names)
	}
}

func TestTheSpansThatEndedLeaveMemory(t *testing.T) {
	var e endedSpans
	tp := sdktrace.NewTracerProvider()
	for range maxEnded + 10 {
		_, s := tp.Tracer("app").Start(context.Background(), "x")
		if !e.first(s.SpanContext()) || e.first(s.SpanContext()) {
			t.Fatal("the first and the second time")
		}
	}
	if len(e.seen) > maxEnded {
		t.Fatalf("%d spans kept", len(e.seen))
	}
}

// An instrumentation of the app writes the error by itself (RecordError), and the SDK writes another.
func TestTheValuesOfARowNeverGoInASpan(t *testing.T) {
	in := newIngest(t)
	c := client(t, in)
	tp := provided(t)
	err := errors.New("duplicate key\nDETAIL:  Key (email)=(ana@example.com) already exists.")
	for _, record := range []func(context.Context){
		func(ctx context.Context) { c.CaptureError(ctx, err, nil) },
		func(ctx context.Context) {
			_, s := bridge.CurrentSpans().Start(ctx, "inner", bridge.KindInternal, nil)
			s.RecordError(err)
			s.End()
		},
	} {
		ctx, s := tp.Tracer("app").Start(context.Background(), "root")
		record(ctx)
		s.RecordError(err)
		s.SetStatus(1, err.Error())
		s.End()
	}
	_ = tp.Shutdown(context.Background())
	c.Flush(3 * time.Second)
	spans, bodies := in.spans(t)
	all := strings.Join(bodies, "")
	if len(spans) != 3 || strings.Contains(all, "ana@example.com") || strings.Count(all, `"stringValue":"*errors.errorString"`) < 4 {
		t.Fatalf("%d spans: %s", len(spans), all)
	}
	for _, s := range spans {
		if s.Status.Message != "duplicate key" {
			t.Errorf("the status of %s: %q", s.Name, s.Status.Message)
		}
	}
}
