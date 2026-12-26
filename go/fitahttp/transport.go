package fitahttp

// The client: each outgoing call becomes a step of the request and a span, and the traceparent only goes to whoever the app names.

import (
	"context"
	"net/http"
	"strconv"

	"fita.sh/go/internal/bridge"
	"fita.sh/go/internal/hook"
)

// Client returns an *http.Client with Fita's Transport over http.DefaultTransport, which sends the
// traceparent only to the TracePropagationTargets of fita.Init and to the addresses in propagateTo.
func Client(propagateTo ...string) *http.Client {
	return &http.Client{Transport: Transport(nil, propagateTo...)}
}

// Transport wraps base (nil: http.DefaultTransport): each call becomes a step of the request in its ctx, which goes
// along with an error, and, with the traces on, a span, a child of the span in the ctx, lasting until the response
// headers arrive. The traceparent only goes to the TracePropagationTargets of fita.Init and to the addresses in
// propagateTo, for this client alone, written the same way: "api.shop.com", "api.shop.com:8443", "*.shop.com" (the
// subdomains, without shop.com itself), "https://api.shop.com/v2". With none, it goes to nobody.
func Transport(base http.RoundTripper, propagateTo ...string) http.RoundTripper {
	return &transport{base: base, propagates: hook.Propagates(propagateTo)}
}

// transport is the RoundTripper that measures.
type transport struct {
	base       http.RoundTripper
	propagates func(address string) bool
}

func (t *transport) next() http.RoundTripper {
	if t.base != nil {
		return t.base
	}
	return http.DefaultTransport
}

func (t *transport) RoundTrip(r *http.Request) (*http.Response, error) {
	resp, err := t.call(r)
	status := 0
	if resp != nil {
		status = resp.StatusCode
	}
	if r.URL != nil {
		hook.Called(r.Context(), method(r), r.URL.String(), status)
	}
	return resp, err
}

// call makes the call, inside a span with the traces on.
func (t *transport) call(r *http.Request) (*http.Response, error) {
	spans := bridge.CurrentSpans()
	if spans == nil {
		return t.next().RoundTrip(r)
	}
	ctx, span := startClient(spans, r)
	if span == nil {
		return t.next().RoundTrip(r)
	}
	// a RoundTripper cannot touch the caller's request: the header goes in a copy
	out := r.Clone(ctx)
	if t.propagates(r.URL.String()) {
		func() {
			defer func() { _ = recover() }()
			spans.Inject(ctx, out.Header)
		}()
	}
	resp, err := t.next().RoundTrip(out)
	func() {
		defer func() { _ = recover() }()
		switch {
		case err != nil:
			span.RecordError(err)
		default:
			span.SetAttributes(map[string]any{"http.response.status_code": resp.StatusCode})
			if resp.StatusCode >= 400 {
				span.SetError(http.StatusText(resp.StatusCode))
			}
		}
		span.End()
	}()
	return resp, err
}

// method is the call's: an empty one is a GET.
func method(r *http.Request) string {
	if r.Method == "" {
		return http.MethodGet
	}
	return r.Method
}

// startClient starts the call's span. Without a span, it returns nil, and the call goes on as it came.
func startClient(spans bridge.Spans, r *http.Request) (_ context.Context, span bridge.Span) {
	defer func() {
		if recover() != nil {
			span = nil
		}
	}()
	ctx := r.Context()
	// only inside a span (a request, a job with a trace): a loose call does not become a trace
	if !spans.Active(ctx) || r.URL == nil {
		return ctx, nil
	}
	u := *r.URL
	u.User = nil
	u.Fragment = ""
	attrs := map[string]any{
		"http.request.method": method(r),
		"url.full":            u.String(),
		"server.address":      u.Hostname(),
	}
	if p, err := strconv.Atoi(u.Port()); err == nil {
		attrs["server.port"] = p
	}
	return spans.Start(ctx, method(r), bridge.KindClient, attrs)
}
