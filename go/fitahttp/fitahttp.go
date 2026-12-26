// Package fitahttp connects net/http to Fita: the server (Handler) and the client (Client, Transport). Only
// the standard library; the traces come from fita.sh/go/tracing, when the app turns it on.
//
//	http.ListenAndServe(":8080", fitahttp.Handler(routes()))
//
// Handler, on each request:
//
//   - puts the place of the user and the flags in the request's ctx: a fita.WithUser inside the handler and
//     each flag that is read hold for the logs, the errors and the trace of the whole request;
//   - recovers the handler's panic, sends the error once (with the user and the flags), writes the panic to
//     the server's log as net/http would, and answers 500, with the server still up. If the response already
//     started, it is too late to answer 500: the panic goes on to net/http, which closes the connection, as
//     without the SDK. http.ErrAbortHandler, which is the way to abort on purpose, is not an error;
//   - keeps the last steps of the request (its logs and its outgoing calls), which go along with the error,
//     and the method and the route of where it happened;
//   - measures the duration, for the http.server.request.duration metric (without needing the traces), with
//     the method, the status and the route: the http.ServeMux pattern ("/orders/{id}"), and never the
//     address. If one of the app's middlewares swaps the *http.Request on the way (r.WithContext), the
//     pattern only shows up with one more Handler right around the mux: the request is still counted only
//     once;
//   - with the traces on, makes the request a span (the caller's traceparent becomes the parent), unless the
//     app already has a span around it (otelhttp, for example).
//
// A request nobody is behind (a health probe, the metrics scrape, a static file) becomes neither a trace nor a
// point of the metric (IgnorePaths, TraceRoutine and TraceStaticAssets, in fita.Init).
//
// Transport (and Client, which uses it) makes each outgoing call a step of the request and, when the traces are
// on, a span. It only sends the traceparent to the addresses the app names (TracePropagationTargets, in
// fita.Init): the rest of the internet does not get to know about the trace.
package fitahttp

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"runtime"
	"strings"

	fita "fita.sh/go"
	"fita.sh/go/internal/hook"
	"fita.sh/go/internal/serve"
)

// Version is the one of the fita.sh/go module, which this package is part of.
const Version = fita.Version

// Handler returns next with Fita around it: the request's user and flags, the panic (which becomes a 500)
// and the trace.
func Handler(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rw := &responseWriter{ResponseWriter: w, ctx: r.Context()}
		// the mux writes the pattern in the r below, the one with the ctx
		ctx, measure := serve.Request(r, func() string { return routeOf(r.Pattern) })
		ctx, span := serve.Start(ctx, r)
		r = r.WithContext(ctx)
		defer func() {
			v := recover()
			if v != nil && v != http.ErrAbortHandler {
				hook.Panic(ctx, v, "http")
				if rw.started() {
					rw.measure(measure, r, http.StatusInternalServerError)
					serve.End(span, r.Method, routeOf(r.Pattern), http.StatusInternalServerError, hook.PanicText(v))
					panic(v)
				}
				logPanic(r, v)
				http.Error(rw, http.StatusText(http.StatusInternalServerError), http.StatusInternalServerError)
			}
			status := rw.status
			if status == 0 && v == nil {
				status = http.StatusOK // net/http answers 200 when the handler writes nothing
			}
			rw.measure(measure, r, status)
			serve.End(span, r.Method, routeOf(r.Pattern), rw.status, "")
			if v == http.ErrAbortHandler {
				panic(v)
			}
		}()
		next.ServeHTTP(rw, r)
	})
}

// routeOf removes the method and the host from the ServeMux pattern ("GET example.com/orders/{id}").
func routeOf(pattern string) string {
	if _, after, ok := strings.Cut(pattern, " "); ok {
		pattern = strings.TrimSpace(after)
	}
	if i := strings.Index(pattern, "/"); i > 0 {
		pattern = pattern[i:]
	}
	return pattern
}

// logPanic writes the panic to the server's log, as net/http would if the panic reached it: an app that
// read the stack in the log keeps reading it.
func logPanic(r *http.Request, v any) {
	defer func() { _ = recover() }()
	const size = 64 << 10
	buf := make([]byte, size)
	buf = buf[:runtime.Stack(buf, false)]
	text := fmt.Sprintf("http: panic serving %v: %v\n%s", r.RemoteAddr, v, buf)
	if srv, ok := r.Context().Value(http.ServerContextKey).(*http.Server); ok && srv.ErrorLog != nil {
		srv.ErrorLog.Print(text)
		return
	}
	log.Print(text)
}

// responseWriter remembers whether the response started and with which code, and lets http.ResponseController
// (Flush, Hijack, the deadlines) reach the one underneath.
type responseWriter struct {
	http.ResponseWriter
	ctx      context.Context
	status   int // what was written, or 0
	wrote    bool
	gone     bool // the caller gave up before the response started
	hijacked bool
}

// begin marks the start of the response, only once.
func (w *responseWriter) begin(status int) {
	if w.wrote {
		return
	}
	w.status, w.wrote, w.gone = status, true, serve.Gone(w.ctx)
}

// measure ends the measurement of the request. A connection the app took over (a websocket) is not measured: it
// lasts as long as the conversation does.
func (w *responseWriter) measure(m serve.Measure, r *http.Request, status int) {
	if w.hijacked {
		return
	}
	if w.gone || (!w.wrote && serve.Gone(w.ctx)) {
		status = 0
	}
	m.End(r.Method, routeOf(r.Pattern), status)
}

// started says whether it is too late to replace the response with a 500.
func (w *responseWriter) started() bool { return w.wrote || w.hijacked }

func (w *responseWriter) WriteHeader(code int) {
	if code >= 200 { // a 1xx is informational, and the response is still to come
		w.begin(code)
	}
	w.ResponseWriter.WriteHeader(code)
}

func (w *responseWriter) Write(b []byte) (int, error) {
	w.begin(http.StatusOK)
	return w.ResponseWriter.Write(b)
}

// ReadFrom lets net/http send a file without copying it through the app's memory (sendfile).
func (w *responseWriter) ReadFrom(src io.Reader) (int64, error) {
	w.begin(http.StatusOK)
	if rf, ok := w.ResponseWriter.(io.ReaderFrom); ok {
		return rf.ReadFrom(src)
	}
	return io.Copy(w.ResponseWriter, src)
}

func (w *responseWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }

func (w *responseWriter) Flush() {
	w.begin(http.StatusOK)
	_ = http.NewResponseController(w.ResponseWriter).Flush()
}

func (w *responseWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	conn, rw, err := http.NewResponseController(w.ResponseWriter).Hijack()
	if err == nil {
		w.hijacked = true
	}
	return conn, rw, err
}
