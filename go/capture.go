package fita

// An error on its way to Errors: the app's CaptureError, the panic that Recover and the middlewares catch, and
// the event both of them build. The chain of causes is in errors.go, and the stack in stack.go.

import (
	"context"
	"fmt"
	"maps"
	"runtime"
	"time"

	"fita.sh/go/internal/bridge"
)

// exception is an error as the SDK caught it.
type exception struct {
	err       error
	typeName  string // the type of a panic value that was not an error
	frames    []map[string]any
	handled   bool   // false: nobody handled it (a panic, the error the framework turned into a 5xx)
	mechanism string // where it came from: generic, panic, http, gin, echo
}

// CaptureError sends an error to Errors, with the errors.Unwrap chain and the caller's stack.
// It returns the event id (the same one Fita shows), or "".
func (c *Client) CaptureError(ctx context.Context, err error, fields Fields) (id string) {
	if c == nil || err == nil {
		return ""
	}
	defer c.guard("CaptureError")
	return c.capture(orBackground(ctx), exception{err: err, frames: stackFrames(false), handled: true, mechanism: "generic"}, fields)
}

// capturePanic sends the panic that is taking the goroutine down, only once per request. It must be
// called from inside the defer that caught it: the stack of where it happened is still there.
func (c *Client) capturePanic(ctx context.Context, v any, mechanism string) {
	defer c.guard("panic")
	// the panic that fita.Recover already sent and threw again, or that the inner middleware already sent
	if repanicked(v) || !scopeFrom(ctx).markPanicked() {
		return
	}
	e := exception{frames: stackFrames(true), handled: false, mechanism: mechanism}
	if err, ok := v.(error); ok {
		e.err = err
	} else {
		e.err, e.typeName = panicError{c.panicText(v)}, "panic"
	}
	c.capture(orBackground(ctx), e, nil)
}

// panicError makes an error out of a panic value that was not one.
type panicError struct{ text string }

func (p panicError) Error() string { return p.text }

// panicText is the text of a panic value. An object goes as JSON, already redacted by its field names: the %v of a
// struct only has the values ("{ana s3cret}"), and in plain text there is no way to tell which one is the password.
func (c *Client) panicText(v any) string {
	if err, ok := v.(error); ok {
		return errorText(err)
	}
	p := makePolicy(RedactOptions{})
	if cfg := c.cfg.Load(); cfg != nil {
		p = cfg.policy
	}
	clean := redact(v, p)
	switch clean.(type) {
	case map[string]any, []any:
		if out, err := dumps(clean); err == nil {
			return string(out)
		}
	}
	return fmt.Sprint(clean)
}

// capture sends the error and returns the event id, or "" when the SDK is off.
func (c *Client) capture(ctx context.Context, e exception, fields Fields) string {
	cfg := c.cfg.Load()
	if cfg == nil || e.err == nil {
		return ""
	}
	s := scopeFrom(ctx)
	// the same error, in the same request, goes only once: the id is the first one's
	if id, sent := s.alreadySent(e.err); sent {
		return id
	}
	id := eventID()
	s.markSent(e.err, id)
	event := errorEvent(ctx, cfg, e, fields)
	event["event_id"] = id
	traced(func(t bridge.Tracing) { t.OnError(ctx, e.err) })
	c.enqueue("errors", "error", event, 3, func(d map[string]any) ([]byte, error) {
		// the id the app received is the one Fita shows, even if BeforeSend removes it
		d["event_id"] = id
		return envelope(d, sdkInfo)
	})
	return id
}

// errorEvent is the event in Sentry's format, still without the event_id.
func errorEvent(ctx context.Context, cfg *config, e exception, fields Fields) map[string]any {
	values := exceptionValues(e.err, e.frames)
	if len(values) > 0 {
		last := values[len(values)-1]
		if e.typeName != "" {
			last["type"] = e.typeName
			delete(last, "module")
		}
		last["mechanism"] = map[string]any{"type": e.mechanism, "handled": e.handled}
	}
	s := scopeFrom(ctx)
	tags := map[string]any{"service": cfg.service}
	for name, variant := range s.variants() {
		tags["flag."+name] = variant
	}
	extra := map[string]any{}
	maps.Copy(extra, fields)
	contexts := map[string]any{
		"runtime": map[string]any{"name": "go", "version": runtime.Version()},
		"os":      map[string]any{"name": runtime.GOOS},
	}
	if traceID, spanID, ok := currentSpan(ctx); ok {
		contexts["trace"] = map[string]any{"trace_id": traceID, "span_id": spanID}
	}
	event := map[string]any{
		"timestamp":   float64(time.Now().UnixMicro()) / 1e6,
		"platform":    "go",
		"level":       "error",
		"environment": cfg.env,
		"server_name": cfg.serverName,
		"exception":   map[string]any{"values": values},
		"tags":        tags,
		"extra":       extra,
		"contexts":    contexts,
		"sdk":         sdkInfo,
	}
	if cfg.release != "" {
		event["release"] = cfg.release
	}
	if id, email := s.person(); id != "" {
		user := map[string]any{"id": id}
		if email != "" {
			user["email"] = email
		}
		event["user"] = user
	}
	return event
}
