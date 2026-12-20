package fitahttp

// The client: each outgoing call becomes a span, and the traceparent only goes to whoever the app names.

import (
	"context"
	"net/http"
	"strconv"
	"strings"

	"fita.sh/go/internal/bridge"
)

// Client returns an *http.Client with Fita's Transport over http.DefaultTransport, which sends the
// traceparent only to the hosts in propagateTo.
func Client(propagateTo ...string) *http.Client {
	return &http.Client{Transport: Transport(nil, propagateTo...)}
}

// Transport wraps base (nil: http.DefaultTransport): with the traces on, each call becomes a span, a child
// of the span in the request's ctx, lasting until the response headers arrive. The traceparent only goes to
// the hosts in propagateTo: "api.shop.com", "api.shop.com:8443" or "*.shop.com" (the subdomains, without
// shop.com itself). With none, it goes to nobody.
func Transport(base http.RoundTripper, propagateTo ...string) http.RoundTripper {
	hosts := make([]string, 0, len(propagateTo))
	for _, h := range propagateTo {
		if h = strings.ToLower(strings.TrimSpace(h)); h != "" {
			hosts = append(hosts, h)
		}
	}
	return &transport{base: base, hosts: hosts}
}

// transport is the RoundTripper that measures.
type transport struct {
	base  http.RoundTripper
	hosts []string
}

func (t *transport) next() http.RoundTripper {
	if t.base != nil {
		return t.base
	}
	return http.DefaultTransport
}

// propagates says whether the request's host is in the app's list.
func (t *transport) propagates(r *http.Request) bool {
	host := strings.ToLower(r.URL.Hostname())
	hostport := strings.ToLower(r.URL.Host)
	for _, h := range t.hosts {
		switch {
		case strings.HasPrefix(h, "*."):
			if strings.HasSuffix(host, h[1:]) {
				return true
			}
		case strings.Contains(h, ":"):
			if hostport == h {
				return true
			}
		case host == h:
			return true
		}
	}
	return false
}

func (t *transport) RoundTrip(r *http.Request) (*http.Response, error) {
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
	if t.propagates(r) {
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
		"http.request.method": r.Method,
		"url.full":            u.String(),
		"server.address":      u.Hostname(),
	}
	if p, err := strconv.Atoi(u.Port()); err == nil {
		attrs["server.port"] = p
	}
	return spans.Start(ctx, r.Method, bridge.KindClient, attrs)
}
