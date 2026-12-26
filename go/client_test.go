package fita

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"go/parser"
	"go/token"
	"log/slog"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"
)

var bg = context.Background()

func toggle(key string, on bool) map[string]any {
	return map[string]any{
		"key": key, "kind": "toggle", "on": on, "fallback": "off", "rest": "off",
		"variants": []any{map[string]any{"key": "on", "value": "true"}, map[string]any{"key": "off", "value": "false"}},
		"rules":    []any{map[string]any{"who": map[string]any{"kind": "everyone"}, "percent": 100, "split": map[string]any{"on": 100}}},
	}
}

func messages(logs []map[string]any) []string {
	var out []string
	for _, l := range logs {
		out = append(out, fmt.Sprint(l["message"]))
	}
	return out
}

// ----- logs -----

func TestLogsGoInBatchesWithTheKeyInTheHeaderAndNeverInTheAddress(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{Service: "checkout"})
	c.Info(bg, "one", Fields{"order": 1})
	c.Warn(bg, "two", nil)
	if !c.Flush(2 * time.Second) {
		t.Fatal("the flush did not finish")
	}
	reqs := f.at("/v1/logs")
	if len(reqs) != 1 {
		t.Fatalf("expected one batch, got %d", len(reqs))
	}
	r := reqs[0]
	if r.Headers.Get("authorization") != "Bearer "+testKey || r.Query != "" || strings.Contains(r.Path, testKey) {
		t.Fatalf("the key must go only in the header: %v %q", r.Headers, r.Query)
	}
	if r.Headers.Get("user-agent") != "fita-sh-go/"+Version {
		t.Fatalf("user-agent: %q", r.Headers.Get("user-agent"))
	}
	logs := f.items(t, "/v1/logs")
	if got := messages(logs); strings.Join(got, ",") != "one,two" {
		t.Fatalf("messages: %v", got)
	}
	first := logs[0]
	if first["level"] != "info" || first["service"] != "checkout" || first["env"] != "production" || fmt.Sprint(first["order"]) != "1" {
		t.Fatalf("the log does not have what was expected: %v", first)
	}
	if _, err := time.Parse(time.RFC3339, first["dt"].(string)); err != nil {
		t.Fatalf("dt: %v", first["dt"])
	}
}

// The Portuguese names (senha, cartao) are here on purpose: the redaction knows them too.
func TestPasswordAndCPFDoNotLeaveEvenIfBeforeSendPutsThemBack(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{BeforeSend: func(kind string, data map[string]any) map[string]any {
		data["senha"] = "put back"
		data["note"] = "cpf 529.982.247-25"
		return data
	}})
	c.Info(bg, "charging", Fields{"password": "x", "cpf": "529.982.247-25", "cartao": "4111 1111 1111 1111"})
	c.Flush(2 * time.Second)
	log := f.items(t, "/v1/logs")[0]
	for _, k := range []string{"senha", "password", "cpf", "cartao"} {
		if log[k] != Redacted {
			t.Fatalf("%s went out: %v", k, log[k])
		}
	}
	if log["note"] != "cpf [redacted]" {
		t.Fatalf("the CPF in the text went out: %v", log["note"])
	}
}

func TestBeforeSendCanDropAndChange(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{BeforeSend: func(kind string, data map[string]any) map[string]any {
		if data["message"] == "drop" {
			return nil
		}
		data["message"] = "changed"
		return data
	}})
	c.Info(bg, "drop", nil)
	c.Info(bg, "keep", nil)
	c.Flush(2 * time.Second)
	if got := messages(f.items(t, "/v1/logs")); strings.Join(got, ",") != "changed" {
		t.Fatalf("messages: %v", got)
	}
}

func TestTheRedactOptionAllowsAnExactNameAndWarnsWhenItIsACredentials(t *testing.T) {
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{Redact: RedactOptions{Allow: []string{"cpf", "password"}, Fields: []string{"badge"}}})
	c.Info(bg, "x", Fields{"cpf": "529.982.247-25", "password": "y", "badge": 7})
	c.Flush(2 * time.Second)
	log := f.items(t, "/v1/logs")[0]
	if log["cpf"] != "[redacted]" && log["cpf"] != "529.982.247-25" {
		t.Fatalf("cpf: %v", log["cpf"])
	}
	if log["password"] != "y" || log["badge"] != Redacted {
		t.Fatalf("what the app chose: %v", log)
	}
	if !strings.Contains(out.String(), "Redact.Allow lets password through: the value goes to Fita in the clear.") {
		t.Fatalf("the warning is missing: %q", out.String())
	}
}

func TestBelowTheMinimumLevelDoesNotLeaveAndOutsideProductionTheDefaultIsDebug(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{LogLevel: "warn"})
	c.Debug(bg, "d", nil)
	c.Info(bg, "i", nil)
	c.Error(bg, "e", nil)
	c.Flush(2 * time.Second)
	if got := messages(f.items(t, "/v1/logs")); strings.Join(got, ",") != "e" {
		t.Fatalf("messages: %v", got)
	}

	g := newFakeIngest(t)
	c2, _ := testClient(t, g, Options{Env: "staging"})
	c2.Debug(bg, "d", nil)
	c2.Flush(2 * time.Second)
	if got := messages(g.items(t, "/v1/logs")); strings.Join(got, ",") != "d" {
		t.Fatalf("messages: %v", got)
	}
}

// ----- slog -----

func TestWhatTheAppWritesWithSlogAlsoGoesAndTheAppHandlerKeepsWriting(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	var app bytes.Buffer
	logger := slog.New(c.SlogHandler(slog.NewTextHandler(&app, &slog.HandlerOptions{Level: slog.LevelInfo})))
	ctx := WithUser(bg, "u1")
	logger.With("component", "billing").WithGroup("order").DebugContext(ctx, "does not pass the app's level")
	logger.With("component", "billing").WithGroup("order").InfoContext(ctx, "order confirmed", "id", 88231, "token", "abc", slog.Group("shipping", "amount", 12.5))
	logger.Error("it went wrong", "err", errors.New("it fell over"))
	c.Flush(2 * time.Second)
	if !strings.Contains(app.String(), "order confirmed") || strings.Contains(app.String(), "does not pass") {
		t.Fatalf("the app's handler: %q", app.String())
	}
	logs := f.items(t, "/v1/logs")
	if got := messages(logs); strings.Join(got, ",") != "order confirmed,it went wrong" {
		t.Fatalf("messages: %v", got)
	}
	l := logs[0]
	order := l["order"].(map[string]any)
	if l["logger"] != "slog" || l["component"] != "billing" || fmt.Sprint(order["id"]) != "88231" || order["token"] != Redacted || l["user_id"] != "u1" {
		t.Fatalf("the slog log: %v", l)
	}
	if fmt.Sprint(order["shipping"].(map[string]any)["amount"]) != "12.5" {
		t.Fatalf("the group: %v", order)
	}
	errLog := logs[1]
	if errLog["level"] != "error" || errLog["err"].(map[string]any)["message"] != "it fell over" {
		t.Fatalf("the error in slog: %v", errLog)
	}
}

func TestSlogWithoutANextHandlerUsesTheSDKLevel(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{LogLevel: "warn"})
	logger := slog.New(c.SlogHandler(nil))
	logger.Info("does not go")
	logger.Warn("goes")
	c.Flush(2 * time.Second)
	if got := messages(f.items(t, "/v1/logs")); strings.Join(got, ",") != "goes" {
		t.Fatalf("messages: %v", got)
	}
}

// ----- errors -----

type gatewayError struct{ cause error }

func (e *gatewayError) Error() string { return "gateway down" }
func (e *gatewayError) Unwrap() error { return e.cause }

func chargeForTheTest(c *Client, ctx context.Context) string {
	err := &gatewayError{cause: fmt.Errorf("database timeout: %w", errors.New("connection refused"))}
	return c.CaptureError(ctx, err, Fields{"order": 88231, "password": "x"})
}

func TestErrorsGoInTheSentryEnvelopeWithTheChainTheUserAndTheStack(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{Release: "r1"})
	ctx := WithUser(bg, "u_1")
	c.Identify(ctx, "u_1", Traits{Email: "ana@example.com"})
	id := chargeForTheTest(c, ctx)
	if !regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(id) {
		t.Fatalf("id: %q", id)
	}
	r := f.waitFor(t, "/api/1/envelope/", 1)[0]
	auth := r.Headers.Get("x-sentry-auth")
	if auth != "Sentry sentry_version=7, sentry_key="+testKey+", sentry_client=fita-sh-go/"+Version || r.Headers.Get("authorization") != "" {
		t.Fatalf("x-sentry-auth: %q", auth)
	}
	ev := r.event(t)
	if ev["event_id"] != id || ev["platform"] != "go" || ev["environment"] != "production" || ev["release"] != "r1" {
		t.Fatalf("event: %v", ev)
	}
	values := ev["exception"].(map[string]any)["values"].([]any)
	if len(values) != 3 {
		t.Fatalf("the chain: %v", values)
	}
	deepest, last := values[0].(map[string]any), values[2].(map[string]any)
	if deepest["value"] != "connection refused" || deepest["type"] != "errorString" || deepest["module"] != "errors" {
		t.Fatalf("the deepest cause: %v", deepest)
	}
	if last["type"] != "gatewayError" || last["module"] != ownPrefix || last["value"] != "gateway down" {
		t.Fatalf("the app's error: %v", last)
	}
	mech := last["mechanism"].(map[string]any)
	if mech["type"] != "generic" || mech["handled"] != true {
		t.Fatalf("mechanism: %v", mech)
	}
	frames := last["stacktrace"].(map[string]any)["frames"].([]any)
	top := frames[len(frames)-1].(map[string]any)
	if top["function"] != "chargeForTheTest" || !strings.HasSuffix(top["filename"].(string), "client_test.go") {
		t.Fatalf("the top of the stack: %v", top)
	}
	for _, fr := range frames {
		for k := range fr.(map[string]any) {
			if k != "filename" && k != "abs_path" && k != "function" && k != "lineno" && k != "in_app" && k != "module" {
				t.Fatalf("the stack carries %q", k)
			}
		}
	}
	user := ev["user"].(map[string]any)
	if user["id"] != "u_1" || user["email"] != "ana@example.com" {
		t.Fatalf("user: %v", user)
	}
	extra := ev["extra"].(map[string]any)
	if fmt.Sprint(extra["order"]) != "88231" || extra["password"] != Redacted {
		t.Fatalf("extra: %v", extra)
	}
	if ev["tags"].(map[string]any)["service"] != "go" {
		t.Fatalf("tags: %v", ev["tags"])
	}
}

func TestErrorsJoinBecomesPartOfTheChain(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	c.CaptureError(bg, fmt.Errorf("save: %w", errors.Join(errors.New("disk full"), errors.New("no network"))), nil)
	ev := f.waitFor(t, "/api/1/envelope/", 1)[0].event(t)
	var got []string
	for _, v := range ev["exception"].(map[string]any)["values"].([]any) {
		got = append(got, v.(map[string]any)["value"].(string))
	}
	want := []string{"no network", "disk full", "disk full\nno network", "save: disk full\nno network"}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Fatalf("the chain: %q", got)
	}
}

// brokenPointer is an error whose Error reads the pointer, as most do.
type brokenPointer struct{ code string }

func (e *brokenPointer) Error() string { return "code " + e.code }

func TestANilErrorIsSaidInsteadOfABlankEvent(t *testing.T) {
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{Release: "v1"})
	if c.CaptureError(bg, nil, nil) == "" {
		t.Fatal("without an id")
	}
	c.Flush(2 * time.Second)
	last := lastValue(t, f.waitFor(t, "/api/1/envelope/", 1)[0].event(t))
	if nothing := contract(t, "error_details.json")["nothing"].(string); last["type"] != "Error" || last["value"] != nothing+" (nil)" {
		t.Fatalf("the event: %v", last)
	}
	// a nil pointer inside the interface is not nil, and does not take the app down
	var typed *brokenPointer
	if c.CaptureError(bg, typed, nil) == "" || c.CaptureError(bg, fmt.Errorf("save: %w", error(nil)), nil) == "" {
		t.Fatal("without an id")
	}
	c.Error(bg, "a typed nil", Fields{"error": typed})
	c.Flush(2 * time.Second)
	if len(f.at("/api/1/envelope/")) != 3 || len(f.items(t, "/v1/logs")) != 1 || out.String() != "" {
		t.Fatalf("lost one of them: %q", out.String())
	}
}

func lastValue(t *testing.T, ev map[string]any) map[string]any {
	t.Helper()
	values := ev["exception"].(map[string]any)["values"].([]any)
	return values[len(values)-1].(map[string]any)
}

// ----- Analytics -----

func TestTrackAndIdentifyLeaveWithTheUserOfTheRequest(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	ctx := c.WithUser(bg, "u_4932")
	c.Identify(ctx, "u_4932", Traits{Email: "ana@example.com", Company: "Shop X", Name: "Ana"})
	c.Track(ctx, "purchased", Fields{"revenue": 129.9, "order": 88231})
	c.Track(bg, "anonymous", nil)
	c.Flush(2 * time.Second)
	events := f.items(t, "/v1/events")
	if len(events) != 3 {
		t.Fatalf("events: %v", events)
	}
	id := events[0]
	traits := id["traits"].(map[string]any)
	if id["type"] != "identify" || id["person_id"] != "u_4932" || traits["email"] != "ana@example.com" || traits["company"] != "Shop X" || traits["name"] != nil {
		t.Fatalf("identify: %v", id)
	}
	tr := events[1]
	props := tr["properties"].(map[string]any)
	if tr["type"] != "event" || tr["name"] != "purchased" || tr["person_id"] != "u_4932" || fmt.Sprint(props["revenue"]) != "129.9" {
		t.Fatalf("track: %v", tr)
	}
	if events[2]["visitor_id"] != "server" || events[2]["person_id"] != nil {
		t.Fatalf("track without a user: %v", events[2])
	}
}

func TestIdentifyFeedsTheFlagContextOfTheSamePerson(t *testing.T) {
	f := newFakeIngest(t)
	flag := toggle("shop", true)
	flag["rules"] = []any{map[string]any{"who": map[string]any{"kind": "company", "value": "Shop X"}, "percent": 100, "split": map[string]any{"on": 100}}}
	f.set(func(f *fakeIngest) { f.rules = []any{flag} })
	c, _ := testClient(t, f, Options{})
	c.Ready(5 * time.Second)
	ctx := c.WithUser(bg, "u1")
	if c.Flag(ctx, "shop", false) {
		t.Fatal("without the company, it does not match")
	}
	c.Identify(ctx, "u1", Traits{Company: "Shop X"})
	if !c.Flag(ctx, "shop", false) {
		t.Fatal("with the company from identify, it matches")
	}
}

// ----- does not start -----

func TestWithoutAKeyItDoesNotStartWarnsOnceAndCallsDoNothing(t *testing.T) {
	c := newClient()
	out := &syncBuffer{}
	c.stderr = out
	c.Init(Options{})
	c.Init(Options{})
	c.Info(bg, "x", nil)
	c.CaptureError(bg, errors.New("x"), nil)
	if c.Flag(bg, "a", false) || !c.Flag(bg, "a", true) || c.Ready(10*time.Millisecond) || !c.Flush(time.Millisecond) || !c.Close(time.Millisecond) {
		t.Fatal("without a key, the calls answer the neutral value")
	}
	if n := strings.Count(out.String(), "the SDK does not start"); n != 1 {
		t.Fatalf("warnings: %q", out.String())
	}
}

func TestKeysThatDoNotStart(t *testing.T) {
	for _, tc := range []struct{ name, key, host, want string }{
		{"the api key", "fita_br_api_abcdefgh123", "", "does not send data"},
		{"HTTP outside the machine", testKey, "http://collector.example", "must be HTTPS"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := newClient()
			out := &syncBuffer{}
			c.stderr = out
			c.Init(Options{Key: tc.key, Host: tc.host})
			if c.cfg.Load() != nil || !strings.Contains(out.String(), tc.want) {
				t.Fatalf("it started, or did not warn: %q", out.String())
			}
		})
	}
}

func TestWarnsWhenThePublicKeyIsUsedOnTheServer(t *testing.T) {
	f := newFakeIngest(t)
	_, out := testClient(t, f, Options{Key: "fita_br_pub_test1234567890"})
	if !strings.Contains(out.String(), "use the secret key") {
		t.Fatalf("the warning is missing: %q", out.String())
	}
}

// ----- never gets in the way -----

type explodes struct{}

func (explodes) String() string { panic("exploded") }

type looped struct{ Self *looped }

func TestStrangeInputAndAPanickingBeforeSendBreakNothing(t *testing.T) {
	f := newFakeIngest(t)
	calls := 0
	c, out := testClient(t, f, Options{BeforeSend: func(kind string, data map[string]any) map[string]any {
		calls++
		if calls == 1 {
			panic("before_send broke")
		}
		return data
	}})
	cycle := map[string]any{}
	cycle["me"] = cycle
	l := &looped{}
	l.Self = l
	var nilCtx context.Context
	c.Info(nilCtx, "strange", Fields{"f": func() {}, "ch": make(chan int), "cycle": cycle, "explode": explodes{}, "struct": l, "nan": 0.0 / zero()})
	c.Info(bg, "second", nil)
	c.Flag(nilCtx, "x", false)
	c.Track(nilCtx, "x", Fields{"f": func() {}})
	c.CaptureError(nilCtx, errors.New("x"), Fields{"cycle": cycle})
	c.WithUser(nilCtx, "u")
	if !c.Flush(2 * time.Second) {
		t.Fatal("the flush did not finish")
	}
	logs := f.items(t, "/v1/logs")
	if len(logs) != 2 {
		t.Fatalf("both logs go out, the first one without before_send: %v", logs)
	}
	first := logs[0]
	if _, has := first["f"]; has {
		t.Fatalf("the function goes away: %v", first)
	}
	if first["cycle"].(map[string]any)["me"] != "[circular]" || first["explode"] != "[unreadable]" || first["nan"] != "NaN" {
		t.Fatalf("the strange one: %v", first)
	}
	if !strings.Contains(out.String(), "BeforeSend panicked") {
		t.Fatalf("the warning is missing: %q", out.String())
	}
}

func zero() float64 { return 0 }

func TestABeforeSendThatCallsTheSDKDoesNotLoopForever(t *testing.T) {
	f := newFakeIngest(t)
	var c *Client
	c, _ = testClient(t, f, Options{BeforeSend: func(kind string, data map[string]any) map[string]any {
		c.Info(bg, "from inside", nil)
		return data
	}})
	c.Info(bg, "from outside", nil)
	c.Flush(2 * time.Second)
}

func TestARefusalWarnsOnceWithTheReasonAndDoesNotRepeat(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.status["/v1/logs"] = 401 })
	c, out := testClient(t, f, Options{})
	c.Info(bg, "a", nil)
	c.Flush(2 * time.Second)
	c.Info(bg, "b", nil)
	c.Flush(2 * time.Second)
	if len(f.at("/v1/logs")) != 2 {
		t.Fatalf("each log once: %d", len(f.at("/v1/logs")))
	}
	if n := strings.Count(out.String(), "the key was rejected"); n != 1 {
		t.Fatalf("warnings: %q", out.String())
	}
}

func TestRetriesWhenFitaIsDown(t *testing.T) {
	f := newFakeIngest(t)
	f.set(func(f *fakeIngest) { f.status["/v1/logs"] = 503 })
	c, _ := testClient(t, f, Options{})
	c.Info(bg, "a", nil)
	f.waitFor(t, "/v1/logs", 1)
	f.set(func(f *fakeIngest) { delete(f.status, "/v1/logs") })
	if !c.Flush(3 * time.Second) {
		t.Fatal("did not send after Fita came back")
	}
	if len(f.at("/v1/logs")) < 2 {
		t.Fatal("did not try again")
	}
}

func TestInDevelopmentItWritesToStderrAndSendsNothing(t *testing.T) {
	f := newFakeIngest(t)
	c, out := testClient(t, f, Options{Env: "development"})
	c.Info(bg, "hello", Fields{"password": "x"})
	c.Flush(time.Second)
	if len(f.at("/v1/logs")) != 0 || len(f.at("/v1/flags/rules")) != 0 {
		t.Fatal("in development nothing goes out")
	}
	if !strings.Contains(out.String(), "(development, not sent) log") || strings.Contains(out.String(), `"x"`) {
		t.Fatalf("stderr: %q", out.String())
	}
}

func TestTheEnvironmentVariableWinsOverTheCode(t *testing.T) {
	f := newFakeIngest(t)
	t.Setenv("FITA_SERVICE", "from-env")
	t.Setenv("FITA_ENV", "staging")
	t.Setenv("FITA_RELEASE", "abc")
	t.Setenv("FITA_KEY", testKey)
	t.Setenv("FITA_HOST", f.URL)
	t.Setenv("FITA_LOG_LEVEL", "error")
	c, _ := testClient(t, nil, Options{Service: "from-code", Env: "production", Key: "fita_br_sec_other1234567", Host: "https://no.example", LogLevel: "debug"})
	c.Warn(bg, "does not go", nil)
	c.Error(bg, "goes", nil)
	c.Flush(2 * time.Second)
	logs := f.items(t, "/v1/logs")
	if len(logs) != 1 || logs[0]["service"] != "from-env" || logs[0]["env"] != "staging" || logs[0]["release"] != "abc" {
		t.Fatalf("logs: %v", logs)
	}
}

func TestFITAENABLEDFalseTurnsEverythingOff(t *testing.T) {
	f := newFakeIngest(t)
	t.Setenv("FITA_ENABLED", "false")
	c, _ := testClient(t, f, Options{})
	c.Info(bg, "x", nil)
	c.Flush(time.Second)
	if c.cfg.Load() != nil || len(f.at("/v1/logs")) != 0 {
		t.Fatal("it started")
	}
}

func TestAfterCloseNothingLeaves(t *testing.T) {
	f := newFakeIngest(t)
	c, _ := testClient(t, f, Options{})
	c.Info(bg, "before", nil)
	if !c.Close(2 * time.Second) {
		t.Fatal("close did not send")
	}
	c.Info(bg, "after", nil)
	c.Init(Options{Key: testKey, Host: f.URL})
	c.Info(bg, "after init", nil)
	time.Sleep(50 * time.Millisecond)
	if got := messages(f.items(t, "/v1/logs")); strings.Join(got, ",") != "before" {
		t.Fatalf("messages: %v", got)
	}
}

// ----- the package -----

func TestTheMainPackageImportsOnlyTheStandardLibrary(t *testing.T) {
	mod, err := os.ReadFile("go.mod")
	if err != nil {
		t.Fatal(err)
	}
	if regexp.MustCompile(`(?m)^\s*require\b`).Match(mod) {
		t.Fatal("the main package's go.mod has a require")
	}
	files, _ := filepath.Glob("*.go")
	inner, _ := filepath.Glob("internal/*/*.go")
	for _, name := range append(files, inner...) {
		if strings.HasSuffix(name, "_test.go") {
			continue
		}
		parsed, err := parser.ParseFile(token.NewFileSet(), name, nil, parser.ImportsOnly)
		if err != nil {
			t.Fatal(err)
		}
		for _, imp := range parsed.Imports {
			path := strings.Trim(imp.Path.Value, `"`)
			first, _, _ := strings.Cut(path, "/")
			if strings.Contains(first, ".") && !strings.HasPrefix(path, ownPrefix+"/") {
				t.Fatalf("%s imports %s, from outside the standard library", name, path)
			}
		}
	}
}
