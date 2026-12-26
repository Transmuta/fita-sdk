package fita

// The link with log/slog: what the app already writes through slog also goes to Fita, and the app's handler
// keeps writing as before.

import (
	"bytes"
	"context"
	"log"
	"log/slog"
	"maps"
	"reflect"
	"strings"
)

type groupedAttrs struct {
	groups []string
	attrs  []slog.Attr
}

type slogHandler struct {
	c      *Client
	next   slog.Handler
	pre    []groupedAttrs
	groups []string
	// tee: each side with its own level (Logger). Without it, next's level applies (SlogHandler).
	tee bool
}

// SlogHandler of the client: the same as fita.SlogHandler.
func (c *Client) SlogHandler(next slog.Handler) slog.Handler {
	return &slogHandler{c: c, next: next}
}

// Logger of the client: the same as fita.Logger.
func (c *Client) Logger() *slog.Logger {
	current := slog.Default().Handler()
	if h, ok := current.(*slogHandler); ok && h.c == c {
		return slog.Default()
	}
	next := current
	if isDefaultHandler(current) {
		// slog's built-in handler writes through the log package, and slog.SetDefault makes the log package
		// write through the new handler: wrapping the built-in one deadlocks the process on the first line. In
		// its place goes an equal one (LEVEL message key=value), with the destination, prefix and time format
		// the log package has now.
		next = &consoleHandler{out: log.New(log.Writer(), log.Prefix(), log.Flags())}
	}
	return slog.New(&slogHandler{c: c, next: next, tee: true})
}

// isDefaultHandler says whether h is the handler slog has before anyone calls SetDefault.
func isDefaultHandler(h slog.Handler) bool {
	t := reflect.TypeOf(h)
	return t != nil && t.String() == "*slog.defaultHandler"
}

func (h *slogHandler) fitaEnabled(level slog.Level) bool {
	if h.c == nil {
		return false
	}
	cfg := h.c.cfg.Load()
	return cfg != nil && levels[slogLevel(level)] >= cfg.minLevel
}

func (h *slogHandler) Enabled(ctx context.Context, level slog.Level) bool {
	if h.next == nil {
		return h.fitaEnabled(level)
	}
	if h.tee {
		return h.fitaEnabled(level) || h.next.Enabled(ctx, level)
	}
	return h.next.Enabled(ctx, level)
}

func slogLevel(level slog.Level) string {
	switch {
	case level >= slog.LevelError:
		return "error"
	case level >= slog.LevelWarn:
		return "warn"
	case level >= slog.LevelInfo:
		return "info"
	}
	return "debug"
}

func (h *slogHandler) Handle(ctx context.Context, r slog.Record) error {
	if !h.tee || h.fitaEnabled(r.Level) {
		h.send(ctx, r)
	}
	if h.next != nil && (!h.tee || h.next.Enabled(ctx, r.Level)) {
		return h.next.Handle(ctx, r)
	}
	return nil
}

func (h *slogHandler) send(ctx context.Context, r slog.Record) {
	c := h.c
	if c == nil || c.cfg.Load() == nil {
		return
	}
	defer c.guard("slog")
	fields := map[string]any{}
	for _, p := range h.pre {
		target := nest(fields, p.groups)
		for _, a := range p.attrs {
			addAttr(target, a)
		}
	}
	target := nest(fields, h.groups)
	r.Attrs(func(a slog.Attr) bool {
		addAttr(target, a)
		return true
	})
	level, message := slogLevel(r.Level), r.Message
	// what comes from the log package may be a line another logger wrote as JSON
	if line, ok := readLogLine(message, level); ok {
		level, message = line.level, line.message
		maps.Copy(line.fields, fields)
		fields = line.fields
	}
	c.log(orBackground(ctx), level, message, fields, "slog", r.Time)
}

func nest(fields map[string]any, groups []string) map[string]any {
	target := fields
	for _, g := range groups {
		inner, ok := target[g].(map[string]any)
		if !ok {
			inner = map[string]any{}
			target[g] = inner
		}
		target = inner
	}
	return target
}

func addAttr(target map[string]any, a slog.Attr) {
	v := a.Value.Resolve()
	if v.Kind() == slog.KindGroup {
		attrs := v.Group()
		if len(attrs) == 0 {
			return
		}
		inner := target
		if a.Key != "" {
			inner = nest(target, []string{a.Key})
		}
		for _, ga := range attrs {
			addAttr(inner, ga)
		}
		return
	}
	if a.Key == "" {
		return
	}
	target[a.Key] = v.Any()
}

func (h *slogHandler) WithAttrs(attrs []slog.Attr) slog.Handler {
	if len(attrs) == 0 {
		return h
	}
	out := *h
	if h.next != nil {
		out.next = h.next.WithAttrs(attrs)
	}
	out.pre = append(append([]groupedAttrs{}, h.pre...), groupedAttrs{groups: h.groups, attrs: attrs})
	return &out
}

func (h *slogHandler) WithGroup(name string) slog.Handler {
	if name == "" {
		return h
	}
	out := *h
	if h.next != nil {
		out.next = h.next.WithGroup(name)
	}
	out.groups = append(append([]string{}, h.groups...), name)
	return &out
}

// consoleHandler writes like slog's built-in handler ("INFO message key=value"), on a log.Logger of its
// own: after slog.SetDefault, the log package starts writing through slog.
type consoleHandler struct {
	out *log.Logger
	ops []func(slog.Handler) slog.Handler
}

func (h *consoleHandler) Enabled(_ context.Context, level slog.Level) bool {
	return level >= slog.LevelInfo
}

func (h *consoleHandler) Handle(ctx context.Context, r slog.Record) error {
	var buf bytes.Buffer
	var text slog.Handler = slog.NewTextHandler(&buf, &slog.HandlerOptions{
		Level: slog.LevelDebug,
		ReplaceAttr: func(groups []string, a slog.Attr) slog.Attr {
			if len(groups) == 0 && (a.Key == slog.TimeKey || a.Key == slog.LevelKey || a.Key == slog.MessageKey) {
				return slog.Attr{}
			}
			return a
		},
	})
	for _, op := range h.ops {
		text = op(text)
	}
	line := r.Level.String() + " " + r.Message
	clean := r.Clone()
	clean.Message = ""
	if err := text.Handle(ctx, clean); err == nil {
		if attrs := strings.TrimSpace(buf.String()); attrs != "" {
			line += " " + attrs
		}
	}
	return h.out.Output(0, line)
}

func (h *consoleHandler) WithAttrs(attrs []slog.Attr) slog.Handler {
	out := *h
	out.ops = append(append([]func(slog.Handler) slog.Handler{}, h.ops...), func(t slog.Handler) slog.Handler { return t.WithAttrs(attrs) })
	return &out
}

func (h *consoleHandler) WithGroup(name string) slog.Handler {
	out := *h
	out.ops = append(append([]func(slog.Handler) slog.Handler{}, h.ops...), func(t slog.Handler) slog.Handler { return t.WithGroup(name) })
	return &out
}
