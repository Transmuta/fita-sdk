package fitaecho_test

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/labstack/echo/v5"
	"github.com/labstack/echo/v5/middleware"

	fita "fita.sh/go"
	"fita.sh/go/fitaecho"
	"fita.sh/go/fitahttp"
	"fita.sh/go/internal/testingest"
)

var ingest *testingest.Server

func TestMain(m *testing.M) {
	testingest.ClearEnv()
	ingest = testingest.New()
	ingest.Rules = []any{testingest.Toggle("new-checkout")}
	fita.Init(fita.Options{Key: testingest.Key, Host: ingest.URL})
	fita.Ready(5 * time.Second)
	code := m.Run()
	fita.Close(2 * time.Second)
	ingest.Close()
	os.Exit(code)
}

func app(recoverFirst bool) *echo.Echo {
	e := echo.New()
	if recoverFirst {
		e.Use(middleware.Recover(), fitaecho.Middleware())
	} else {
		e.Use(fitaecho.Middleware(), middleware.Recover())
	}
	e.GET("/orders/:id", func(c *echo.Context) error {
		ctx := fita.WithUser(c.Request().Context(), "u_4932")
		fita.Flag(ctx, "new-checkout", false)
		switch c.Param("id") {
		case "panic":
			panic("the handler broke")
		case "error":
			return errors.New("gateway down")
		case "502":
			return echo.NewHTTPError(http.StatusBadGateway, "the gateway fell over")
		case "captured":
			err := errors.New("already sent")
			fita.CaptureError(ctx, err, nil)
			return err
		case "404":
			return echo.ErrNotFound
		}
		return c.NoContent(http.StatusOK)
	})
	return e
}

func request(h http.Handler, path string) int {
	w := httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest(http.MethodGet, path, nil))
	return w.Code
}

func sentValues(t *testing.T) []string {
	t.Helper()
	fita.Flush(2 * time.Second)
	var out []string
	for _, ev := range ingest.Errors() {
		out = append(out, testingest.ErrorValue(ev))
	}
	return out
}

func TestThePanicIsSentOnceWhicheverOrderTheRecoverIs(t *testing.T) {
	for _, first := range []bool{true, false} {
		ingest.Reset()
		e := app(first)
		if code := request(e, "/orders/panic"); code != http.StatusInternalServerError {
			t.Fatalf("echo's Recover answers 500: %d", code)
		}
		values := sentValues(t)
		if len(values) != 1 || !strings.Contains(values[0], "the handler broke") {
			t.Fatalf("Recover first=%v: expected the panic, once: %v", first, values)
		}
		ev := ingest.Errors()[0]
		if ev["user"].(map[string]any)["id"] != "u_4932" || ev["tags"].(map[string]any)["flag.new-checkout"] != "on" {
			t.Fatalf("the user and the flag: %v %v", ev["user"], ev["tags"])
		}
	}
}

func TestTheErrorThatBecomes5xxGoesOnceAndTheEchoAnswerDoesNotChange(t *testing.T) {
	ingest.Reset()
	e := app(true)
	codes := []int{request(e, "/orders/error"), request(e, "/orders/502"), request(e, "/orders/captured"), request(e, "/orders/404"), request(e, "/orders/1")}
	want := []int{500, 502, 500, 404, 200}
	for i := range want {
		if codes[i] != want[i] {
			t.Fatalf("echo's codes changed: %v", codes)
		}
	}
	// the HTTPError's text ("code=502, message=…") goes through the redaction, which hides the value of code=
	values := sentValues(t)
	slices.Sort(values) // errors go in parallel, and arrive in any order
	if len(values) != 3 || values[0] != "already sent" || !strings.Contains(values[1], "the gateway fell over") || values[2] != "gateway down" {
		t.Fatalf("the errors: %q", values)
	}
}

func TestTheRequestBecomesASpanNamedByTheEchoRoute(t *testing.T) {
	ingest.Reset()
	fake := &testingest.FakeSpans{}
	t.Cleanup(fake.Install())
	request(app(true), "/orders/502")
	spans := fake.Snapshot()
	if len(spans) != 1 {
		t.Fatalf("expected one span, got %d", len(spans))
	}
	s := spans[0].Get()
	if s.Name != "GET /orders/:id" || s.Attributes["http.response.status_code"] != http.StatusBadGateway || s.Error == "" || !s.Ended {
		t.Fatalf("the span: %+v", s)
	}
}

func TestTheDurationGoesByTheEchoRouteOncePerRequest(t *testing.T) {
	fita.Flush(2 * time.Second) // what the other tests left in the aggregator, which is a single one
	ingest.Reset()
	e := app(true)
	for _, path := range []string{"/orders/88231", "/orders/2", "/orders/502", "/orders/panic", "/nothing/88231"} {
		request(e, path)
	}
	// inside fitahttp.Handler, the request counts only once, with echo's route
	request(fitahttp.Handler(e), "/orders/3")
	fita.Flush(2 * time.Second)
	want := "GET - 404 x1,GET /orders/:id 200 x3,GET /orders/:id 500 x1,GET /orders/:id 502 x1"
	if got := strings.Join(ingest.Requests(), ","); got != want {
		t.Fatalf("got %s, want %s", got, want)
	}
	if body := strings.Join(ingest.Bodies("/v1/metrics"), ""); strings.Contains(body, "/88231") {
		t.Fatalf("the address went out: %s", body)
	}
}

func TestWhoGaveUpBeforeTheEchoAnswerCountsWithoutStatus(t *testing.T) {
	fita.Flush(2 * time.Second) // what the other tests left in the aggregator, which is a single one
	ingest.Reset()
	e := echo.New()
	e.Use(fitaecho.Middleware())
	ctx, cancel := context.WithCancel(context.Background())
	e.GET("/slow", func(c *echo.Context) error {
		cancel()
		return ctx.Err()
	})
	e.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/slow", nil).WithContext(ctx))
	fita.Flush(2 * time.Second)
	if got := strings.Join(ingest.Requests(), ","); got != "GET /slow - x1" {
		t.Fatalf("got %s", got)
	}
}

// An error that comes back after the response went out does not change the status the caller received.
func TestTheErrorAfterTheAnswerKeepsTheStatusThatWentOut(t *testing.T) {
	fita.Flush(2 * time.Second) // what the other tests left in the aggregator, which is a single one
	ingest.Reset()
	e := echo.New()
	e.Use(fitaecho.Middleware())
	e.GET("/report", func(c *echo.Context) error {
		_ = c.String(http.StatusAccepted, "started")
		return errors.New("it fell over halfway")
	})
	if code := request(e, "/report"); code != http.StatusAccepted {
		t.Fatalf("answered %d", code)
	}
	if values := sentValues(t); len(values) != 0 {
		t.Fatalf("it did not become a 5xx, and it is not the middleware's error: %v", values)
	}
	if got := strings.Join(ingest.Requests(), ","); got != "GET /report 202 x1" {
		t.Fatalf("got %s", got)
	}
}

// The panic with an object: the span status does not carry the password either.
func TestThePanicWithAnObjectDoesNotPutThePasswordInTheSpan(t *testing.T) {
	fita.Flush(2 * time.Second) // what the other tests left in the queue
	ingest.Reset()
	fake := &testingest.FakeSpans{}
	t.Cleanup(fake.Install())
	e := echo.New()
	e.Use(middleware.Recover(), fitaecho.Middleware())
	e.GET("/", func(*echo.Context) error { panic(struct{ Password string }{"secret-123"}) })
	request(e, "/")
	if s := fake.Snapshot()[0].Get(); s.Error != `{"Password":"[redacted]"}` {
		t.Fatalf("the span status: %q", s.Error)
	}
	fita.Flush(2 * time.Second)
	if sent := ingest.Errors(); len(sent) != 1 || testingest.ErrorValue(sent[0]) != `{"Password":"[redacted]"}` {
		t.Fatalf("the error: %v", sent)
	}
}

func TestTheErrorHasTheRouteOfEchoAndTheProbeIsNotMeasured(t *testing.T) {
	fita.Flush(2 * time.Second)
	ingest.Reset()
	h := app(true)
	for _, path := range []string{"/orders/error", "/orders/panic", "/orders/captured", "/healthz", "/app.css"} {
		request(h, path)
	}
	fita.Flush(2 * time.Second)
	events := ingest.Errors()
	if len(events) != 3 {
		t.Fatalf("%d errors", len(events))
	}
	for _, ev := range events {
		if r, _ := ev["request"].(map[string]any); r["method"] != "GET" || r["url"] != "/orders/:id" {
			t.Errorf("the request: %v", ev["request"])
		}
	}
	for _, r := range ingest.Requests() {
		if strings.Contains(r, " 404 ") {
			t.Errorf("measured %s", r)
		}
	}
}
