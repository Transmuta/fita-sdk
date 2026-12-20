package fita

// The door for the integrations (internal/hook): fitahttp, fitasql, fitazap, fitazerolog, fitagin and
// fitaecho talk to the default client through here.

import (
	"context"
	"time"

	"fita.sh/go/internal/hook"
)

func init() {
	hook.Request = func(ctx context.Context) context.Context { return withRequestScope(orBackground(ctx)) }
	hook.Panic = func(ctx context.Context, v any, mechanism string) { std.capturePanic(ctx, v, mechanism) }
	hook.PanicText = func(v any) string { return std.panicText(v) }
	hook.Error = func(ctx context.Context, err error, mechanism string) {
		if err == nil {
			return
		}
		defer std.guard("hook.Error")
		// no stack: the error came back from the handler, and the stack of this moment would be the framework's,
		// not the one of where the error was born
		std.capture(orBackground(ctx), exception{err: err, handled: false, mechanism: mechanism}, nil)
	}
	hook.Log = func(ctx context.Context, level, message string, fields map[string]any, origin string, when time.Time) {
		defer std.guard(origin)
		std.log(orBackground(ctx), level, message, fields, origin, when)
	}
	hook.LogEnabled = func(level string) bool {
		cfg := std.cfg.Load()
		l, ok := levels[level]
		return cfg != nil && ok && l >= cfg.minLevel
	}
	hook.Fields = func(ctx context.Context) map[string]any {
		if std.cfg.Load() == nil {
			return nil
		}
		out := map[string]any{}
		addContext(orBackground(ctx), out)
		return out
	}
	// whoever calls through here (zerolog's Fatal) is about to end the process
	hook.Flush = func(timeout time.Duration) bool { return std.flush(timeout, true) }
	hook.MeasuresRequests = std.measuresRequests
	hook.RequestDuration = std.recordRequest
}
