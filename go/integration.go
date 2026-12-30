package fita

// The door for the integrations (internal/hook): fitahttp, fitasql, fitazap, fitazerolog, fitagin and
// fitaecho talk to the default client through here.

import (
	"context"
	"maps"
	"net/http"
	"time"

	"fita.sh/go/internal/hook"
)

func init() {
	hook.Request = func(ctx context.Context) context.Context { return openRequest(orBackground(ctx), &request{}) }
	hook.OpenRequest = func(r *http.Request, route func() string) context.Context {
		return openRequest(r.Context(), newRequestOf(r, route))
	}
	hook.SkipsRequest = func(method, path string) bool {
		cfg := std.cfg.Load()
		return cfg != nil && cfg.skipsRequest(method, path)
	}
	hook.Propagates = func(more []string) func(string) bool {
		own := readTargets("", more, nil, nil)
		return func(address string) bool {
			cfg := std.cfg.Load()
			return isTarget(address, own) || (cfg != nil && isTarget(address, cfg.targets))
		}
	}
	hook.ContextFields = func(ctx context.Context) map[string]any {
		if rc := contextFrom(ctx); rc != nil {
			return maps.Clone(rc.fields)
		}
		return nil
	}
	hook.Logged = func(ctx context.Context, level, message string) {
		if cfg := std.cfg.Load(); cfg != nil && levels[level] >= cfg.minLevel && !cfg.breadcrumbs.Disabled {
			defer std.guard("hook.Logged")
			contextFrom(ctx).step(cfg.policy.logStep(level, message, ""))
		}
	}
	hook.Called = func(ctx context.Context, method, address string, status int) {
		cfg, rc := std.cfg.Load(), contextFrom(ctx)
		if cfg == nil || rc == nil || cfg.breadcrumbs.Disabled {
			return
		}
		defer std.guard("hook.Called")
		if clean := cleanAddress(address, cfg.breadcrumbs.FullPaths); clean != "" {
			rc.step(callStep(method, clean, status))
		}
	}
	hook.Panic = func(ctx context.Context, v any, mechanism string) { std.capturePanic(ctx, v, mechanism) }
	hook.PanicText = func(v any) string { return std.panicText(v) }
	hook.Error = func(ctx context.Context, err error, mechanism string) {
		defer std.guard("hook.Error")
		std.captureUnhandled(ctx, err, mechanism)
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
