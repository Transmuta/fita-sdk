package fita

// The link with the tracing package (fita.sh/go/tracing), which is another module: the two meet in
// internal/bridge, without this one importing OpenTelemetry. Without traces, nothing here does anything.

import (
	"context"

	"fita.sh/go/internal/bridge"
)

// traced calls the tracing package without ever letting one of its defects reach the app.
func traced(fn func(t bridge.Tracing)) {
	t := bridge.CurrentTracing()
	if t == nil {
		return
	}
	defer func() { _ = recover() }()
	fn(t)
}

// currentSpan is the active span in ctx, for the log and the error to carry the trace_id.
func currentSpan(ctx context.Context) (traceID, spanID string, ok bool) {
	traced(func(t bridge.Tracing) { traceID, spanID, ok = t.Current(ctx) })
	return
}

// clientSink is the delivery point of the traces: tracing converts the spans and sends them through here, with
// the same key, the same redaction and the same queue.
type clientSink struct {
	c   *Client
	cfg *config
}

// SendSpans puts a resourceSpans, already in JSON and redacted, in the traces queue.
func (s *clientSink) SendSpans(resourceSpans []byte) {
	if s.c.closed.Load() {
		return
	}
	if s.cfg.dryRun {
		s.c.print("(development, not sent) trace")
		return
	}
	_ = s.c.lanes["traces"].push(resourceSpans, 1)
}

// Clean passes a span's attributes through the app's redaction.
func (s *clientSink) Clean(attributes map[string]any) map[string]any {
	out, _ := redact(attributes, s.cfg.policy).(map[string]any)
	return out
}

// Resource gives the service, the environment and the version.
func (s *clientSink) Resource() (service, env, release string) {
	return s.cfg.service, s.cfg.env, s.cfg.release
}

// SampleRate is the sampling of fita.Init; ok false when there is none.
func (s *clientSink) SampleRate() (rate float64, ok bool) {
	return s.cfg.sampleRate, s.cfg.sampleSet
}
