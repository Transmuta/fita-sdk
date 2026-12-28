package fitagin_test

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

	"github.com/gin-gonic/gin"

	fita "fita.sh/go"
	"fita.sh/go/fitagin"
	"fita.sh/go/fitahttp"
	"fita.sh/go/internal/testingest"
)

var ingest *testingest.Server

func TestMain(m *testing.M) {
	testingest.ClearEnv()
	gin.SetMode(gin.ReleaseMode)
	ingest = testingest.New()
	ingest.Rules = []any{testingest.Toggle("new-checkout")}
	fita.Init(fita.Options{Key: testingest.Key, Host: ingest.URL})
	fita.Ready(5 * time.Second)
	code := m.Run()
	fita.Close(2 * time.Second)
	ingest.Close()
	os.Exit(code)
}

func engine(recoveryLog *strings.Builder) *gin.Engine {
	r := gin.New()
	r.Use(gin.RecoveryWithWriter(recoveryLog))
	r.Use(fitagin.Middleware())
	r.GET("/orders/:id", func(c *gin.Context) {
		ctx := fita.WithUser(c.Request.Context(), "u_4932")
		fita.Flag(ctx, "new-checkout", false)
		switch c.Param("id") {
		case "panic":
			panic("the handler broke")
		case "error":
			_ = c.AbortWithError(http.StatusBadGateway, errors.New("gateway down"))
		case "captured":
			err := errors.New("already sent")
			fita.CaptureError(ctx, err, nil)
			_ = c.AbortWithError(http.StatusInternalServerError, err)
		case "404":
			_ = c.AbortWithError(http.StatusNotFound, errors.New("not found"))
		default:
			c.Status(http.StatusOK)
		}
	})
	return r
}

func request(r http.Handler, path string) int {
	w := httptest.NewRecorder()
	r.ServeHTTP(w, httptest.NewRequest(http.MethodGet, path, nil))
	return w.Code
}

func TestThePanicIsSentOnceAndGinRecoveryStillAnswers500(t *testing.T) {
	ingest.Reset()
	var recoveryLog strings.Builder
	r := engine(&recoveryLog)
	if code := request(r, "/orders/panic"); code != http.StatusInternalServerError {
		t.Fatalf("gin.Recovery answers 500: %d", code)
	}
	fita.Flush(2 * time.Second)
	sent := ingest.Errors()
	if len(sent) != 1 || testingest.ErrorValue(sent[0]) != "the handler broke" {
		t.Fatalf("expected the panic, once: %v", sent)
	}
	ev := sent[0]
	if ev["user"].(map[string]any)["id"] != "u_4932" || ev["tags"].(map[string]any)["flag.new-checkout"] != "on" {
		t.Fatalf("the user and the flag: %v %v", ev["user"], ev["tags"])
	}
	if !strings.Contains(recoveryLog.String(), "the handler broke") {
		t.Fatalf("gin.Recovery writes the stack, as without Fita: %q", recoveryLog.String())
	}
}

func TestTheErrorOfA5xxGoesOnceAndA4xxDoesNotGo(t *testing.T) {
	ingest.Reset()
	r := engine(&strings.Builder{})
	if code := request(r, "/orders/error"); code != http.StatusBadGateway {
		t.Fatalf("the app's status: %d", code)
	}
	request(r, "/orders/captured")
	request(r, "/orders/404")
	request(r, "/orders/1")
	fita.Flush(2 * time.Second)
	sent := ingest.Errors()
	var values []string
	for _, ev := range sent {
		values = append(values, testingest.ErrorValue(ev))
	}
	slices.Sort(values) // errors go in parallel, and arrive in any order
	if strings.Join(values, ",") != "already sent,gateway down" {
		t.Fatalf("the errors: %v", values)
	}
}

func TestTheRequestBecomesASpanNamedByTheGinRoute(t *testing.T) {
	ingest.Reset()
	fake := &testingest.FakeSpans{}
	t.Cleanup(fake.Install())
	r := engine(&strings.Builder{})
	request(r, "/orders/error?token=x")
	spans := fake.Snapshot()
	if len(spans) != 1 {
		t.Fatalf("expected one span, got %d", len(spans))
	}
	s := spans[0].Get()
	if s.Name != "GET /orders/:id" || s.Attributes["http.response.status_code"] != http.StatusBadGateway || s.Error != "gateway down" || !s.Ended {
		t.Fatalf("the span: %+v", s)
	}
}

func TestTheDurationGoesByTheGinRouteOncePerRequest(t *testing.T) {
	fita.Flush(2 * time.Second) // what the other tests left in the aggregator, which is a single one
	ingest.Reset()
	r := engine(&strings.Builder{})
	for _, path := range []string{"/orders/88231", "/orders/2", "/orders/error", "/orders/panic", "/nothing/88231"} {
		request(r, path)
	}
	// inside fitahttp.Handler, the request counts only once, with gin's route
	request(fitahttp.Handler(r), "/orders/3")
	fita.Flush(2 * time.Second)
	want := "GET - 404 x1,GET /orders/:id 200 x3,GET /orders/:id 500 x1,GET /orders/:id 502 x1"
	if got := strings.Join(ingest.Requests(), ","); got != want {
		t.Fatalf("got %s, want %s", got, want)
	}
	if body := strings.Join(ingest.Bodies("/v1/metrics"), ""); strings.Contains(body, "/88231") {
		t.Fatalf("the address went out: %s", body)
	}
}

func TestWhoGaveUpBeforeTheGinAnswerCountsWithoutStatus(t *testing.T) {
	fita.Flush(2 * time.Second) // what the other tests left in the aggregator, which is a single one
	ingest.Reset()
	r := gin.New()
	r.Use(fitagin.Middleware())
	ctx, cancel := context.WithCancel(context.Background())
	r.GET("/slow", func(c *gin.Context) {
		cancel()
		c.String(http.StatusInternalServerError, "nobody receives this")
	})
	r.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/slow", nil).WithContext(ctx))
	fita.Flush(2 * time.Second)
	if got := strings.Join(ingest.Requests(), ","); got != "GET /slow - x1" {
		t.Fatalf("got %s", got)
	}
}

// The panic with an object: the span status does not carry the password either.
func TestThePanicWithAnObjectDoesNotPutThePasswordInTheSpan(t *testing.T) {
	fita.Flush(2 * time.Second) // what the other tests left in the queue
	ingest.Reset()
	fake := &testingest.FakeSpans{}
	t.Cleanup(fake.Install())
	r := gin.New()
	r.Use(gin.RecoveryWithWriter(&strings.Builder{}), fitagin.Middleware())
	r.GET("/", func(*gin.Context) { panic(struct{ Password string }{"secret-123"}) })
	request(r, "/")
	if s := fake.Snapshot()[0].Get(); s.Error != `{"Password":"[redacted]"}` {
		t.Fatalf("the span status: %q", s.Error)
	}
	fita.Flush(2 * time.Second)
	if sent := ingest.Errors(); len(sent) != 1 || testingest.ErrorValue(sent[0]) != `{"Password":"[redacted]"}` {
		t.Fatalf("the error: %v", sent)
	}
}

func TestTheErrorHasTheRouteOfGinAndTheProbeIsNotMeasured(t *testing.T) {
	fita.Flush(2 * time.Second)
	ingest.Reset()
	h := engine(&strings.Builder{})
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
