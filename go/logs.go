package fita

// The logs: the item that goes out to /v1/logs, with the user, the variants and the trace of ctx.

import (
	"context"
	"fmt"
	"maps"
	"strings"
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
	if cfg == nil {
		c.early(first(origin, "fita."+strings.ToUpper(level[:1])+level[1:]))
		return
	}
	if levels[level] < cfg.minLevel {
		return
	}
	rc := contextFrom(ctx)
	if rc != nil && !cfg.breadcrumbs.Disabled {
		rc.step(cfg.policy.logStep(level, message, loggerName(origin, fields)))
	}
	keep, summary := c.burst.admit(time.Now(), levels[level] >= levels["warn"])
	c.sayDropped(summary)
	if !keep {
		return
	}
	data := make(map[string]any, len(fields)+10)
	if rc != nil {
		maps.Copy(data, rc.fields)
	}
	maps.Copy(data, fields)
	addContext(ctx, data)
	// one the app named after its ORM stays: it says that the message is a query
	if name, _ := data["logger"].(string); origin != "" && !isQueryLogger(name) {
		data["logger"] = origin
	}
	c.sendLog(cfg, level, message, data, when)
}

// loggerName is the name that says whether the text is an ORM's query: that of the app's own logger, when it has one.
// In the field logger, which many apps use for something else, only an ORM's counts.
func loggerName(origin string, fields map[string]any) string {
	for _, field := range []string{"zap.logger", "logger"} {
		if name, ok := fields[field].(string); ok && (field != "logger" || origin == "" || isQueryLogger(name)) {
			return name
		}
	}
	return origin
}

// sendLog puts a log in the queue, with what every one has.
func (c *Client) sendLog(cfg *config, level, message string, data map[string]any, when time.Time) {
	data["service"], data["env"] = cfg.service, cfg.env
	if cfg.release != "" {
		data["release"] = cfg.release
	}
	if when.IsZero() {
		when = time.Now()
	}
	data["dt"] = nowISO(when)
	data["level"] = level
	data["message"] = message
	c.enqueue("logs", "log", data, levels[level], itemJSON)
}

// sayDropped sends the SDK's own log with how many the burst cap dropped, which does not count against it.
func (c *Client) sayDropped(n int) {
	cfg := c.cfg.Load()
	if n == 0 || cfg == nil {
		return
	}
	message := fmt.Sprintf("fita: %d logs dropped by the burst cap", n)
	c.warn("burst", message+" (Options.Burst). The ones over it do not reach Fita.")
	c.sendLog(cfg, "warn", message, map[string]any{"fita.dropped": n}, time.Time{})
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
