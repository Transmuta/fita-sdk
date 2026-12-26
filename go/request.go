package fita

// What goes with everything inside a request besides the user: the fields of WithFields, the steps that led to an error
// (trail.go) and the request itself. It travels in the context.Context, next to the user (scope.go).

import (
	"context"
	"maps"
	"net/http"
	"sync"
)

type contextKey struct{}

// requestContext is opened by the middlewares, by WrapHandler and by the WithUser or WithFields outside a request (a
// job). It does not change once created: a WithFields inside creates another one, with the same steps and request.
type requestContext struct {
	fields  Fields
	trail   *trail
	request *request // nil outside a request
}

// request is the request a middleware received.
type request struct {
	method string
	device string

	mu     sync.Mutex
	routes []func() string // one per middleware, from the outermost
	fields Fields          // those of every WithFields inside
}

func contextFrom(ctx context.Context) *requestContext {
	if ctx == nil {
		return nil
	}
	rc, _ := ctx.Value(contextKey{}).(*requestContext)
	return rc
}

// withContext returns ctx with a context, or the same ctx if it already has one.
func withContext(ctx context.Context) context.Context {
	if contextFrom(ctx) != nil {
		return ctx
	}
	return context.WithValue(ctx, contextKey{}, &requestContext{trail: &trail{}})
}

// openRequest returns ctx with the place of the request's user, fields and steps. An inner middleware uses the outer
// one's. What the server's own ctx already had (a WithUser or a WithFields around the server) stays, but each request
// has its own from there on: with the outer one, the steps of all of them would mix.
func openRequest(ctx context.Context, r *request) context.Context {
	outer := contextFrom(ctx)
	if outer != nil && outer.request != nil {
		outer.request.join(r)
		return ctx
	}
	rc := &requestContext{trail: &trail{}, request: r}
	if outer != nil {
		rc.fields = outer.fields
	}
	ctx = context.WithValue(ctx, scopeKey{}, scopeFrom(ctx).separate())
	return context.WithValue(ctx, contextKey{}, rc)
}

// newRequestOf reads what the SDK keeps of a request. route gives its template, once the router has matched it.
func newRequestOf(r *http.Request, route func() string) *request {
	out := &request{method: r.Method, device: deviceOf(r.UserAgent())}
	if route != nil {
		out.routes = []func() string{route}
	}
	return out
}

// join adds what an inner middleware knows, which is usually the route.
func (r *request) join(inner *request) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.routes = append(r.routes, inner.routes...)
	r.method, r.device = first(r.method, inner.method), first(r.device, inner.device)
}

// route is the template of the route (/orders/{id}), or "": the address never takes its place. The innermost
// middleware knows it better.
func (r *request) route() string {
	r.mu.Lock()
	routes := r.routes
	r.mu.Unlock()
	for i := len(routes) - 1; i >= 0; i-- {
		if route := safeRoute(routes[i]); route != "" {
			return route
		}
	}
	return ""
}

// safeRoute reads a template, which the router may be writing at this very moment for a goroutine that the app started
// before it.
func safeRoute(read func() string) (route string) {
	defer func() {
		if recover() != nil {
			route = ""
		}
	}()
	return read()
}

// describe is the request as an error carries it.
func (r *request) describe() map[string]any {
	out := map[string]any{}
	if r.method != "" {
		out["method"] = truncate(r.method, 16)
	}
	if route := r.route(); route != "" {
		out["url"] = route
	}
	return out
}

// device is that of the request, or "".
func (rc *requestContext) device() string {
	if rc == nil || rc.request == nil {
		return ""
	}
	return rc.request.device
}

func (rc *requestContext) route() string {
	if rc == nil || rc.request == nil {
		return ""
	}
	return rc.request.route()
}

// step adds a step, if ctx is inside a request (or a WithUser, or a WithFields).
func (rc *requestContext) step(s map[string]any) {
	if rc != nil {
		rc.trail.add(s)
	}
}

// allFields are the fields for an error that a middleware caught: it only has the ctx of the outside, and so it takes
// those of every WithFields inside the request.
func (rc *requestContext) allFields() Fields {
	if rc == nil {
		return nil
	}
	if rc.request == nil {
		return rc.fields
	}
	rc.request.mu.Lock()
	defer rc.request.mu.Unlock()
	out := maps.Clone(rc.fields)
	if out == nil {
		return maps.Clone(rc.request.fields)
	}
	maps.Copy(out, rc.request.fields)
	return out
}

// WithFields returns a ctx whose logs and errors carry these fields, besides the ones of the ctx it came from. The
// ones of the call win over them.
func (c *Client) WithFields(ctx context.Context, fields Fields) (out context.Context) {
	ctx = orBackground(ctx)
	out = ctx
	if c != nil {
		defer c.guard("WithFields")
	}
	rc := &requestContext{fields: Fields{}, trail: &trail{}}
	if around := contextFrom(ctx); around != nil {
		rc.trail, rc.request = around.trail, around.request
		maps.Copy(rc.fields, around.fields)
	}
	maps.Copy(rc.fields, fields)
	if r := rc.request; r != nil {
		r.mu.Lock()
		if r.fields == nil {
			r.fields = Fields{}
		}
		maps.Copy(r.fields, fields)
		r.mu.Unlock()
	}
	return context.WithValue(ctx, contextKey{}, rc)
}
