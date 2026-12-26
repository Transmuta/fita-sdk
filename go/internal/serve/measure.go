package serve

import (
	"context"
	"errors"
	"net/http"
	"sync/atomic"
	"time"

	"fita.sh/go/internal/hook"
)

// timing is the request being measured. It is its own ctx, so that the measurement costs a single
// allocation.
type timing struct {
	context.Context
	start time.Time
	route atomic.Pointer[string]
}

type timingKey struct{}

func (t *timing) Value(key any) any {
	if key == (timingKey{}) {
		return t
	}
	return t.Context.Value(key)
}

// Measure is the measurement of a request, for http.server.request.duration. With one Fita middleware inside
// another (fitagin inside fitahttp.Handler), the outer one measures, only once, and the inner one gives the
// route, which it knows better.
type Measure struct {
	t     *timing
	outer bool
}

// Request opens a request: the place of its user, fields and steps, and its measurement. route gives the template of
// its route, once the router has matched it.
func Request(r *http.Request, route func() string) (context.Context, Measure) {
	ctx := hook.OpenRequest(r, route)
	if hook.SkipsRequest(r.Method, r.URL.Path) { // nobody is behind it: a health probe, a static file
		return ctx, Measure{}
	}
	return Time(ctx)
}

// Time starts the measurement. With the request metrics off, ctx comes back as it was. The fitagin and the fitaecho of
// before Request call it.
func Time(ctx context.Context) (context.Context, Measure) {
	if t, ok := ctx.Value(timingKey{}).(*timing); ok {
		return ctx, Measure{t: t}
	}
	if !hook.MeasuresRequests() {
		return ctx, Measure{}
	}
	t := &timing{Context: ctx, start: time.Now()}
	return t, Measure{t: t, outer: true}
}

// End ends the measurement: the route template ("" if there is none, and never the address) and the status the
// caller received (0: they gave up before the response).
func (m Measure) End(method, route string, status int) {
	if m.t == nil {
		return
	}
	defer func() { _ = recover() }()
	if !m.outer {
		if route != "" {
			known := route // a copy: with &route, every request would allocate
			m.t.route.Store(&known)
		}
		return
	}
	if inner := m.t.route.Load(); inner != nil {
		route = *inner
	}
	hook.RequestDuration(method, route, status, time.Since(m.t.start))
}

// Gone says whether the caller already gave up: net/http cancels the request's ctx when the connection drops.
func Gone(ctx context.Context) bool { return errors.Is(ctx.Err(), context.Canceled) }

// Received is the status the caller received, for a framework that does not tell when the response started:
// with the connection gone, what was not written and the error (almost always that of the canceled ctx itself)
// reached nobody.
func Received(ctx context.Context, status int, written bool) int {
	if Gone(ctx) && (!written || status >= 500) {
		return 0
	}
	return status
}
