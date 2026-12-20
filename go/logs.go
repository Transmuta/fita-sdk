package fita

// The logs: the item that goes out to /v1/logs, with the user, the variants and the trace of ctx.

import (
	"context"
	"maps"
	"time"
)

// Debug sends a log at the debug level.
func (c *Client) Debug(ctx context.Context, message string, fields Fields) {
	c.logPublic(ctx, "debug", message, fields)
}

// Info sends a log at the info level.
func (c *Client) Info(ctx context.Context, message string, fields Fields) {
	c.logPublic(ctx, "info", message, fields)
}

// Warn sends a log at the warn level.
func (c *Client) Warn(ctx context.Context, message string, fields Fields) {
	c.logPublic(ctx, "warn", message, fields)
}

// Error sends a log at the error level. To send an error to Errors, use CaptureError.
func (c *Client) Error(ctx context.Context, message string, fields Fields) {
	c.logPublic(ctx, "error", message, fields)
}

func (c *Client) logPublic(ctx context.Context, level, message string, fields Fields) {
	if c == nil {
		return
	}
	defer c.guard(level)
	c.log(orBackground(ctx), level, message, fields, "", time.Time{})
}

// log puts a log in the queue. A name the SDK uses (service, level, message...) wins over the app's field with the
// same name. origin is the library it came from (slog, zap, zerolog), and when, the time of the record (zero: now).
func (c *Client) log(ctx context.Context, level, message string, fields Fields, origin string, when time.Time) {
	cfg := c.cfg.Load()
	if cfg == nil || levels[level] < cfg.minLevel {
		return
	}
	data := make(map[string]any, len(fields)+10)
	maps.Copy(data, fields)
	data["service"], data["env"] = cfg.service, cfg.env
	if cfg.release != "" {
		data["release"] = cfg.release
	}
	addContext(ctx, data)
	if when.IsZero() {
		when = time.Now()
	}
	data["dt"] = nowISO(when)
	data["level"] = level
	data["message"] = message
	if origin != "" {
		data["logger"] = origin
	}
	c.enqueue("logs", "log", data, levels[level], itemJSON)
}

// addContext puts in a log what ctx knows: user_id, flag.<name>, trace_id and span_id.
func addContext(ctx context.Context, data map[string]any) {
	s := scopeFrom(ctx)
	if id, _ := s.person(); id != "" {
		data["user_id"] = id
	}
	for name, variant := range s.variants() {
		data["flag."+name] = variant
	}
	if traceID, spanID, ok := currentSpan(ctx); ok {
		data["trace_id"], data["span_id"] = traceID, spanID
	}
}
