package testingest

import (
	"context"
	"fmt"
	"net/http"
	"sync"
	"sync/atomic"

	"fita.sh/go/internal/bridge"
)

// FakeSpans is a fake tracing package, which keeps the spans that were started: the fitahttp and fitasql
// tests check what they would ask of OpenTelemetry without depending on it.
type FakeSpans struct {
	mu    sync.Mutex
	Spans []*FakeSpan
	next  atomic.Int64
}

// FakeSpan is a fake span.
type FakeSpan struct {
	mu         sync.Mutex
	ID         string
	Parent     string
	Name       string
	Kind       bridge.SpanKind
	Attributes map[string]any
	Error      string
	Ended      bool
}

type fakeKey struct{}

// Install puts the fake package in place of the tracing one, and returns the function that removes it.
func (f *FakeSpans) Install() func() {
	previous := bridge.SetTracing(f)
	return func() { bridge.SetTracing(previous) }
}

// Root starts a span in ctx, like the app's otelhttp.
func (f *FakeSpans) Root(ctx context.Context, name string) (context.Context, *FakeSpan) {
	ctx, s := f.Start(ctx, name, bridge.KindServer, nil)
	return ctx, s.(*FakeSpan)
}

// Snapshot copies the spans started so far.
func (f *FakeSpans) Snapshot() []*FakeSpan {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]*FakeSpan(nil), f.Spans...)
}

func (f *FakeSpans) Start(ctx context.Context, name string, kind bridge.SpanKind, attributes map[string]any) (context.Context, bridge.Span) {
	s := &FakeSpan{ID: fmt.Sprint(f.next.Add(1)), Name: name, Kind: kind, Attributes: map[string]any{}}
	if parent, ok := ctx.Value(fakeKey{}).(*FakeSpan); ok {
		s.Parent = parent.ID
	}
	if remote, ok := ctx.Value(remoteKey{}).(string); ok && s.Parent == "" {
		s.Parent = remote
	}
	for k, v := range attributes {
		s.Attributes[k] = v
	}
	f.mu.Lock()
	f.Spans = append(f.Spans, s)
	f.mu.Unlock()
	return context.WithValue(ctx, fakeKey{}, s), s
}

func (f *FakeSpans) Active(ctx context.Context) bool {
	_, ok := ctx.Value(fakeKey{}).(*FakeSpan)
	return ok
}

type remoteKey struct{}

// Extract reads the fake traceparent: the parent's id in the x-fake-parent header.
func (f *FakeSpans) Extract(ctx context.Context, header http.Header) context.Context {
	if p := header.Get("x-fake-parent"); p != "" {
		return context.WithValue(ctx, remoteKey{}, p)
	}
	return ctx
}

func (f *FakeSpans) Inject(ctx context.Context, header http.Header) {
	if s, ok := ctx.Value(fakeKey{}).(*FakeSpan); ok {
		header.Set("traceparent", "00-fake-"+s.ID+"-01")
	}
}

func (f *FakeSpans) Current(ctx context.Context) (string, string, bool) {
	if s, ok := ctx.Value(fakeKey{}).(*FakeSpan); ok {
		return fmt.Sprintf("%032s", "1"), fmt.Sprintf("%016s", s.ID), true
	}
	return "", "", false
}
func (f *FakeSpans) OnFlag(context.Context, string, string) {}
func (f *FakeSpans) OnUser(context.Context, string)         {}
func (f *FakeSpans) OnError(ctx context.Context, err error) {
	if s, ok := ctx.Value(fakeKey{}).(*FakeSpan); ok {
		s.RecordError(err)
	}
}
func (f *FakeSpans) Flush() {}

func (s *FakeSpan) SetAttributes(attributes map[string]any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for k, v := range attributes {
		s.Attributes[k] = v
	}
}
func (s *FakeSpan) SetName(name string) {
	s.mu.Lock()
	s.Name = name
	s.mu.Unlock()
}
func (s *FakeSpan) SetError(message string) {
	s.mu.Lock()
	s.Error = message
	s.mu.Unlock()
}
func (s *FakeSpan) RecordError(err error) { s.SetError(err.Error()) }
func (s *FakeSpan) End() {
	s.mu.Lock()
	s.Ended = true
	s.mu.Unlock()
}

// SpanView is the copy of a fake span.
type SpanView struct {
	ID, Parent, Name, Error string
	Kind                    bridge.SpanKind
	Attributes              map[string]any
	Ended                   bool
}

// Get copies the span, under the lock.
func (s *FakeSpan) Get() SpanView {
	s.mu.Lock()
	defer s.mu.Unlock()
	attrs := map[string]any{}
	for k, v := range s.Attributes {
		attrs[k] = v
	}
	return SpanView{ID: s.ID, Parent: s.Parent, Name: s.Name, Kind: s.Kind, Attributes: attrs, Error: s.Error, Ended: s.Ended}
}
