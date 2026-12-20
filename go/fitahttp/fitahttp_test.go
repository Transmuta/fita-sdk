package fitahttp_test

import (
	"context"
	"errors"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	fita "fita.sh/go"
	"fita.sh/go/fitahttp"
	"fita.sh/go/internal/bridge"
	"fita.sh/go/internal/testingest"
)

var ingest *testingest.Server

func TestMain(m *testing.M) {
	testingest.ClearEnv()
	ingest = testingest.New()
	ingest.Rules = []any{testingest.Toggle("new-checkout")}
	fita.Init(fita.Options{Key: testingest.Key, Host: ingest.URL, Service: "shop"})
	fita.Ready(5 * time.Second)
	code := m.Run()
	fita.Close(2 * time.Second)
	ingest.Close()
	os.Exit(code)
}

type syncBuffer struct {
	mu sync.Mutex
	b  strings.Builder
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

func serve(t *testing.T, h http.Handler) (*httptest.Server, *syncBuffer) {
	t.Helper()
	ingest.Reset()
	serverLog := &syncBuffer{}
	srv := httptest.NewUnstartedServer(h)
	srv.Config.ErrorLog = log.New(serverLog, "", 0)
	srv.Start()
	t.Cleanup(srv.Close)
	return srv, serverLog
}

func get(t *testing.T, url string) (int, error) {
	t.Helper()
	resp, err := http.Get(url)
	if err != nil {
		return 0, err
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	return resp.StatusCode, nil
}

func errorsSent(t *testing.T) []map[string]any {
	t.Helper()
	fita.Flush(2 * time.Second)
	return ingest.Errors()
}

func TestAPanicBecomesA500WithTheUserAndTheFlagAndTheServerStaysUp(t *testing.T) {
	srv, serverLog := serve(t, fitahttp.Handler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/ok" {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		ctx := fita.WithUser(r.Context(), "u_7")
		fita.Flag(ctx, "new-checkout", false)
		panic("the handler broke")
	})))
	if status, err := get(t, srv.URL+"/x"); err != nil || status != http.StatusInternalServerError {
		t.Fatalf("expected 500, got %d %v", status, err)
	}
	if status, err := get(t, srv.URL+"/ok"); err != nil || status != http.StatusNoContent {
		t.Fatalf("the server went down: %d %v", status, err)
	}
	sent := errorsSent(t)
	if len(sent) != 1 {
		t.Fatalf("expected one error, got %d", len(sent))
	}
	ev := sent[0]
	values := ev["exception"].(map[string]any)["values"].([]any)
	last := values[len(values)-1].(map[string]any)
	mechanism := last["mechanism"].(map[string]any)
	if last["value"] != "the handler broke" || mechanism["type"] != "http" || mechanism["handled"] != false {
		t.Fatalf("the error: %v", last)
	}
	if ev["user"].(map[string]any)["id"] != "u_7" || ev["tags"].(map[string]any)["flag.new-checkout"] != "on" {
		t.Fatalf("the user and the flag: %v / %v", ev["user"], ev["tags"])
	}
	if !strings.Contains(serverLog.String(), "http: panic serving") || !strings.Contains(serverLog.String(), "the handler broke") {
		t.Fatalf("the panic did not go to the server's log: %q", serverLog.String())
	}
}

func TestAPanicAfterTheResponseStartedLetsNetHTTPCloseTheConnection(t *testing.T) {
	srv, serverLog := serve(t, fitahttp.Handler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("content-length", "100")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("started"))
		panic("in the middle of the response")
	})))
	resp, err := http.Get(srv.URL)
	if err == nil {
		_, err = io.ReadAll(resp.Body)
		resp.Body.Close()
	}
	if err == nil {
		t.Fatal("the response that was cut short should have failed on the caller")
	}
	if sent := errorsSent(t); len(sent) != 1 {
		t.Fatalf("expected one error, got %d", len(sent))
	}
	if !strings.Contains(serverLog.String(), "in the middle of the response") {
		t.Fatalf("net/http writes the panic: %q", serverLog.String())
	}
}

func TestErrAbortHandlerIsNotAnError(t *testing.T) {
	srv, _ := serve(t, fitahttp.Handler(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		panic(http.ErrAbortHandler)
	})))
	if _, err := get(t, srv.URL); err == nil {
		t.Fatal("the abort closes the connection")
	}
	if sent := errorsSent(t); len(sent) != 0 {
		t.Fatalf("the abort is not an error: %v", sent)
	}
}

func TestTheSameErrorGoesOnceWhicheverWayItComes(t *testing.T) {
	cases := map[string]http.Handler{
		"Recover inside the handler": http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
			defer fita.Recover()
			panic(errors.New("once"))
		}),
		"CaptureError and then the panic with the same error": http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			err := errors.New("once")
			fita.CaptureError(r.Context(), err, nil)
			panic(err)
		}),
		"two Handlers, one inside the other": fitahttp.Handler(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
			panic(errors.New("once"))
		})),
	}
	for name, h := range cases {
		t.Run(name, func(t *testing.T) {
			srv, _ := serve(t, fitahttp.Handler(h))
			if status, _ := get(t, srv.URL); status != http.StatusInternalServerError {
				t.Fatalf("expected 500, got %d", status)
			}
			if sent := errorsSent(t); len(sent) != 1 || testingest.ErrorValue(sent[0]) != "once" {
				t.Fatalf("expected a single error, got %d", len(sent))
			}
		})
	}
}

func TestTheRequestCarriesTheUserAndTheFlagsToItsLogs(t *testing.T) {
	var outer context.Context
	inner := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ctx := fita.WithUser(r.Context(), "u_8")
		fita.Flag(ctx, "new-checkout", false)
		w.WriteHeader(http.StatusOK)
	})
	srv, _ := serve(t, fitahttp.Handler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		outer = r.Context()
		inner.ServeHTTP(w, r)
		// after the handler, with the outer ctx: the user and the flag it saw
		fita.Info(outer, "end of the request", nil)
	})))
	if status, _ := get(t, srv.URL); status != http.StatusOK {
		t.Fatalf("status %d", status)
	}
	fita.Flush(2 * time.Second)
	logs := ingest.Logs()
	if len(logs) != 1 || logs[0]["user_id"] != "u_8" || logs[0]["flag.new-checkout"] != "on" {
		t.Fatalf("the request's log: %v", logs)
	}
}

func TestTheWrappedWriterKeepsFlushAndTheResponseController(t *testing.T) {
	srv, _ := serve(t, fitahttp.Handler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, ok := w.(http.Flusher); !ok {
			http.Error(w, "no Flusher", http.StatusTeapot)
			return
		}
		if err := http.NewResponseController(w).SetWriteDeadline(time.Now().Add(time.Second)); err != nil {
			http.Error(w, err.Error(), http.StatusTeapot)
			return
		}
		w.WriteHeader(http.StatusOK)
	})))
	if status, _ := get(t, srv.URL); status != http.StatusOK {
		t.Fatalf("status %d", status)
	}
}

// ----- the traces -----

func TestTheRequestBecomesASpanNamedByTheRouteUnlessTheAppAlreadyHasOne(t *testing.T) {
	fake := &testingest.FakeSpans{}
	t.Cleanup(fake.Install())
	mux := http.NewServeMux()
	mux.HandleFunc("GET /orders/{id}", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadGateway)
	})
	srv, _ := serve(t, fitahttp.Handler(mux))
	req, _ := http.NewRequest(http.MethodGet, srv.URL+"/orders/7?token=secret&id=7", nil)
	req.Header.Set("x-fake-parent", "remote")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	spans := fake.Snapshot()
	if len(spans) != 1 {
		t.Fatalf("expected one span, got %d", len(spans))
	}
	s := spans[0].Get()
	if s.Name != "GET /orders/{id}" || s.Attributes["http.route"] != "/orders/{id}" || s.Parent != "remote" || !s.Ended {
		t.Fatalf("the span: %+v", s)
	}
	if s.Attributes["http.response.status_code"] != 502 || s.Error == "" || s.Attributes["url.query"] != "token=secret&id=7" {
		// redacting the query is the main package's job, when the span goes out
		t.Fatalf("the status and the query: %+v", s)
	}

	// with one of the app's spans around it (otelhttp), it does not open another
	app := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ctx, root := fake.Root(r.Context(), "otelhttp")
		defer root.End()
		fitahttp.Handler(mux).ServeHTTP(w, r.WithContext(ctx))
	})
	srv2, _ := serve(t, app)
	_, _ = get(t, srv2.URL+"/orders/8")
	if n := len(fake.Snapshot()); n != 2 {
		t.Fatalf("expected only the app's span on top, got %d", n)
	}
}

func TestTheTransportSendsTheTraceparentOnlyToTheHostsTheAppSaid(t *testing.T) {
	fake := &testingest.FakeSpans{}
	t.Cleanup(fake.Install())
	var mu sync.Mutex
	seen := map[string]string{}
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen[r.Host] = r.Header.Get("traceparent")
		mu.Unlock()
		w.WriteHeader(http.StatusNotFound)
	}))
	defer target.Close()
	port := target.URL[strings.LastIndex(target.URL, ":")+1:]
	client := fitahttp.Client("localhost:" + port)

	ctx, root := fake.Root(context.Background(), "request")
	for _, host := range []string{"localhost", "127.0.0.1"} {
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+host+":"+port+"/x?key=secret", nil)
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if req.Header.Get("traceparent") != "" {
			t.Fatal("Transport touched the caller's request")
		}
	}
	root.End()
	mu.Lock()
	toLocalhost, toIP := seen["localhost:"+port], seen["127.0.0.1:"+port]
	mu.Unlock()
	if toLocalhost == "" || toIP != "" {
		t.Fatalf("the traceparent went to the wrong host, or did not go: %q %q", toLocalhost, toIP)
	}
	spans := fake.Snapshot()
	if len(spans) != 3 {
		t.Fatalf("expected the root and the two calls, got %d", len(spans))
	}
	call := spans[1].Get()
	if call.Name != "GET" || call.Parent != root.ID || call.Attributes["http.response.status_code"] != 404 || call.Error == "" {
		t.Fatalf("the call's span: %+v", call)
	}

	// outside a span, the call does not become a trace
	resp, err := client.Get("http://localhost:" + port)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if n := len(fake.Snapshot()); n != 3 {
		t.Fatalf("the loose call became a span: %d", n)
	}
}

// roundTrip is one of the app's RoundTrippers.
type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestTheListOfHostsAcceptsThePortAndTheSubdomains(t *testing.T) {
	fake := &testingest.FakeSpans{}
	t.Cleanup(fake.Install())
	ctx, root := fake.Root(context.Background(), "request")
	defer root.End()
	sent := map[string]bool{}
	base := roundTrip(func(r *http.Request) (*http.Response, error) {
		sent[r.URL.Host] = r.Header.Get("traceparent") != ""
		return &http.Response{StatusCode: http.StatusOK, Body: http.NoBody}, nil
	})
	rt := fitahttp.Transport(base, " API.shop.com ", "*.internal.com", "payments.com:8443", "")
	want := map[string]bool{
		"api.shop.com": true, "API.shop.com:80": true, "other.shop.com": false,
		"a.internal.com": true, "b.a.internal.com": true, "internal.com": false, "notinternal.com": false,
		"payments.com:8443": true, "payments.com": false,
	}
	for host := range want {
		req, _ := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+host+"/x", nil)
		if _, err := rt.RoundTrip(req); err != nil {
			t.Fatal(err)
		}
	}
	for host, propagates := range want {
		if sent[host] != propagates {
			t.Errorf("%s: sent %v, want %v", host, sent[host], propagates)
		}
	}
}

func TestTheFailedCallGoesOnTheSpanAndTheErrorBackToTheAppWithoutThePassword(t *testing.T) {
	fake := &testingest.FakeSpans{}
	t.Cleanup(fake.Install())
	ctx, root := fake.Root(context.Background(), "request")
	defer root.End()
	down := errors.New("connection refused")
	rt := fitahttp.Transport(roundTrip(func(*http.Request) (*http.Response, error) { return nil, down }))
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, "https://ana:secret@example.com:8443/x#end", nil)
	if _, err := rt.RoundTrip(req); !errors.Is(err, down) {
		t.Fatalf("the error comes back the same: %v", err)
	}
	s := fake.Snapshot()[1].Get()
	if s.Error != "connection refused" || !s.Ended || s.Attributes["url.full"] != "https://example.com:8443/x" || s.Attributes["server.port"] != 8443 {
		t.Fatalf("the span: %+v", s)
	}
}

func TestADefectInTheTracingPackageDoesNotReachTheCall(t *testing.T) {
	ctx, _ := (&testingest.FakeSpans{}).Root(context.Background(), "request")
	previous := bridge.SetTracing(&brokenClientSpans{})
	t.Cleanup(func() { bridge.SetTracing(previous) })
	called := false
	rt := fitahttp.Transport(roundTrip(func(*http.Request) (*http.Response, error) {
		called = true
		return &http.Response{StatusCode: http.StatusOK, Body: http.NoBody}, nil
	}))
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, "http://api.shop.com", nil)
	if _, err := rt.RoundTrip(req); err != nil || !called {
		t.Fatalf("the call should have gone out: %v", err)
	}
}

func TestAFileStillGoesStraightToTheConnection(t *testing.T) {
	fresh(t)
	body := strings.Repeat("a", 100_000)
	h := fitahttp.Handler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// io.Copy only uses sendfile if the ResponseWriter is an io.ReaderFrom
		if _, ok := w.(io.ReaderFrom); !ok {
			t.Error("the ResponseWriter lost ReadFrom")
		}
		_, _ = io.Copy(w, struct{ io.Reader }{strings.NewReader(body)})
	}))
	srv, _ := serve(t, h)
	resp, err := http.Get(srv.URL)
	if err != nil {
		t.Fatal(err)
	}
	got, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	// and with an underlying ResponseWriter that does not have ReadFrom
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
	if string(got) != body || rec.Body.String() != body {
		t.Fatalf("the body: %d and %d bytes", len(got), rec.Body.Len())
	}
	expectDurations(t, "GET - 200 x2")
}

func TestTheRouteDoesNotCarryTheHostOfThePattern(t *testing.T) {
	fresh(t)
	mux := http.NewServeMux()
	mux.HandleFunc("GET shop.com/orders/{id}", func(http.ResponseWriter, *http.Request) {})
	mux.HandleFunc("shop.com/customers/{id}", func(http.ResponseWriter, *http.Request) {})
	h := fitahttp.Handler(mux)
	for _, path := range []string{"/orders/1", "/customers/1"} {
		h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "http://shop.com"+path, nil))
	}
	expectDurations(t, "GET /customers/{id} 200 x1", "GET /orders/{id} 200 x1")
}

func TestWithoutAServerThePanicGoesToTheDefaultLog(t *testing.T) {
	out := &syncBuffer{}
	previous := log.Writer()
	log.SetOutput(out)
	t.Cleanup(func() { log.SetOutput(previous) })
	rec := httptest.NewRecorder()
	fitahttp.Handler(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { panic("no server") })).
		ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
	if rec.Code != http.StatusInternalServerError || !strings.Contains(out.String(), "no server") {
		t.Fatalf("answered %d, wrote %q", rec.Code, out.String())
	}
}

// The panic with an object: the span status does not carry the password either.
func TestThePanicWithAnObjectDoesNotPutThePasswordInTheSpan(t *testing.T) {
	fita.Flush(2 * time.Second) // what the other tests left in the queue
	ingest.Reset()
	fake := &testingest.FakeSpans{}
	t.Cleanup(fake.Install())
	handler := fitahttp.Handler(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK) // with the response started, the panic goes on, and the span carries its text
		panic(struct{ Password string }{"secret-123"})
	}))
	func() {
		defer func() { _ = recover() }()
		handler.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/", nil))
	}()
	if s := fake.Snapshot()[0].Get(); s.Error != `{"Password":"[redacted]"}` {
		t.Fatalf("the span status: %q", s.Error)
	}
	fita.Flush(2 * time.Second)
	if sent := ingest.Errors(); len(sent) != 1 || testingest.ErrorValue(sent[0]) != `{"Password":"[redacted]"}` {
		t.Fatalf("the error: %v", sent)
	}
}
