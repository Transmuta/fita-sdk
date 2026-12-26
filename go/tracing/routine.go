package tracing

// The requests nobody is behind (a health probe, the metrics scrape, a static file) do not become a trace, and
// neither does what they start: the ping to the database, the call to another service. Which ones they are, the main
// package says (fita.Init). The decision is the request span's, taken when it starts, and follows its descendants by
// span id, never by the trace id: a later request that brings the same trace id from outside is traced as usual.

import (
	"go.opentelemetry.io/otel/attribute"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"

	"fita.sh/go/internal/bridge"
)

// maxSkipped is how many spans of these requests are remembered in each half. A span can start after the request that
// left it running ended, and so they leave by age.
const maxSkipped = 20000

// skipped are the spans left out, in two halves: with the new one full, the old one goes away.
type skipped struct{ now, before map[trace.SpanID]struct{} }

func (s *skipped) add(id trace.SpanID) {
	if s.now == nil || len(s.now) >= maxSkipped {
		s.before, s.now = s.now, map[trace.SpanID]struct{}{}
	}
	s.now[id] = struct{}{}
}

func (s *skipped) has(id trace.SpanID) bool {
	_, now := s.now[id]
	_, before := s.before[id]
	return now || before
}

// textOf is the first of these attributes that is there: OpenTelemetry changed the names, and an app's
// instrumentation may still use the older ones.
func textOf(attributes []attribute.KeyValue, names ...attribute.Key) string {
	for _, name := range names {
		for _, kv := range attributes {
			if kv.Key == name {
				return kv.Value.AsString()
			}
		}
	}
	return ""
}

// isRoutine says whether a request that arrives is one of those.
func isRoutine(kind trace.SpanKind, attributes []attribute.KeyValue) bool {
	if kind != trace.SpanKindServer {
		return false
	}
	requests, ok := bridge.CurrentSink().(bridge.Requests)
	return ok && requests.Skips(textOf(attributes, "http.request.method", "http.method"), textOf(attributes, "url.path", "http.target"))
}

// leftOut says whether this span was left out when it started.
func (p *processor) leftOut(id trace.SpanID) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.skipped.has(id)
}

// leaves says whether the span that starts is left out, and remembers it. With the processor's lock.
func (p *processor) leaves(s sdktrace.ReadWriteSpan) bool {
	parent := s.Parent()
	child := parent.IsValid() && !parent.IsRemote()
	if (child && p.skipped.has(parent.SpanID())) || (!child && isRoutine(s.SpanKind(), s.Attributes())) {
		p.skipped.add(s.SpanContext().SpanID())
		return true
	}
	return false
}
