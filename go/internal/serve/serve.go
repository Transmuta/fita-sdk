// Package serve is the span of an incoming request, the same in fitahttp, fitagin and fitaecho: it
// starts with the caller's traceparent (if the app has no span around it) and ends with the route, the
// response code and the error.
package serve

import (
	"context"
	"net"
	"net/http"

	"fita.sh/go/internal/bridge"
)

// Start starts the request's span, if the traces are on and the app has none around it (otelhttp,
// otelgin). Without a span, it returns nil.
func Start(ctx context.Context, r *http.Request) (out context.Context, span bridge.Span) {
	defer func() {
		if recover() != nil {
			// with a defect in the traces, the request goes on with the ctx it had: a nil ctx would bring down the
			// caller's r.WithContext
			out, span = ctx, nil
		}
	}()
	spans := bridge.CurrentSpans()
	if spans == nil || spans.Active(ctx) {
		return ctx, nil
	}
	scheme := "http"
	if r.TLS != nil {
		scheme = "https"
	}
	attrs := map[string]any{
		"http.request.method": r.Method,
		"url.path":            r.URL.Path,
		"url.scheme":          scheme,
		"server.address":      hostOnly(r.Host),
	}
	if r.URL.RawQuery != "" {
		// the SDK's redaction hides the value of the parameters with a secret's name (token, key, senha...)
		attrs["url.query"] = r.URL.RawQuery
	}
	if ua := r.UserAgent(); ua != "" {
		attrs["user_agent.original"] = ua
	}
	return spans.Start(spans.Extract(ctx, r.Header), r.Method, bridge.KindServer, attrs)
}

// End ends the span with the route (the pattern, like /orders/{id}), the code and the problem (the panic
// message, if there was one). 5xx is an error.
func End(span bridge.Span, method, route string, status int, problem string) {
	if span == nil {
		return
	}
	defer func() { _ = recover() }()
	attrs := map[string]any{}
	if status > 0 {
		attrs["http.response.status_code"] = status
	}
	if route != "" {
		attrs["http.route"] = route
		span.SetName(method + " " + route)
	}
	span.SetAttributes(attrs)
	if status >= 500 {
		if problem == "" {
			problem = http.StatusText(status)
		}
		span.SetError(problem)
	}
	span.End()
}

func hostOnly(hostport string) string {
	if host, _, err := net.SplitHostPort(hostport); err == nil {
		return host
	}
	return hostport
}
