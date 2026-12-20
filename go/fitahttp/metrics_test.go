package fitahttp_test

import (
	"bufio"
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	fita "fita.sh/go"
	"fita.sh/go/fitahttp"
	"fita.sh/go/internal/testingest"
)

// durations are the durations of the requests that arrived, each one as "METHOD route status xN".
func durations(t *testing.T) []string {
	t.Helper()
	fita.Flush(2 * time.Second)
	return ingest.Requests()
}

// fresh sends what the other tests left in the aggregator, which is a single one, and forgets what arrived.
func fresh(t *testing.T) {
	t.Helper()
	fita.Flush(2 * time.Second)
	ingest.Reset()
}

func expectDurations(t *testing.T, want ...string) {
	t.Helper()
	if got := durations(t); strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestTheDurationGoesByTheRouteTemplateAndNeverByTheAddress(t *testing.T) {
	fresh(t)
	mux := http.NewServeMux()
	mux.HandleFunc("GET /orders/{id}", func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(20 * time.Millisecond)
		_, _ = w.Write([]byte("ok"))
	})
	mux.HandleFunc("GET /empty", func(http.ResponseWriter, *http.Request) {}) // net/http answers 200
	mux.HandleFunc("GET /crash", func(http.ResponseWriter, *http.Request) { panic("x") })
	srv, _ := serve(t, fitahttp.Handler(mux))
	for _, path := range []string{"/orders/88231", "/orders/2?token=x", "/empty", "/crash", "/nothing/88231"} {
		_, _ = get(t, srv.URL+path)
	}
	expectDurations(t, "GET - 404 x1", "GET /crash 500 x1", "GET /empty 200 x1", "GET /orders/{id} 200 x2")
	for _, p := range ingest.Points() {
		if p.Name != testingest.Duration {
			t.Fatalf("the flush only sends the app's and the requests': %s", p.Name)
		}
		if p.Kind != "histogram" || p.Unit != "s" {
			t.Fatalf("the point: %+v", p)
		}
		if p.Labels["http.route"] == "/orders/{id}" && (p.Value < 0.04 || p.Value > 2) {
			t.Fatalf("the duration in seconds: %v", p.Value)
		}
	}
	if body := strings.Join(ingest.Bodies("/v1/metrics"), ""); strings.Contains(body, "/88231") || strings.Contains(body, "token") {
		t.Fatalf("the address went out: %s", body)
	}
}

func TestWhoGaveUpBeforeTheAnswerCountsWithoutStatus(t *testing.T) {
	fresh(t)
	done := make(chan struct{})
	mux := http.NewServeMux()
	mux.HandleFunc("GET /slow", func(w http.ResponseWriter, r *http.Request) {
		defer close(done)
		<-r.Context().Done()
		w.WriteHeader(http.StatusInternalServerError) // nobody receives this
	})
	srv, _ := serve(t, fitahttp.Handler(mux))
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, srv.URL+"/slow", nil)
	if resp, err := http.DefaultClient.Do(req); err == nil {
		resp.Body.Close()
		t.Fatal("the call should have given up")
	}
	<-done
	time.Sleep(20 * time.Millisecond)
	expectDurations(t, "GET /slow - x1")
}

func TestWhoLeftInTheMiddleOfTheAnswerKeepsTheStatus(t *testing.T) {
	fresh(t)
	done := make(chan struct{})
	mux := http.NewServeMux()
	mux.HandleFunc("GET /events", func(w http.ResponseWriter, r *http.Request) {
		defer close(done)
		_, _ = w.Write([]byte("data: 1\n\n"))
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	})
	srv, _ := serve(t, fitahttp.Handler(mux))
	resp, err := http.Get(srv.URL + "/events")
	if err != nil {
		t.Fatal(err)
	}
	_, _ = bufio.NewReader(resp.Body).ReadString('\n')
	resp.Body.Close()
	<-done
	time.Sleep(20 * time.Millisecond)
	expectDurations(t, "GET /events 200 x1")
}

func TestAHandlerInsideAnotherCountsOnceAndTheInnerOneKnowsTheRoute(t *testing.T) {
	fresh(t)
	mux := http.NewServeMux()
	mux.HandleFunc("GET /orders/{id}", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusNoContent) })
	// one of the app's middlewares that swaps the *http.Request: the outer one does not see the route the mux found
	auth := func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			next.ServeHTTP(w, r.WithContext(fita.WithUser(r.Context(), "u_1")))
		})
	}
	srv, _ := serve(t, fitahttp.Handler(auth(fitahttp.Handler(mux))))
	_, _ = get(t, srv.URL+"/orders/1")
	expectDurations(t, "GET /orders/{id} 204 x1")

	srv, _ = serve(t, fitahttp.Handler(auth(mux)))
	_, _ = get(t, srv.URL+"/orders/1")
	expectDurations(t, "GET - 204 x1")
}

func TestTheSameContextInEveryRequestStillCountsEachOne(t *testing.T) {
	fresh(t)
	base := fita.WithUser(context.Background(), "robot")
	h := fitahttp.Handler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusOK) }))
	for range 3 {
		h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/", nil).WithContext(base))
	}
	expectDurations(t, "GET - 200 x3")
}

func TestATakenOverConnectionIsNotMeasured(t *testing.T) {
	fresh(t)
	srv, _ := serve(t, fitahttp.Handler(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, rw, err := http.NewResponseController(w).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.Close()
		_, _ = rw.WriteString("HTTP/1.1 101 Switching Protocols\r\n\r\n")
		_ = rw.Flush()
	})))
	conn, err := net.Dial("tcp", strings.TrimPrefix(srv.URL, "http://"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_, _ = conn.Write([]byte("GET /ws HTTP/1.1\r\nHost: x\r\n\r\n"))
	if line, _ := bufio.NewReader(conn).ReadString('\n'); !strings.Contains(line, "101") {
		t.Fatalf("the response: %q", line)
	}
	time.Sleep(20 * time.Millisecond)
	expectDurations(t) // a 3-hour websocket is not a 3-hour request
}

func BenchmarkHandler(b *testing.B) {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /orders/{id}", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusOK) })
	r := httptest.NewRequest(http.MethodGet, "/orders/1", nil)
	for name, h := range map[string]http.Handler{"without Fita": mux, "with Fita": fitahttp.Handler(mux)} {
		b.Run(name, func(b *testing.B) {
			b.ReportAllocs()
			for b.Loop() {
				h.ServeHTTP(discard{}, r)
			}
		})
	}
}

type discard struct{}

func (discard) Header() http.Header         { return nil }
func (discard) Write(p []byte) (int, error) { return len(p), nil }
func (discard) WriteHeader(int)             {}
