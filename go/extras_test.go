package fita

// The calls around the rest: heartbeats, the span of the app's own, the function handler and every flag at once. And
// what fita.Init says about its options.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"log/slog"
	"math"
	"net"
	"net/http"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"

	"fita.sh/go/internal/bridge"
)

// withoutPlatformRelease takes away the commit the hosting platform or the CI gives, which counts as the release:
// GitHub Actions sets GITHUB_SHA in every job.
func withoutPlatformRelease(t *testing.T) {
	t.Helper()
	for _, name := range releaseVars {
		t.Setenv(name, "")
	}
}

// ----- heartbeats -----

func TestWithHeartbeatSaysHowTheJobWentAndGivesBackItsError(t *testing.T) {
	withoutPlatformRelease(t)
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{Env: "staging"})
	broke := errors.New("no space")
	if err := c.WithHeartbeat("ok-job", func() error { time.Sleep(20 * time.Millisecond); return nil }); err != nil {
		t.Fatal(err)
	}
	if err := c.WithHeartbeat("bad-job", func() error { return broke }); err != broke {
		t.Fatalf("the job's error: %v", err)
	}
	func() {
		defer func() {
			if v := recover(); v != "boom" {
				t.Errorf("the job's panic: %v", v)
			}
		}()
		_ = c.WithHeartbeat("panic-job", func() error { panic("boom") })
	}()
	c.Flush(2 * time.Second)
	got := map[string]string{}
	for _, r := range f.waitFor(t, "/api/1/envelope/", 3) {
		body := decodeJSON(t, []byte(strings.Split(string(r.Body), "\n")[2])).(map[string]any)
		took, err := body["duration"].(json.Number).Float64()
		if err != nil || took < 0 || took > 5 || (body["monitor_slug"] == "ok-job" && took < 0.02) || body["release"] != nil {
			t.Fatalf("the check-in: %v", body)
		}
		got[str(body["monitor_slug"])] = str(body["status"])
	}
	if fmt.Sprint(got) != "map[bad-job:error ok-job:ok panic-job:error]" {
		t.Fatalf("the check-ins: %v", got)
	}
	if c.WithHeartbeat("nothing", nil) != nil {
		t.Fatal("a nil job")
	}
}

func TestInDevelopmentTheHeartbeatIsOnlyWritten(t *testing.T) {
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{Env: "development"})
	c.Heartbeat("backup", Failed)
	c.Flush(time.Second)
	if len(f.at("/api/1/envelope/")) != 0 || !strings.Contains(out.String(), "(development, not sent) check-in backup error") {
		t.Fatalf("wrote %q", out.String())
	}
}

// ----- the span -----

// spanning is a tracing package that starts spans, in memory.
type spanning struct {
	fakeTracing
	started []string
	span    *memorySpan
	breaks  bool
}

type memorySpan struct {
	attributes map[string]any
	problem    string
	ended      int
}

func (s *memorySpan) SetAttributes(map[string]any) {}
func (s *memorySpan) SetName(string)               {}
func (s *memorySpan) SetError(m string)            { s.problem = m }
func (s *memorySpan) RecordError(err error)        { s.problem = err.Error() }
func (s *memorySpan) End()                         { s.ended++ }

func (s *spanning) Start(ctx context.Context, name string, _ bridge.SpanKind, attributes map[string]any) (context.Context, bridge.Span) {
	if s.breaks {
		panic("the tracing package broke")
	}
	s.started = append(s.started, name)
	s.span = &memorySpan{attributes: attributes}
	return context.WithValue(ctx, spanKey{}, "inside"), s.span
}
func (s *spanning) Active(context.Context) bool                                { return true }
func (s *spanning) Extract(ctx context.Context, _ http.Header) context.Context { return ctx }
func (s *spanning) Inject(context.Context, http.Header)                        {}

func TestSpanMeasuresTheFunctionAndMarksItsError(t *testing.T) {
	tr := &spanning{}
	withTracing(t, tr)
	type plan string
	err := Span(bg, strings.Repeat("n", 300), func(ctx context.Context) error {
		if ctx.Value(spanKey{}) != "inside" {
			t.Error("the ctx of the inside")
		}
		return errors.New("refused")
	}, Fields{"gateway": plan("pix"), "tries": 2}, Fields{"price": 1.5, "last": true, "list": []int{1}})
	if err == nil || err.Error() != "refused" || tr.span.problem != "refused" || tr.span.ended != 1 || len(tr.started[0]) != maxSpanName {
		t.Fatalf("the span: %+v, %v", tr.span, err)
	}
	if got := fmt.Sprintf("%#v", tr.span.attributes); got != `map[string]interface {}{"gateway":"pix", "last":true, "list":"[1]", "price":1.5, "tries":2}` {
		t.Fatalf("the attributes: %s", got)
	}
	func() {
		defer func() {
			if recover() != "boom" {
				t.Error("the panic did not go on")
			}
		}()
		_ = Span(bg, "panics", func(context.Context) error { panic("boom") })
	}()
	if tr.span.problem != "boom" || tr.span.ended != 1 {
		t.Fatalf("the span of the panic: %+v", tr.span)
	}
}

func TestSpanOnlyRunsTheFunctionWithoutTheTraces(t *testing.T) {
	ran := 0
	run := func(context.Context) error { ran++; return nil }
	_ = Span(bg, "no traces", run)
	withTracing(t, &spanning{breaks: true})
	_ = Span(bg, "a defect in the traces", run)
	withTracing(t, &spanning{})
	_ = Span(bg, "", run)
	if err := Span(bg, "nothing", nil); err != nil || ran != 3 {
		t.Fatalf("ran %d times", ran)
	}
}

// ----- the function handler -----

func TestTheWrappedHandlerSendsBeforeItAnswers(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	asDefault(t, c)
	broke := errors.New("the queue is gone")
	handler := WrapHandler(func(ctx context.Context, n int) (string, error) {
		ctx = WithFields(WithUser(ctx, fmt.Sprint("u", n)), Fields{"n": n})
		Info(ctx, fmt.Sprint("event ", n), nil)
		switch n {
		case 1:
			return "done", nil
		case 2:
			return "", broke
		}
		panic("boom")
	})
	if out, err := handler(bg, 1); out != "done" || err != nil {
		t.Fatalf("answered %q, %v", out, err)
	}
	if got := messages(f.items(t, "/v1/logs")); len(got) != 1 {
		t.Fatalf("answered before the log arrived: %v", got)
	}
	if _, err := handler(bg, 2); err != broke {
		t.Fatalf("the error: %v", err)
	}
	func() {
		defer func() {
			if recover() != "boom" {
				t.Error("the panic did not go on")
			}
		}()
		_, _ = handler(bg, 3)
	}()
	events := eventsOf(t, f, 2)
	for i, want := range []string{"the queue is gone", "boom"} {
		last := lastValue(t, events[i])
		mechanism := last["mechanism"].(map[string]any)
		n := fmt.Sprint(i + 2)
		if last["value"] != want || mechanism["type"] != "aws-lambda" || mechanism["handled"] != false || events[i]["user"].(map[string]any)["id"] != "u"+n || fmt.Sprint(events[i]["extra"].(map[string]any)["n"]) != n {
			t.Fatalf("the event: %v", events[i])
		}
		if got := steps(events[i]); len(got) != 1 || got[0]["message"] != "event "+n {
			t.Fatalf("the steps: %v", got)
		}
	}
}

func TestTheWrappedHandlerDoesNotWaitPastItsDeadline(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.status["/v1/logs"] = http.StatusServiceUnavailable })
	c, _ := testClient(t, f, Options{})
	asDefault(t, c)
	ctx, cancel := context.WithTimeout(bg, 200*time.Millisecond)
	defer cancel()
	started := time.Now()
	_, _ = WrapHandler(func(ctx context.Context, _ any) (any, error) { Info(ctx, "x", nil); return nil, nil })(ctx, nil)
	if took := time.Since(started); took > time.Second {
		t.Fatalf("held the handler for %s", took)
	}
}

// ----- every flag at once -----

func TestAllFlagsDoNotCountAsSeenAndTheBrowserOnesAreTheMarked(t *testing.T) {
	f := newFakeIngest(t)
	open := toggle("open", true)
	open["client_side"] = true
	secret := toggle("secret", true)
	secret["client_side"] = false
	f.set(func(f *fakeIngest) { f.rules = []any{open, secret} })
	c, out := testClient(t, f, Options{Release: "v1"})
	c.Ready(5 * time.Second)
	ctx := c.WithUser(bg, "ana")
	want := FlagDecision{Variant: "on", Value: "true"}
	if all := c.AllFlags(ctx); len(all) != 2 || all["secret"] != want {
		t.Fatalf("all: %v", all)
	}
	if browser := c.BrowserFlags(ctx); len(browser) != 1 || browser["open"] != want {
		t.Fatalf("the browser's: %v", browser)
	}
	c.Flush(time.Second)
	if n := len(f.at("/v1/events")); n != 0 || out.String() != "" {
		t.Fatalf("%d exposures, and %q", n, out.String())
	}
}

func TestWithoutTheMarkTheBrowserGetsNoFlagAndTheAppIsTold(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.rules = []any{toggle("a", true)} })
	c, out := testClient(t, f, Options{})
	c.Ready(5 * time.Second)
	if got := c.BrowserFlags(bg); len(got) != 0 || !strings.Contains(out.String(), "BrowserFlags gives none") {
		t.Fatalf("%v, and %q", got, out.String())
	}
}

func TestHTMLJSONCannotCloseTheTag(t *testing.T) {
	got := HTMLJSON(map[string]any{"x": "</script><!-- & \u2028\u2029"})
	if strings.ContainsAny(got, "<>&\u2028\u2029") || decodeJSON(t, []byte(got)).(map[string]any)["x"] != "</script><!-- & \u2028\u2029" {
		t.Fatalf("%s", got)
	}
	for _, v := range []any{func() {}, math.NaN(), explodingJSON{}} {
		if got := HTMLJSON(v); got != "null" {
			t.Errorf("%T: %s", v, got)
		}
	}
}

type explodingJSON struct{}

func (explodingJSON) MarshalJSON() ([]byte, error) { panic("x") }

// ----- the exposure -----

func TestTheExposureGoesOncePerVariantAndOfACohortOnlyAfterTheAnswer(t *testing.T) {
	f := newFakeIngest(t)
	byPlan := onlyFor("by-plan", map[string]any{"kind": "property", "prop": "plan", "op": "=", "value": "pro"})
	f.set(func(f *fakeIngest) { f.rules = []any{byPlan, cohortFlag()} })
	c, _ := testClient(t, f, Options{})
	c.Ready(5 * time.Second)
	free := c.WithUser(bg, "ana", Traits{Properties: Fields{"plan": "free"}})
	pro := c.WithUser(bg, "ana", Traits{Properties: Fields{"plan": "pro"}})
	for range 3 {
		c.Flag(free, "by-plan", false)
		c.Flag(pro, "by-plan", false)
	}
	c.Flag(c.WithUser(bg, "bia"), "beta", false) // the question has only just gone
	c.Flush(2 * time.Second)
	var got []string
	for _, e := range f.items(t, "/v1/events") {
		got = append(got, fmt.Sprint(e["flag"], "=", e["variant"]))
	}
	if strings.Join(got, ",") != "by-plan=off,by-plan=on" {
		t.Fatalf("the exposures: %v", got)
	}
}

// ----- the options -----

func TestTheFlagsIntervalStaysWithinRange(t *testing.T) {
	for asked, want := range map[time.Duration]time.Duration{0: 30 * time.Second, time.Millisecond: time.Second, -1: time.Second, 2 * time.Hour: time.Hour, 5 * time.Second: 5 * time.Second} {
		warned := ""
		cfg := newConfig(Options{Key: testKey, Release: "v1", FlagsInterval: asked}, func(_, m string) { warned += m })
		if cfg.flagsInterval != want || (warned != "") != (asked != 0 && asked != want) {
			t.Errorf("%s: %s, and warned %q", asked, cfg.flagsInterval, warned)
		}
	}
}

func TestEachWrongOptionIsSaidOnce(t *testing.T) {
	t.Setenv("FITA_TRACE_ROUTINE", "true")
	for want, o := range map[string]Options{
		"Burst takes numbers from zero up: using 10000 logs per 5s.": {Burst: Burst{Max: -1}},
		"BufferBytes of -1 is not valid: using 10485760 (10 MB).":    {BufferBytes: -1},
		"IgnoreErrorPatterns has a nil expression":                   {IgnoreErrorPatterns: []*regexp.Regexp{nil}},
		"TracePropagationPatterns has a nil expression":              {TracePropagationPatterns: []*regexp.Regexp{nil}},
		"SampleRate goes from 0 to 1, and 10 is outside: using 1":    {SampleRate: 10},
	} {
		c, out := testClient(t, newFakeIngest(t), func() Options { o.Release = "v1"; return o }())
		if got := out.String(); !strings.Contains(got, want) || strings.Count(got, "\n") != 1 || c.cfg.Load() == nil {
			t.Errorf("%q: %q", want, got)
		}
	}
	for name, value := range map[string]string{"FITA_TRACE_ROUTINE": "sure", "FITA_IGNORE_STATIC_ASSETS": "2", "FITA_SAMPLE_RATE": "-1"} {
		t.Run(name, func(t *testing.T) {
			t.Setenv(name, value)
			_, out := testClient(t, newFakeIngest(t), Options{Release: "v1"})
			if got := out.String(); !strings.Contains(got, name) || strings.Count(got, "\n") != 1 {
				t.Errorf("%q", got)
			}
		})
	}
}

func TestTheVariablesOfTheRequestsWinOverTheCode(t *testing.T) {
	t.Setenv("FITA_TRACE_ROUTINE", "true")
	t.Setenv("FITA_IGNORE_STATIC_ASSETS", "false")
	if cfg := newConfig(Options{Key: testKey, IgnorePaths: []string{"/ping"}}, quiet); cfg.skipsRequest("GET", "/ping") || cfg.skipsRequest("GET", "/x.css") {
		t.Fatal("the variables keep everything")
	}
	t.Setenv("FITA_TRACE_ROUTINE", "off")
	t.Setenv("FITA_IGNORE_STATIC_ASSETS", "yes")
	t.Setenv("FITA_IGNORE_PATHS", "/pong")
	cfg := newConfig(Options{Key: testKey, TraceRoutine: true, TraceStaticAssets: true, IgnorePaths: []string{"/ping"}}, quiet)
	for _, path := range []string{"/ping", "/pong", "/healthz", "/x.css"} {
		if !cfg.skipsRequest("GET", path) {
			t.Errorf("%s was kept", path)
		}
	}
}

func TestACallBeforeInitIsSaidOnce(t *testing.T) {
	c := newClient()
	out := &syncBuffer{}
	c.stderr = out
	c.Info(bg, "lost", nil)
	c.Track(bg, "lost", nil)
	if got := out.String(); strings.Count(got, "\n") != 1 || !strings.Contains(got, "fita.Info was used before fita.Init") {
		t.Fatalf("the warning: %q", got)
	}
	t.Setenv("FITA_ENABLED", "false")
	off := newClient()
	off.stderr = out
	off.Info(bg, "x", nil)
	off.Init(Options{Key: testKey})
	off.Info(bg, "x", nil)
	if strings.Count(out.String(), "\n") != 1 {
		t.Fatalf("turned off, it says nothing: %q", out.String())
	}
}

func TestWithoutAReleaseItSaysSo(t *testing.T) {
	withoutPlatformRelease(t)
	f := newFakeIngest(t)
	for env, want := range map[string]int{"production": 1, "development": 0} {
		_, out := testClient(t, f, Options{Env: env})
		if strings.Count(out.String(), "no release: set FITA_RELEASE") != want {
			t.Errorf("%s: %q", env, out.String())
		}
	}
}

// ----- the logs over the cap and the ones in JSON -----

func TestTheLogsOverTheCapAreCountedAndTheStepStays(t *testing.T) {
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{Release: "v1", Burst: Burst{Max: 2, Period: time.Hour}})
	ctx := receivedRequest("/x", "")
	for i := range 5 {
		c.Info(ctx, fmt.Sprint("info ", i), nil)
	}
	c.Warn(ctx, "a warning", nil)
	c.CaptureError(ctx, errors.New("x"), nil)
	c.Flush(2 * time.Second)
	logs := f.items(t, "/v1/logs")
	if got := strings.Join(messages(logs), ","); got != "info 0,info 1,a warning,fita: 3 logs dropped by the burst cap" {
		t.Fatalf("the logs: %s", got)
	}
	if last := logs[3]; last["level"] != "warn" || last["fita.dropped"] != json.Number("3") || last["service"] == nil {
		t.Fatalf("the summary: %v", last)
	}
	if n := len(steps(eventsOf(t, f, 1)[0])); n != 6 {
		t.Fatalf("%d steps", n)
	}
	if !strings.Contains(out.String(), "3 logs dropped by the burst cap (Options.Burst)") {
		t.Fatalf("the warning: %q", out.String())
	}
}

func TestTheIgnoredErrorDoesNotGo(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{IgnoreErrors: []string{"context canceled"}, IgnoreErrorPatterns: []*regexp.Regexp{regexp.MustCompile(`^brokenPointer: `)}})
	if c.CaptureError(bg, fmt.Errorf("query: %w", context.Canceled), nil) != "" || c.CaptureError(bg, &brokenPointer{"7"}, nil) != "" {
		t.Fatal("an ignored error got an id")
	}
	c.CaptureError(bg, errors.New("this one goes"), nil)
	c.Flush(2 * time.Second)
	if n := len(f.at("/api/1/envelope/")); n != 1 {
		t.Fatalf("%d errors", n)
	}
}

func TestTheLineInJSONFromTheLogPackageBecomesALogWithFields(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	previous, flags, writer := slog.Default(), log.Flags(), log.Writer()
	t.Cleanup(func() { slog.SetDefault(previous); log.SetFlags(flags); log.SetOutput(writer) })
	slog.SetDefault(slog.New(c.SlogHandler(nil)))
	log.Print(`{"message":"payment queued","severity":"warning","gateway":"pix","password":"x"}`)
	slog.Info(`{"msg":"from slog","order":1}`, "order", 2)
	log.Print("plain {text}")
	c.Flush(2 * time.Second)
	got := f.items(t, "/v1/logs")
	if got[0]["message"] != "payment queued" || got[0]["level"] != "warn" || got[0]["gateway"] != "pix" || got[0]["password"] != Redacted || got[0]["severity"] != nil {
		t.Fatalf("the line: %v", got[0])
	}
	if got[1]["message"] != "from slog" || got[1]["order"] != json.Number("2") || got[2]["message"] != "plain {text}" {
		t.Fatalf("the others: %v", got[1:])
	}
}

// ----- the error as a field -----

// awsError answers as the AWS SDK's do, by methods.
type awsError struct{}

func (awsError) Error() string       { return "slow down" }
func (awsError) ErrorCode() string   { return "SlowDown" }
func (awsError) HTTPStatusCode() int { return 503 }

type httpError struct{ Status string }

func (httpError) Error() string   { return "bad gateway" }
func (httpError) StatusCode() int { return 502 }

// mysqlError has the shape of go-sql-driver's, and pgError that of pgx's.
type mysqlError struct {
	Number   uint16
	SQLState [5]byte
	Message  string
}

func (e *mysqlError) Error() string { return e.Message }

type pgError struct {
	Severity, Code, Message, Detail, SchemaName, TableName, ColumnName, ConstraintName string
	Position                                                                           int32
}

func (e *pgError) Error() string    { return e.Message }
func (e *pgError) SQLState() string { return e.Code }

type stateError struct{ Code int }

func (stateError) Error() string    { return "x" }
func (stateError) SQLState() string { return "40001" }

type onlyState struct{}

func (onlyState) Error() string    { return "x" }
func (onlyState) SQLState() string { return "40001" }

type brokenDetails struct{}

func (brokenDetails) Error() string     { return "x" }
func (brokenDetails) ErrorCode() string { panic("it broke") }

func TestTheDetailsOfTheErrorsOfTheSystemAndOfTheDrivers(t *testing.T) {
	_, dial := net.DialTimeout("tcp", "127.0.0.1:1", time.Second)
	_, missing := os.Open("/does/not/exist")
	var nilPg *pgError
	for name, tc := range map[string]struct {
		err  error
		want string
	}{
		"a refused connection": {dial, `{"address":"127.0.0.1","code":"ECONNREFUSED","errno":111,"port":1,"syscall":"connect"}`},
		"a missing file":       {missing, `{"code":"ENOENT","errno":2}`},
		"a name that is not":   {&net.DNSError{Name: "db.internal", Err: "no such host"}, `{"hostname":"db.internal"}`},
		"the AWS SDK":          {awsError{}, `{"code":"SlowDown","statusCode":503}`},
		"an HTTP client":       {httpError{Status: "502 Bad Gateway"}, `{"status":"502 Bad Gateway","statusCode":502}`},
		"MySQL":                {&mysqlError{Number: 1062, SQLState: [5]byte{'2', '3', '0', '0', '0'}, Message: "Duplicate entry"}, `{"errno":1062,"sqlState":"23000"}`},
		"Postgres":             {&pgError{Severity: "ERROR", Code: "23505", Detail: "Key (email)=(ana@example.com)", SchemaName: "public", TableName: "users", ConstraintName: "users_email_key", Position: 3}, `{"code":"23505","constraint":"users_email_key","schema":"public","severity":"ERROR","table":"users"}`},
		"a state and a code":   {stateError{Code: 7}, `{"code":7,"sqlState":"40001"}`},
		"only a state":         {onlyState{}, `{"code":"40001"}`},
		"a nil pointer":        {nilPg, `{}`},
		"a defect in it":       {brokenDetails{}, `{}`},
	} {
		if got := asJSON(t, errorDetails(fmt.Errorf("around: %w", tc.err))); got != tc.want {
			t.Errorf("%s: got %s, want %s", name, got, tc.want)
		}
	}
}

func TestAGroupWithoutAMessageInALogFieldKeepsTheErrorsInside(t *testing.T) {
	got := asJSON(t, clean(errorGroup{errors: []error{nil, errors.New("a")}}))
	if got != `{"errors":[{"message":"a","name":"errorString"}],"message":"a","name":"errorGroup"}` {
		t.Fatalf("the group: %s", got)
	}
}

func TestTheAddressOfTheSpanOfACall(t *testing.T) {
	c, _ := testClient(t, newFakeIngest(t), Options{TracePropagationTargets: []string{"*"}, Breadcrumbs: Breadcrumbs{FullPaths: true}})
	requests := bridge.CurrentSink().(bridge.Requests)
	for in, want := range map[string]string{
		"HTTPS://API.shop.com:443/a/../b?x=1#y": "https://api.shop.com/b?x=1",
		"http://shop.com:80":                    "http://shop.com/",
		"http://[::1]:8080/ana@example.com":     "http://[::1]:8080/ana@example.com",
		"mailto:ana@example.com":                "mailto:",
		"http:///x":                             "",
	} {
		if got := requests.CleanAddress(in); got != want {
			t.Errorf("%s: got %q, want %q", in, got, want)
		}
	}
	if !requests.Propagates("http://a.com/") || !requests.Skips("GET", "/healthz") || requests.Skips("GET", "/a") || c == nil {
		t.Error("the targets or the probe")
	}
	if got := shortText(strings.Repeat("é", 10000)); len([]rune(got)) != maxCrumbText {
		t.Errorf("a huge message: %d", len([]rune(got)))
	}
}

func TestAnErrorAsAFieldGoesWholeAndNeverTheValuesOfTheRow(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	broken := &driverError{Code: "23505", Table: "users", ConstraintName: "users_email_key", Detail: "Key (email)=(ana@example.com)", SQL: "insert ana@example.com"}
	err := fmt.Errorf("sign up: %w", broken)
	c.Error(bg, "with Err", Err(err))
	slog.New(c.SlogHandler(nil)).Error("with slog", "error", errors.Join(err, errors.New("other")))
	c.CaptureError(bg, err, nil)
	c.Flush(2 * time.Second)
	logs := f.items(t, "/v1/logs")
	want := map[string]any{"name": "wrapError", "message": "sign up: the query failed", "cause": map[string]any{
		"name": "driverError", "message": "the query failed", "code": "23505", "table": "users", "constraint": "users_email_key",
	}}
	if !sameJSON(t, logs[0]["error"], want) {
		t.Fatalf("the field: %v", logs[0]["error"])
	}
	if inside := logs[1]["error"].(map[string]any)["errors"].([]any); len(inside) != 2 || !sameJSON(t, inside[0], want) {
		t.Fatalf("the group: %v", logs[1]["error"])
	}
	if extra := eventsOf(t, f, 1)[0]["extra"].(map[string]any); extra["error.code"] != "23505" || extra["error.table"] != "users" || extra["error.detail"] != nil {
		t.Fatalf("the error: %v", extra)
	}
	for _, r := range append(f.at("/v1/logs"), f.at("/api/1/envelope/")...) {
		if strings.Contains(string(r.Body), "ana@example.com") {
			t.Fatalf("a value of the row went out: %s", r.Body)
		}
	}
	if Err(nil) != nil {
		t.Fatal("without an error, no field")
	}
}
