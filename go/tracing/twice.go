package tracing

import (
	"sync"

	"go.opentelemetry.io/otel/trace"
)

// alreadyEnded are the last spans that ended. With Fita's processor added twice to the same TracerProvider (a tracing.Start and
// a SpanProcessor, in two files of the app), each span ends once in each, and only the first one sends it.
var alreadyEnded endedSpans

const maxEnded = 4096

type endedSpans struct {
	mu   sync.Mutex
	seen map[spanKey]bool
	ring [maxEnded]spanKey
	next int
}

type spanKey struct {
	trace trace.TraceID
	span  trace.SpanID
}

// first says whether this span had not ended yet in another processor.
func (e *endedSpans) first(sc trace.SpanContext) bool {
	key := spanKey{sc.TraceID(), sc.SpanID()}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.seen[key] {
		return false
	}
	if e.seen == nil {
		e.seen = make(map[spanKey]bool, maxEnded)
	}
	delete(e.seen, e.ring[e.next])
	e.ring[e.next], e.seen[key] = key, true
	e.next = (e.next + 1) % maxEnded
	return true
}
