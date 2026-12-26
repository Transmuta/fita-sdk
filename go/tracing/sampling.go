package tracing

// Fita's sampling: the sampled fraction and the whole trace of every request with an error, always.
//
// Sampling alone would throw the trace away before knowing whether there was an error. So every span is
// recorded: Start's sampler only marks the sampled ones (and the traceparent goes with the mark), and the
// processor sends a span of a sampled trace the moment it ends. The spans of an unsampled trace stay here: if
// any had an error, the trace goes whole (what was waiting and what is still to end); if the root of this
// process (the span without a parent, or with its parent in another service) ends with no error at all, the
// trace leaves memory without going.
//
// The sampling goes by the trace_id (the last 52 bits), and not by a random number: every service with the
// same fraction decides the same for the same trace. The child of a span of this process follows its parent;
// the sampled mark of a traceparent from outside does not decide (the browser and the phone send them all
// marked). The processor decides by the same threshold, and not by the mark: with the app's TracerProvider,
// the sampler is the app's, and Fita's fraction applies all the same.
//
// An error is the Error status, the error.type attribute, the exception event or a server span with an HTTP
// status of 500 or above. The first span with an error decides the trace: what was waiting goes out right away.
//
// There are caps, so that memory does not grow: 1,000 spans per trace, 1,000 traces waiting, 50,000 spans kept
// in total and 60 s of waiting. Past one of them, the trace decides by what it has seen (a waiting trace has
// had no error yet: it is left out) and the SDK warns once per cap. The decision of the last 10,000 traces is
// remembered, for a span that ends after the root. The rule and the caps are the same in every language
// (docs/new-language.md, in fita-sdk).

import (
	"encoding/binary"
	"fmt"
	"slices"
	"strconv"
	"time"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"
)

const maxDecided = 10000

// limits are the caps of the waiting. The tests lower them.
type limits struct {
	spansPerTrace int           // spans kept from one trace
	traces        int           // traces waiting for the end
	held          int           // spans kept in total, from every waiting trace
	wait          time.Duration // how long a trace waits for the root
}

var defaultLimits = limits{spansPerTrace: 1000, traces: 1000, held: 50000, wait: 60 * time.Second}

// pendingTrace is an unsampled trace that has had no error yet, waiting for the root.
type pendingTrace struct {
	id    trace.TraceID
	spans []sdktrace.ReadOnlySpan
	err   bool
	since time.Time
}

// tail keeps the waiting traces and the last decisions. All of it under the processor's lock.
type tail struct {
	limits  limits
	pending map[trace.TraceID]*pendingTrace
	order   []trace.TraceID // from the one waiting longest to the newest, with the already decided in between
	held    int             // spans kept in total
	decided map[trace.TraceID]bool
	// the order of the remembered decisions, as a ring: the oldest goes when it passes 10,000
	decidedOrder []trace.TraceID
	decidedNext  int
	warned       map[string]bool // the caps that were already warned about
}

func (t *tail) init() {
	*t = tail{
		limits:  defaultLimits,
		pending: map[trace.TraceID]*pendingTrace{},
		decided: map[trace.TraceID]bool{},
		warned:  map[string]bool{},
	}
}

// sampled is the sampling by trace_id (contract/traces.json): the last 13 hexadecimal digits (52 bits)
// become the number n, and the trace is sampled if n < fraction × 2^52. n fits exactly in a float64.
func sampled(id trace.TraceID, rate float64) bool {
	if rate >= 1 {
		return true
	}
	if !(rate > 0) {
		return false
	}
	n := binary.BigEndian.Uint64(id[8:16]) & (1<<52 - 1)
	return float64(n) < rate*(1<<52)
}

// sampler is Start's sampler: it records every span and only decides the sampled mark. The child of a span
// of this process follows its parent; without a parent, or with one from outside (the traceparent), the
// sampling goes by the trace_id.
type sampler struct{ rate func() float64 }

func (s sampler) ShouldSample(p sdktrace.SamplingParameters) sdktrace.SamplingResult {
	var parent trace.SpanContext
	if p.ParentContext != nil {
		parent = trace.SpanContextFromContext(p.ParentContext)
	}
	var keep bool
	if parent.IsValid() && !parent.IsRemote() {
		keep = parent.IsSampled()
	} else if isRoutine(p.Kind, p.Attributes) {
		keep = false // and so whoever this request calls does not keep it either
	} else {
		keep = sampled(p.TraceID, s.rate())
	}
	decision := sdktrace.RecordOnly
	if keep {
		decision = sdktrace.RecordAndSample
	}
	return sdktrace.SamplingResult{Decision: decision, Tracestate: parent.TraceState()}
}

func (sampler) Description() string { return "FitaSampler" }

// failed says whether the span had an error: the status, error.type, the exception event or a server 5xx.
// A client span with a 5xx only counts with the error status.
func failed(s sdktrace.ReadOnlySpan) bool {
	if s.Status().Code == codes.Error {
		return true
	}
	var status, legacy attribute.Value
	for _, a := range s.Attributes() {
		switch a.Key {
		case "error.type":
			return true
		case "http.response.status_code":
			status = a.Value
		case "http.status_code":
			legacy = a.Value
		}
	}
	for _, e := range s.Events() {
		if e.Name == "exception" {
			return true
		}
	}
	if s.SpanKind() != trace.SpanKindServer {
		return false
	}
	if status.Type() == attribute.EMPTY {
		status = legacy
	}
	return httpStatus(status) >= 500
}

// httpStatus is the HTTP code, which each instrumentation records with a different type; 0 if it is not a number.
func httpStatus(v attribute.Value) float64 {
	switch v.Type() {
	case attribute.INT64:
		return float64(v.AsInt64())
	case attribute.FLOAT64:
		return v.AsFloat64()
	case attribute.STRING:
		if n, err := strconv.ParseFloat(v.AsString(), 64); err == nil {
			return n
		}
	}
	return 0
}

// localRoot says whether the span is the root of the trace in this process.
func localRoot(s sdktrace.ReadOnlySpan) bool {
	parent := s.Parent()
	return !parent.IsValid() || parent.IsRemote()
}

// warnOnce returns the warning about a cap the first time, and "" afterwards.
func (t *tail) warnOnce(topic, message string) string {
	if t.warned[topic] {
		return ""
	}
	t.warned[topic] = true
	return message
}

// remember keeps the decision of a trace, for a span that is still to end.
func (t *tail) remember(id trace.TraceID, keep bool) {
	if _, known := t.decided[id]; !known {
		if len(t.decidedOrder) < maxDecided {
			t.decidedOrder = append(t.decidedOrder, id)
		} else {
			delete(t.decided, t.decidedOrder[t.decidedNext])
			t.decidedOrder[t.decidedNext] = id
			t.decidedNext = (t.decidedNext + 1) % maxDecided
		}
	}
	t.decided[id] = keep
}

// decide takes the trace out of the waiting and returns its spans, if they go: those that had an error, and those
// that were sampled (with the fraction that went up while the trace waited).
func (t *tail) decide(pt *pendingTrace, rate float64) []sdktrace.ReadOnlySpan {
	delete(t.pending, pt.id)
	t.held -= len(pt.spans)
	keep := pt.err || sampled(pt.id, rate)
	t.remember(pt.id, keep)
	if keep {
		return pt.spans
	}
	return nil
}

// oldest returns the trace that has waited longest, removing the already decided ones from the front of the order.
func (t *tail) oldest() *pendingTrace {
	for len(t.order) > 0 {
		if pt := t.pending[t.order[0]]; pt != nil {
			return pt
		}
		t.order = t.order[1:]
	}
	return nil
}

// add receives the span that ended and returns those that can already go out, and a warning (once per cap).
func (t *tail) add(s sdktrace.ReadOnlySpan, rate float64, now time.Time) (ready []sdktrace.ReadOnlySpan, warning string) {
	ready, warning = t.expire(rate, now)
	id := s.SpanContext().TraceID()
	pt := t.pending[id]
	// a span that ends after the decision follows its trace
	if pt == nil {
		if keep, known := t.decided[id]; known {
			if keep {
				ready = append(ready, s)
			}
			return ready, warning
		}
	}
	// a sampled trace goes out right away
	if sampled(id, rate) {
		if pt != nil {
			ready = append(ready, t.decide(pt, rate)...)
		}
		return append(ready, s), warning
	}
	if pt == nil {
		if len(t.pending) >= t.limits.traces {
			ready = append(ready, t.decide(t.oldest(), rate)...)
			warning = first(warning, t.warnOnce("pending", fmt.Sprintf("more than %s traces waiting for the root: the oldest ones are not sent (they were not sampled and had no error).", thousands(t.limits.traces))))
		}
		pt = t.open(id, now)
	}
	pt.spans = append(pt.spans, s)
	t.held++
	switch {
	case failed(s):
		pt.err = true
		ready = append(ready, t.decide(pt, rate)...)
	case localRoot(s):
		ready = append(ready, t.decide(pt, rate)...)
	case len(pt.spans) > t.limits.spansPerTrace:
		ready = append(ready, t.decide(pt, rate)...)
		warning = first(warning, t.warnOnce("spans", fmt.Sprintf("a trace went past %s spans before the root ended: it is not sent (it was not sampled and had no error).", thousands(t.limits.spansPerTrace))))
	}
	if t.held > t.limits.held {
		for old := t.oldest(); old != nil && t.held > t.limits.held; old = t.oldest() {
			ready = append(ready, t.decide(old, rate)...)
		}
		warning = first(warning, t.warnOnce("held", fmt.Sprintf("more than %s spans kept waiting for their traces to end: the oldest traces are not sent (they were not sampled and had no error).", thousands(t.limits.held))))
	}
	return ready, warning
}

// expire decides the traces that have waited too long.
func (t *tail) expire(rate float64, now time.Time) (ready []sdktrace.ReadOnlySpan, warning string) {
	for old := t.oldest(); old != nil && now.Sub(old.since) >= t.limits.wait; old = t.oldest() {
		ready = append(ready, t.decide(old, rate)...)
		warning = first(warning, t.warnOnce("wait", fmt.Sprintf("a trace went past %d s without the root ending: it is not sent (it was not sampled and had no error).", int(t.limits.wait.Seconds()))))
	}
	return ready, warning
}

// open puts a new trace in the waiting. The order also keeps the already decided ones, which leave when they reach the
// front: with many behind a long trace, it is rebuilt with only the ones still waiting.
func (t *tail) open(id trace.TraceID, now time.Time) *pendingTrace {
	pt := &pendingTrace{id: id, since: now}
	t.pending[id] = pt
	t.order = append(t.order, id)
	if len(t.order) > 2*len(t.pending)+1000 {
		t.order = slices.DeleteFunc(t.order, func(id trace.TraceID) bool { return t.pending[id] == nil })
	}
	return pt
}

// drain decides every waiting trace, in Shutdown: a trace without an error that is still waiting does not go.
func (t *tail) drain(rate float64) []sdktrace.ReadOnlySpan {
	var ready []sdktrace.ReadOnlySpan
	for _, id := range t.order {
		if pt := t.pending[id]; pt != nil {
			ready = append(ready, t.decide(pt, rate)...)
		}
	}
	t.order = nil
	return ready
}

// thousands writes the number with the thousands comma: 50000 is 50,000.
func thousands(n int) string {
	s := strconv.Itoa(n)
	for i := len(s) - 3; i > 0; i -= 3 {
		s = s[:i] + "," + s[i:]
	}
	return s
}

// first is the first warning: a span writes only one.
func first(warning, other string) string {
	if warning != "" {
		return warning
	}
	return other
}
